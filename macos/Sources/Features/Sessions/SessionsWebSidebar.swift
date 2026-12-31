import AppKit
import SwiftUI
import WebKit

extension WKWebView {
    /// Call `window.<obj>.<method>(…)` in the page with JSON data, each argument a JSON text the
    /// page parses. The script is the same text for every call, so WebKit compiles it once. A
    /// script with the data written into it (`evaluateJavaScript("X.setData({…})")`) is a new
    /// program each time, and the page's process kept them: the sidebar, sent all the sessions
    /// dozens of times a minute, grew to about 200 MB with 30 sessions open (M4, 2026-12-31).
    func callPage(_ obj: String, _ method: String, json args: [String]) {
        var named: [String: Any] = [:]
        for (i, a) in args.enumerated() { named["a\(i)"] = a }
        let list = args.indices.map { "JSON.parse(a\($0))" }.joined(separator: ", ")
        callAsyncJavaScript("if (window.\(obj) && \(obj).\(method)) \(obj).\(method)(\(list))",
                            arguments: named, in: nil, in: .page, completionHandler: nil)
    }
}

/// The sessions sidebar and the panel above the terminal, as two web pages shipped
/// in the app (Pages/switchboard-sidebar.html, Pages/switchboard-panel.html). The
/// session tracker (Switchboard) sends them the sessions; they ask it to search.
///
/// One web view is shared by all windows and moves into whichever window is in
/// front, so the app holds one page in memory, not one per session window.
/// Clicks, menus, questions and keyboard shortcuts stay native: the page calls
/// the app through `window.webkit.messageHandlers.sessions`.
@MainActor
final class SessionsWeb: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply, WKNavigationDelegate, ObservableObject {
    /// The sidebar page.
    static let shared = SessionsWeb(path: "sidebar")
    /// The banner above the terminal: this session, its login, what it needs, and its tabs.
    static let banner = SessionsWeb(path: "banner")
    /// The conversation view (to try out), in place of a session's terminal (SBConvView).
    static let conv = SessionsWeb(path: "conv")

    let webView: WKWebView
    let path: String
    private var loaded = false
    /// The panel above the terminal has one fixed height, so nothing ever jumps.
    /// banner.html lays itself out for exactly this height.
    static let bannerHeight: CGFloat = 94

    init(path: String) {
        self.path = path
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let controller = WKUserContentController()
        config.userContentController = controller
        let web = SessionsWebView(frame: .zero, configuration: config)
        webView = web
        super.init()
        web.owner = self
        controller.add(self, name: "sessions")
        controller.addScriptMessageHandler(self, contentWorld: .page, name: "sessionsReply")
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsMagnification = false
    }

