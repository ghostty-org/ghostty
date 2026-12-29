import AppKit
import Foundation

// The session browser's Chrome engine (CEF). Each tab is Chrome or Safari (WebKit); Chrome is the
// default, the toolbar's Chrome / Safari button switches a tab (Calvin, 2026-11-30: "can we use
// chrome/chromium instead? i find it to be more reliable than safari. though it might be smart to
// at least test on safari").
//
// The CEF code is libsbcef.dylib in Contents/Frameworks (macos/cef/sbcef.mm). It is opened
// here with dlopen at the first Chrome tab that loads a page, so the app links nothing of CEF and
// Chrome costs nothing until then. A copy without the engine (or where it cannot start) uses
// Safari for every tab.

@MainActor
enum SessionsCEF {
    // MARK: The C API

    private typealias EventFn = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, Int32, Int32) -> Void
    private typealias DecideFn = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, Int32, Int32) -> Int32
    private typealias AskFn = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, Int32) -> UnsafeMutablePointer<CChar>?
    private typealias PopupFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int32, Int32) -> UnsafeMutableRawPointer?
    private typealias ResultFn = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?) -> Void
    private struct Callbacks {
        var event: EventFn?
        var decide: DecideFn?
        var ask: AskFn?
        var popup: PopupFn?
    }
    private typealias StartFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafeRawPointer?) -> Int32
    private typealias NewFn = @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias ViewFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias LoadFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void
    private typealias CmdFn = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void
    private typealias StateFn = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    private typealias ZoomFn = @convention(c) (UnsafeMutableRawPointer?, Double) -> Void
    private typealias FindFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int32, Int32) -> Void
    private typealias ReplyFn = @convention(c) (UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?) -> Void
    private typealias DevToolsFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, ResultFn?, UnsafeMutableRawPointer?) -> Int32
    private typealias EventsFn = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?
    private typealias CountFn = @convention(c) () -> Int32
    private typealias VoidFn = @convention(c) () -> Void
    /// A key the page did not take (its NSEvent): 1 when it was Switchboard's.
    private typealias KeyFn = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    private typealias SetKeyFn = @convention(c) (KeyFn?) -> Void

    private static var handle: UnsafeMutableRawPointer?
    private static var fNew: NewFn?
    private static var fDetach: ViewFn?
    private static var fCreate: ViewFn?
    private static var fSetPhone: CmdFn?
    private static var fLoad: LoadFn?
    private static var fCmd: CmdFn?
    private static var fState: StateFn?
    private static var fZoom: ZoomFn?
    private static var fFind: FindFn?
    private static var fReply: ReplyFn?
    private static var fDevTools: DevToolsFn?
    private static var fEvents: EventsFn?
    private static var fCount: CountFn?
    private static var fCloseAll: CountFn?
    private static var fShutdown: VoidFn?
    private static var fOpen: EventsFn2?
    private typealias EventsFn2 = @convention(c) () -> UnsafeMutablePointer<CChar>?
    /// The callbacks live as long as the app (CEF keeps a copy of the struct).
    private static var callbacks = Callbacks()

    /// The engine is in this copy of the app (the dylib and the framework are in its bundle).
    static var available: Bool {
        let fw = Bundle.main.privateFrameworksPath ?? ""
        return FileManager.default.fileExists(atPath: fw + "/libsbcef.dylib")
            && FileManager.default.fileExists(atPath: fw + "/Chromium Embedded Framework.framework")
    }
    /// CEF runs (started at the first Chrome tab that loads).
    private(set) static var started = false
    /// How long CefInitialize took (for checks).
    private(set) static var startSeconds: Double = 0
    /// Why it could not start (then every tab uses Safari).
    private(set) static var problem: String?
    /// How many Chrome browsers live now.
    static var browserCount: Int { Int(fCount?() ?? 0) }
    /// The 1Password extension's ID (its store key is in its manifest, so it matches the store's).
    static let onePasswordID = "aeblfdkhhhdcdjpifhhbdiojplfjncoa"
    static var onePasswordPath: String? {
        let p = (Bundle.main.resourcePath ?? "") + "/cef-extensions/1password"
        return FileManager.default.fileExists(atPath: p + "/manifest.json") ? p : nil
    }

    private static func sym<T>(_ name: String, _ type: T.Type) -> T? {
        guard let handle, let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: type)
    }

    /// Load the dylib and start CEF, once. false: it could not (problem says why).
    static func start() -> Bool {
        if started { return true }
        if problem != nil { return false }
        guard available else { problem = "the Chrome engine is not in this copy"; return false }
        let path = (Bundle.main.privateFrameworksPath ?? "") + "/libsbcef.dylib"
        guard let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            problem = "dlopen \(path): \(String(cString: dlerror()))"
            return false
        }
        handle = h
        let fStart = sym("sbcef_start", StartFn.self)
        fNew = sym("sbcef_view_new", NewFn.self)
        fDetach = sym("sbcef_view_detach", ViewFn.self)
        fCreate = sym("sbcef_view_create", ViewFn.self)
        fSetPhone = sym("sbcef_view_set_phone", CmdFn.self)
        fLoad = sym("sbcef_view_load", LoadFn.self)
        fCmd = sym("sbcef_view_cmd", CmdFn.self)
        fState = sym("sbcef_view_state", StateFn.self)
        fZoom = sym("sbcef_view_zoom", ZoomFn.self)
        fFind = sym("sbcef_view_find", FindFn.self)
        fReply = sym("sbcef_view_reply", ReplyFn.self)
        fDevTools = sym("sbcef_view_devtools", DevToolsFn.self)
        fEvents = sym("sbcef_view_events", EventsFn.self)
        fCount = sym("sbcef_browser_count", CountFn.self)
        fCloseAll = sym("sbcef_close_all", CountFn.self)
        fShutdown = sym("sbcef_shutdown", VoidFn.self)
        fOpen = sym("sbcef_open_browsers", EventsFn2.self)
        guard let fStart, fNew != nil else { problem = "the Chrome engine's library is incomplete"; return false }
        let root = SBPaths.data + "/cef"
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        // No keychain question ("Chromium Safe Storage") for each new profile.
        var switches = ["use-mock-keychain"]
        if let ext = onePasswordPath {
            switches.append("load-extension=\(ext)")
            switches.append("disable-features=DisableLoadExtensionCommandLineSwitch")
            OnePassword.prepareNativeHost(root: root)
        }
        // More Chromium switches, for checks ("a,b=c").
        if let more = ProcessInfo.processInfo.environment["SWITCHBOARD_CEF_SWITCHES"], !more.isEmpty {
            switches += more.split(separator: ",").map(String.init)
        }
        if let port = ProcessInfo.processInfo.environment["SWITCHBOARD_CEF_DEBUG_PORT"], !port.isEmpty {
            switches.append("remote-debugging-port=\(port)")
            switches.append("remote-allow-origins=*")
        }
        menuObserver = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            MainActor.assumeIsolated { trackingMenu = note.object as? NSMenu }
        }
        callbacks = Callbacks(event: onEvent, decide: onDecide, ask: onAsk, popup: onPopup)
        // A key the page did not take goes to Switchboard's own keys (⌘J, ⌘O…) before the
        // app's menu: the page has every key first, as in Chrome (SessionsStore.appAction).
        sym("sbcef_set_key_fn", SetKeyFn.self)?(onKey)
        let t0 = Date()
        let ok = withUnsafePointer(to: &callbacks) { fStart(root, switches.joined(separator: "\n"), UnsafeRawPointer($0)) } == 1
        startSeconds = Date().timeIntervalSince(t0)
        if !ok { problem = "CEF did not start (see \(root)/cef.log)"; return false }
        started = true
        DocPage.log("Chrome engine started in \(Int(startSeconds * 1000)) ms")
        return true
    }

    // MARK: Quit

    /// Set once the Chrome pages closed for a quit.
    private static var closedForQuit = false

    /// Before the app quits: close every Chrome page and wait until CEF says they are gone (at most
    /// 3 s), then `done`, exactly once. Pages that close early let CEF shut down cleanly in
    /// applicationWillTerminate.
    ///
    /// The wait is a timer in the common run loop modes, not a main-queue block: Restart to update
    /// calls NSApp.terminate from a main-queue block, and terminate's own loop runs inside it, so
    /// the main queue was held and the wait never ran again: the app never answered its quit and
    /// took no input (Calvin, 2026-11-30: "restarting switchboard failed. The window is still open
    /// and I cannot interact with any session"). CEF's own pump runs in those modes too.
    static func closeAllForQuit(_ done: @escaping @MainActor () -> Void) {
        guard started, !closedForQuit, browserCount > 0 else { done(); return }
        closedForQuit = true
        armQuitDeadline()
        let t0 = Date()
        _ = fCloseAll?()
        var finished = false
        let timer = Timer(timeInterval: 0.03, repeats: true) { t in
            MainActor.assumeIsolated {
                guard !finished, browserCount == 0 || Date().timeIntervalSince(t0) > 3 else { return }
                finished = true
                t.invalidate()
                let left = browserCount > 0 ? fOpen?().map { p in defer { free(p) }; return String(cString: p) } ?? "" : ""
                DocPage.log("Chrome pages closed for the quit in \(Int(Date().timeIntervalSince(t0) * 1000)) ms (\(browserCount) left\(left.isEmpty ? "" : ": " + left)); run loop mode \(RunLoop.current.currentMode?.rawValue ?? "?")")
                done()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Once the app has decided to quit: whatever CEF does, the process ends within 5 s (a thread of
    /// its own, so a main thread stuck in CEF cannot hold it). The helpers end with it.
    static func armQuitDeadline() {
        guard !deadlineArmed else { return }
        deadlineArmed = true
        quitDeadlineAt = Date().addingTimeInterval(5)
        let log = SBPaths.data + "/browser.log"
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 5) {
            let line = "\(ISO8601DateFormatter().string(from: Date())) The quit took more than 5 s: Switchboard ended itself\n"
            if let h = FileHandle(forWritingAtPath: log) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
            _exit(0)
        }
    }
    private static var deadlineArmed = false
    /// When the deadline ends the process (the quit window counts down to it).
    private(set) static var quitDeadlineAt: Date?

    static func shutdown() {
        guard started else { return }
        armQuitDeadline()   // CefShutdown must not hold the quit either
        fShutdown?()
        started = false
    }

    // MARK: For checks

    private static var menuObserver: Any?
    /// The menu that tracks now (a page's context menu), so a check can read and close it.
    weak static var trackingMenu: NSMenu?

    // MARK: One Chrome page

    /// The Chrome page of one tab: its NSView, and what CEF said last.
    @MainActor final class Page {
        let view: NSView
        fileprivate let raw: UnsafeMutableRawPointer
        private let box: Unmanaged<PageBox>
        weak var owner: DocPage?
        var url: URL?
        var title = ""
        var loading = false
        var canGoBack = false
        var canGoForward = false
        var progress: Double = 0
        /// A text field (or an editable part, or a frame) in the page has the keyboard: ⌘← ⌘→ are its.
        var editableFocused = false
        /// The browser exists and its scripts are set: loads go now (before, the last one waits).
        private(set) var ready = false
        private var queued: URL?
        /// The browser was asked for (its first page given).
        private var asked = false
        private var phoneOn = false
        private var zoomLevel: Double = 0
        var closed = false
        /// What went wrong, for checks: crashes ("status n code"), failed loads.
        var crashes: [String] = []
        var errors: [String] = []
        /// When the view was made, the browser came and the first page loaded (for checks).
        let made = Date()
        var createdAt: Date?
        var firstLoaded: Date?

        /// A new Chrome page (popup: its browser comes from the page that opens it). Nil when the
        /// engine cannot start.
        init?(popup: Bool = false) {
            guard SessionsCEF.start(), let fNew = SessionsCEF.fNew else { return nil }
            let b = Unmanaged<PageBox>.passRetained(PageBox())
            guard let p = fNew("about:blank", b.toOpaque()) else { b.release(); return nil }
            raw = p
            box = b
            view = Unmanaged<NSView>.fromOpaque(p).takeRetainedValue()
            b.takeUnretainedValue().page = self
            view.setAccessibilityLabel("Web page")
        }

        /// The tab is gone: its browser closes and its events stop.
        func close() {
            guard !closed else { return }
            closed = true
            SessionsCEF.fCmd?(raw, 7)
            SessionsCEF.fDetach?(raw)
            view.removeFromSuperview()
            box.release()
        }

        func load(_ url: URL) {
            self.url = url
            if ready { SessionsCEF.fLoad?(raw, url.absoluteString); return }
            if !asked {
                // The browser starts with this page (no about:blank before it in its history); the
                // page scripts come in when it is ready (and again when the page has loaded).
                asked = true
                SessionsCEF.fLoad?(raw, url.absoluteString)
                SessionsCEF.fCreate?(raw)
                return
            }
            queued = url
        }
        func back() { SessionsCEF.fCmd?(raw, 0) }
        func forward() { SessionsCEF.fCmd?(raw, 1) }
        func reload() { SessionsCEF.fCmd?(raw, 2) }
        func reloadPastCache() { SessionsCEF.fCmd?(raw, 6) }
        func stop() { SessionsCEF.fCmd?(raw, 3) }
        func showDevTools() { SessionsCEF.fCmd?(raw, 4) }
        /// An Edit command in the frame that has the keyboard: "copy", "cut", "paste", "selectAll",
        /// "undo", "redo", "pasteAsPlainText" (sbcef's commands 10…16).
        func edit(_ name: String) {
            let codes = ["undo": 10, "redo": 11, "copy": 12, "cut": 13, "paste": 14, "selectAll": 15, "pasteAsPlainText": 16]
            if let c = codes[name] { SessionsCEF.fCmd?(raw, Int32(c)) }
        }
        func closeDevTools() { SessionsCEF.fCmd?(raw, 5) }
        /// The page takes the keyboard: Chromium's view becomes first responder and CEF focuses the page.
        func focus() {
            if let r = responder, let w = view.window { w.makeFirstResponder(r) }
            SessionsCEF.fCmd?(raw, 8)
        }
        var state: Int32 { SessionsCEF.fState?(raw) ?? 0 }
        var hasDevTools: Bool { state & 2 != 0 }

        /// For checks: what Chromium bases the page's visibility on (its view hidden, its window
        /// shown, AppKit's occlusion, and Chromium's own "occluded" mark on the window).
        var visibilityReport: [String: Any] {
            var chain: [[String: Any]] = []
            var v: NSView? = view
            while let x = v, chain.count < 5 {
                chain.append(["class": String(describing: type(of: x)), "hidden": x.isHidden, "hidden_up": x.isHiddenOrHasHiddenAncestor])
                v = x.subviews.first
            }
            var out: [String: Any] = ["chain": chain, "app_active": NSApp.isActive]
            if let w = view.window {
                let occluded = w.responds(to: NSSelectorFromString("isOccluded")) ? (w.value(forKey: "occluded") as? Bool ?? false) : false
                out["window"] = ["number": w.windowNumber, "visible": w.isVisible, "key": w.isKeyWindow, "main": w.isMainWindow,
                                 "appkit_visible": w.occlusionState.contains(.visible), "chromium_occluded": occluded,
                                 "child": w.parent != nil, "title": w.title]
            }
            return out
        }

        /// Chromium's own view in the page (it takes the keyboard).
        var responder: NSView? {
            var best: NSView?
            var stack: [NSView] = [view]
            while let v = stack.popLast() { if v.acceptsFirstResponder { best = v }; stack += v.subviews }
            return best
        }
        /// A responder is the page (Chromium's view or a view in it).
        func contains(_ r: NSResponder?) -> Bool {
            guard let v = r as? NSView else { return false }
            return v === view || v.isDescendant(of: view)
        }

        /// The page's zoom (1 = 100%): CEF's level is log base 1.2.
        func setZoom(_ factor: CGFloat) {
            zoomLevel = Foundation.log(Double(max(0.25, factor))) / Foundation.log(1.2)
            SessionsCEF.fZoom?(raw, zoomLevel)
        }

        func find(_ text: String, forward: Bool, next: Bool) { SessionsCEF.fFind?(raw, text, forward ? 1 : 0, next ? 1 : 0) }
        func stopFinding() { SessionsCEF.fFind?(raw, "", 1, 0) }
        func reply(_ id: Int32, ok: Bool, text: String = "") { SessionsCEF.fReply?(raw, id, ok ? 1 : 0, text) }

        /// Phone: Chrome's own device emulation (as its DevTools device mode): 393 points wide at
        /// 3×, the iPhone user agent, and touch (a click is a tap, a drag scrolls, (hover: none),
        /// (pointer: coarse), a round touch pointer).
        func setPhone(_ on: Bool) {
            phoneOn = on
            SessionsCEF.fSetPhone?(raw, on ? 1 : 0)
            guard ready else { return }
            applyPhone()
        }

        private func applyPhone() {
            if phoneOn {
                devtools("Emulation.setDeviceMetricsOverride", ["width": Int(DocPage.phoneSize.width), "height": 0, "deviceScaleFactor": 3, "mobile": true]) { _, _ in }
                devtools("Emulation.setUserAgentOverride", ["userAgent": DocPage.phoneAgent, "platform": "iPhone"]) { _, _ in }
                devtools("Emulation.setTouchEmulationEnabled", ["enabled": true, "maxTouchPoints": 5]) { _, _ in }
                devtools("Emulation.setEmitTouchEventsForMouse", ["enabled": true, "configuration": "mobile"]) { _, _ in }
            } else {
                devtools("Emulation.clearDeviceMetricsOverride", [:]) { _, _ in }
                devtools("Emulation.setUserAgentOverride", ["userAgent": ""]) { _, _ in }
                devtools("Emulation.setTouchEmulationEnabled", ["enabled": false]) { _, _ in }
                devtools("Emulation.setEmitTouchEventsForMouse", ["enabled": false]) { _, _ in }
            }
        }

        /// JavaScript in the page: an expression, its value (promises are awaited).
        func evaluate(_ expression: String, userGesture: Bool = false, done: @escaping @MainActor (Any?, String?) -> Void) {
            devtools("Runtime.evaluate", ["expression": expression, "returnByValue": true, "awaitPromise": true, "userGesture": userGesture], timeout: 25) { ok, json in
                guard ok, let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { done(nil, ok ? "no answer" : json); return }
                if let ex = obj["exceptionDetails"] as? [String: Any] {
                    let text = ((ex["exception"] as? [String: Any])?["description"] as? String) ?? ex["text"] as? String ?? "exception"
                    done(nil, text)
                    return
                }
                done((obj["result"] as? [String: Any])?["value"], nil)
            }
        }

        /// A picture of the page as it shows (DevTools draws it: a window picture leaves it blank).
        func snapshot(done: @escaping @MainActor (NSImage?) -> Void) {
            devtools("Page.captureScreenshot", ["format": "png"], timeout: 4) { ok, json in
                let obj = ok ? (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] : nil
                done((obj?["data"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap { NSImage(data: $0) })
            }
        }

        /// A DevTools protocol method on the page; done gets the result JSON (or the error).
        /// timeout: the answer gives up after it (a picture of a page that is between two loads
        /// waits for a frame that may not come soon).
        func devtools(_ method: String, _ params: [String: Any]? = nil, timeout: TimeInterval = 0, done: @escaping @MainActor (Bool, String) -> Void) {
            let json = params.flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { String(data: $0, encoding: .utf8) }
            let box = ResultBox(done)
            let b = Unmanaged.passRetained(box)
            let id = SessionsCEF.fDevTools?(raw, method, json, SessionsCEF.onResult, b.toOpaque()) ?? 0
            if id == 0 { b.release(); box.finish(false, "not sent (no browser yet)"); return }
            if timeout > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { MainActor.assumeIsolated { box.finish(false, "no answer in \(Int(timeout)) s") } }
            }
        }

        /// DevTools events kept since the last call (for checks).
        func takeEvents() -> [Any] {
            guard let p = SessionsCEF.fEvents?(raw) else { return [] }
            defer { free(p) }
            return String(cString: p).split(separator: "\n").map { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) ?? String($0) }
        }

        // MARK: From CEF

        /// The browser came: the page scripts go in first (StyleWatch, the keyboard watch), then
        /// the page that waited loads.
        fileprivate func created() {
            createdAt = Date()
            let script = SessionsCEF.pageScript
            // Scripts for new documents run only with the Page domain on.
            devtools("Page.enable", [:]) { _, _ in }
            devtools("Page.addScriptToEvaluateOnNewDocument", ["source": script]) { _, _ in }
            devtools("Runtime.addBinding", ["name": "sbPost"]) { _, _ in }
            devtools("Runtime.enable", [:]) { [weak self] _, _ in
                guard let self else { return }
                self.ready = true
                if self.phoneOn { self.applyPhone() }
                if abs(self.zoomLevel) > 0.001 { SessionsCEF.fZoom?(self.raw, self.zoomLevel) }
                // The first page is already on its way (a popup's: its opener started it): its scripts now.
                self.devtools("Runtime.evaluate", ["expression": script]) { _, _ in }
                if let q = self.queued { self.queued = nil; SessionsCEF.fLoad?(self.raw, q.absoluteString) }
                self.owner?.cefEvent(self, .created, "", 0, 0)
            }
        }

        fileprivate func event(_ ev: Ev, _ text: String, _ a: Int32, _ b: Int32) {
            switch ev {
            case .address: url = URL(string: text)
            case .title: title = text
            case .loading:
                loading = a & 1 != 0
                canGoBack = a & 2 != 0
                canGoForward = a & 4 != 0
                if !loading, firstLoaded == nil, url?.absoluteString != "about:blank" { firstLoaded = Date() }
            case .progress: progress = Double(a) / 1000
            case .crash: crashes.append("status \(a) code \(b)")
            case .error: if b == 1 { errors.append(text.replacingOccurrences(of: "\n", with: " ") + " (\(a))") }
            case .binding:
                guard let o = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
                      let payload = o["payload"] as? String,
                      let m = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { return }
                switch m["h"] as? String {
                case "focus": editableFocused = m["m"] as? Bool ?? false
                case "sbStyles": if let body = m["m"] as? [String: Any] { StyleWatch.handle(body) }
                default: break
                }
                return
            case .created: created(); return
            case .loadEnd:
                // The page scripts in a page that came before they were set (they run once a page).
                if ready { devtools("Runtime.evaluate", ["expression": SessionsCEF.pageScript]) { _, _ in } }
            default: break
            }
            owner?.cefEvent(self, ev, text, a, b)
        }
    }

    /// What CEF tells a page (sbcef.mm's EV_*).
    enum Ev: Int32 {
        case address = 1, title, loading, error, crash, created, closed, progress, loadEnd, favicon, find, binding,
             menu, jsDialog, fileDialog, beforeUnload, download, menuOpen
    }

    /// The scripts every Chrome page gets at its start: the keyboard watch (does a text field have
    /// it) and StyleWatch, whose messages come back through the sbPost binding.
    static let pageScript: String = {
        let focus = #"""
        (() => {
          if (window.__sbChrome) return;
          window.__sbChrome = true;
          const post = (h, m) => { try { window.sbPost(JSON.stringify({ h, m })); } catch (e) {} };
          const editable = () => { const e = document.activeElement; return !!e && (e.isContentEditable || /^(INPUT|TEXTAREA|SELECT|IFRAME)$/.test(e.tagName)); };
          let last = null;
          const tell = () => { const v = editable(); if (v !== last) { last = v; post('focus', v); } };
          addEventListener('focusin', tell, true);
          addEventListener('focusout', () => setTimeout(tell, 0), true);
          addEventListener('pageshow', () => { last = null; tell(); });
        })();
        """#
        let styles = StyleWatch.script.replacingOccurrences(
            of: "window.webkit.messageHandlers.sbStyles.postMessage(m);",
            with: "window.sbPost(JSON.stringify({ h: 'sbStyles', m: m }));")
        return focus + "\nif (window === window.top) {\n" + styles + "\n}"
    }()

    private final class PageBox { weak var page: Page? }
    private final class ResultBox {
        let done: @MainActor (Bool, String) -> Void
        private var fired = false
        init(_ d: @escaping @MainActor (Bool, String) -> Void) { done = d }
        /// Once: the answer, or the time-out, whichever comes first.
        @MainActor func finish(_ ok: Bool, _ s: String) {
            guard !fired else { return }
            fired = true
            done(ok, s)
        }
    }

    private static func page(_ ctx: UnsafeMutableRawPointer?) -> Page? {
        ctx.flatMap { Unmanaged<PageBox>.fromOpaque($0).takeUnretainedValue().page }
    }

    private static let onEvent: EventFn = { ctx, ev, text, a, b in
        let s = text.map { String(cString: $0) } ?? ""
        MainActor.assumeIsolated {
            guard let e = Ev(rawValue: ev) else { return }
            page(ctx)?.event(e, s, a, b)
        }
    }

    private static let onKey: KeyFn = { raw in
        guard let raw else { return 0 }
        let event = Unmanaged<NSEvent>.fromOpaque(raw).takeUnretainedValue()
        return MainActor.assumeIsolated { SessionsStore.shared.pageLeft(event) ? 1 : 0 }
    }

    private static let onDecide: DecideFn = { ctx, kind, url, a, b in
        let s = url.map { String(cString: $0) } ?? ""
        return MainActor.assumeIsolated {
            guard let p = page(ctx), let owner = p.owner, let u = URL(string: s) else { return 0 }
            return owner.cefDecide(kind: kind, url: u, a, b) ? 1 : 0
        }
    }

    private static let onAsk: AskFn = { ctx, kind, text, _ in
        let s = text.map { String(cString: $0) } ?? ""
        return MainActor.assumeIsolated {
            guard kind == 1, page(ctx) != nil else { return nil }
            return strdup(DocPage.downloadDestination(s).path)
        }
    }

    private static let onPopup: PopupFn = { ctx, url, disposition, gesture in
        let s = url.map { String(cString: $0) } ?? ""
        return MainActor.assumeIsolated {
            guard let p = page(ctx), let owner = p.owner, let popup = owner.cefPopup(url: URL(string: s), disposition: disposition, gesture: gesture != 0) else { return nil }
            return popup.raw
        }
    }

    private static let onResult: ResultFn = { ctx, ok, json in
        guard let ctx else { return }
        let s = json.map { String(cString: $0) } ?? ""
        MainActor.assumeIsolated {
            Unmanaged<ResultBox>.fromOpaque(ctx).takeRetainedValue().finish(ok != 0, s)
        }
    }
}

/// 1Password in Chrome tabs: its extension (unpacked in the app, with its store key so the ID is
/// the store's) loads when the engine starts. Its desktop app talks to it through a native
/// messaging host; CEF reads the host's manifest from its own folder, so the manifest 1Password
/// wrote for Google Chrome is copied there.
@MainActor
enum OnePassword {
    static let hostNames = ["com.1password.1password", "com.1password.1password7"]

    static func prepareNativeHost(root: String) {
        let dir = root + "/NativeMessagingHosts"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let chrome = NSHomeDirectory() + "/Library/Application Support/Google/Chrome/NativeMessagingHosts"
        for name in hostNames {
            let src = chrome + "/" + name + ".json", dst = dir + "/" + name + ".json"
            guard let data = FileManager.default.contents(atPath: src),
                  var m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            var origins = m["allowed_origins"] as? [String] ?? []
            let ours = "chrome-extension://\(SessionsCEF.onePasswordID)/"
            if !origins.contains(ours) { origins.append(ours) }
            m["allowed_origins"] = origins
            if let out = try? JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted]) {
                FileManager.default.createFile(atPath: dst, contents: out)
            }
        }
    }

    /// The extension's popup (its toolbar button in Chrome).
    static var popupURL: URL { URL(string: "chrome-extension://\(SessionsCEF.onePasswordID)/popup/index.html")! }
}

/// The 1Password button's popup: the extension's own popup page, in a Chrome page in a popover
/// under the browser's toolbar (as its button in Chrome's toolbar shows it).
@MainActor
enum OnePasswordPopover {
    private static var popover: NSPopover?
    private static var page: SessionsCEF.Page?

    static func show() {
        if let p = popover, p.isShown { p.close(); return }
        guard let window = NSApp.keyWindow ?? SessionsAPI.mainWindow(),
              let holder = findHolder(in: window.contentView?.superview ?? window.contentView) else { return }
        guard let c = page ?? SessionsCEF.Page() else { return }
        page = c
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 560))
        c.view.frame = box.bounds
        c.view.autoresizingMask = [.width, .height]
        box.addSubview(c.view)
        let vc = NSViewController()
        vc.view = box
        let p = NSPopover()
        p.contentViewController = vc
        p.contentSize = box.frame.size
        p.behavior = .transient
        popover = p
        // Under the toolbar, near its right end.
        let r = NSRect(x: holder.bounds.maxX - 220, y: holder.isFlipped ? 0 : holder.bounds.maxY - 1, width: 1, height: 1)
        p.show(relativeTo: r, of: holder, preferredEdge: .minY)
        c.load(OnePassword.popupURL)
    }

    /// For checks: the popup is open, and its page's address and title.
    static var state: [String: Any] {
        ["shown": popover?.isShown ?? false, "url": page?.url?.absoluteString ?? "", "title": page?.title ?? ""]
    }
    static var popupPage: SessionsCEF.Page? { page }

    private static func findHolder(in root: NSView?) -> NSView? {
        guard let root else { return nil }
        var stack: [NSView] = [root]
        while let v = stack.popLast() {
            if v is BrowserPageHolder, v.window != nil { return v }
            stack += v.subviews
        }
        return nil
    }
}
