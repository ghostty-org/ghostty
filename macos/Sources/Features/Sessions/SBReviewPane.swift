import AppKit
import SwiftUI
import WebKit
import ImageIO

/// The review list on screen (SBReviewList keeps it): every session's items in a pane on the left,
/// next to the sidebar (⌘⇧L), or in a window of its own that floats over Switchboard's windows
/// (Float in its header). In this session (⌘I) shows the items of the session in front, with the
/// same page (Pages/switchboard-review.js).
///
/// Each item: its screenshot (click: larger), title, what to check, its link (opens in that
/// session's browser), a checkbox, and a feedback box: Enter sends it to the session as a message
/// that names the item. The microphone button types what you say into the box (SBReviewDictation); the record button
/// records the browser with your voice (SBReviewRecorder) and sends the video.
///
/// Nothing here comes to the front by itself: a new item only updates the list.
@MainActor
final class SBReviewPane: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = SBReviewPane()

    @Published private(set) var docked: Bool
    @Published var width: Double
    @Published private(set) var floating = false
    /// Open reviews and decisions, for the header.
    @Published var waiting = 0
    /// The pane's page; it moves into the window in front, like the sidebar.
    private(set) lazy var dockPage = SBReviewPage()
    private var floatPage: SBReviewPage?
    private var panel: NSPanel?

    private override init() {
        docked = UserDefaults.standard.bool(forKey: "sessions.review.docked")
        width = UserDefaults.standard.object(forKey: "sessions.review.width") as? Double ?? 380
        super.init()
        waiting = SBReviewList.shared.waiting
        SBReviewProbe.shared.start()
    }

    /// ⌘⇧L: the pane on the left opens or closes; while the list floats, its window closes.
    func toggle() {
        if floating { setFloating(false) } else { setDocked(!docked) }
    }

    func setDocked(_ on: Bool) {
        if on, floating { closePanel() }
        docked = on
        UserDefaults.standard.set(on, forKey: "sessions.review.docked")
        if on { SBReviewList.shared.attach(dockPage.webView) }
    }

    func setWidth(_ w: Double) {
        width = min(900, max(300, w))
        UserDefaults.standard.set(width, forKey: "sessions.review.width")
    }

    /// The list in its own window, over Switchboard's windows (it hides while you are in another
    /// app). The pane on the left closes meanwhile.
    func setFloating(_ on: Bool) {
        guard on else { closePanel(); return }
        if docked { docked = false; UserDefaults.standard.set(false, forKey: "sessions.review.docked") }
        floating = true
        let p = panel ?? makePanel()
        panel = p
        if let fp = floatPage { SBReviewList.shared.attach(fp.webView) }
        p.orderFront(nil)
    }

    private func makePanel() -> NSPanel {
        let page = floatPage ?? SBReviewPage()
        floatPage = page
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 680),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        p.title = "Review"
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = true
        p.isReleasedWhenClosed = false
        p.becomesKeyOnlyIfNeeded = true
        p.minSize = NSSize(width: 300, height: 260)
        p.contentView = NSHostingView(rootView: ReviewPaneView(page: page, floating: true))
        p.delegate = self
        if !p.setFrameUsingName("SwitchboardReviewList") {
            // First time: at the left of the window you work in.
            if let w = NSApp.keyWindow ?? NSApp.mainWindow {
                p.setFrameTopLeftPoint(NSPoint(x: w.frame.minX + 24, y: w.frame.maxY - 60))
            } else {
                p.center()
            }
        }
        p.setFrameAutosaveName("SwitchboardReviewList")
        return p
    }

    private func closePanel() {
        floating = false
        panel?.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        floating = false
    }

    var state: [String: Any] {
        ["docked": docked, "floating": floating, "width": width, "waiting": waiting,
         "panelVisible": panel?.isVisible ?? false, "dockInWindow": docked && dockPage.webView.window != nil]
    }

    /// A page of the list, for checks: dock, float or session (In this session).
    func web(_ place: String) -> WKWebView? {
        switch place {
        case "dock": return docked ? dockPage.webView : nil
        case "float": return floating ? floatPage?.webView : nil
        case "session": return SessionsDocPanes.madeToolPage(.session)?.webView
        default: return nil
        }
    }

    // MARK: What a page sends

    /// {type: "review", op, …} from a list page (the pane, its window, or In this session).
    static func handle(_ body: [String: Any], web: WKWebView) {
        let list = SBReviewList.shared
        switch body["op"] as? String ?? "" {
        case "hello":
            list.attach(web)
        case "check":
            guard let id = body["id"] as? String else { return }
            _ = list.setDone(id, body["on"] as? Bool != false, by: "you")
        case "feedback":
            guard let id = body["id"] as? String else { return }
            let text = body["text"] as? String ?? ""
            Task { @MainActor in
                let r = await list.sendFeedback(id, text: text)
                sent(web, id, r.ok, r.message)
            }
        case "open":
            guard let k = body["k"] as? String else { return }
            open(k)
        case "link":
            // The page opens in that session's browser: a running session comes in front first. A
            // session that does not run is not started for it: the page opens in the browser in front.
            guard let k = body["k"] as? String, let s = body["url"] as? String, let url = URL(string: s) else { return }
            let key = list.currentKey(k)
            // The note goes under the cards, not over them (SessionBrowser.noteBottom).
            if SBReviewList.frontKey() == key || !running(key) {
                SessionBrowser.nextOpenFromReview = url
                SessionsLinkOpener.open(url)
            } else {
                open(key)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    SessionBrowser.nextOpenFromReview = url
                    SessionsLinkOpener.open(url)
                }
            }
        case "answer":
            // An option on a card (A, B…): the answer goes to its session, as a reply goes.
            guard let id = body["id"] as? String, let label = body["label"] as? String else { return }
            let text = body["text"] as? String ?? ""
            Task { @MainActor in
                let r = await list.sendAnswer(id, label: label, text: text)
                sent(web, id, r.ok, r.message)
            }
        case "ship":
            // Ship it: "Ship it! merge pr for review item …" to its session, as a reply goes.
            guard let id = body["id"] as? String else { return }
            Task { @MainActor in
                let r = await list.sendShip(id)
                sent(web, id, r.ok, r.message)
            }
        case "warm":
            // The server mark on a card: start the link's server and check it again (SBReviewProbe).
            guard let id = body["id"] as? String else { return }
            SBReviewProbe.shared.warm(id)
        case "dictate":
            // The microphone button: speech recognition into the card's box (SBReviewDictation).
            // Not macOS dictation: `startDictation:` sent from here took the app down (see there).
            guard let id = body["id"] as? String else { return }
            if body["stop"] as? Bool == true { SBReviewDictation.shared.stopForSend(id) } else { SBReviewDictation.shared.toggle(id, web: web) }
        case "quick":
            // Start now / Write a PRD on a planned item: a message to its session.
            guard let id = body["id"] as? String, let what = body["what"] as? String else { return }
            Task { @MainActor in
                let r = await list.sendQuick(id, what)
                sent(web, id, r.ok, r.message)
            }
        case "pasteFiles":
            // ⌘V with files or a picture in a card's box: their paths (a picture is saved as a
            // file), shown as small pictures in the box and sent with the reply.
            guard let id = body["id"] as? String else { return }
            let paths = SessionsAttachments.fromPasteboard(.general)
            guard let d = try? JSONSerialization.data(withJSONObject: [id, paths]) else { return }
            web.evaluateJavaScript("window.SBR && SBR.addFiles && SBR.addFiles(...\(String(decoding: d, as: UTF8.self)))")
        case "zoom":
            // A screenshot, big over the whole Switchboard window (arrows: the others on the page).
            let files = body["files"] as? [String] ?? []
            SBReviewZoom.show(files: files, at: (body["i"] as? NSNumber)?.intValue ?? 0, from: web)
        case "rec":
            // The record button: start, or stop and send (SBReviewRecorder).
            guard let id = body["id"] as? String else { return }
            SBReviewRecorder.shared.toggle(id, text: body["text"] as? String ?? "", web: web)
        case "mics":
            // The microphone list, in your order ({"order": [names]}).
            if let order = body["order"] as? [String] { SBReviewRecorder.shared.micOrder = order }
            list.pushAll()
        case "dock":
            shared.setDocked(true)
        case "float":
            shared.setFloating(true)
        default:
            break
        }
    }

    /// Tell the page whether its feedback went.
    static func sent(_ web: WKWebView, _ id: String, _ ok: Bool, _ message: String) {
        guard let d = try? JSONSerialization.data(withJSONObject: [id, message]) else { return }
        web.evaluateJavaScript("(a => window.SBR && SBR.sent(a[0], \(ok), a[1]))(\(String(decoding: d, as: UTF8.self)))")
    }

    static func running(_ key: String) -> Bool {
        if SBPeers.isPeer(key) { return SBPeers.shared.row(key)?.row["o"] as? Bool ?? false }
        return Switchboard.shared.entry(key)?.isOpen ?? false
    }

    /// Go to a session: one of this Mac's, or another machine's (its conversation in place of the terminal).
    static func open(_ k: String) {
        let key = SBReviewList.shared.currentKey(k)
        if SBPeers.isPeer(key) {
            SessionSwitchLog.because("the review list: open a session of another machine")
            SBPeers.shared.open(key)
        } else {
            SessionsStore.shared.open(key: key, via: "the review list")
        }
    }
}