    func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        load()
    }

    /// The page from the app bundle. The base URL keeps the address the helper used to
    /// serve it from, so what the page remembers (row order, folded groups, column
    /// settings: its localStorage) carries over.
    private func load() {
        let file = path == "sidebar" ? "switchboard-sidebar" : path == "conv" ? "switchboard-conversation" : "switchboard-panel"
        guard let url = Bundle.main.url(forResource: file, withExtension: "html"),
              let html = try? String(contentsOf: url, encoding: .utf8) else { return }
        webView.loadHTMLString(html, baseURL: URL(string: "http://127.0.0.1:4477/\(path)"))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A new page (first load, or a reload) knows nothing yet.
        pageReady()
    }

    private func pageReady() {
        lastContext = ""
        if let json = Switchboard.shared.currentJSON() { setData(json) }
        if path == "sidebar" {
            setFocus(SessionsStore.shared.focusedSurfaceID)
            setHistory(back: SessionHistory.shared.canGoBack, forward: SessionHistory.shared.canGoForward)
        } else if path == "conv" {
            if let k = convKey { show(k) }
        } else { pushBannerContext() }
    }

    // MARK: The conversation view

    /// The session the conversation page shows.
    private(set) var convKey: String?

    /// Show this session's conversation (and the message to jump to, once).
    func show(_ k: String) {
        guard path == "conv" else { return }
        convKey = k
        loadIfNeeded()
        let jump = SBConvView.shared.takeJump(k)
        guard let data = try? JSONSerialization.data(withJSONObject: ["k": k, "jump": jump as Any? ?? NSNull()] as [String: Any]),
              let json = String(data: data, encoding: .utf8) else { return }
        sendUnsent()
        webView.callPage("Conv", "show", json: [json])
        // The reply box gets the keyboard, not the terminal under the view (after the session
        // switch, which gives its terminal the keyboard).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.convKey == k, let w = self.webView.window, w.isKeyWindow else { return }
            w.makeFirstResponder(self.webView)
            self.webView.evaluateJavaScript("document.getElementById('input') && document.getElementById('input').focus()")
        }
    }

    /// The panel's switch follows the view: its context again, now.
    func refreshContext() {
        lastContext = ""
        pushBannerContext()
    }

    /// Whether the ‹ and › buttons can go anywhere.
    func setHistory(back: Bool, forward: Bool) {
        guard path == "sidebar" else { return }
        // With when you last visited each session: the Visited sort and its times.
        webView.evaluateJavaScript("window.Sessions && Sessions.setHistory && Sessions.setHistory(\(back), \(forward), \(SessionHistory.shared.visitTimesJSON))")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        lastContext = ""
        load()
    }

    /// The newest data while the page is not shown: it gets it when it shows (`shown`).
    private var unsent: String?

    /// The sessions (the tracker's JSON), whenever they change. The Conversation page gets nothing
    /// while it is not in a window or is hidden (no Conversation view shows): each call woke it up
    /// for nothing, about 47 times a minute (2026-12-30). The sidebar and the panel always get it:
    /// the sidebar's order drives ⌘↑ and ⌘↓ also while it is hidden.
    func setData(_ json: String) {
        if path == "conv", webView.window == nil || webView.isHiddenOrHasHiddenAncestor {
            unsent = json
            return
        }
        unsent = nil
        let fn = path == "sidebar" ? "Sessions" : path == "conv" ? "Conv" : "Banner"
        webView.callPage(fn, "setData", json: [json])
    }

    /// The page is shown again (in a window, not hidden): the data it missed meanwhile.
    func shown() {
        guard let json = unsent, webView.window != nil, !webView.isHiddenOrHasHiddenAncestor else { return }
        setData(json)
    }

    /// The data the Conversation page missed, now, before it shows a session (its reply box
    /// names the session from these rows).
    private func sendUnsent() {
        guard let json = unsent else { return }
        unsent = nil
        webView.callPage("Conv", "setData", json: [json])
    }

    // MARK: Banner context (which window, its terminals, its tabs, update)

    private var lastContext = ""

    /// Tell the banner which session window is in front, its terminals and tabs.
    func pushBannerContext() {
        guard path == "banner" else { return }
        // The window that holds the banner now (it follows the front window), even
        // when the app is not active.
        let candidates = [webView.window, NSApp.keyWindow, NSApp.mainWindow]
        let key = candidates.compactMap { $0 }.first { $0.windowController is BaseTerminalController }
        // The panel belongs to the whole window (the session), not to one tab: send
        // the terminals of every tab, first tab first, so a new shell tab keeps the
        // same session above it.
        // One window holds every session: the panel shows the tabs of the session you are in.
        let shown = key.map { $0.tabGroup?.selectedWindow ?? $0 }
        let windows: [NSWindow] = (shown?.windowController as? TerminalController)
            .map { SessionsAPI.windows(ofWorkspace: $0.sessionsWorkspace) } ?? shown.map { [$0] } ?? []
        let surfaces = windows.flatMap {
            ($0.windowController as? BaseTerminalController)?.surfaceTree.root?.leaves().map { $0.id.uuidString } ?? []
        }
        var tabs: [[String: Any]] = []
        if let key {
            // Tabs live in the panel, always shown. TerminalWindow hides the macOS tab bar.
            let selected = shown ?? key
            for w in windows {
                let surfaceTitle = (w.windowController as? BaseTerminalController)?.focusedSurface?.title ?? ""
                let title = !surfaceTitle.isEmpty ? surfaceTitle : (w.title == "Switchboard" || w.title.isEmpty ? "Terminal" : w.title)
                tabs.append(["id": w.windowNumber, "title": title, "selected": w === selected])
            }
        }
        var ctx: [String: Any] = ["surfaces": surfaces, "tabs": tabs, "board": SBBoard.shared.summary,
                                  "conv": Array(SBConvView.shared.on).sorted()]
        // Another machine's session in front (SBPeers): the panel is about it, not the terminal under it.
        if let p = SBPeers.shared.panelContext() { ctx["peer"] = p }
        // The session's browser while it is hidden (⌘B): the panel offers it again, with its tab count.
        if let ws = (shown?.windowController as? TerminalController)?.sessionsWorkspace,
           let b = SessionsDocPanes.shared.browsers[ws], b.isOpen, b.hidden {
            ctx["browser"] = ["tabs": b.tabs.count]
        }
        let v = SessionsVersion.shared
        // "busy": a quit or restart runs (SessionsQuit): the panel's Update button is off.
        if v.updateAvailable { ctx["update"] = ["running": v.runningBuild, "installed": v.installedBuild, "busy": SessionsQuit.shared.busy] }
        guard let data = try? JSONSerialization.data(withJSONObject: ctx, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        if json == lastContext { return }
        lastContext = json
        webView.evaluateJavaScript("window.Banner ? (Banner.setContext(\(json)), true) : false") { [weak self] result, _ in
            // Not delivered (the page was still loading): send it again next time.
            if (result as? Bool) != true { self?.lastContext = "" }
        }
    }

    /// Links (artifacts and so on) open in the browser, not inside the sidebar.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .linkActivated, let url = action.request.url {
            SessionsLinkOpener.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    // MARK: App → page

    /// A pick in a menu the page asked for (pageMenu): back to the page, with the menu's id.
    func pageMenuPick(_ id: String, _ value: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [id, value]),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.Sessions && Sessions.menuPick && Sessions.menuPick(...\(json))")
    }

    /// Move all to: a list that shows only one login shows every login again.
    func loginMoved(from: String, to: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [from, to]),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.Sessions && Sessions.loginMoved && Sessions.loginMoved(...\(json))")
    }

    /// A usage card's menu: hide that card (on false), show it again, or show every hidden card (nil).
    func setCardShown(_ id: String?, _ on: Bool) {
        guard let data = try? JSONSerialization.data(withJSONObject: [id.map { $0 as Any } ?? NSNull(), on]),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.Sessions && Sessions.setCardShown && Sessions.setCardShown(...\(json))")
    }

    func setFolder(_ path: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [path]),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.Sessions && Sessions.setFolder(\(json)[0])")
    }

    func setFocus(_ id: String?) {
        let arg = id.map { "'\($0)'" } ?? "null"
        webView.evaluateJavaScript("window.Sessions && Sessions.setFocus(\(arg))")
    }

    /// ⌘N: the sidebar's New session form, with the keyboard in its message.
    func openNewForm(tries: Int = 10) {
        guard let w = webView.window, w.isKeyWindow || tries == 0 else {
            if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.openNewForm(tries: tries - 1) } }
            return
        }
        w.makeFirstResponder(webView)
        webView.evaluateJavaScript("window.Sessions && Sessions.openNewForm && Sessions.openNewForm()")
    }

    /// ⌘1 ⌘2: one column or two, as a click on the sidebar's 1 | 2 switch.
    func setColumns(_ n: Int, tries: Int = 20) {
        // Just shown (the sidebar was hidden): the page joins the window a moment later. Out of
        // a window the page's script waited until the next key, and that key's change was lost.
        guard webView.window != nil || tries == 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.setColumns(n, tries: tries - 1) }
            return
        }
        webView.evaluateJavaScript("window.Sessions && Sessions.setCols && Sessions.setCols(\(n))")
    }

    func focusSearch(tries: Int = 10) {
        // Just shown (⌘P with the sidebar hidden): the page joins the window a moment later.
        guard let w = webView.window, w.isKeyWindow || tries == 0 else {
            if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.focusSearch(tries: tries - 1) } }
            return
        }
        w.makeFirstResponder(webView)
        webView.evaluateJavaScript("window.Sessions && Sessions.focusSearch()")
    }

    // MARK: Page → app

    /// Questions with an answer: search.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any] else { replyHandler(nil, nil); return }
        if body["type"] as? String == "pasteFiles" {
            // A paste in the new-session form with files or a picture in it: their paths.
            replyHandler(["paths": SessionsAttachments.fromPasteboard(.general)], nil)
            return
        }
        if body["type"] as? String == "conv", let k = body["k"] as? String, SBPeers.isPeer(k) {
            // A session of another machine (SBPeers): what its connection got.
            replyHandler(SBPeers.shared.items(k, fresh: body["fresh"] as? Bool == true), nil)
            return
        }
        if body["type"] as? String == "convSend", let k = body["k"] as? String, let text = body["text"] as? String, SBPeers.isPeer(k) {
            // The reply box of another machine's session: sent there, typed once (its files first).
            let files = (body["files"] as? [String] ?? []).filter { FileManager.default.fileExists(atPath: $0) }
            Task { @MainActor in
                let r = await SBPeers.shared.send(k, text, files: files)
                replyHandler(["ok": r.ok, "message": r.message], nil)
            }
            return
        }
        if body["type"] as? String == "peerKeys", let k = body["k"] as? String {
            // The keys under another machine's terminal screen (Esc, ⌃C, ↑, ↓, Return, 1, 2, 3).
            let keys = body["keys"] as? [String] ?? []
            Task { @MainActor in
                let r = await SBPeers.shared.keys(k, keys)
                replyHandler(["ok": r.ok, "message": r.message], nil)
            }
            return
        }
        if body["type"] as? String == "conv", let k = body["k"] as? String {
            // The conversation page asks for its items: all, or what is new.
            let fresh = body["fresh"] as? Bool == true
            Task { @MainActor in replyHandler(await SBConvView.shared.items(k, fresh: fresh), nil) }
            return
        }
        if body["type"] as? String == "convSend", let k = body["k"] as? String, let text = body["text"] as? String {
            // The conversation page's reply box: typed into the session's terminal, with Return.
            // Files dropped or pasted there go below the message, as paths (for a session on
            // another machine, copied there first, as from the phone).
            let files = (body["files"] as? [String] ?? []).filter { FileManager.default.fileExists(atPath: $0) }
            guard !files.isEmpty else {
                let (ok, msg) = Switchboard.shared.send(k, text)
                replyHandler(["ok": ok, "message": msg], nil)
                return
            }
            Task { @MainActor in
                var paths = files
                if let e = Switchboard.shared.entry(k), e.isOpen, let sf = e.surface_id {
                    let r = await Switchboard.shared.filesFor(surface: sf, files)
                    guard let p = r.paths else { replyHandler(["ok": false, "message": r.problem], nil); return }
                    paths = p
                }
                let (ok, msg) = Switchboard.shared.send(k, Switchboard.firstMessage(text, files: paths))
                replyHandler(["ok": ok, "message": msg], nil)
            }
            return
        }
        guard body["type"] as? String == "search" else { replyHandler(nil, nil); return }
        let q = (body["q"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if body["deep"] as? Bool == true {
            // "Search inside conversations": only when you ask for it.
            Task { @MainActor in replyHandler(await Switchboard.shared.searchConversations(q), nil) }
            return
        }
        // As you type: the sessions in the list, by name, summary, folder…
        var reply: [String: Any] = ["s": Switchboard.shared.search(q)]
        // …and your other machines' sessions (SBPeers), running or not.
        reply["p"] = Switchboard.shared.searchPeers(q)
        // A pasted session id (or "claude --resume <id>"): offer to resume it.
        guard let r = q.lowercased().range(of: #"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#, options: .regularExpression) else {
            replyHandler(reply, nil)
            return
        }
        let sid = String(q.lowercased()[r])
        Task { @MainActor in
            reply["id"] = await Switchboard.shared.lookupSessionID(sid) ?? ["id": sid, "missing": true]
            replyHandler(reply, nil)
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        let store = SessionsStore.shared
        switch type {
        case "ready":
            pageReady()
        case "convView":
            // Conversation | Terminal (the panel's switch, or the conversation page's).
            guard let k = body["k"] as? String else { return }
            if SBPeers.isPeer(k) {
                // Another machine's session: Conversation | Terminal is its screen there, or not.
                if let on = body["on"] as? Bool { SBPeers.shared.setScreen(k, !on) } else { SBPeers.shared.toggleScreen() }
                return
            }
            if let on = body["on"] as? Bool { SBConvView.shared.set(k, on) } else { SBConvView.shared.toggle(k) }
        case "convFocus":
            // The composer was clicked: the page takes the keyboard from the terminal under it.
            webView.window?.makeFirstResponder(webView)
        case "histBack":
            SessionHistory.shared.goBack("the ‹ button")
        case "histForward":
            SessionHistory.shared.goForward("the › button")
        case "movedAway":
            SessionsWebView.listMovedWhileAway = true
        case "histMenu":
            menuActions = []
            let menu = SessionHistory.shared.menu { [unowned self] title, checked, action in self.item(title, checked: checked, action) }
            let x = body["x"] as? Double ?? 0, y = body["y"] as? Double ?? 0
            let point = webView.isFlipped ? NSPoint(x: x, y: y) : NSPoint(x: x, y: webView.bounds.height - y)
            menu.popUp(positioning: nil, at: point, in: webView)
        case "phoneLinkSignIn":
            // The sidebar's "Your other machines' sessions" card: sign in with Simplero (the browser).
            SBAccount.shared.signIn()
        case "newWarm":
            // The new-session form opened on a login (or closed): start its Claude now, so it
            // is at its prompt by the time you press Enter.
            // On another machine there is no spare: look whether that machine answers instead.
            let machine = (body["machine"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            SBSpares.shared.want(machine == nil ? body["login"] as? String : nil)
            SessionsWebView.newFormOpen = (body["login"] as? String) != nil || body["open"] as? Bool == true
            if SessionsFormState.shared.open != SessionsWebView.newFormOpen { SessionsFormState.shared.open = SessionsWebView.newFormOpen }
            if let m = SBMachines.named(machine) {
                Task { @MainActor in _ = await SBMachines.prepare(m, force: true); Switchboard.shared.publish() }
            }
        case "wide":
            // A dropdown opened or closed (see SessionsFormState.wide).
            let w = max(0, CGFloat(body["w"] as? Double ?? 0))
            if SessionsFormState.shared.wide != w { SessionsFormState.shared.wide = w }
        case "newFolder":
            // The folder new sessions start in: the spares wait there.
            if let cwd = body["cwd"] as? String, !cwd.isEmpty { SBSpares.shared.folder = SBPaths.expand(cwd); SBSpares.shared.tick() }
        case "open":
            guard let k = body["k"] as? String else { return }
            store.open(key: k, via: body["via"] as? String ?? "a click on the sidebar")
        case "peerOpen":
            // A session of another machine: its conversation in place of the terminal (SBPeers).
            guard let k = body["k"] as? String, SBPeers.isPeer(k) else { return }
            SBPeers.shared.open(k)
        case "peerClose":
            SBPeers.shared.close()
        case "peerScreen":
            // The conversation page of another machine's session shows its terminal screen, or not.
            guard let k = body["k"] as? String else { return }
            SBPeers.shared.setScreen(k, body["on"] as? Bool == true)
        case "pageMenu":
            // A menu the page describes: the toolbar menus over each column of the sidebar (where
            // it runs, the agent's state, sort and group, the filters). Native, so it is never
            // squeezed into the sidebar's width; a pick goes back to the page (pageMenuPick).
            guard let id = body["id"] as? String else { return }
            menuActions = []
            let menu = pageMenu(body["items"] as? [[String: Any]] ?? [], id: id)
            lastPageMenu = menu
            let x = body["x"] as? Double ?? 0, y = body["y"] as? Double ?? 0
            let point = webView.isFlipped ? NSPoint(x: x, y: y) : NSPoint(x: x, y: webView.bounds.height - y)
            menu.popUp(positioning: nil, at: point, in: webView)
            if lastPageMenu === menu { lastPageMenu = nil }
        case "folderMenu":
            // Where new sessions start: your usual folders, or any folder.
            let folders = body["folders"] as? [String] ?? []
            let current = body["current"] as? String ?? ""
            let machine = (body["machine"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            menuActions = []
            let menu = NSMenu()
            let head = NSMenuItem(title: machine.map { "Start it in this folder on \($0):" } ?? "Start new sessions in:", action: nil, keyEquivalent: "")
            head.isEnabled = false
            menu.addItem(head)
            for f in folders {
                menu.addItem(item(f, checked: f == current) { [weak self] in self?.setFolder(f) })
            }
            menu.addItem(.separator())
            if let machine {
                // A folder there: this Mac cannot browse it, so you type it.
                menu.addItem(item("Other folder on \(machine)…") { [weak self] in
                    self?.ask("Folder on \(machine)", placeholder: "~/Simplero-2", initial: current) { self?.setFolder($0) }
                })
                let x = body["x"] as? Double ?? 0, y = body["y"] as? Double ?? 0
                let point = webView.isFlipped ? NSPoint(x: x, y: y) : NSPoint(x: x, y: webView.bounds.height - y)
                menu.popUp(positioning: nil, at: point, in: webView)
                return
            }
            menu.addItem(item("Other folder…") { [weak self] in
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.prompt = "Use this folder"
                panel.message = "New sessions start in this folder."
                panel.directoryURL = URL(fileURLWithPath: (current as NSString).expandingTildeInPath)
                guard panel.runModal() == .OK, let url = panel.url else { return }
                let home = NSHomeDirectory()
                let path = url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
                self?.setFolder(path)
            })
            let x = body["x"] as? Double ?? 0, y = body["y"] as? Double ?? 0
            let point = webView.isFlipped ? NSPoint(x: x, y: y) : NSPoint(x: x, y: webView.bounds.height - y)
            menu.popUp(positioning: nil, at: point, in: webView)
        case "nav":
            store.navOrder = body["keys"] as? [String] ?? []
        case "menu":
            guard let k = body["k"] as? String, let s = store.payload?.s.first(where: { $0.k == k }) else { return }
            showMenu(for: s)
        case "subMenu":
            // Right-click a usage card at the top: Move all to (a Claude login), Hide this card, and
            // Show <name> for each card you hid.
            let d = body["d"] as? String
            guard let card = body["card"] as? String ?? d else { return }
            let menu: NSMenu
            if let d = d { menu = loginCardMenu(for: d) } else { menuActions = []; menu = NSMenu() }
            addCardItems(menu, card: card, last: body["last"] as? Bool == true,
                         hidden: (body["hidden"] as? [[String]] ?? []).filter { $0.count == 2 })
            guard !menu.items.isEmpty else { return }
            let point = webView.convert(webView.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
            menu.popUp(positioning: nil, at: point, in: webView)
        case "loginMenu":
            // A native menu, so it draws over the terminal instead of being cut off by the banner.
            guard let k = body["k"] as? String else { return }
            let menu = loginPillMenu(k, current: body["ld"] as? String ?? "")
            let x = body["x"] as? Double ?? 0, y = body["y"] as? Double ?? 0
            let point = webView.isFlipped ? NSPoint(x: x, y: y) : NSPoint(x: x, y: webView.bounds.height - y)
            menu.popUp(positioning: nil, at: point, in: webView)
        case "stageMenu":
            // The panel's Board button: move this session to another column of the Board (⌘⇧B)
            // without leaving it.
            guard let k = body["k"] as? String else { return }
            let now = body["col"] as? String ?? ""
            menuActions = []
            let menu = NSMenu()
            let head = NSMenuItem(title: "Move it on the Board to:", action: nil, keyEquivalent: "")
            head.isEnabled = false
            menu.addItem(head)
            for c in SBBoard.shared.columns {
                guard let id = c["id"] else { continue }
                let i = item(c["name"] ?? "Column", checked: id == now) { SBBoard.shared.move(k, to: id) }
                if id == now { i.action = nil }
                menu.addItem(i)
            }
            menu.addItem(.separator())
            if !now.isEmpty { menu.addItem(item("Take it off the Board") { SBBoard.shared.move(k, to: nil) }) }
            if SessionsDocPanes.shared.tool != SBToolPage.Kind.board.rawValue {
                menu.addItem(item("Show the Board  ⌘⇧B") { SessionsDocPanes.shared.toggle(.board) })
            }
            let x = body["x"] as? Double ?? 0, y = body["y"] as? Double ?? 0
            let point = webView.isFlipped ? NSPoint(x: x, y: y) : NSPoint(x: x, y: webView.bounds.height - y)
            menu.popUp(positioning: nil, at: point, in: webView)
        case "openLink":
            guard let u = body["url"] as? String, let url = URL(string: u) else { return }
            SessionsLinkOpener.open(url)
        case "seen":
            if let k = body["k"] as? String, let t = (body["t"] as? NSNumber)?.doubleValue { Switchboard.shared.noteSeen(k, at: t) }
        case "showBrowser":
            // The panel's Browser button: the hidden browser of this session shows again.
            if let ws = (webView.window?.windowController as? TerminalController)?.sessionsWorkspace {
                SessionsDocPanes.shared.browsers[ws]?.setHidden(false)
            }
        case "changes":
            // The files chip in the panel: what this session changed.
            guard let k = body["k"] as? String else { return }
            SessionsDocPanes.shared.openChanges(k)
        case "switchLogin":
            guard let k = body["k"] as? String, let login = body["login"] as? String else { return }
            store.send(["op": "switch", "k": k, "login": login])
        case "op":
            if let o = body["o"] as? [String: Any] {
                SessionSwitchLog.because("the sidebar: \(o["op"] as? String ?? "an action")")
                if let op = o["op"] as? String, let k = o["k"] as? String,
                   let action = ["done": "Archive", "close": "Close", "park": "Park", "pin_off": "Turn off", "turn_off": "Turn off"][op],
                   !(op == "pin_off" || op == "turn_off" ? store.confirmTurnOff(k) : store.confirmClose(k, action: action)) { return }
                if o["op"] as? String == "resume_conv", let key = o["key"] as? String,
                   let d = SBHistory.shared.doc(key), let warning = SBHistory.shared.otherMacWarning(d) {
                    // Another Mac changed it in the last minutes: it may still run there.
                    let alert = NSAlert()
                    alert.messageText = "Resume “\(d.title)” here?"
                    alert.informativeText = warning
                    alert.addButton(withTitle: "Resume here")
                    alert.addButton(withTitle: "Cancel")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                    var forced = o
                    forced["force"] = true
                    store.send(forced)
                    return
                }
                if o["op"] as? String == "new" {
                    // The form cleared itself: give the message back if the session did not start.
                    store.send(o) { [weak self] ok in
                        if !ok { self?.webView.evaluateJavaScript("window.Sessions && Sessions.newFailed && Sessions.newFailed()") }
                    }
                    return
                }
                store.send(o)
            }
        case "restartUpdate":
            SessionsVersion.shared.restart()
        case "colsWidth":
            // Columns 2 → 1 halves the sidebar; 1 → 2 doubles it (Calvin, 2026-12-02). The same
            // limits as dragging its edge. SessionsSidebar reads this setting (@AppStorage).
            guard let f = body["factor"] as? Double, f > 0 else { return }
            let d = UserDefaults.standard, key = "sessions.sidebar.width"
            let w = d.object(forKey: key) as? Double ?? 460
            d.set(min(1000, max(300, (w * f).rounded())), forKey: key)
        case "selectTab":
            guard let id = body["id"] as? Int, let w = NSApp.window(withWindowNumber: id) else { return }
            SessionSwitchLog.because("a tab in the panel")
            SessionsAPI.bringForward(w)
            lastContext = ""
            pushBannerContext()
        case "newTab":
            guard let appDelegate = NSApp.delegate as? AppDelegate, let key = NSApp.keyWindow else { return }
            _ = TerminalController.newTab(appDelegate.ghostty, from: key)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.lastContext = ""; self.pushBannerContext() }
        case "closeTab":
            guard let id = body["id"] as? Int, let w = NSApp.window(withWindowNumber: id) else { return }
            // Close this tab only (asks first if something still runs in it).
            if let controller = w.windowController as? TerminalController { controller.closeTab(nil) } else { w.performClose(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.lastContext = ""; self.pushBannerContext() }
        case "blur":
            // Esc in the search box: give the keyboard back to the terminal.
            if let controller = webView.window?.windowController as? BaseTerminalController,
               let view = controller.focusedSurface {
                webView.window?.makeFirstResponder(view)
            }
        default:
            break
        }
    }

    // MARK: Native right-click menu

    private var menuActions: [() -> Void] = []
    /// The page's menu while it is open (for checks: /sb/sessionmenu {"page": true}).
    var lastPageMenu: NSMenu?

    /// A menu from the page's items: {t, v, on, tip}, {head}, {sep}, or {t, on, sub: [items]}.
    private func pageMenu(_ items: [[String: Any]], id: String) -> NSMenu {
        let menu = NSMenu()
        for it in items {
            if it["sep"] as? Bool == true { menu.addItem(.separator()); continue }
            if let head = it["head"] as? String {
                let h = NSMenuItem(title: head, action: nil, keyEquivalent: "")
                h.isEnabled = false
                menu.addItem(h)
                continue
            }
            let title = it["t"] as? String ?? ""
            let i: NSMenuItem
            if let sub = it["sub"] as? [[String: Any]] {
                i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                i.submenu = pageMenu(sub, id: id)
            } else {
                let v = it["v"] as? String ?? ""
                i = item(title) { [weak self] in self?.pageMenuPick(id, v) }
            }
            i.state = it["on"] as? Bool == true ? .on : .off
            if let tip = it["tip"] as? String, !tip.isEmpty { i.toolTip = tip }
            menu.addItem(i)
        }
        return menu
    }

    @objc private func runMenuItem(_ sender: NSMenuItem) {
        guard sender.tag >= 0, sender.tag < menuActions.count else { return }
        menuActions[sender.tag]()
    }

    /// A login's menu line also says how it stands: what is left of its week, when it resets,
    /// and its free resets, in a lighter color after the name.
    @MainActor static func addStanding(_ i: NSMenuItem, _ dir: String) {
        guard let more = Switchboard.shared.loginStanding(dir) else { return }
        let t = NSMutableAttributedString(string: i.title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        t.append(NSAttributedString(string: "   " + more, attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                                                                       .foregroundColor: NSColor.secondaryLabelColor]))
        i.attributedTitle = t
    }

    private func item(_ title: String, checked: Bool = false, _ action: @escaping () -> Void) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: #selector(runMenuItem(_:)), keyEquivalent: "")
        i.target = self
        i.tag = menuActions.count
        i.state = checked ? .on : .off
        menuActions.append(action)
        return i
    }

    /// Move to folder: Claude resumes the conversation in the folder you pick, when its turn is
    /// over and you are not looking at it (right away when it waits for you).
    private func moveItems(_ s: SessionItem) -> [NSMenuItem] {
        let store = SessionsStore.shared
        var items: [NSMenuItem] = []
        func disabled(_ t: String) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
            i.isEnabled = false
            return i
        }
        if let to = s.mv, s.mvm != true {
            items.append(disabled(s.mvr == "#slot" ? "Puts its work in a slot when its turn is over" : "Moves to \(to) when its turn is over"))
            items.append(item(s.mvr == "#slot" ? "Do it now (stops what it does)" : "Move now (stops what it does)") { store.send(["op": "move", "k": s.k, "cwd": s.mvr ?? to, "now": true]) })
            items.append(item("Don’t move it") { store.send(["op": "move_cancel", "k": s.k]) })
            items.append(.separator())
        }
        let here = s.cwd ?? ""
        if here == Switchboard.defaultFolder && s.isOpen && s.mvr != "#slot" {
            // In the shared checkout: its Claude moves its own changes to a slot of its own.
            items.append(item("Put its work in a slot (out of ~/Simplero)") { store.send(["op": "move", "k": s.k, "cwd": "#slot"]) })
            items.append(.separator())
        }
        for f in Switchboard.shared.usualFolders() {
            if f == here {
                items.append(item("\(f)  (now)", checked: true) {})
                items.last?.action = nil
            } else {
                items.append(item(f, checked: f == s.mv) { store.send(["op": "move", "k": s.k, "cwd": f]) })
            }
        }
        items.append(.separator())
        items.append(item("Other folder…") {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.prompt = "Move here"
            panel.message = "Claude resumes “\(s.n)” in this folder."
            panel.directoryURL = URL(fileURLWithPath: (here as NSString).expandingTildeInPath)
            guard panel.runModal() == .OK, let url = panel.url else { return }
            store.send(["op": "move", "k": s.k, "cwd": SBPaths.tilde(url.path)])
        })
        return items
    }

    private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let m = NSMenu(title: title)
        items.forEach { m.addItem($0) }
        parent.submenu = m
        return parent
    }

    /// Reopen in: a closed session runs again on the machine, agent and Claude login you pick, in
    /// one step (Switchboard.reopenIn). Machine › agent › login; a check mark on what it was.
    private func reopenInItems(_ s: SessionItem) -> [NSMenuItem] {
        let store = SessionsStore.shared
        let from = s.a ?? "claude"
        let canMove = from == "claude" || from == "agy"
        let places: [(String, String)] = [("", "This Mac")] + SBMachines.all.map { ($0.name, $0.name) }
        return places.compactMap { (m, title) -> NSMenuItem? in
            let here = m == (s.m ?? "")
            guard here || canMove else { return nil }
            let agents: [NSMenuItem] = SBContinue.startable(on: m.isEmpty ? nil : m).map { a in
                let go = { (login: String?) in
                    var msg: [String: Any] = ["op": "reopen_in", "k": s.k, "machine": m, "agent": a]
                    if let login { msg["login"] = login }
                    SessionSwitchLog.because("Reopen in on “\(s.n)”")
                    store.send(msg)
                }
                guard a == "claude" else { return item(SBContinue.name(a), checked: here && a == from) { go(nil) } }
                let logins = SBLogins.dirs.map { d in
                    let i = item(store.payload?.spares?[d]?.lg ?? SBLogins.short(d), checked: here && from == "claude" && s.ld == d) { go(d) }
                    Self.addStanding(i, d)
                    return i
                }
                let sub = submenu("Claude", logins)
                if here && from == "claude" { sub.state = .on }
                return sub
            }
            let i = submenu(title, agents)
            if here { i.state = .on }
            return i
        }
    }

    private func ask(_ title: String, placeholder: String, initial: String = "", done: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = placeholder
        field.stringValue = initial
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            let v = field.stringValue.trimmingCharacters(in: .whitespaces)
            if !v.isEmpty { done(v) }
        }
    }

    /// A login card's right-click menu (also for checks: /sb/sessionmenu with "login"): Move all
    /// to › the other logins. Sessions that do not run change at once; running ones when their
    /// turn is over.
    /// The panel's login button: another login for a Claude session. A Codex, Grok or
    /// Antigravity session has no Claude login: its button offers only Continue in.
    /// (Also for checks: /sb/sessionmenu with "pill".)
    func loginPillMenu(_ k: String, current: String) -> NSMenu {
        let store = SessionsStore.shared
        menuActions = []
        let menu = NSMenu()
        if let e = Switchboard.shared.entry(k), let a = e.agent, a != "claude" {
            let targets = continueItems(k, title: { "Continue in " + $0 })
            if targets.isEmpty {
                let none = NSMenuItem(title: "It cannot continue in another agent yet", action: nil, keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
            }
            targets.forEach { menu.addItem($0) }
            return menu
        }
        let head = NSMenuItem(title: "Resume this conversation with:", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        for dir in SBLogins.dirs {
            let name = SBLogins.short(dir)
            let i = item(dir == current ? "\(name) (now)" : name, checked: dir == current) {
                store.send(["op": "switch", "k": k, "login": dir])
            }
            if dir == current { i.action = nil }
            Self.addStanding(i, dir)
            menu.addItem(i)
        }
        return menu
    }

    /// Continue in: one item per agent the session can go on in (SBContinue.targets). Claude is
    /// a submenu of its logins, the login with room first.
    private func continueItems(_ k: String, title: (String) -> String = { $0 }) -> [NSMenuItem] {
        let store = SessionsStore.shared
        return SBContinue.targets(Switchboard.shared.entry(k)).map { a in
            guard a == "claude" else {
                return item(title(SBContinue.name(a))) { store.send(["op": "continue_in", "k": k, "agent": a]) }
            }
            return submenu(title("Claude"), SBContinue.logins().map { d in
                let i = item(store.payload?.spares?[d]?.lg ?? SBLogins.short(d)) {
                    store.send(["op": "continue_in", "k": k, "agent": "claude", "login": d])
                }
                Self.addStanding(i, d)
                return i
            })
        }
    }

    func loginCardMenu(for d: String) -> NSMenu {
        let sb = Switchboard.shared
        menuActions = []
        let menu = NSMenu()
        let name = { (x: String) in SessionsStore.shared.payload?.spares?[x]?.lg ?? SBLogins.short(x) }
        let all = sb.loginSessions(d), running = all.filter { $0.e.isOpen }.count
        if all.isEmpty {
            let i = NSMenuItem(title: "No sessions on \(name(d))", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        } else {
            let others: [NSMenuItem] = SBLogins.dirs.filter { $0 != d }.map { to in
                let wk = sb.usePct(to, "wk")
                return item(name(to) + (wk.map { "  ·  \($0)% of the week used" } ?? "")) { [weak self] in
                    sb.moveAllSessions(from: d, to: to)
                    self?.loginMoved(from: d, to: to)
                }
            }
            let head = NSMenuItem(title: all.count == 1 ? "1 session" : "\(all.count) sessions"
                + (running > 0 ? " (\(running) running: \(running == 1 ? "it moves" : "they move") when \(running == 1 ? "its" : "their") turn is over)" : ""),
                action: nil, keyEquivalent: "")
            head.isEnabled = false
            menu.addItem(submenu("Move all to", [head, .separator()] + others))
        }
        let waiting = sb.loginMovesWaiting(from: d)
        if waiting > 0 {
            menu.addItem(item(waiting == 1 ? "Don’t move the 1 waiting session" : "Don’t move the \(waiting) waiting sessions") { sb.cancelLoginMoves(from: d) })
        }
        return menu
    }

    /// A usage card's own items: hide it, and bring back each card you hid. The page keeps the
    /// list (`hidden`: id and name); the last card you see cannot hide, so one is always there.
    private func addCardItems(_ menu: NSMenu, card: String, last: Bool, hidden: [[String]]) {
        var items: [NSMenuItem] = []
        if !last { items.append(item("Hide this card") { [weak self] in self?.setCardShown(card, false) }) }
        for h in hidden { items.append(item("Show \(h[1])") { [weak self] in self?.setCardShown(h[0], true) }) }
        if hidden.count > 1 { items.append(item("Show all hidden cards") { [weak self] in self?.setCardShown(nil, true) }) }
        if !items.isEmpty && !menu.items.isEmpty { menu.addItem(.separator()) }
        items.forEach { menu.addItem($0) }
    }

    private func showMenu(for s: SessionItem) {
        let menu = sessionMenu(for: s)
        let point = webView.convert(webView.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        menu.popUp(positioning: nil, at: point, in: webView)
    }

    /// The session's right-click menu (also for checks: /sb/sessionmenu).
    func sessionMenu(for s: SessionItem) -> NSMenu {
        let store = SessionsStore.shared
        menuActions = []
        let menu = NSMenu()
        menu.addItem(item(s.isOpen ? "Go to session" : s.isPinned || s.isOff ? "Start it" : "Reopen here") { store.open(s) })
        // Reopen in: another machine, agent or Claude login, in one step.
        if !s.isOpen && !s.isPinned && s.a != "shell" && s.k.contains(":") && !s.k.hasPrefix("surface:") && !s.k.hasPrefix("peer:") {
            menu.addItem(submenu("Reopen in", reopenInItems(s)))
        }
        // Restart: its agent stops and starts again on the same conversation, in the same terminal.
        // Also while it works (it is stuck), with no question.
        if s.isOpen && s.a != "shell" {
            menu.addItem(item("Restart") { store.send(["op": "restart", "k": s.k]) })
        }
        // A pin stays: no Archive or Close. Unpin it first.
        if s.isPinned {
            let n = (store.pins.firstIndex { $0.k == s.k } ?? 99) + 1
            if s.isOpen {
                // It stops (its memory is free again) and stays pinned: a click starts it again.
                menu.addItem(item("Turn off (keeps the pin)") {
                    guard store.confirmTurnOff(s.k) else { return }
                    store.send(["op": "pin_off", "k": s.k])
                })
            }
            menu.addItem(item("Unpin" + (n <= 9 ? "  (⌃\(n))" : "")) { store.send(["op": "unpin", "k": s.k]) })
            // Its place among the pins (⌃1…⌃9 follow it). Dragging a pin does the same.
            let keys = store.pins.map(\.k)
            if let i = keys.firstIndex(of: s.k) {
                let move = { (to: Int) -> NSMenuItem in
                    let it = self.item(to < i ? "Move left" : "Move right") {
                        var order = keys
                        order.swapAt(i, to)
                        store.send(["op": "pin_order", "keys": order])
                    }
                    if !keys.indices.contains(to) { it.action = nil }
                    return it
                }
                menu.addItem(move(i - 1))
                menu.addItem(move(i + 1))
            }
        } else if s.isOpen || s.a != "shell" {
            let n = store.pins.count + 1
            menu.addItem(item("Pin" + (n <= 9 ? "  (⌃\(n) opens it)" : "")) { store.send(["op": "pin", "k": s.k]) })
        }
        // Close: it stops, and stays under Not running until you archive it (a click resumes it).
        // Archive: you are done with it.
        if s.isOpen && !s.isPinned {
            if s.a == "shell" {
                // A shell has nothing to resume, so it is only closed.
                menu.addItem(item("Close (it and its tabs)") {
                    guard store.confirmClose(s.k, action: "Close") else { return }
                    store.send(["op": "done", "k": s.k])
                })
            } else {
                // It stops (its memory is free again) and its card stays in its list: a click starts it again.
                menu.addItem(item("Turn off (keeps its card)") {
                    guard store.confirmTurnOff(s.k) else { return }
                    store.send(["op": "turn_off", "k": s.k])
                })
                menu.addItem(item("Close (keep it under Not running)") {
                    guard store.confirmClose(s.k, action: "Close") else { return }
                    store.send(["op": "close", "k": s.k])
                })
                menu.addItem(item("Archive (done with it)") {
                    guard store.confirmClose(s.k, action: "Archive") else { return }
                    store.send(["op": "done", "k": s.k])
                })
            }
        } else if !s.isPinned && !s.isOpen && s.a != "shell" {
            if s.isArchived {
                menu.addItem(item("Take it out of the Archive") { store.send(["op": "unarchive", "k": s.k]) })
            } else {
                menu.addItem(item("Move to the Archive") { store.send(["op": "done", "k": s.k]) })
            }
        }
        menu.addItem(item(s.st == "handled" ? "Needs me again" : "Mark as handled") { store.send(["op": "ack", "k": s.k]) })
        // Priority: first in every list. Its Board column can make it one too.
        if s.a != "shell" {
            let marked = SBBoard.shared.markedPriority(s.k)
            menu.addItem(item("Priority (first in every list)", checked: marked) { SBBoard.shared.setPriority(s.k, !marked) })
            if !marked, let col = SBBoard.shared.priorityColumn(s.k, onBoard: s.isOpen) {
                let i = NSMenuItem(title: "Priority: it is in “\(col)” on the Board", action: nil, keyEquivalent: "")
                i.isEnabled = false
                menu.addItem(i)
            }
        }
        // Its column on the Board, as the Board's own card menu does. A pin stays in Pinned.
        if !s.isPinned && !s.isArchived {
            let now = SBBoard.shared.column(of: s.k, onBoard: s.isOpen && s.a != "shell")
            var cols: [NSMenuItem] = SBBoard.shared.columns.compactMap { c in
                guard let id = c["id"] else { return nil }
                let i = item(c["name"] ?? "Column", checked: id == now) { SBBoard.shared.move(s.k, to: id) }
                if id == now { i.action = nil }
                return i
            }
            if !now.isEmpty { cols += [.separator(), item("Take it off the Board") { SBBoard.shared.move(s.k, to: nil) }] }
            menu.addItem(submenu("Move to column", cols))
        }
        menu.addItem(.separator())
        menu.addItem(submenu("Class", (store.payload?.classes ?? []).map { c in
            item(c, checked: s.c == c) { store.send(["op": "cls", "k": s.k, "cls": c]) }
        } + [.separator(), item("New class…") { [weak self] in
            self?.ask("New class", placeholder: "e.g. Infra") { store.send(["op": "cls", "k": s.k, "cls": $0]) }
        }]))
        menu.addItem(submenu("Labels", (store.payload?.labels ?? []).map { l in
            item(l, checked: s.labels.contains(l)) { store.send(["op": "label", "k": s.k, "label": l]) }
        } + [.separator(), item("New label…") { [weak self] in
            self?.ask("New label", placeholder: "e.g. later") { store.send(["op": "label", "k": s.k, "label": $0]) }
        }]))
        menu.addItem(item("Rename…") { [weak self] in
            self?.ask("Rename session", placeholder: "Name", initial: s.n) { store.send(["op": "rename", "k": s.k, "name": $0]) }
        })
        if s.isOpen, let replies = s.rp?.filter({ $0.count >= 2 }), !replies.isEmpty {
            menu.addItem(submenu("Reply", replies.map { r in item(r[0]) { store.send(["op": "send", "k": s.k, "text": r[1]]) } }))
        }
        if let arts = s.art, !arts.isEmpty {
            menu.addItem(submenu("Artifacts", arts.map { u in
                item("Open " + (u.split(separator: "/").last.map(String.init) ?? u)) {
                    if let url = URL(string: u) { SessionsLinkOpener.open(url) }
                }
            }))
        }
        // A Codex, Grok or Antigravity session has no Claude login to switch.
        if s.a == nil || s.a == "claude" || s.a == "shell" {
            menu.addItem(submenu("Switch login", SBLogins.dirs.map { d in
                let i = item(store.payload?.spares?[d]?.lg ?? SBLogins.short(d), checked: s.ld == d) {
                    if s.ld != d { store.send(["op": "switch", "k": s.k, "login": d]) }
                }
                Self.addStanding(i, d)
                return i
            }))
        }
        // Continue in: a new session of another agent takes the work over, here or on its machine.
        let onward = continueItems(s.k)
        if !onward.isEmpty { menu.addItem(submenu("Continue in", onward)) }
        // Move to machine: Claude and Antigravity sessions (Move to folder: Claude only).
        let isClaude = s.a == "claude" && s.k.hasPrefix("claude:"), isAgy = s.a == "agy" && s.k.hasPrefix("agy:")
        if isClaude || isAgy {
            if isClaude && s.m == nil { menu.addItem(submenu("Move to folder", moveItems(s))) }
            // This Mac and every machine but the one it runs on.
            let places = (s.m == nil ? [] : [("", "This Mac")]) + SBMachines.all.filter { $0.name != s.m }.map { ($0.name, $0.name) }
            if !places.isEmpty {
                // With its work tree: the branch, its commits, its uncommitted changes and new files.
                // (Antigravity in the shared checkout moves only its conversation: no "with its work tree".)
                var items: [NSMenuItem] = []
                if s.mvm == true, let to = s.mv {
                    let head = NSMenuItem(title: "Moves to \(to) when its turn is over", action: nil, keyEquivalent: "")
                    head.isEnabled = false
                    items.append(head)
                    items.append(item("Move now (stops what it does)") { store.send(["op": "move", "k": s.k, "cwd": s.mvr ?? "@", "now": true]) })
                    items.append(item("Don’t move it") { store.send(["op": "move_cancel", "k": s.k]) })
                    items.append(.separator())
                }
                for (target, title) in places {
                    items.append(item(isAgy ? title : "\(title) (with its work tree)", checked: s.mvm == true && s.mvr == "@" + target) {
                        store.send(["op": "move", "k": s.k, "cwd": "@" + target])
                    })
                }
                menu.addItem(submenu("Move to machine", items))
            }
        }
        if !s.isOpen && !s.isPinned {
            menu.addItem(.separator())
            menu.addItem(item("Remove from list") { store.send(["op": "forget", "k": s.k]) })
        }
        return menu
    }
}

/// The New session form is open: the sidebar's page is drawn wider than its column, over the
/// window, so the form has the room it needs (Calvin, 2026-11-29: "the new session modal doesn't
/// have to be confined to the left part of the app").
@MainActor
final class SessionsFormState: ObservableObject {
    static let shared = SessionsFormState()
    @Published var open = false
    /// The form's width over the window (the page lays the form out at this width, less 26).
    static let width: CGFloat = 720
    /// A dropdown in the page is open (the Deploy question, the New session form): the page asks
    /// to be drawn this wide (points from its left edge; 0: only its column), over the window, so a
    /// dropdown is never squeezed into the sidebar (Calvin, 2026-12-05: "stop restricting width of
    /// dropdowns to the left sidebar width. For good. No need. It's a damn dropdown!!"). The page
    /// (`wideOn`) keeps the part outside the sidebar clear; a click there closes the dropdown.
    @Published var wide: CGFloat = 0
    /// The page is drawn wider than its column now.
    var isWide: Bool { open || wide > 0 }

    /// The page's width while wide: what it asked for, inside the window (32 points to spare).
    func pageWidth(sidebar: CGFloat, total: CGFloat) -> CGFloat {
        let want = max(open ? Self.width : 0, wide)
        return want > 0 ? max(sidebar, min(want, total - 32)) : sidebar
    }
}

/// The pages' web view. Files dropped on it: the page only learns their names, so their paths
/// go to the sidebar page from here (the new-session form attaches them).
final class SessionsWebView: WKWebView {
    /// The new-session form is open (the page says so with `newWarm`).
    static var newFormOpen = false

    /// The page this view shows (it gets the data it missed while hidden when it shows).
    weak var owner: SessionsWeb?

    override func viewDidUnhide() {
        super.viewDidUnhide()
        owner?.shown()
    }

    /// This page (or a view inside it) has the keyboard.
    var hasKeyboard: Bool {
        guard let r = window?.firstResponder as? NSView else { return false }
        return r === self || r.isDescendant(of: self)
    }

    /// ⌘V, ⌘C, ⌘X, ⌘A go straight to the page when it has the keyboard. Through the
    /// menu, ⌘V did not reach the new-session form. A paste with files or a picture on the
    /// clipboard attaches them to the open form (by their paths; a picture is saved as a file).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘ with an arrow (and ⇧ to select) in the open new-session form: it moves in the text,
        // not to another session or tab.
        if Self.newFormOpen, event.type == .keyDown, hasKeyboard,
           event.modifierFlags.contains(.command), (123...126).contains(event.keyCode) {
            keyDown(with: event)
            return true
        }
        guard event.type == .keyDown, hasKeyboard,
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        let action: Selector
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "v":
            // The new-session form, or the conversation page's reply box: the files or the picture.
            if Self.newFormOpen || self === SessionsWeb.conv.webView, SessionsAttachments.hasFiles(.general) {
                let paths = SessionsAttachments.fromPasteboard(.general)
                if let data = try? JSONSerialization.data(withJSONObject: paths), let json = String(data: data, encoding: .utf8) {
                    evaluateJavaScript("window.Sessions && Sessions.droppedFiles && Sessions.droppedFiles(\(json))")
                }
                return true
            }
            action = #selector(NSText.paste(_:))
        case "c": action = #selector(NSText.copy(_:))
        case "x": action = #selector(NSText.cut(_:))
        case "a": action = #selector(NSText.selectAll(_:))
        default: return super.performKeyEquivalent(with: event)
        }
        return NSApp.sendAction(action, to: self, from: nil)
    }

    /// The page must not look like it has the keyboard when it does not: tell it when the
    /// keyboard leaves (a click in the terminal), and after it moves to another window
    /// (⌘↑ ⌘↓), where the terminal has the keyboard. Its focused field stays focused in the
    /// page otherwise, with a blinking caret.
    /// The rows moved while you were in another app (the page says so, see `Sessions.away`).
    static var listMovedWhileAway = false

    /// The first click on a window in the background also clicks the row (WebKit refuses it
    /// by default, so a click from another app only brought the window forward). Not when that
    /// click brings Switchboard back and the rows moved while you were away: another session
    /// may be where the one you saw was. That click only brings Switchboard forward.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        let comingBack = !NSApp.isActive || Date().timeIntervalSince(SessionSwitchLog.activeSince) < 0.5
        guard comingBack, Self.listMovedWhileAway else { return true }
        SessionSwitchLog.line("A click on the sidebar brought Switchboard back and opened nothing: the rows moved while you were away")
        return false
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { keyboardLeft() }
        return ok
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        owner?.shown()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, let w = self.window else { return }
            let r = w.firstResponder
            if !(r === self || (r as? NSView)?.isDescendant(of: self) == true) { self.keyboardLeft() }
        }
    }

    private func keyboardLeft() {
        evaluateJavaScript("window.Sessions && Sessions.keyboardLeft && Sessions.keyboardLeft()")
    }

    /// Files or a picture dragged onto the conversation page: Switchboard takes them itself, at
    /// once, for the reply box. WebKit answered only after its page did (a quick drop was lost), and
    /// a picture with no file did not reach the page at all.
    private func convDrag(_ sender: NSDraggingInfo) -> Bool {
        self === SessionsWeb.conv.webView && SessionsAttachments.hasFiles(sender.draggingPasteboard)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        convDrag(sender) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        convDrag(sender) ? .copy : super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if let sender, convDrag(sender) { return }
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        convDrag(sender) ? true : super.prepareForDragOperation(sender)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let sender, convDrag(sender) { return }
        super.concludeDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if convDrag(sender) {
            let paths = SessionsAttachments.fromPasteboard(sender.draggingPasteboard)
            guard !paths.isEmpty, let data = try? JSONSerialization.data(withJSONObject: paths),
                  let json = String(data: data, encoding: .utf8) else { return false }
            evaluateJavaScript("window.Sessions && Sessions.droppedFiles && Sessions.droppedFiles(\(json))")
            return true
        }
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let done = super.performDragOperation(sender)
        if !urls.isEmpty, let data = try? JSONSerialization.data(withJSONObject: urls.map(\.path)),
           let json = String(data: data, encoding: .utf8) {
            evaluateJavaScript("window.Sessions && Sessions.droppedFiles && Sessions.droppedFiles(\(json))")
        }
        return done
    }
}

/// Files for a new session's first message.
enum SessionsAttachments {
    /// Pictures you paste are saved here; Claude reads them by their path.
    static var folder: String { SBPaths.data + "/attachments" }

    /// The clipboard holds files or a picture (not only text).
    static func hasFiles(_ pb: NSPasteboard) -> Bool {
        let types = pb.types ?? []
        return types.contains(.fileURL) || types.contains(.png) || types.contains(.tiff)
    }

    /// What a paste adds: copied files by their own paths, else a copied picture (a
    /// screenshot) saved as a PNG file.
    @MainActor
    static func fromPasteboard(_ pb: NSPasteboard) -> [String] {
        let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return urls.map(\.path) }
        var png = pb.data(forType: .png)
        if png == nil, let tiff = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff) {
            png = rep.representation(using: .png, properties: [:])
        }
        guard let png else { return [] }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let path = "\(folder)/pasted-\(f.string(from: Date()))-\(UUID().uuidString.prefix(4).lowercased()).png"
        return SBFiles.writeAtomic(png, path) ? [path] : []
    }

    /// Pasted pictures older than 30 days go (a session that still needs one has read it by then).
    static func prune() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder) else { return }
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        for n in names where n.hasPrefix("pasted-") {
            let p = folder + "/" + n
            if let d = (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date, d < cutoff { try? fm.removeItem(atPath: p) }
        }
    }
}

/// Holds the shared web view for one window. When that window comes to the
/// front, the web view moves into it.
final class SessionsWebHolder: NSView {
    private var observer: Any?
    var page: SessionsWeb = .shared
    /// The conversation page: the session it shows here.
    var convKey: String?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        guard let window else { return }
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.adopt() }
        }
        // Also when the page shows in no window now (its last holder left the window).
        if window.isKeyWindow || page.webView.superview == nil || page.webView.window == nil { adopt() }
    }

    @MainActor func adopt() {
        let web = page.webView
        page.loadIfNeeded()
        if page.path == "banner" { page.pushBannerContext() }
        if page.path == "conv", let convKey, convKey != page.convKey || web.superview !== self { page.show(convKey) }
        guard web.superview !== self else { return }
        web.removeFromSuperview()
        web.frame = bounds
        web.autoresizingMask = [.width, .height]
        addSubview(web)
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

struct SessionsWebSidebar: NSViewRepresentable {
    var page: SessionsWeb = .shared
    var convKey: String? = nil
    func makeNSView(context: Context) -> SessionsWebHolder {
        let h = SessionsWebHolder()
        h.page = page
        h.convKey = convKey
        return h
    }
    func updateNSView(_ nsView: SessionsWebHolder, context: Context) {
        guard nsView.convKey != convKey else { return }
        nsView.convKey = convKey
        if nsView.window != nil { nsView.adopt() }
    }
}


/// `$BROWSER` for everything that runs in Switchboard's terminals, and the note helpers. Claude
/// Code opens a link you click in it with "$BROWSER <url>" (else `open`), and so do gh and other
/// tools. The scripts hand the link to Switchboard with their terminal, so it opens as a tab in
/// the browser of the session it came from; without Switchboard, the link opens as usual. Both
/// are on the terminals' PATH:
///
///   switchboard-open URL...               open the links as tabs in this session's browser
///   switchboard-open URL --note "text"    also set the session's part of the sticky note
///   switchboard-note                      print the note: the session's part, then "You:" and yours
enum SessionsLinkHelper {
    static var dir: String { SBPaths.data + "/bin" }
    static var path: String { dir + "/switchboard-open" }
    static var notePath: String { dir + "/switchboard-note" }

    /// Finds Switchboard (its port and key) and this terminal. A tool may run without a terminal
    /// of its own: then the first parent process that has one counts.
    private static let prelude = #"""
    info="${SESSIONS_API_INFO:-$HOME/.config/session-inbox/ghostty-api.json}"
    port=$(sed -n 's/.*"port"[^0-9]*\([0-9][0-9]*\).*/\1/p' "$info" 2>/dev/null)
    token=$(sed -n 's/.*"token"[^"]*"\([^"]*\)".*/\1/p' "$info" 2>/dev/null)
    pid=$$; tty=""
    # In tmux (a session that keeps running when Switchboard quits): the terminal that shows it.
    if [ -n "${TMUX:-}" ]; then
      for tm in "$(command -v tmux 2>/dev/null)" /opt/homebrew/bin/tmux /usr/local/bin/tmux; do
        [ -n "$tm" ] && [ -x "$tm" ] || continue
        tty=$("$tm" -S "${TMUX%%,*}" display-message -p -t "${TMUX_PANE:-}" '#{client_tty}' 2>/dev/null); tty="${tty#/dev/}"; break
      done
    fi
    while [ -z "$tty" ] && [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null; do
      t=$(ps -o tty= -p "$pid" 2>/dev/null | tr -d ' ')
      case "$t" in ""|"?"|"??") pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ') ;; *) tty="$t"; break ;; esac
    done
    """#

    static let script = #"""
    #!/bin/sh
    # Switchboard: BROWSER for the programs in its terminals (written by the app at each start).
    # Opens each link as a tab in the browser of this terminal's session. Without Switchboard,
    # opens it as usual.
    #   switchboard-open URL...               open the links
    #   switchboard-open URL --note "text"    also set the session's part of the sticky note
    case "$1" in -h|--help) sed -n '5,6p' "$0" | sed 's/^# //'; exit 0 ;; esac
    """# + "\n" + prelude + "\n" + #"""
    json() { printf '%s' "$1" | awk 'BEGIN{ORS=""} {gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); gsub(/\t/,"\\t"); gsub(/\r/,""); if (NR>1) printf "\\n"; print}'; }
    # Says so when the link goes to your own browser: the session's browser takes dev pages (.test, .internal, a machine's TLD such as .om01) and Doc links.
    send() {
      [ -n "$port" ] || return 1
      out=$(curl -sf -m 3 -H "x-token: $token" -H "Content-Type: application/json" -d "$1" "http://127.0.0.1:$port/sb/openlink") || return 1
      case "$out" in *'"route":"browser"'*) echo "switchboard-open: $2 opens in your own browser (the session's browser takes only dev pages, such as .test, .internal and .om01, and Doc links)" ;; esac
    }
    note=""; hasnote=0; take=0
    for a in "$@"; do
      if [ $take = 1 ]; then note="$a"; hasnote=1; take=0; continue; fi
      case "$a" in --note) take=1 ;; --note=*) note="${a#--note=}"; hasnote=1 ;; esac
    done
    sent=0; take=0
    for a in "$@"; do
      if [ $take = 1 ]; then take=0; continue; fi
      case "$a" in --note) take=1; continue ;; --note=*) continue ;; esac
      body="{\"url\":\"$(json "$a")\",\"tty\":\"$tty\""
      [ $hasnote = 1 ] && [ $sent = 0 ] && body="$body,\"note\":\"$(json "$note")\""
      sent=1
      send "$body}" "$a" && continue
      open "$a"
    done
    if [ $sent = 0 ] && [ $hasnote = 1 ]; then
      send "{\"tty\":\"$tty\",\"note\":\"$(json "$note")\"}" || { echo "switchboard-open: Switchboard did not answer" >&2; exit 1; }
    fi
    """#

    static let noteScript = #"""
    #!/bin/sh
    # Switchboard: prints the sticky note of this terminal's session (written by the app at each
    # start): the session's part, then "You:" and what you wrote.
    """# + "\n" + prelude + "\n" + #"""
    [ -n "$port" ] && curl -sf -m 3 -H "x-token: $token" "http://127.0.0.1:$port/sb/note?tty=$tty" && exit 0
    echo "switchboard-note: Switchboard did not answer" >&2
    exit 1
    """#

    /// Write the scripts, point BROWSER at the first and put their folder on PATH; terminals and
    /// their programs inherit both.
    static func install() {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for (p, text) in [(path, script), (notePath, noteScript)] {
            guard SBFiles.writeAtomic(Data(text.utf8), p) else { continue }
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: p)
        }
        setenv("BROWSER", path, 1)
        let now = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        if !now.split(separator: ":").contains(Substring(dir)) { setenv("PATH", dir + ":" + now, 1) }
    }
}

/// Opens web links as tabs in the browser of the session in front (SessionsBrowser.swift).
/// Sign-in pages, links with `nextToSession: false` (a tab's "Open in browser") and links
/// while no session is in front open in your default browser. (Before, an installed Link Router
/// took them even when it was not the default, so they opened in Arc: Calvin, 2026-12-17: "It
/// should open the default browser.") When Link Router is the default, it decides as usual.
enum SessionsLinkOpener {
    static let routerID = "com.simplero.link-router"

    /// Link Router, only while it is the default browser.
    static func routerIfDefault() -> URL? {
        guard let probe = URL(string: "https://example.com"),
              let app = NSWorkspace.shared.urlForApplication(toOpen: probe),
              Bundle(url: app)?.bundleIdentifier == routerID else { return nil }
        return app
    }

    /// A test copy (SWITCHBOARD_QUIET) notes the links it opens ("tab …" for a tab in the
    /// session's browser), and opens no other app.
    static var lastOpened: [String] = []

    /// A page on a test server (*.test, *.internal, a machine's TLD such as *.om01, localhost),
    /// as Link Router sends to Chrome.
    static func isTestServer(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        let host = (url.host ?? "").lowercased()
        return SBDevHosts.isDevHost(host)
            || ["localhost", "127.0.0.1", "0.0.0.0", "::1", "[::1]"].contains(host)
    }

    /// Your own browser (the default browser), never the session's browser:
    /// ⌘⇧-click in the terminal or in a page, ⌘⇧O and "Open in browser" all come here. A test
    /// copy notes "system <url>" and opens nothing.
    static func openInSystemBrowser(_ url: URL) {
        if SBPaths.quiet { lastOpened.append("system " + url.absoluteString); return }
        open(url, nextToSession: false)
    }

    /// ⌘⇧-click in a terminal: the link Ghostty opens next goes to your own browser (set just
    /// before Ghostty opens it, used once).
    static var systemBrowserUntil = Date.distantPast

    /// ⌘-click (the session's browser) or ⌘⇧-click (`systemBrowser`: your own browser) on a
    /// terminal: open the link under the mouse. True when there was a link (the click then does
    /// nothing else).
    @MainActor static func openLinkUnderMouse(_ view: Ghostty.SurfaceView, _ event: NSEvent, systemBrowser: Bool) -> Bool {
        if systemBrowser { systemBrowserUntil = Date().addingTimeInterval(1.5) }
        let opened = view.openLinkOnFocusClick(event)
        if !opened { systemBrowserUntil = .distantPast }
        return opened
    }

    /// `background`: the browser opens the page but does not come to the front (a test-server
    /// link ⌘-clicked in the terminal): you stay in Switchboard.
    static func open(_ url: URL, nextToSession: Bool = true, background: Bool = false) {
        if nextToSession, Date() < systemBrowserUntil {
            systemBrowserUntil = .distantPast
            openInSystemBrowser(url)
            return
        }
        if nextToSession, SessionsDocPanes.belongsInBrowser(url), Thread.isMainThread {
            let shown: Bool = MainActor.assumeIsolated {
                guard let ws = SessionsDocPanes.shownSession else { return false }
                SessionsDocPanes.shared.open(url, session: ws)
                return true
            }
            if shown {
                if SBPaths.quiet { lastOpened.append("tab " + url.absoluteString) }
                return
            }
        }
        // Not a dev page or a Doc: your own browser.
        if nextToSession, ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !SessionsDocPanes.belongsInBrowser(url) {
            openInSystemBrowser(url)
            return
        }
        if SBPaths.quiet { lastOpened.append((background ? "background " : "") + url.absoluteString); return }
        let web = ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        if web, background {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            var c = URLComponents()
            c.scheme = "x-link-router"
            c.path = "background"
            c.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
            if let router = routerIfDefault(), routerOpensInBackground(router), let bg = c.url {
                NSWorkspace.shared.open([bg], withApplicationAt: router, configuration: config) { _, error in
                    if error != nil { DispatchQueue.main.async { open(url, nextToSession: false) } }
                }
                return
            }
            if let browser = NSWorkspace.shared.urlForApplication(toOpen: url) {
                NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: config) { _, error in
                    if error != nil { DispatchQueue.main.async { NSWorkspace.shared.open(url) } }
                }
                return
            }
        }
        if web, let router = routerIfDefault() {
            NSWorkspace.shared.open([url], withApplicationAt: router, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if error != nil { DispatchQueue.main.async { NSWorkspace.shared.open(url) } }
            }
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// An older Link Router does not know x-link-router: links: it would drop the link.
    private static func routerOpensInBackground(_ router: URL) -> Bool {
        let types = Bundle(url: router)?.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        return types.contains { ($0["CFBundleURLSchemes"] as? [String] ?? []).contains("x-link-router") }
    }
}