/// One page of the list (all sessions), in the pane on the left or in the list's window.
@MainActor
final class SBReviewPage: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let webView: WKWebView

    override init() {
        let config = WKWebViewConfiguration()
        SBReviewShots.register(config)
        let web = SBReviewWebView(frame: .zero, configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        webView = web
        super.init()
        config.userContentController.add(WeakHandler(self), name: "sessions")
        web.navigationDelegate = self
        if let url = Bundle.main.url(forResource: "switchboard-review", withExtension: "html") {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], body["type"] as? String == "review" else { return }
        SBReviewPane.handle(body, web: webView)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        // The page itself loads from the app; a link the page did not take goes to the browser.
        if action.navigationType == .linkActivated, let url = action.request.url {
            decisionHandler(.cancel)
            if url.scheme == "http" || url.scheme == "https" { SessionsLinkOpener.open(url) }
            return
        }
        decisionHandler(.allow)
    }

    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: SBReviewPage?
        init(_ t: SBReviewPage) { target = t }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            MainActor.assumeIsolated { target?.userContentController(c, didReceive: m) }
        }
    }
}

/// A review list page. Files or a picture dragged onto it: Switchboard takes them and gives their
/// paths to the card under the pointer, where they show as small pictures in the reply box. The
/// page alone learns only the files' names, and WebKit put the path in the box as text.
final class SBReviewWebView: WKWebView {
    private func files(_ s: NSDraggingInfo) -> Bool { SessionsAttachments.hasFiles(s.draggingPasteboard) }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        files(sender) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        files(sender) ? .copy : super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if let sender, files(sender) { return }
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        files(sender) ? true : super.prepareForDragOperation(sender)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let sender, files(sender) { return }
        super.concludeDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard files(sender) else { return super.performDragOperation(sender) }
        let paths = SessionsAttachments.fromPasteboard(sender.draggingPasteboard)
        let p = convert(sender.draggingLocation, from: nil)
        let y = isFlipped ? p.y : bounds.height - p.y
        guard !paths.isEmpty, let d = try? JSONSerialization.data(withJSONObject: paths) else { return false }
        evaluateJavaScript("window.SBR && SBR.dropFiles && SBR.dropFiles(\(String(decoding: d, as: UTF8.self)), \(Int(p.x)), \(Int(y)))")
        return true
    }
}

/// sbreview://shot/<file>: an item's screenshot, from review/ in Switchboard's data folder.
/// sbreview://file/?p=<path>&w=N: a picture attached to a reply, at most N pixels on its longer side.
final class SBReviewShots: NSObject, WKURLSchemeHandler {
    static let shared = SBReviewShots()

    static func register(_ config: WKWebViewConfiguration) {
        config.setURLSchemeHandler(shared, forURLScheme: "sbreview")
    }

    /// Tasks WebKit stopped before their picture was ready (a thumbnail is made off the main thread).
    private var stopped = Set<ObjectIdentifier>()
    private let work = DispatchQueue(label: "switchboard.review.thumbs", qos: .userInitiated)

    /// `?w=N`: a picture at most N pixels wide or high (cards show screenshots small). A page
    /// decodes every picture at its full size: 80 screenshots of a Retina screen took about
    /// 500 MB in the page and its GPU process; thumbnails take an eighth. They are kept in
    /// review/.thumbs/ and made again when the screenshot is newer.
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        if let url = task.request.url, url.host == "file" { attached(url, task); return }
        guard let url = task.request.url, url.host == "shot" else {
            task.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        let name = url.lastPathComponent
        let path = SBPaths.data + "/review/" + name
        guard !name.hasPrefix("."), !name.contains("/"), FileManager.default.fileExists(atPath: path) else {
            task.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        let width = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "w" }?.value.flatMap(Int.init).map { min(max($0, 64), 4096) }
        let id = ObjectIdentifier(task)
        work.async {
            let made = width.flatMap { Self.thumbnail(path, name: name, width: $0) }
            let data = made ?? FileManager.default.contents(atPath: path)
            let ext = made != nil ? "png" : (name as NSString).pathExtension.lowercased()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.stopped.remove(id) == nil else { return }
                    guard let data else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
                    let mime = ["png": "image/png", "jpg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"][ext] ?? "application/octet-stream"
                    task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
                    task.didReceive(data)
                    task.didFinish()
                }
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        stopped.insert(ObjectIdentifier(task))
    }

    /// An attached picture (pictures only), made small off the main thread.
    private func attached(_ url: URL, _ task: any WKURLSchemeTask) {
        let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let path = ((q.first { $0.name == "p" }?.value ?? "") as NSString).expandingTildeInPath
        let width = q.first { $0.name == "w" }?.value.flatMap(Int.init).map { min(max($0, 64), 4096) } ?? 1600
        let ext = (path as NSString).pathExtension.lowercased()
        guard path.hasPrefix("/"), ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp"].contains(ext) else {
            task.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        let id = ObjectIdentifier(task)
        work.async {
            var data: Data?
            if let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
               let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                                                       kCGImageSourceThumbnailMaxPixelSize: width] as CFDictionary) {
                let out = NSMutableData()
                if let dst = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(dst, img, nil)
                    if CGImageDestinationFinalize(dst) { data = out as Data }
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.stopped.remove(id) == nil else { return }
                    guard let data else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
                    task.didReceive(URLResponse(url: url, mimeType: "image/png", expectedContentLength: data.count, textEncodingName: nil))
                    task.didReceive(data)
                    task.didFinish()
                }
            }
        }
    }

    /// The small copies of a screenshot that is gone.
    nonisolated static func removeThumbnails(of name: String) {
        let dir = SBPaths.data + "/review/.thumbs", base = "-" + (name as NSString).deletingPathExtension + ".png"
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(base) {
            try? FileManager.default.removeItem(atPath: dir + "/" + f)
        }
    }

    /// The screenshot at most `width` pixels on its longer side, as PNG (nil: it is already that
    /// small, or it cannot be read).
    nonisolated static func thumbnail(_ path: String, name: String, width: Int) -> Data? {
        let dir = SBPaths.data + "/review/.thumbs"
        let out = dir + "/\(width)-" + (name as NSString).deletingPathExtension + ".png"
        let fm = FileManager.default
        let srcDate = (try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date ?? .distantFuture
        if let d = (try? fm.attributesOfItem(atPath: out)[.modificationDate]) as? Date, d >= srcDate,
           let data = fm.contents(atPath: out) { return data }
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              max(w, h) > width else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: width]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, nil)
        guard CGImageDestinationFinalize(dst) else { return nil }
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? (data as Data).write(to: URL(fileURLWithPath: out), options: .atomic)
        return data as Data
    }
}

/// The list's pane: its name, how many items wait on you, Float (or Dock) and Close, then the page.
struct ReviewPaneView: View {
    let page: SBReviewPage
    let floating: Bool
    @ObservedObject private var pane = SBReviewPane.shared

    private var hint: some View {
        Text("⌘⇧L").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).fixedSize()
    }

    @ViewBuilder private var waits: some View {
        if pane.waiting > 0 {
            Text("\(pane.waiting) wait\(pane.waiting == 1 ? "s" : "") on you")
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).fixedSize()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Review").font(.system(size: 13, weight: .semibold)).fixedSize()
                // In a narrow pane the shortcut goes first, then the count; the buttons keep their words.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { hint; waits }
                    waits
                    Color.clear.frame(width: 0, height: 0)
                }
                .layoutPriority(1)   // offered the room before the spacer, so it shows what fits
                Spacer(minLength: 4)
                Button {
                    if floating { pane.setDocked(true) } else { pane.setFloating(true) }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: floating ? "sidebar.left" : "macwindow.on.rectangle").font(.system(size: 12, weight: .semibold))
                        Text(floating ? "Dock" : "Float").font(.system(size: 13, weight: .semibold)).lineLimit(1).fixedSize()
                    }
                    .padding(.horizontal, 8).frame(minHeight: 30).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(floating ? "Put the list back on the left of the window" : "Show the list in its own window, over the browser")
                if !floating {
                    Button { pane.setDocked(false) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                            Text("Close").font(.system(size: 13, weight: .semibold)).lineLimit(1).fixedSize()
                        }
                        .padding(.horizontal, 8).frame(minHeight: 30).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Close (⌘⇧L)")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            Divider()
            ToolWebHolderView(web: page.webView)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
