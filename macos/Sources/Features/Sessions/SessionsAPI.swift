import AppKit
import Foundation
import Network
import GhosttyKit
import CoreImage
import IOSurface
import WebKit
import SwiftUI

/// A small local HTTP API for checks and scripts: list the terminals (with tty and
/// pid), read their text, type into them, focus, close, open tabs, see what the
/// sidebar gets, run a sidebar op, and render a window to PNG without taking the screen.
/// The terminal helpers below are also what the session tracker (Switchboard) uses.
///
/// Listens on 127.0.0.1 only. Every request must carry the token written to
/// ~/.config/session-inbox/ghostty-api.json at launch.
@MainActor
final class SessionsAPI {
    static let shared = SessionsAPI()

    private var listener: NWListener?
    private let token = UUID().uuidString
    private(set) var port: UInt16 = 4478

    private var infoURL: URL {
        // SESSIONS_API_INFO lets a test copy run without taking over the real app's API file.
        if let p = ProcessInfo.processInfo.environment["SESSIONS_API_INFO"], !p.isEmpty {
            return URL(fileURLWithPath: p)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/session-inbox/ghostty-api.json")
    }

    func start() {
        guard listener == nil else { return }
        listen(on: 4478)
    }

    /// Bind 127.0.0.1:<port>; if it is taken (another copy runs), try the next one.
    private func listen(on candidate: UInt16) {
        guard candidate <= 4498 else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: candidate)!)
        guard let l = try? NWListener(using: params) else { listen(on: candidate + 1); return }
        l.newConnectionHandler = { [weak self] conn in
            Task { @MainActor in self?.accept(conn) }
        }
        l.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    self.port = candidate
                    self.writeInfo()
                case .failed:
                    l.cancel()
                    if self.listener === l { self.listener = nil }
                    self.listen(on: candidate + 1)
                default:
                    break
                }
            }
        }
        listener = l
        l.start(queue: .main)
    }

    private func writeInfo() {
        let dir = infoURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let info: [String: Any] = ["port": Int(port), "token": token, "pid": Int(getpid())]
        if let data = try? JSONSerialization.data(withJSONObject: info) {
            try? data.write(to: infoURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: infoURL.path)
        }
    }

    // MARK: HTTP

    private func accept(_ conn: NWConnection) {
        conn.start(queue: .main)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { return }
                var buf = buffer
                if let data { buf.append(data) }
                if let req = Request(buf) {
                    if req.path.hasPrefix("/sb/review"), req.headers["x-token"] == self.token {
                        // The review list (SBReviewList): the `switchboard review` command, and checks.
                        SBReviewList.shared.api(method: req.method, path: req.path, query: req.query, json: req.json) { status, body in
                            self.respond(conn, status: status, body: body)
                        }
                        return
                    }
                    if req.method == "POST", req.path == "/sb/op", req.headers["x-token"] == self.token {
                        // For checks: run an op the way the sidebar does, and answer when it is done.
                        Task { @MainActor in
                            let (ok, message) = await Switchboard.shared.dispatch(req.json)
                            self.respond(conn, status: 200, body: ["ok": ok, "message": message])
                        }
                        return
                    }
                    if req.method == "POST", req.path == "/sb/continuein", req.headers["x-token"] == self.token {
                        // For checks: Continue in without the menus ({"k", "agent", "login"?, "focus"?}).
                        // Answers when it is done: the hand-off file, the new terminal and key, and
                        // whether the old session went to the Archive.
                        Task { @MainActor in
                            SessionSwitchLog.because("the API: /sb/continuein")
                            let r = await SBContinue.run(req.json["k"] as? String ?? "", to: req.json["agent"] as? String ?? "",
                                                         login: req.json["login"] as? String, focus: req.json["focus"] as? Bool ?? false)
                            self.respond(conn, status: 200, body: r.json)
                        }
                        return
                    }
                    if req.method == "POST", req.path == "/sb/new", req.headers["x-token"] == self.token {
                        // The `switchboard` command (scripts/switchboard): a new session, as the new-session
                        // form starts it ({"agent", "machine", "login", "cwd", "prompt", "name"}), never in
                        // front. Answers with its terminal ("sf"), so the command can find its row.
                        Task { @MainActor in
                            SessionSwitchLog.because("the API: /sb/new")
                            var msg = req.json
                            msg["select"] = false
                            msg["files"] = nil
                            let r = await Switchboard.shared.newSession(msg)
                            self.respond(conn, status: 200, body: ["ok": r.ok, "message": r.message, "sf": r.surface.map { $0 as Any } ?? NSNull()])
                        }
                        return
                    }
                    if req.method == "GET", req.path == "/sb/conv", req.headers["x-token"] == self.token {
                        // The `switchboard` command (show): the end of a session's conversation, as the
                        // phone reads it. ?k=<session key>&n=<items, at most 200>. "none": no file yet.
                        let sb = Switchboard.shared
                        let k = req.query["k"] ?? ""
                        let n = min(max(Int(req.query["n"] ?? "") ?? 40, 1), 200)
                        guard let e = sb.entry(k) ?? sb.reg.sessions.values.first(where: { $0.was == k }),
                              let sid = e.session_id, let kind = e.agent else {
                            self.respond(conn, status: 200, body: ["items": [], "none": true])
                            return
                        }
                        let machine = SBMachines.named(e.machine), key = e.key
                        Task.detached(priority: .userInitiated) {
                            let items = SBConversation.tail(kind: kind, sid: sid, machine: machine, last: n)
                            let body: [String: Any] = ["k": key, "items": (items ?? []).map(\.json), "none": items == nil]
                            await MainActor.run { self.respond(conn, status: 200, body: body) }
                        }
                        return
                    }
                    if req.method == "POST", req.path == "/sb/convsearch", req.headers["x-token"] == self.token {
                        // For checks: what the sidebar search answers ({"q": "words"}): the name
                        // results ("s") and "Search inside conversations" ("conv").
                        Task { @MainActor in
                            let q = req.json["q"] as? String ?? ""
                            var r = await Switchboard.shared.searchConversations(q)
                            r["s"] = Switchboard.shared.search(q)
                            self.respond(conn, status: 200, body: r)
                        }
                        return
                    }
                    if req.path == "/sb/convindex", req.headers["x-token"] == self.token {
                        // For checks: the conversation index. {"pass": true} reads what changed now and
                        // waits; {"key": "codex:<id>"} gives one conversation and its warning.
                        let pass = req.json["pass"] as? Bool == true, key = req.json["key"] as? String
                        Task.detached(priority: .userInitiated) {
                            let t0 = Date()
                            if pass { SBHistory.shared.passNow() }
                            let st = SBHistory.shared.status
                            var body: [String: Any] = ["home": SBHistory.shared.home ?? NSNull(), "db": SBHistory.shared.dbPath,
                                                       "busy": st.busy, "done": st.done, "todo": st.todo, "docs": st.docs,
                                                       "last_pass_seconds": st.lastPassSeconds, "waited": Date().timeIntervalSince(t0),
                                                       "db_bytes": (try? FileManager.default.attributesOfItem(atPath: SBHistory.shared.dbPath)[.size]) ?? 0]
                            if let key, let d = SBHistory.shared.doc(key) {
                                body["doc"] = ["title": d.title, "cwd": d.cwd ?? "", "branch": d.branch ?? "", "mtime": d.mtime,
                                               "machine": d.machine ?? "", "this_mac": d.thisMac.map { $0 as Any } ?? NSNull(), "path": d.path]
                                body["warning"] = SBHistory.shared.otherMacWarning(d) ?? NSNull()
                            }
                            await MainActor.run { self.respond(conn, status: 200, body: body) }
                        }
                        return
                    }
                    if req.method == "POST", req.path == "/sb/modal", req.headers["x-token"] == self.token {
                        // For checks: the dialog that is open now (its text and buttons), and with
                        // "press": <button title>, a press on that button.
                        guard let w = NSApp.modalWindow, let alert = w.contentView.flatMap({ v -> [NSButton] in
                            func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
                            return all(v).compactMap { $0 as? NSButton }
                        }) else { self.respond(conn, status: 200, body: ["open": false]); return }
                        let texts = w.contentView.map { v -> [String] in
                            func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
                            return all(v).compactMap { ($0 as? NSTextField)?.stringValue }.filter { !$0.isEmpty }
                        } ?? []
                        let buttons = alert.map { ["title": $0.title, "key": $0.keyEquivalent] }
                        if let press = req.json["press"] as? String, let b = alert.first(where: { $0.title == press }) {
                            DispatchQueue.main.async { b.performClick(nil) }
                        }
                        self.respond(conn, status: 200, body: ["open": true, "text": texts, "buttons": buttons])
                        return
                    }
                    if req.method == "POST", req.path == "/sb/cef", req.headers["x-token"] == self.token {
                        MainActor.assumeIsolated { self.cefCheck(conn, req) }
                        return
                    }
                    if req.method == "POST", req.path == "/sb/eval", req.headers["x-token"] == self.token {
                        // For checks: run JavaScript in the sidebar, the panel page or the review list (or, with "pane":
                        // <terminal id>, the page next to that terminal's session) and return its result.
                        let pg = req.json["page"] as? String
                        let page = pg == "banner" ? SessionsWeb.banner : pg == "conv" ? SessionsWeb.conv : SessionsWeb.shared
                        // "review": the review list's page in the pane (made if it was not yet).
                        let web: WKWebView = pg == "review" ? SBReviewPane.shared.dockPage.webView : page.webView
                        if let pid = req.json["pane"] as? String, let view = SessionsAPI.surface(id: pid),
                           let controller = BaseTerminalController.controller(owning: view) as? TerminalController,
                           let doc = SessionsDocPanes.shared.pages[controller.sessionsWorkspace] {
                            // The session's page, in its engine (Chrome or Safari).
                            doc.callAsync(req.json["js"] as? String ?? "") { result in
                                switch result {
                                case .success(let v): self.respond(conn, status: 200, body: ["result": v ?? NSNull()])
                                case .failure(let e): self.respond(conn, status: 500, body: ["error": "\(e)"])
                                }
                            }
                            return
                        }
                        web.callAsyncJavaScript(req.json["js"] as? String ?? "", arguments: [:], in: nil, in: .page) { result in
                            Task { @MainActor in
                                switch result {
                                case .success(let v): self.respond(conn, status: 200, body: ["result": v ?? NSNull()])
                                case .failure(let e): self.respond(conn, status: 500, body: ["error": "\(e)"])
                                }
                            }
                        }
                        return
                    }
                    if req.method == "POST", req.path == "/sb/links", req.headers["x-token"] == self.token {
                        // For checks: the links (and, with "brief": true, the brief) of any conversation id.
                        let sid = req.json["sid"] as? String ?? ""
                        let withBrief = req.json["brief"] as? Bool == true
                        let login = req.json["login"] as? String
                        Task.detached(priority: .userInitiated) {
                            let links = SBLinks.index([(sid: sid, loginDir: login)])[sid] ?? []
                            let rows: [[String: Any]] = links.map { ["kind": $0.kind, "url": $0.url, "title": $0.title ?? NSNull(), "label": SBLinks.label($0), "login": $0.login ?? NSNull()] }
                            var body: [String: Any] = ["links": rows, "chrome": SBLinks.chromeCount]
                            if withBrief, let b = SBLinks.brief(sid) {
                                body["brief"] = ["goal": b.goal, "open": b.open.map { ["who": $0.who ?? "", "text": $0.text] }]
                            }
                            await MainActor.run { self.respond(conn, status: 200, body: body) }
                        }
                        return
                    }
                    if req.method == "POST", req.path == "/sb/webwatch", req.headers["x-token"] == self.token {
                        // For checks: this app's WebKit GPU processes; {"stop": true} stops them the
                        // way the sidebar watch does when the sidebar does not draw.
                        let before = SBWebWatch.gpuProcesses()
                        let stopped = req.json["stop"] as? Bool == true ? SBWebWatch.stopGPU() : []
                        self.respond(conn, status: 200, body: ["gpu": before.map { Int($0) }, "stopped": stopped.map { Int($0) }])
                        return
                    }
                    if req.method == "POST", req.path == "/sb/tool", req.headers["x-token"] == self.token {
                        // For checks: ⌘⇧B / ⌘⇧I / ⌘I ({"kind": "board"|"map"|"session"}), as the keys do; {} closes it.
                        // {"kind": "diff", "k": "<session key>"}: Changes of that session, as a click on its files chip.
                        if req.json["kind"] as? String == "diff", let key = req.json["k"] as? String { SessionsDocPanes.shared.openChanges(key) }
                        else if req.json["kind"] as? String == "display", let key = req.json["k"] as? String { SessionsDocPanes.shared.openDisplay(key) }
                        else if let k = (req.json["kind"] as? String).flatMap(SBToolPage.Kind.init(rawValue:)) { SessionsDocPanes.shared.toggle(k) }
                        else { SessionsDocPanes.shared.tool = nil }
                        self.respond(conn, status: 200, body: ["tool": SessionsDocPanes.shared.tool ?? ""])
                        return
                    }
                    if req.method == "GET", req.path == "/sb/state", req.headers["x-token"] == self.token {
                        let key = (req.query["k"] ?? "").isEmpty ? (SessionsDocPanes.shownSession ?? "default") : req.query["k"]!
                        let wait = Double(req.query["wait"] ?? "") ?? 0
                        let sinceAt = Double(req.query["at"] ?? "") ?? 0
                        if wait > 0 {
                            Task { @MainActor in
                                let st = await SBState.shared.waitForChange(key, sinceAt: sinceAt, timeout: wait)
                                self.respond(conn, status: 200, body: st)
                            }
                        } else {
                            self.respond(conn, status: 200, body: SBState.shared.read(key))
                        }
                        return
                    }
                    if req.method == "PATCH", req.path == "/sb/state", req.headers["x-token"] == self.token {
                        let key = (req.json["k"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? SessionsDocPanes.shownSession ?? "default"
                        guard let patch = req.json["patch"] as? [String: Any] else {
                            self.respond(conn, status: 400, body: ["error": "patch object required"]); return
                        }
                        let updated = SBState.shared.patch(key, patch)
                        self.respond(conn, status: 200, body: updated)
                        return
                    }
                    if req.method == "POST", req.path == "/sb/display", req.headers["x-token"] == self.token {
                        let key = (req.json["k"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? SessionsDocPanes.shownSession ?? "default"
                        if req.json["close"] as? Bool == true {
                            if SessionsDocPanes.shared.tool == SBToolPage.Kind.display.rawValue {
                                SessionsDocPanes.shared.tool = nil
                            }
                            self.respond(conn, status: 200, body: ["ok": true, "closed": true])
                            return
                        }
                        if req.json["clear"] as? Bool == true {
                            let updated = SBState.shared.patch(key, ["display": NSNull()])
                            self.respond(conn, status: 200, body: updated)
                            return
                        }
                        let updated: [String: Any]
                        let patchObj: [String: Any]
                        if let diff = req.json["diff"] as? [String: Any] {
                            patchObj = ["display": diff]
                            updated = SBState.shared.patch(key, patchObj)
                        } else if let full = req.json["display"] as? [String: Any] {
                            // Replace display whole by clearing first, then applying the new object.
                            _ = SBState.shared.patch(key, ["display": NSNull()])
                            patchObj = ["display": full]
                            updated = SBState.shared.patch(key, patchObj)
                        } else {
                            patchObj = [:]
                            updated = SBState.shared.read(key)
                        }
                        SessionsDocPanes.shared.openDisplay(key, patch: patchObj)
                        self.respond(conn, status: 200, body: updated)
                        return
                    }
                    if req.method == "POST", req.path == "/sb/nudge", req.headers["x-token"] == self.token {
                        guard let key = req.json["k"] as? String, !key.isEmpty else {
                            self.respond(conn, status: 400, body: ["error": "k required"]); return
                        }
                        let text = req.json["text"] as? String ?? ""
                        let sender = (req.json["sender"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "user"
                        let msgID = req.json["id"] as? String
                        let fallback = req.json["fallback"] as? Bool ?? false
                        var res = SBState.shared.enqueueInbox(key, text: text, sender: sender, id: msgID)
                        if (res["status"] as? String) == "left", fallback, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Task { @MainActor in
                                let (ok, message) = await Switchboard.shared.dispatch(["op": "send", "k": key, "text": text, "focus": false])
                                res["fallback_sent"] = ok
                                res["message"] = message
                                self.respond(conn, status: 200, body: res)
                            }
                            return
                        }
                        self.respond(conn, status: 200, body: res)
                        return
                    }
                    if req.method == "GET", req.path == "/sb/inbox/drain", req.headers["x-token"] == self.token {
                        let key = (req.query["k"] ?? "").isEmpty ? (SessionsDocPanes.shownSession ?? "default") : req.query["k"]!
                        let taken = SBState.shared.drainInbox(key)
                        self.respond(conn, status: 200, body: ["taken": taken])
                        return
                    }
                    if req.method == "POST", req.path == "/sb/inbox/flush", req.headers["x-token"] == self.token {
                        let key = (req.json["k"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? SessionsDocPanes.shownSession ?? "default"
                        let left = SBState.shared.flushInbox(key)
                        self.respond(conn, status: 200, body: ["left": left])
                        return
                    }
                    if req.method == "POST", req.path == "/sb/tooljs", req.headers["x-token"] == self.token {
                        // For checks: run JS in a tool page ({"page": "board", "js": "..."}), as clicks there would.
                        let kind = (req.json["page"] as? String).flatMap(SBToolPage.Kind.init(rawValue:)) ?? .board
                        let web = SessionsDocPanes.shared.toolPage(kind).webView
                        // {"click": [x, y]}: first a real mouse click at that point of the page.
                        if let xy = req.json["click"] as? [Double], xy.count == 2, let w = web.window {
                            let p = web.convert(NSPoint(x: xy[0], y: web.isFlipped ? xy[1] : web.bounds.height - xy[1]), to: nil)
                            for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                                if let ev = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                               windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                                    switch type {
                                    case .mouseMoved: web.mouseMoved(with: ev)
                                    case .leftMouseDown: web.mouseDown(with: ev)
                                    default: web.mouseUp(with: ev)
                                    }
                                }
                                RunLoop.current.run(until: Date().addingTimeInterval(0.12))
                            }
                        }
                        web.evaluateJavaScript(req.json["js"] as? String ?? "") { out, err in
                            Task { @MainActor in
                                self.respond(conn, status: err == nil ? 200 : 500, body: ["out": out.map { "\($0)" } ?? "", "error": err.map { "\($0)" } ?? ""])
                            }
                        }
                        return
                    }
                    if req.method == "GET", req.path == "/sb/note", req.headers["x-token"] == self.token {
                        // switchboard-note: the sticky note of the session of a terminal (?tty=), as text.
                        let ws = SessionsAPI.session(ofTTY: req.query["tty"]) ?? SessionsDocPanes.shownSession
                        let b = ws.flatMap { SessionsDocPanes.shared.browser($0, create: false) }
                        self.respondText(conn, b?.noteText ?? "You:\n\n")
                        return
                    }
                    if req.method == "GET", req.path == "/sb/quitshot", req.headers["x-token"] == self.token {
                        // For checks: a picture of the quit window (SessionsQuit), while it shows.
                        guard let w = SessionsQuit.shared.windowForChecks else {
                            self.respond(conn, status: 404, body: ["error": "no quit window"]); return
                        }
                        SessionsAPI.windowPicture(w) { png in
                            if let png { self.respond(conn, status: 200, body: ["png": png.base64EncodedString()]) }
                            else { self.respond(conn, status: 500, body: ["error": "no image"]) }
                        }
                        return
                    }
                    if req.method == "GET", req.path == "/sb/browsershot", req.headers["x-token"] == self.token {
                        // For checks: a picture of the window of a terminal's session (?id=) as you see
                        // it, pages, terminals and the note drawn in; ?popout=1: the browser's own window.
                        guard let view = SessionsAPI.surface(id: req.query["id"]),
                              let controller = BaseTerminalController.controller(owning: view) as? TerminalController else {
                            self.respond(conn, status: 404, body: ["error": "no such terminal"]); return
                        }
                        let ws = controller.sessionsWorkspace
                        let shown = SessionsAPI.windows(ofWorkspace: ws).first { $0 === $0.tabGroup?.selectedWindow } ?? controller.window
                        let w = req.query["popout"] == "1" ? SessionsDocPanes.shared.browsers[ws]?.popWindow : shown
                        guard let w else { self.respond(conn, status: 404, body: ["error": "no window"]); return }
                        w.contentView?.layoutSubtreeIfNeeded()
                        // ?pointer=x,y: the Phone touch mark drawn at that point of the page (CSS pixels),
                        // where the pointer is; a window picture has no pointer in it.
                        var mark: NSPoint?
                        if let xy = req.query["pointer"]?.split(separator: ",").compactMap({ Double($0) }), xy.count == 2,
                           let doc = SessionsDocPanes.shared.pages[ws], let web = doc.currentView, web.window === w {
                            let z = doc.zoom, y = CGFloat(xy[1]) * z
                            mark = web.convert(NSPoint(x: CGFloat(xy[0]) * z, y: web.isFlipped ? y : web.bounds.height - y), to: nil)
                        }
                        SessionsAPI.windowPicture(w) { png in
                            var png = png
                            if let m = mark, let data = png { png = SessionsAPI.drawTouchMark(on: data, at: m, window: w) ?? data }
                            if let png { self.respond(conn, status: 200, body: ["png": png.base64EncodedString(), "width": w.frame.width, "height": w.frame.height]) }
                            else { self.respond(conn, status: 500, body: ["error": "no image"]) }
                        }
                        return
                    }
                    if req.method == "GET", req.path == "/sb/snap", req.headers["x-token"] == self.token {
                        // For checks: a picture of the sidebar or the panel page (window pictures leave web views blank).
                        // ?page=board / session: that tool page.
                        let page = req.query["page"] == "banner" ? SessionsWeb.banner : req.query["page"] == "conv" ? SessionsWeb.conv : SessionsWeb.shared
                        var web: WKWebView = page.webView
                        if let t = req.query["page"].flatMap(SBToolPage.Kind.init(rawValue:)) { web = SessionsDocPanes.shared.toolPage(t).webView }
                        // ?pane=<terminal id>: the page next to that terminal's session (either engine).
                        var doc: DocPage?
                        if let pid = req.query["pane"], let view = SessionsAPI.surface(id: pid),
                           let controller = BaseTerminalController.controller(owning: view) as? TerminalController {
                            doc = SessionsDocPanes.shared.pages[controller.sessionsWorkspace]
                        }
                        let shoot: (@escaping @MainActor (NSImage?) -> Void) -> Void = { done in
                            if let doc { doc.snapshot(done: done) } else { web.takeSnapshot(with: nil) { img, _ in MainActor.assumeIsolated { done(img) } } }
                        }
                        shoot { image in
                            Task { @MainActor in
                                guard let tiff = image?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                                      let png = rep.representation(using: .png, properties: [:]) else {
                                    self.respond(conn, status: 500, body: ["error": "no image"]); return
                                }
                                self.respond(conn, status: 200, body: ["png": png.base64EncodedString()])
                            }
                        }
                        return
                    }
                    let (status, body) = self.handle(req)
                    self.respond(conn, status: status, body: body)
                } else if done || error != nil || buf.count > (4 << 20) {
                    conn.cancel()
                } else {
                    self.receive(conn, buffer: buf)
                }
            }
        }
    }

    private func respondText(_ conn: NWConnection, _ text: String) {
        let data = Data(text.utf8)
        var out = Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n".utf8)
        out.append(data)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    /// The Chrome engine's checks (/sb/cef, see SessionsCEF).
    private func cefCheck(_ conn: NWConnection, _ req: Request) {
        // For checks of the Chrome engine: {"id": terminal, "act": "state" | "engine" | "devtools" (+ "method",
        // "params") | "eval" (+ "js") | "shot" | "showdevtools" | "closedevtools" | "alert"}.
        let browser = SessionsAPI.surface(id: req.json["id"] as? String)
            .flatMap { BaseTerminalController.controller(owning: $0) as? TerminalController }
            .flatMap { SessionsDocPanes.shared.browser($0.sessionsWorkspace, create: false) }
        let page = browser?.front
        let cef = page?.cefPage
        func state() -> [String: Any] {
            var out: [String: Any] = ["available": SessionsCEF.available, "engine": page?.engine.rawValue ?? "", "started": SessionsCEF.started,
                                      "onepassword": OnePasswordPopover.state, "menu_open": SessionsCEF.trackingMenu != nil,
                                      "start_seconds": SessionsCEF.startSeconds, "problem": SessionsCEF.problem ?? "",
                                      "windows": NSApp.windows.filter { $0.isVisible }.map { $0.title },
                                      "all_windows": NSApp.windows.count, "browsers": SessionsCEF.browserCount,
                                      "modal": NSApp.modalWindow != nil]
            if let cef {
                out["url"] = cef.url?.absoluteString ?? ""
                out["title"] = cef.title
                out["loading"] = cef.loading
                out["back"] = cef.canGoBack
                out["forward"] = cef.canGoForward
                out["bits"] = Int(cef.state)
                out["crashes"] = cef.crashes
                out["errors"] = cef.errors
                out["created_after"] = cef.createdAt.map { $0.timeIntervalSince(cef.made) } ?? -1
                out["first_load_after"] = cef.firstLoaded.map { $0.timeIntervalSince(cef.made) } ?? -1
                out["view_frame"] = [cef.view.frame.minX, cef.view.frame.minY, cef.view.frame.width, cef.view.frame.height]
                out["in_window"] = cef.view.window != nil
                out["visibility"] = cef.visibilityReport
            }
            return out
        }
        let act = req.json["act"] as? String ?? "state"
        if act == "engine", let e = (req.json["engine"] as? String).flatMap(DocPage.Engine.init(rawValue:)) {
            page?.setEngine(e)
            self.respond(conn, status: 200, body: state())
            return
        }
        if act == "onepassword" {
            // The toolbar's 1Password button.
            OnePasswordPopover.show()
            self.respond(conn, status: 200, body: state())
            return
        }
        if act == "onepassword_eval", let c = OnePasswordPopover.popupPage {
            c.evaluate(req.json["js"] as? String ?? "document.title") { v, err in
                var body = state(); body["result"] = v ?? NSNull(); body["error"] = err ?? ""
                self.respond(conn, status: 200, body: body)
            }
            return
        }
        if act == "onepassword_shot", let c = OnePasswordPopover.popupPage {
            c.snapshot { img in
                var body = state()
                if let tiff = img?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                    body["png"] = png.base64EncodedString()
                }
                self.respond(conn, status: 200, body: body)
            }
            return
        }
        if act == "racecheck" {
            // A Chrome page whose place changes size after its browser was asked for and before CEF's
            // view comes (a tab that loads before it shows, or comes back at launch): CEF's view must
            // fill the new size. Answers the frames once the page has loaded.
            guard let c = SessionsCEF.Page() else { self.respond(conn, status: 200, body: ["error": "no Chrome"]); return }
            c.load(URL(string: req.json["url"] as? String ?? "about:blank")!)
            c.view.setFrameSize(NSSize(width: 700, height: 900))
            var tries = 0
            func look() {
                tries += 1
                let sub = c.view.subviews.first
                if (sub == nil || c.loading || c.firstLoaded == nil) && tries < 100 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { look() } }
                    return
                }
                c.evaluate("[innerWidth, innerHeight]") { v, _ in
                    let body: [String: Any] = ["host": [c.view.frame.width, c.view.frame.height],
                                               "cef_view": sub.map { [$0.frame.width, $0.frame.height] } ?? [],
                                               "inner": v ?? NSNull()]
                    c.close()
                    self.respond(conn, status: 200, body: body)
                }
            }
            look()
            return
        }
        if act == "plusmenu" {
            // The tab row's + button: its context menu as a right-click on it gets it (its items), and
            // {"pick": title} chooses one of them.
            var body = state()
            guard let w = browser?.addressFields.allObjects.first(where: { $0.window != nil })?.window,
                  let content = w.contentView, let frameView = content.superview else {
                body["error"] = "no browser window"; self.respond(conn, status: 200, body: body); return
            }
            // The + button's place (SwiftUI's global frame: from the top left of the whole window,
            // its title bar included).
            let f = browser?.plusFrame ?? .zero
            guard f.width > 0 else { body["error"] = "no + button"; self.respond(conn, status: 200, body: body); return }
            let p = NSPoint(x: f.midX, y: w.frame.height - f.midY)
            body["plus_at"] = [p.x, p.y]
            var v = content.hitTest(frameView.convert(p, from: nil))
            var menu: NSMenu?
            if let ev = NSEvent.mouseEvent(with: .rightMouseDown, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                while let x = v, menu == nil { menu = x.menu(for: ev); v = x.superview }
            }
            body["items"] = menu?.items.map(\.title).filter { !$0.isEmpty } ?? []
            body["hit"] = content.hitTest(frameView.convert(p, from: nil)).map { String(describing: type(of: $0)) } ?? "none"
            if let t = req.json["pick"] as? String, let m = menu, let i = m.items.firstIndex(where: { $0.title == t }) {
                m.performActionForItem(at: i)
                body["picked"] = t
            }
            self.respond(conn, status: 200, body: body)
            return
        }
        if act == "menu_pick" {
            // The context menu that is open: pick its item by title (as a click on it).
            var body = state()
            if let m = SessionsCEF.trackingMenu {
                body["items"] = m.items.map(\.title).filter { !$0.isEmpty }
                if let t = req.json["title"] as? String, let i = m.items.firstIndex(where: { $0.title == t }) {
                    m.performActionForItem(at: i)
                    body["picked"] = t
                }
                m.cancelTracking()
            }
            self.respond(conn, status: 200, body: body)
            return
        }
        if act == "quit" {
            // Quit as an update does (no "Quit Switchboard?" question): applicationWillTerminate shuts CEF down.
            self.respond(conn, status: 200, body: state())
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated { SessionsQuit.shared.request(skipQuestions: true, why: "the API's quit") }
            }
            return
        }
        if act == "apphide" {
            // For checks on a QA machine: the app hides ({"on": true}) or shows again without
            // coming to the front (its windows' visibility changes, as Chromium's occlusion sees it).
            if req.json["on"] as? Bool == true { NSApp.hide(nil) } else { NSApp.unhideWithoutActivation() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.respond(conn, status: 200, body: state()) }
            return
        }
        if act == "alert" {
            // A modal dialog, as Switchboard's own alerts are (the run loop goes modal).
            // Not in a main-queue block: a modal loop inside one would hold the main queue (and
            // this API) until it ends. The run loop runs it, as a click on a button does.
            RunLoop.main.perform(inModes: [.default]) {
                let a = NSAlert()
                a.messageText = "Chrome engine check"
                a.addButton(withTitle: "OK")
                a.runModal()
            }
            self.respond(conn, status: 200, body: state())
            return
        }
        guard let cef else { self.respond(conn, status: 200, body: state()); return }
        let win = cef.view.window
        /// A point of the page (CSS pixels from its top left) in the window, and an event there.
        func inWindow(_ xy: [Double]) -> NSPoint {
            cef.view.convert(NSPoint(x: xy[0], y: cef.view.isFlipped ? xy[1] : cef.view.bounds.height - xy[1]), to: nil)
        }
        /// The deepest view of the Chrome page that takes the keyboard (Chromium's own view).
        func pageResponder() -> NSView? {
            var best: NSView?
            var stack: [NSView] = [cef.view]
            while let v = stack.popLast() { if v.acceptsFirstResponder { best = v }; stack += v.subviews }
            return best
        }
        switch act {
        case "load":
            // {"url": "..."}: the tab loads it as the address bar does (also chrome:// pages).
            if let u = (req.json["url"] as? String).flatMap(URL.init(string:)) { page?.load(u) }
            self.respond(conn, status: 200, body: state())
        case "crash":
            // The page's renderer process crashes (Chromium's own debug address, as the address bar loads it).
            cef.devtools("Page.crash", [:]) { _, _ in }
            self.respond(conn, status: 200, body: state())
        case "reload", "back", "forward":
            // The toolbar's buttons (DocPage's own code).
            if act == "reload" { page?.reloadPage() } else if act == "back" { page?.goBack() } else { page?.goForward() }
            self.respond(conn, status: 200, body: state())
        case "events": var body = state(); body["events"] = cef.takeEvents(); self.respond(conn, status: 200, body: body)
        case "winsize":
            // {"size": [w, h]}: the session window's size (a test copy starts small).
            if let wh = req.json["size"] as? [Double], wh.count == 2, let w = win {
                w.setFrame(NSRect(x: w.frame.minX, y: w.frame.minY, width: wh[0], height: wh[1]), display: true)
            }
            self.respond(conn, status: 200, body: state())
        case "scroll":
            // {"at": [x, y], "dy": -300}: a scroll wheel event through the window, as the mouse sends it.
            guard let w = win, let xy = req.json["at"] as? [Double], xy.count == 2,
                  let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(req.json["dy"] as? Double ?? -300), wheel2: 0, wheel3: 0) else {
                self.respond(conn, status: 200, body: state()); return
            }
            let p = inWindow(xy)
            cg.location = CGPoint(x: w.frame.minX + p.x, y: (NSScreen.screens.first?.frame.height ?? 0) - (w.frame.minY + p.y))
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(w.windowNumber))
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(w.windowNumber))
            var body = state()
            if let ev = NSEvent(cgEvent: cg) {
                let hit = w.contentView?.superview?.hitTest(ev.locationInWindow) ?? w.contentView?.hitTest(ev.locationInWindow)
                body["hit"] = hit.map { String(describing: type(of: $0)) } ?? ""
                if req.json["via"] as? String == "view", let r = pageResponder() { r.scrollWheel(with: ev); body["hit"] = "direct " + String(describing: type(of: r)) }
                else if let hit { hit.scrollWheel(with: ev) } else { w.sendEvent(ev) }
            }
            self.respond(conn, status: 200, body: body)
        case "click", "rightclick":
            // {"at": [x, y]}: a mouse click (or right click) through the window.
            guard let w = win, let xy = req.json["at"] as? [Double], xy.count == 2 else { self.respond(conn, status: 200, body: state()); return }
            let p = inWindow(xy)
            let right = act == "rightclick"
            let direct = req.json["via"] as? String == "view"
            let target = pageResponder()
            var body = state()
            // A right click opens Chromium's context menu, which runs its own loop: answer first.
            self.respond(conn, status: 200, body: body)
            body = [:]
            RunLoop.main.perform(inModes: [.default]) {
                for type in right ? [NSEvent.EventType.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp] {
                    guard let ev = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                      pressure: type == .leftMouseUp || type == .rightMouseUp ? 0 : 1) else { continue }
                    if direct, let r = target {
                        switch type {
                        case .leftMouseDown: r.mouseDown(with: ev)
                        case .leftMouseUp: r.mouseUp(with: ev)
                        case .rightMouseDown: r.rightMouseDown(with: ev)
                        default: r.rightMouseUp(with: ev)
                        }
                    } else { w.sendEvent(ev) }
                }
            }
        case "focus":
            // The page takes the keyboard: Chromium's view becomes first responder, and CEF's SetFocus.
            if let r = pageResponder() { win?.makeFirstResponder(r) }
            cef.focus()
            var body = state()
            body["first_responder"] = win?.firstResponder.map { String(describing: type(of: $0)) } ?? ""
            body["key_window"] = win?.isKeyWindow ?? false
            body["app_active"] = NSApp.isActive
            body["app_hidden"] = NSApp.isHidden
            body["window_visible"] = win?.isVisible ?? false
            body["occlusion_visible"] = win?.occlusionState.contains(.visible) ?? false
            self.respond(conn, status: 200, body: body)
        case "escape":
            // Closes the menu that tracks now (Chromium's context menu), else an esc key at the front of the event queue.
            var body = state()
            body["menu"] = SessionsCEF.trackingMenu.map { $0.items.map(\.title).filter { !$0.isEmpty } } ?? []
            if let m = SessionsCEF.trackingMenu { m.cancelTracking(); self.respond(conn, status: 200, body: body); return }
            if let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: win?.windowNumber ?? 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                         isARepeat: false, keyCode: 53) {
                NSApp.postEvent(ev, atStart: true)
            }
            self.respond(conn, status: 200, body: state())
        case "type":
            // {"text": "abc"}: the page takes the keyboard, then key events through the window.
            guard let w = win, let r = pageResponder() else { self.respond(conn, status: 200, body: state()); return }
            w.makeFirstResponder(r)
            var body = state()
            body["responder"] = String(describing: type(of: r))
            for ch in (req.json["text"] as? String ?? "") {
                let s = String(ch)
                for t in [NSEvent.EventType.keyDown, .keyUp] {
                    if let ev = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: w.windowNumber, context: nil, characters: s, charactersIgnoringModifiers: s,
                                                 isARepeat: false, keyCode: 0) {
                        if req.json["via"] as? String == "view" { t == .keyDown ? r.keyDown(with: ev) : r.keyUp(with: ev) } else { w.sendEvent(ev) }
                    }
                }
            }
            self.respond(conn, status: 200, body: body)
        case "windowshot":
            // The session window as a picture, with the Chrome page drawn in its place (a window
            // picture leaves GPU-drawn pages blank; DevTools draws the page itself).
            guard let w = win else { self.respond(conn, status: 200, body: state()); return }
            let frame = cef.view.convert(cef.view.bounds, to: nil)
            SessionsAPI.windowPicture(w) { png in
                cef.devtools("Page.captureScreenshot", ["format": "png"]) { ok, json in
                    var body = state()
                    guard let png, let base = NSImage(data: png) else { body["error"] = "no window picture"; self.respond(conn, status: 200, body: body); return }
                    let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
                    let page = (obj?["data"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap { NSImage(data: $0) }
                    let size = w.frame.size
                    let out = NSImage(size: size)
                    out.lockFocus()
                    base.draw(in: NSRect(origin: .zero, size: size))
                    page?.draw(in: frame)
                    out.unlockFocus()
                    if let tiff = out.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let data = rep.representation(using: .png, properties: [:]) {
                        body["png"] = data.base64EncodedString()
                    }
                    body["page_drawn"] = page != nil
                    self.respond(conn, status: 200, body: body)
                }
            }
        case "showdevtools": cef.showDevTools(); self.respond(conn, status: 200, body: state())
        case "closedevtools": cef.closeDevTools(); self.respond(conn, status: 200, body: state())
        case "devtools", "eval", "shot":
            let method = act == "eval" ? "Runtime.evaluate" : act == "shot" ? "Page.captureScreenshot" : req.json["method"] as? String ?? ""
            let params: [String: Any]? = act == "eval" ? ["expression": req.json["js"] as? String ?? "", "returnByValue": true, "awaitPromise": true]
                : act == "shot" ? ["format": "png"] : req.json["params"] as? [String: Any]
            let t0 = Date()
            cef.devtools(method, params) { ok, json in
                var body = state()
                body["ok"] = ok
                body["ms"] = Int(Date().timeIntervalSince(t0) * 1000)
                body["result"] = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) ?? json
                self.respond(conn, status: 200, body: body)
            }
        default: self.respond(conn, status: 200, body: state())
        }
    }

    private func respond(_ conn: NWConnection, status: Int, body: Any) {
        let json = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        var head = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(json.count)\r\nConnection: close\r\n\r\n"
        if status != 200 { head = head.replacingOccurrences(of: " OK", with: " Error") }
        var out = Data(head.utf8)
        out.append(json)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private struct Request {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let json: [String: Any]

        init?(_ data: Data) {
            guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            guard let head = String(data: data[..<sep.lowerBound], encoding: .utf8) else { return nil }
            var lines = head.components(separatedBy: "\r\n")
            let first = lines.removeFirst().split(separator: " ")
            guard first.count >= 2 else { return nil }
            method = String(first[0])
            var h: [String: String] = [:]
            for l in lines {
                if let i = l.firstIndex(of: ":") {
                    h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
                }
            }
            headers = h
            let length = Int(h["content-length"] ?? "0") ?? 0
            let bodyStart = sep.upperBound
            guard data.count - bodyStart >= length else { return nil }
            let body = data[bodyStart..<(bodyStart + length)]
            json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let target = String(first[1])
            let comps = URLComponents(string: target)
            path = comps?.path ?? target
            var q: [String: String] = [:]
            for item in comps?.queryItems ?? [] { q[item.name] = item.value ?? "" }
            query = q
        }
    }

    private func handle(_ req: Request) -> (Int, Any) {
        if req.method == "POST", !req.path.hasPrefix("/sb/history") {
            SessionSwitchLog.because("the API: \(req.path)" + ((req.json["op"] as? String).map { " \($0)" } ?? ""))
        }
        guard req.headers["x-token"] == token else { return (403, ["error": "bad token"]) }
        switch (req.method, req.path) {
        case ("GET", "/terminals"):
            return (200, ["terminals": terminals()])
        case ("GET", "/text"):
            guard let view = surface(req.query["id"]) else { return (404, ["error": "no such terminal"]) }
            let n = Int(req.query["lines"] ?? "0") ?? 0
            let text = n > 0 ? SessionsAPI.tailText(of: view, lines: n) : view.cachedScreenContents.get()
            return (200, ["text": text])
        case ("POST", "/input"):
            guard let id = req.json["id"] as? String,
                  SessionsAPI.sendInput(id, text: req.json["text"] as? String ?? "", enter: (req.json["enter"] as? Bool) == true)
            else { return (404, ["error": "no such terminal"]) }
            return (200, ["ok": true])
        case ("POST", "/focus"):
            guard let view = surface(req.json["id"] as? String) else { return (404, ["error": "no such terminal"]) }
            SessionsAPI.focus(view)
            return (200, ["ok": true])
        case ("POST", "/close"):
            guard let id = req.json["id"] as? String, SessionsAPI.closeTerminal(id) else { return (404, ["error": "no such terminal"]) }
            return (200, ["ok": true])
        case ("POST", "/closewindow"):
            guard let id = req.json["id"] as? String, SessionsAPI.closeSession(id) else { return (404, ["error": "no such terminal"]) }
            return (200, ["ok": true])
        case ("POST", "/new"):
            guard let made = SessionsAPI.openTab(
                cwd: req.json["cwd"] as? String, input: req.json["input"] as? String,
                env: req.json["env"] as? [String: String] ?? [:], focus: (req.json["focus"] as? Bool) ?? true,
                split: (req.json["split"] as? Bool) == true, tabOf: req.json["tab_of"] as? String,
                title: req.json["title"] as? String)
            else { return (500, ["error": "no terminal"]) }
            return (200, ["id": made.id, "tab": made.tab, "ws": made.ws])
        case ("POST", "/sb/convview"):
            // For checks: the conversation view of a session ({"k"}): {"on": true|false} flips it,
            // {"at": message id} opens it there (as Show in conversation does).
            guard let k = req.json["k"] as? String else { return (400, ["error": "k"]) }
            if let at = req.json["at"] as? String { SBConvView.shared.show(k, at: at) }
            else if let on = req.json["on"] as? Bool { SBConvView.shared.set(k, on) }
            return (200, ["on": Array(SBConvView.shared.on).sorted(), "shown": SessionsWeb.conv.convKey ?? NSNull(),
                          "inWindow": SessionsWeb.conv.webView.window != nil])
        case ("POST", "/sb/topics"):
            // For checks: a session's topics ({"k"}), with {"brief": {...}} put in first, {"set": [id, state|null]}
            // as a right-click does, {"turns": id} as a click on a card does.
            guard let k = req.json["k"] as? String else { return (400, ["error": "k"]) }
            if let set = req.json["set"] as? [Any], let id = set.first as? String {
                Switchboard.shared.setTopicState(k, id, set.count > 1 ? set[1] as? String : nil)
            }
            return (200, Switchboard.shared.topicCheck(k, brief: req.json["brief"], turns: req.json["turns"] as? String))
        case ("GET", "/sb/payload"):
            // For checks: what the sidebar gets now.
            return (200, Switchboard.shared.payloadObject())
        case ("GET", "/sb/peers"):
            // For checks: the other machines (SBPeers): each connection, its rows, the sidebar's groups.
            var out = SBPeers.shared.check()
            out["groups"] = SBPeers.shared.groups(localKeys: [])
            return (200, out)
        case ("POST", "/newtab"):
            // A real tab in the front session window (what ⌘T does). Used to check the banner tabs.
            guard let appDelegate = NSApp.delegate as? AppDelegate,
                  let window = NSApp.keyWindow ?? SessionsAPI.mainWindow().map({ $0.tabGroup?.selectedWindow ?? $0 })
            else { return (404, ["error": "no window"]) }
            _ = TerminalController.newTab(appDelegate.ghostty, from: window)
            return (200, ["ok": true])
        case ("POST", "/check"):
            // For checks only: run what a key does (no keystrokes needed). {"id", "do": "closeWindow" | "tab", "n"}
            guard let view = surface(req.json["id"] as? String),
                  let controller = BaseTerminalController.controller(owning: view) as? TerminalController else {
                return (404, ["error": "no such terminal"])
            }
            switch req.json["do"] as? String {
            case "closeWindow": controller.closeWindow(nil)
            case "tab": SessionsAPI.gotoSessionTab(req.json["n"] as? Int ?? 1, from: controller)
            case "miniaturize": controller.window?.miniaturize(nil)
            case "detach": controller.window?.moveTabToNewWindow(nil)
            case "bring":
                guard let w = controller.window else { break }
                let how = req.json["how"] as? String ?? ""
                if how == "fixed" { SessionsAPI.bringForward(w); break }
                if how.contains("demin") { w.deminiaturize(nil) }
                w.tabGroup?.selectedWindow = w
                w.makeKeyAndOrderFront(nil)
                if how.contains("front") { w.orderFrontRegardless() }
            default: return (400, ["error": "unknown check"])
            }
            return (200, ["ok": true])
        case ("POST", "/sb/boardmove"):
            // For checks: what the panel's Board menu does. {"k", "col"}; no col takes it off.
            guard let k = req.json["k"] as? String else { return (400, ["error": "k"]) }
            SBBoard.shared.move(k, to: req.json["col"] as? String)
            return (200, ["board": SBBoard.shared.summary])
        case ("POST", "/sb/sessionmenu"):
            // For checks: the sidebar's right-click menu of a session ({"k"}), as titles; with
            // "pick": ["Submenu", "Item"], it runs that item as a click would.
            // {"login": "~/.claude-ccl"}: a login card's menu instead. {"k", "pill": true}: the
            // panel's login button menu of that session.
            // {"page": true}: the page's menu that is open now (a toolbar menu over a column); a
            // pick closes it.
            let menu: NSMenu
            if req.json["page"] as? Bool == true {
                guard let m = SessionsWeb.shared.lastPageMenu else { return (404, ["error": "no page menu open"]) }
                menu = m
            } else if let d = req.json["login"] as? String {
                menu = SessionsWeb.shared.loginCardMenu(for: d)
            } else if req.json["pill"] as? Bool == true, let k = req.json["k"] as? String {
                menu = SessionsWeb.shared.loginPillMenu(k, current: Switchboard.shared.entry(k)?.login_dir ?? "")
            } else {
                guard let k = req.json["k"] as? String,
                      let s = SessionsStore.shared.payload?.s.first(where: { $0.k == k }) else { return (400, ["error": "k"]) }
                menu = SessionsWeb.shared.sessionMenu(for: s)
            }
            func rows(_ m: NSMenu) -> [Any] {
                m.items.filter { !$0.isSeparatorItem }.map { it in
                    let t = (it.state == .on ? "✓ " : "") + it.title + (it.action == nil && it.submenu == nil ? " (off)" : "")
                    return it.submenu.map { [t: rows($0)] as Any } ?? t
                }
            }
            if let pick = req.json["pick"] as? [String], !pick.isEmpty {
                var m = menu
                for (n, title) in pick.enumerated() {
                    guard let i = m.items.firstIndex(where: { $0.title == title }) else { return (404, ["error": "no item \(title)"]) }
                    if n == pick.count - 1 { m.performActionForItem(at: i) } else if let sub = m.items[i].submenu { m = sub }
                }
                if req.json["page"] as? Bool == true { menu.cancelTracking() }
                return (200, ["picked": pick, "board": SBBoard.shared.summary,
                              "loginMoves": Switchboard.shared.loginMoves])
            }
            if req.json["page"] as? Bool == true, req.json["close"] as? Bool == true { menu.cancelTracking() }
            return (200, ["menu": rows(menu)])
        case ("POST", "/sb/boardprio"):
            // For checks: mark a session ({"k", "on"}) or a column ({"col", "on"}) as a priority.
            let on = req.json["on"] as? Bool ?? true
            if let k = req.json["k"] as? String {
                SBBoard.shared.setPriority(k, on)
            } else if let col = req.json["col"] as? String {
                var state = SBBoard.shared.json
                state["cols"] = ((state["cols"] as? [[String: Any]]) ?? []).map { c in
                    var c = c
                    if c["id"] as? String == col { if on { c["prio"] = true } else { c.removeValue(forKey: "prio") } }
                    return c
                }
                SBBoard.shared.save(state)
            } else { return (400, ["error": "k or col"]) }
            return (200, ["board": SBBoard.shared.json])
        case ("POST", "/sb/restart"):
            // For checks: what "Restart to update" does, without the question.
            // A second call while one runs does nothing (SessionsQuit): `started` says which.
            let started = !SessionsQuit.shared.busy
            Task { @MainActor in SessionsVersion.shared.restart(confirm: false, why: "the API's restart") }
            return (200, ["ok": true, "started": started])
        case ("GET", "/sb/quit"), ("POST", "/sb/quit"):
            // For checks: the quit's phase, steps, window, how many requests it ignored, whether the
            // Quit menu item is on, and the sheets that are up (the "Quit Switchboard?" question).
            // POST {"keys": n, "gap": s}: ⌘Q n times, s apart (as typed: the menu, or the key binding
            // when the item is off). {"press": "Cancel"}: press that button on the sheet that is up.
            let sheets = NSApp.windows.compactMap(\.attachedSheet)
            func buttons(_ v: NSView) -> [NSButton] { ((v as? NSButton).map { [$0] } ?? []) + v.subviews.flatMap(buttons) }
            if let press = req.json["press"] as? String,
               let b = sheets.compactMap(\.contentView).flatMap(buttons).first(where: { $0.title == press }) {
                RunLoop.main.perform(inModes: [.common]) { b.performClick(nil) }
            }
            let n = req.json["keys"] as? Int ?? 0, gap = req.json["gap"] as? Double ?? 0.3
            for i in 0..<n {
                // Timers in the common modes: the second press must also arrive during the quit's own loop.
                let t = Timer(timeInterval: 0.05 + Double(i) * gap, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        guard let w = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.windowController is BaseTerminalController }),
                              let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: w.windowNumber, context: nil, characters: "q", charactersIgnoringModifiers: "q",
                                                       isARepeat: false, keyCode: 12) else { return }
                        NSApp.sendEvent(e)
                    }
                }
                RunLoop.main.add(t, forMode: .common)
            }
            var body = SessionsQuit.shared.json
            body["waiting_to_resume"] = Switchboard.shared.waitingToResume   // key → old pid (resumeWhenStopped)
            let quitItem = NSApp.mainMenu?.items.first?.submenu?.items.first(where: { $0.action == #selector(AppDelegate.quitFromMenu(_:)) })
            body["quit_menu_enabled"] = quitItem.map { (NSApp.delegate as? AppDelegate)?.validateMenuItem($0) ?? false } ?? NSNull()
            body["sheets"] = sheets.map { w in
                func texts(_ v: NSView) -> [String] { ((v as? NSTextField).map { [$0.stringValue] } ?? []) + v.subviews.flatMap(texts) }
                return ["text": w.contentView.map(texts) ?? [], "buttons": w.contentView.map(buttons)?.map(\.title) ?? []]
            }
            return (200, body)
        case ("POST", "/sb/quitpreview"):
            // For checks and pictures: the quit window with these steps, without quitting.
            // {"restart": true, "dark": true, "steps": [{"id","text","state","detail"}], "outcome": "…"}; {"close": true} closes it.
            if req.json["close"] as? Bool == true { SessionsQuit.shared.endPreview(); return (200, SessionsQuit.shared.json) }
            let steps = ((req.json["steps"] as? [[String: Any]]) ?? []).enumerated().map { i, o in
                SessionsQuit.Step(id: o["id"] as? String ?? "\(i)", text: o["text"] as? String ?? "",
                                  state: SessionsQuit.StepState(rawValue: o["state"] as? String ?? "") ?? .waiting,
                                  detail: o["detail"] as? String)
            }
            SessionsQuit.shared.preview(restart: req.json["restart"] as? Bool ?? false, steps: steps,
                                        outcome: req.json["outcome"] as? String, dark: req.json["dark"] as? Bool)
            return (200, SessionsQuit.shared.json)
        case ("POST", "/sb/badgecheck"):
            // For checks: the box that shows files going to another machine, on a terminal
            // (?id=), at `sent` of `total` bytes (no `sent`: still connecting). Returns its picture.
            guard let view = surface(req.json["id"] as? String) else { return (404, ["error": "no such terminal"]) }
            let total = Int64(req.json["total"] as? Int ?? 0)
            guard let b = SBTransferBadge.show(on: view, what: req.json["what"] as? String ?? "clip.mov", machine: "om01", total: total) else { return (500, ["error": "no box"]) }
            if let sent = req.json["sent"] as? Int { b.update(sent: Int64(sent)) }
            view.layoutSubtreeIfNeeded()
            let rep = b.bitmapImageRepForCachingDisplay(in: b.bounds)
            if let rep { b.cacheDisplay(in: b.bounds, to: rep) }
            let png = rep?.representation(using: .png, properties: [:])
            let frame = b.frame
            b.finish()
            return (200, ["png": (png?.base64EncodedString() as Any?) ?? NSNull(), "frame": [frame.minX, frame.minY, frame.width, frame.height], "view": [view.bounds.width, view.bounds.height]])
        case ("GET", "/sb/termshot"):
            // For checks: what a terminal drew (?id=, or ?spare=<login dir>), read from its
            // layer, without a screen capture.
            let view = surface(req.query["id"]) ?? req.query["spare"].flatMap { SBSpares.shared.spares[$0]?.view }
            guard let view else { return (404, ["error": "no such terminal"]) }
            guard let png = SessionsAPI.drawnPicture(view) else { return (200, ["png": NSNull(), "note": "nothing drawn yet"]) }
            return (200, ["png": png.base64EncodedString()])
        case ("GET", "/sb/promptcheck"):
            // For checks: what Move to folder reads in a terminal (?id=): its prompt, the cursor,
            // background work, and (?k=) why that session cannot move yet ("free" when it can).
            guard let view = surface(req.query["id"]) else { return (404, ["error": "no such terminal"]) }
            let text = SessionsAPI.activeText(of: view) ?? ""
            let c = SessionsAPI.cursor(of: view)
            var out: [String: Any] = ["prompt": SBScreen.promptText(text) ?? NSNull(), "background": SBScreen.backgroundBusy(text),
                                      "cursor": c.map { [$0.row, $0.col] } ?? [], "row": c.flatMap { SessionsAPI.rowText(of: view, $0.row) } ?? NSNull()]
            if let k = req.query["k"] { out["blocker"] = Switchboard.shared.moveCheck(k) }
            return (200, out)
        case ("POST", "/sb/clickcheck"):
            // For checks: move the mouse to a cell of a terminal and click it, with ⌘ when
            // "mods" is "command" ({"id", "row", "col"}); then the links a test copy would have opened.
            guard let view = surface(req.json["id"] as? String), let s = view.surface, let w = view.window else { return (404, ["error": "no such terminal"]) }
            let size = ghostty_surface_size(s)
            let scale = Double(w.backingScaleFactor)
            let cw = Double(size.cell_width_px) / scale, ch = Double(size.cell_height_px) / scale
            var row = Double(req.json["row"] as? Int ?? 0), col = Double(req.json["col"] as? Int ?? 0)
            if let needle = req.json["find"] as? String {
                // The last row of the active area with this text, and a cell inside it.
                var found = false
                for r in stride(from: Int(size.rows) - 1, through: 0, by: -1) {
                    if let t = SessionsAPI.rowText(of: view, r), let range = t.range(of: needle) {
                        row = Double(r); col = Double(t.distance(from: t.startIndex, to: range.lowerBound) + 2); found = true; break
                    }
                }
                if !found { return (404, ["error": "text not on the screen"]) }
            }
            let pad = req.json["pad"] as? Double ?? 2
            let local = NSPoint(x: pad + (col + 0.5) * cw, y: view.isFlipped ? pad + (row + 0.5) * ch : view.bounds.height - pad - (row + 0.5) * ch)
            let p = view.convert(local, to: nil)
            // "command" for ⌘-click, "command+shift" for ⌘⇧-click (your own browser).
            let mods: NSEvent.ModifierFlags = req.json["mods"] as? String == "command" ? [.command]
                : req.json["mods"] as? String == "command+shift" ? [.command, .shift] : []
            SessionsLinkOpener.lastOpened = []
            if req.json["focusclick"] as? Bool == true {
                // A click that only moves the keyboard here (another view had it): the link opens.
                guard let ev = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return (500, ["error": "no event"]) }
                let opened = view.openLinkOnFocusClick(ev)
                RunLoop.current.run(until: Date().addingTimeInterval(1.0))
                return (200, ["link": opened, "opened": SessionsLinkOpener.lastOpened])
            }
            // "drag": n drags n cells to the right before the release; "double": a double-click;
            // "hover": only move the mouse there (the answer's "pointer" is the mouse pointer then).
            let drag = Double(req.json["drag"] as? Int ?? 0)
            let end = view.convert(NSPoint(x: local.x + drag * cw, y: local.y), to: nil)
            var steps: [(NSEvent.EventType, NSPoint, Int)] = [(.mouseMoved, p, 1)]
            if req.json["hover"] as? Bool != true {
                steps.append((.leftMouseDown, p, 1))
                if drag != 0 { steps.append((.leftMouseDragged, end, 1)) }
                steps.append((.leftMouseUp, end, 1))
                if req.json["double"] as? Bool == true { steps += [(.leftMouseDown, p, 2), (.leftMouseUp, p, 2)] }
            }
            for (type, at, clicks) in steps {
                guard let ev = NSEvent.mouseEvent(with: type, location: at, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1) else { continue }
                // "app": through the app, as a real click comes (its event monitors see it).
                if req.json["app"] as? Bool == true, type != .mouseMoved { NSApp.sendEvent(ev); RunLoop.current.run(until: Date().addingTimeInterval(0.05)); continue }
                switch type {
                case .mouseMoved: view.mouseMoved(with: ev)
                case .leftMouseDragged: view.mouseDragged(with: ev)
                case .leftMouseDown: view.mouseDown(with: ev)
                default: view.mouseUp(with: ev)
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            let selection = view.surface.flatMap { s -> String? in
                var text = ghostty_text_s()
                guard ghostty_surface_read_selection(s, &text) else { return nil }
                defer { ghostty_surface_free_text(s, &text) }
                return String(cString: text.text)
            }
            return (200, ["opened": SessionsLinkOpener.lastOpened, "selection": selection as Any? ?? NSNull(),
                          "pointer": "\(view.pointerStyle)", "cell": [cw, ch], "grid": [Int(size.columns), Int(size.rows)]])
        case ("POST", "/sb/filelink"):
            // For checks: a terminal link as a session clicked it ({"link", "osc8", "machine", "folder"});
            // "machine" and "folder" stand for the session's. True when Switchboard opened it itself.
            SessionsLinkOpener.lastOpened = []
            guard let link = req.json["link"] as? String else { return (400, ["error": "no link"]) }
            let osc8 = req.json["osc8"] as? Bool == true
            // A link Claude Code cut with "…": {"screen": the terminal's text, "conversation": its
            // transcript} → the whole URL Switchboard opens (null: none).
            if let screen = req.json["screen"] as? String {
                let sides = SBTermLinks.cutSides(link, in: screen)
                let whole = sides.flatMap { SBTermLinks.wholeURL(link, sides: $0, in: req.json["conversation"] as? String ?? "") }
                return (200, ["cut": sides.map { [$0.start, $0.end] } as Any? ?? NSNull(), "whole": whole as Any? ?? NSNull()])
            }
            var opened = false
            if let folder = req.json["folder"] as? String {
                let place = SBTermLinks.Place(machine: (req.json["machine"] as? String).map { SBMachines.named($0) ?? SBMachines.Machine(name: $0) }, folders: [folder], key: nil)
                if let ref = SBTermLinks.fileRef(link, osc8: osc8) { SessionsDocPanes.shared.openFile(ref, place); opened = true }
            } else {
                opened = SBTermLinks.open(link, osc8: osc8, surface: surface(req.json["id"] as? String))
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            return (200, ["handled": opened, "opened": SessionsLinkOpener.lastOpened, "tool": SessionsDocPanes.shared.tool ?? ""])
        case ("POST", "/sb/dropcheck"):
            // For checks: files dragged onto the conversation page ({"paths": [...]} or {"png": true}
            // for a picture with no file), as AppKit hands a drop over: the view under the reply box
            // that takes it, what it answers while you hover, the drop, and the files the page holds.
            // {"terminal": true}: onto the terminal of the session in front instead (no page over it).
            let web = SessionsWeb.conv.webView
            let onto: NSView? = req.json["terminal"] as? Bool == true
                ? NSApp.windows.lazy.compactMap { Self.firstSurface(in: $0.contentView) }.first
                : (web.window == nil ? nil : web)
            guard let onto, let w = onto.window else { return (400, ["error": "nothing to drop on"]) }
            let at = onto.convert(NSPoint(x: onto.bounds.midX, y: onto.isFlipped ? onto.bounds.maxY - 30 : 30), to: nil)
            let top = w.contentView?.superview ?? w.contentView
            let hit = top?.hitTest(top?.superview?.convert(at, from: nil) ?? at)
            var chain: [String] = []
            var target: NSView?
            for v in sequence(first: hit, next: { $0?.superview }) {
                guard let v else { break }
                chain.append(String(describing: type(of: v)))
                if target == nil, !Set(v.registeredDraggedTypes).isDisjoint(with: [.fileURL, .png, .tiff]) { target = v }
            }
            let pb = NSPasteboard(name: NSPasteboard.Name("sbqa-drop-" + UUID().uuidString))
            pb.clearContents()
            if req.json["png"] as? Bool == true {
                let img = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { r in NSColor.systemRed.setFill(); r.fill(); return true }
                pb.writeObjects([img])
            } else {
                pb.writeObjects(((req.json["paths"] as? [String]) ?? []).map { URL(fileURLWithPath: $0) as NSURL })
            }
            // The view AppKit itself picks for a drag there (its own hit test, not -hitTest:).
            var appkit = "none"
            var picked: NSView?
            if let frame = w.contentView?.superview {
                let sel = NSSelectorFromString("_hitTest:dragTypes:")
                if frame.responds(to: sel), let imp = class_getMethodImplementation(type(of: frame), sel) {
                    typealias HitDrag = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<CGPoint>, AnyObject) -> AnyObject?
                    var pt = at
                    let types = NSSet(array: (pb.types ?? []).map(\.rawValue))
                    if let v = unsafeBitCast(imp, to: HitDrag.self)(frame, sel, &pt, types) as? NSView { picked = v; appkit = String(describing: type(of: v)) }
                }
            }
            // The drop goes where AppKit sends it ({"hit": true}: to the view -hitTest: finds).
            if req.json["hit"] as? Bool != true, let picked { target = picked }
            guard let target else { return (200, ["chain": chain, "target": NSNull(), "appkit": appkit]) }
            let drag = SBFakeDrag(window: w, location: at, pasteboard: pb)
            let entered = target.draggingEntered(drag)
            var updated: [UInt] = []
            // {"quick": true}: dropped right after it came in.
            for _ in 0..<(req.json["quick"] as? Bool == true ? 1 : 8) { RunLoop.current.run(until: Date().addingTimeInterval(0.1)); updated.append(target.draggingUpdated(drag).rawValue) }
            let accepted = updated.last ?? 0
            var performed = false
            if accepted != 0 {
                _ = target.prepareForDragOperation(drag)
                performed = target.performDragOperation(drag)
                target.concludeDragOperation(drag)
            } else {
                target.draggingExited(drag)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            var files: Any = NSNull()
            var doneJS = false
            web.evaluateJavaScript("JSON.stringify(files)") { r, _ in files = r ?? NSNull(); doneJS = true }
            for _ in 0..<20 where !doneJS { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            pb.releaseGlobally()
            return (200, ["chain": chain, "appkit": appkit, "target": String(describing: type(of: target)), "entered": entered.rawValue,
                          "updated": updated, "performed": performed, "files": files])
        case ("GET", "/sb/filepage"):
            // For checks: what the File page shows (loading, path, start, end, text, error), and the
            // links a test copy noted since the last click (a PR link opens after git answers).
            // ?appearance=dark|light: the page's own look, for pictures of both (""/none: its window's).
            if let a = req.query["appearance"] {
                SessionsDocPanes.shared.toolPage(.file).webView.appearance = a == "dark" ? NSAppearance(named: .darkAqua) : a == "light" ? NSAppearance(named: .aqua) : nil
            }
            var f = SessionsDocPanes.shared.toolPage(.file).file ?? [:]
            if let t = f["text"] as? String { f["text"] = String(t.prefix(400)); f["chars"] = t.count }
            return (200, ["file": f, "tool": SessionsDocPanes.shared.tool ?? "", "opened": SessionsLinkOpener.lastOpened])
        case ("POST", "/sb/askcheck"):
            // For checks: which login Switchboard's own Claude calls use. {"usage": {login: {"h5": {"p": 40}, "wk": {"p": 100}}}}
            if let u = req.json["usage"] as? [String: Any] { SBBackground.setOwnUsage(u) }
            let order = SBBackground.ownLogins()
            let out = req.json["run"] as? Bool == true ? SBBackground.ask("haiku", "Say ok", timeout: 20) : nil
            return (200, ["order": order, "out": out as Any? ?? NSNull(), "used": SBBackground.ownLast as Any? ?? NSNull(), "after": SBBackground.ownLogins()])
        case ("POST", "/sb/keycheck"):
            // For checks: press a key with ⌘ (or ⌃) on the sidebar page the way AppKit dispatches it
            // (local monitors, the window's views, then the menu). {"key": "v"}
            // ?pane=<terminal id>: the page next to that terminal's session instead of the sidebar.
            var web: NSView = SessionsWeb.shared.webView
            if let pid = req.json["pane"] as? String, let view = surface(pid),
               let controller = BaseTerminalController.controller(owning: view) as? TerminalController,
               let page = SessionsDocPanes.shared.pages[controller.sessionsWorkspace] { web = page.keyView ?? page.pageView }
            guard var w = web.window else { return (404, ["error": "no window for that page"]) }
            // With a terminal for the keyboard: that terminal's window.
            if let tid = req.json["responder_terminal"] as? String, let tw = surface(tid)?.window { w = tw }
            if req.json["handover"] as? Bool == true, let tid = req.json["responder_terminal"] as? String {
                // What ⌘V does in a session on another machine (a test copy is never the active
                // app, so Ghostty's own ⌘V binding takes the key there first).
                return (200, ["handed_over": Switchboard.shared.handOverClipboard(surface: tid)])
            }
            if req.json["click"] as? Bool == true {
                // A click in the middle of the page, the way AppKit dispatches it (monitors first).
                let p = web.convert(NSPoint(x: web.bounds.midX, y: web.bounds.midY), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let m = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.sendEvent(m) }
                }
            }
            if let tid = req.json["responder_terminal"] as? String, let tv = surface(tid) {
                // As when the terminal takes the keyboard back (its window came forward).
                w.makeFirstResponder(tv)
            } else if req.json["click"] as? Bool != true, req.json["keep"] as? Bool != true {   // keep: whatever has the keyboard keeps it
                w.makeFirstResponder(web)
            }
            let ch = req.json["key"] as? String ?? "v"
            let arrows: [String: (UInt16, String)] = ["up": (126, "\u{F700}"), "down": (125, "\u{F701}"), "left": (123, "\u{F702}"), "right": (124, "\u{F703}")]
            let code: UInt16 = arrows[ch]?.0 ?? ["v": 9, "c": 8, "x": 7, "a": 0, "f": 3, "g": 5, "1": 18, "2": 19, "3": 20, "=": 24, "-": 27, "0": 29, "z": 6][ch] ?? 9
            // "mods": "control" for ⌃ (the pins' keys) instead of ⌘; "command+shift" for ⇧⌘.
            let mods: NSEvent.ModifierFlags = req.json["mods"] as? String == "control" ? [.control]
                : req.json["mods"] as? String == "command+shift" ? [.command, .shift] : [.command]
            let chars = arrows[ch]?.1 ?? (mods.contains(.shift) ? ch.uppercased() : ch)
            guard let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods,
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                            context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                            isARepeat: false, keyCode: code) else { return (500, ["error": "no event"]) }
            if req.json["send"] as? Bool == true {
                // Through the app's whole key path (its key monitors first).
                NSApp.sendEvent(ev)
                return (200, ["sent": true, "focused": (SessionsStore.shared.focusedSurfaceID as Any?) ?? NSNull()])
            }
            let before = String(describing: w.firstResponder.map { type(of: $0) })
            if req.json["direct"] as? Bool == true {
                // What the Paste menu item does once AppKit routes it to the page.
                let ok = NSApp.sendAction(Selector(("paste:")), to: web, from: nil)
                return (200, ["sent": ok])
            }
            if req.json["probe"] as? Bool == true {
                // Which view takes it: ask the terminals and the web views one by one.
                var hits: [String] = []
                var stack: [NSView] = [w.contentView?.superview ?? w.contentView].compactMap { $0 }
                while let v = stack.popLast() {
                    if v is Ghostty.SurfaceView || v is WKWebView || v.className.contains("RenderWidgetHostView") {
                        let focused = (v as? Ghostty.SurfaceView)?.focused
                        let name = v === SessionsWeb.shared.webView ? "sidebar page" : v === SessionsWeb.banner.webView ? "panel page" : "\(type(of: v))"
                        hits.append("\(name) focused=\(String(describing: focused)) takes=\(v.performKeyEquivalent(with: ev))")
                    } else { stack += v.subviews }
                }
                return (200, ["views": hits])
            }
            var by = "nothing"
            if w.performKeyEquivalent(with: ev) { by = "window views" } else if NSApp.mainMenu?.performKeyEquivalent(with: ev) == true { by = "menu" }
            return (200, ["handled_by": by, "first_responder_before": before,
                          "first_responder_after": String(describing: w.firstResponder.map { type(of: $0) }),
                          "app_active": NSApp.isActive, "window_is_key": w.isKeyWindow])
        case ("GET", "/sb/phonelink"):
            // For checks: the Phone Link window's content as a picture (not shown on screen), and
            // the account state. ?report=1 reports this Mac to Simplero first.
            let a = SBAccount.shared
            let renderer = ImageRenderer(content: PhoneLinkView(account: a).background(Color(nsColor: .windowBackgroundColor)))
            renderer.scale = 2
            let png = renderer.nsImage.flatMap { $0.tiffRepresentation }.flatMap { NSBitmapImageRep(data: $0) }
                .flatMap { $0.representation(using: .png, properties: [:]) }
            return (200, ["signed_in": a.signedIn, "person": a.person?.name ?? NSNull(), "machine_id": SBAccount.machineID,
                          "machines": a.machines.map { ["id": $0.id, "name": $0.name, "online": $0.online, "address": $0.address] },
                          "last_report": a.lastReport.map { $0.timeIntervalSince1970 } ?? NSNull(),
                          "problem": a.problem ?? NSNull(), "png": png?.base64EncodedString() ?? NSNull()])
        case ("POST", "/sb/phonelink/report"):
            Task { @MainActor in await SBAccount.shared.report() }
            return (200, ["ok": true])
        case ("POST", "/sb/keypress"):
            // For checks: keys as the keyboard sends them, through the app's own event loop (the key
            // monitors, the window's views, the menu, then the view with the keyboard). A test copy
            // on a locked screen gets no keys from the keyboard, so the keys go in its event queue.
            // {"keys": [[code, flags], …]}: key codes and CGEventFlags as `keypost --char` prints
            // them (the layout gives the characters: SessionsKeys). {"window": terminal id}: the
            // window of that terminal (else the key window). {"gap": s} between keys (default 0.12).
            // {"pasteboard": text}: the clipboard holds that text first, written by this app (macOS
            // asks before an app pastes what another app wrote, unless a person pressed ⌘V).
            // {"activate": true}: the window comes to the front first; on a locked screen, where no
            // app can, NSApp says it is its key and main window (SessionsKeys.pretendKeyWindow).
            if let text = req.json["pasteboard"] as? String {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            let w = surface(req.json["window"] as? String)?.window ?? NSApp.keyWindow
            if req.json["activate"] as? Bool == true, let w {
                NSApp.activate(ignoringOtherApps: true)
                w.makeKeyAndOrderFront(nil)
                if !NSApp.isActive { SessionsKeys.pretendKeyWindow(w) }
                if w.isMiniaturized { w.deminiaturize(nil) }
            }
            let gap = req.json["gap"] as? Double ?? 0.12
            var made: [[String: Any]] = []
            for (i, k) in (req.json["keys"] as? [[Any]] ?? []).enumerated() {
                guard k.count >= 2, let code = (k[0] as? NSNumber)?.uint16Value, let flags = (k[1] as? NSNumber)?.uint64Value else { continue }
                let evs = SessionsKeys.events(code: code, mods: SessionsKeys.modifiers(cgFlags: flags), window: w)
                let down = evs.first { $0.type == .keyDown }
                made.append(["chars": down?.characters ?? "", "unmod": down?.charactersIgnoringModifiers ?? "",
                             "type": evs.first.map { $0.type == .flagsChanged ? "flags" : "key" } ?? ""])
                // Timers in the common modes: each key goes in the queue after the one before was handled.
                let t = Timer(timeInterval: 0.02 + Double(i) * gap, repeats: false) { _ in
                    MainActor.assumeIsolated { for e in evs { NSApp.postEvent(e, atStart: false) } }
                }
                RunLoop.main.add(t, forMode: .common)
            }
            return (200, ["keys": made, "active": NSApp.isActive, "key_window": NSApp.keyWindow?.title ?? NSNull(),
                          "app_keys": SessionsStore.shared.appKeysDone,
                          "main_window": NSApp.mainWindow?.title ?? NSNull(), "window": w?.title ?? NSNull(),
                          "first_responder": SessionsAPI.responderName(w?.firstResponder), "miniaturized": w?.isMiniaturized ?? false, "trace": SessionsKeys.trace,
                          // The Edit menu: each item's title, key and action (keys go to text fields through it).
                          "edit_menu": (NSApp.mainMenu?.items.first { $0.submenu?.items.contains { $0.action == #selector(NSText.copy(_:)) } == true }?
                            .submenu?.items ?? []).filter { !$0.isSeparatorItem }.map { it in
                                let m = it.keyEquivalentModifierMask
                                let mods = (m.contains(.control) ? "⌃" : "") + (m.contains(.option) ? "⌥" : "") + (m.contains(.shift) ? "⇧" : "") + (m.contains(.command) ? "⌘" : "")
                                return "\(it.title) [\(mods)\(it.keyEquivalent)] \(it.action.map { NSStringFromSelector($0) } ?? "")"
                            }])
        case ("POST", "/sb/openlink"):
            // A link a program in one of the terminals opened ($BROWSER, switchboard-open, see
            // SessionsLinkHelper): a tab in the browser of that terminal's session; a sign-in page
            // where Link Router sends it. {"url", "tty", "note"?, "dry"?}; "note" without "url"
            // only sets the session's part of the sticky note.
            let raw = (req.json["url"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let url = URL(string: raw).flatMap { $0.scheme == nil ? nil : $0 }
            let note = req.json["note"] as? String
            guard url != nil || note != nil else { return (400, ["error": "no url"]) }
            let tty = (req.json["tty"] as? String ?? "").replacingOccurrences(of: "/dev/", with: "")
            let term = tty.isEmpty ? nil : SessionsAPI.terminalList().first { $0.tty.hasSuffix("/" + tty) || $0.tty == tty }
            let ws = SessionsAPI.session(ofTTY: tty) ?? SessionsDocPanes.shownSession
            let route = url.map { SessionsDocPanes.belongsInBrowser($0) && ws != nil ? "tab" : "browser" } ?? "note"
            if req.json["dry"] as? Bool != true {
                if let url {
                    if route == "tab", let ws { SessionsDocPanes.shared.open(url, session: ws) } else { SessionsLinkOpener.openInSystemBrowser(url) }
                }
                // The note of the link's tab (no link: of the tab in front). It wins over a Review line.
                if let note, let ws, let b = SessionsDocPanes.shared.browser(ws, create: true) {
                    b.setNote(note, on: url.flatMap { b.tab(for: $0) }, fromHelper: true)
                }
            }
            return (200, ["route": route, "session": (ws as Any?) ?? NSNull(), "terminal": (term?.id as Any?) ?? NSNull()])
        case ("POST", "/sb/browser"), ("GET", "/sb/browser"):
            // For checks: the browser of a terminal's session (id). POST does, in this order:
            // {"open": [urls]} tabs as a link does; {"note": text} the session's part of the note,
            // {"you": text} yours; {"key": "l" | "\\" | "j" | "t" | "w", "shift": true} a key as
            // you press it (with "give": "page" | "address" | "terminal" first: who has the keyboard);
            // {"act": "bigger" | "smaller" | "popout" | "popin" | "newtab" | "closetab" | "reopen" |
            // "front" | "closeall" | "note" | "noteplace" (the note's first place), "tab": index in the tab row};
            // {"note_at": [x, y]} the note at that place (points from the page's top left corner); {"fold": true} folds the note. GET (or the answer): the state.
            let id = req.method == "GET" ? req.query["id"] : req.json["id"] as? String
            guard let view = surface(id), let controller = BaseTerminalController.controller(owning: view) as? TerminalController
            else { return (404, ["error": "no such terminal"]) }
            let ws = controller.sessionsWorkspace
            let panes = SessionsDocPanes.shared
            var handled: Any = NSNull()
            var youFocused: Bool?
            if req.method == "POST" {
                // {"reset_opened": true}: forget the links a test copy noted as opened.
                if req.json["reset_opened"] as? Bool == true { SessionsLinkOpener.lastOpened = [] }
                let b = panes.browser(ws, create: true)!
                for u in req.json["open"] as? [String] ?? [] { if let url = URL(string: u) { panes.open(url, session: ws) } }
                // {"open_card": [url]}: as a review card opens it (its note at the bottom).
                for u in req.json["open_card"] as? [String] ?? [] {
                    if let url = URL(string: u) { SessionBrowser.nextOpenFromReview = url; panes.open(url, session: ws) }
                }
                if let n = req.json["note"] as? String { b.setNote(n, fromHelper: true) }
                if let y = req.json["you"] as? String { b.noteYou = y }
                if let f = req.json["fold"] as? Bool { b.noteFolded = f; b.noteShown = true }
                // {"click": [x, y], "mods": "command" | "command+shift"}: a real mouse click on the page
                // in front, at that point (CSS pixels from its top left corner), with those keys held.
                if let xy = req.json["click"] as? [Double], xy.count == 2, let front = b.front, let shown = front.currentView,
                   let web = front.engine == .chrome ? front.keyView : shown, let w = web.window {
                    let m = req.json["mods"] as? String
                    let flags: NSEvent.ModifierFlags = m == "command+shift" ? [.command, .shift] : m == "command" ? [.command] : []
                    if front.engine == .chrome { front.focusPageView() }
                    let z = front.engine == .chrome ? front.zoom : 1
                    let p = shown.convert(NSPoint(x: xy[0] * z, y: shown.isFlipped ? xy[1] * z : shown.bounds.height - xy[1] * z), to: nil)
                    for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                        guard let ev = NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                          pressure: type == .leftMouseUp ? 0 : 1) else { continue }
                        switch type {
                        case .mouseMoved: web.mouseMoved(with: ev)
                        case .leftMouseDown: web.mouseDown(with: ev)
                        default: web.mouseUp(with: ev)
                        }
                        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                    }
                }
                if let xy = req.json["note_at"] as? [Double], xy.count == 2 { b.notePos = CGPoint(x: xy[0], y: xy[1]); b.noteShown = true }
                let shown = b.shownTabs
                let tab = (req.json["tab"] as? Int).flatMap { shown.indices.contains($0) ? shown[$0] : nil } ?? b.front
                switch req.json["act"] as? String {
                case "bigger": b.setBig(true)
                case "smaller": b.setBig(false)
                case "popout": b.popOut()
                case "popin": b.popIn()
                case "newtab": b.newTab()
                case "newtab_safari": b.newTab(engine: .safari)            // the menu's "New tab in Safari"
                case "engine": tab.map { $0.setEngine($0.engine == .chrome ? .safari : .chrome) }   // the toolbar's Chrome / Safari button
                case "find":                                                // ⌘F and a text ({"text"}; "back": true for ⇧↩)
                    if let t = tab { t.openFind(); t.findText = req.json["text"] as? String ?? ""; t.find(backwards: req.json["back"] as? Bool == true) }
                case "closetab": if let tab { b.close(tab) }
                case "reopen": b.reopenClosed()
                case "front": if let tab { b.select(tab) }
                case "closeall": b.closeAll()
                case "note": b.toggleNote()
                case "noteplace": b.notePos = nil; b.noteShown = true   // its first place
                case "system": b.openFrontInSystemBrowser()                 // "Open in browser"
                case "phone": b.front.map { $0.setPhone(!$0.phone) }        // Phone (⌘⇧M), on or off
                case "report": b.front?.copyReport()                        // Copy page report (the tab's menu)
                case "crash":                                               // the page's process dies, as in a crash
                    // WebKit's own way to end the page's process; without it, what a crash calls.
                    if let page = b.front, page.engine == .chrome {
                        // DevTools' Page.crash: the renderer ends as in a real crash.
                        page.cefPage?.devtools("Page.crash", [:]) { _, _ in }
                        handled = "Chrome: Page.crash"
                    } else if let page = b.front {
                        let web = page.webView
                        if let sel = ["_killWebContentProcessAndResetState", "_killWebContentProcess"].map({ Selector($0) }).first(where: { web.responds(to: $0) }) {
                            web.perform(sel)
                            handled = "killed with \(NSStringFromSelector(sel))"
                        } else {
                            page.webViewWebContentProcessDidTerminate(web)
                            handled = "no way to end the process here: told the page it crashed"
                        }
                    }
                case "reloadnow": b.front?.reloadNow()                      // the panel's Reload now
                case "noteclose": b.noteShown = false                       // the note's ✕
                case "hide": b.setHidden(true)                              // Hide browser (⌘B)
                case "show": b.setHidden(false)
                default: break
                }
                if let k = req.json["key"] as? String {
                    let w = b.popWindow ?? SessionsAPI.windows(ofWorkspace: ws).first { $0 === $0.tabGroup?.selectedWindow } ?? controller.window
                    switch req.json["give"] as? String {
                    case "page": b.front?.focusPageView()
                    case "address": b.focusAddress()
                    case "terminal": w?.makeFirstResponder(view)
                    case "note": b.noteShown = true; b.noteFolded = false; RunLoop.current.run(until: Date().addingTimeInterval(0.3))
                    default: break
                    }
                    if req.json["give"] as? String != "note" { RunLoop.current.run(until: Date().addingTimeInterval(0.15)) }
                    // "note": your part of the note, right before the key (see focusYouNow).
                    if req.json["give"] as? String == "note" { youFocused = b.focusYouNow() }
                    // "mods": "none" | "ctrl" | "ctrl+shift" | "cmd+shift" (default ⌘; "shift": true for ⌘⇧).
                    // Keys by name: "esc", "tab", "left", "right", "return".
                    var mods: NSEvent.ModifierFlags = req.json["shift"] as? Bool == true ? [.command, .shift] : [.command]
                    switch req.json["mods"] as? String {
                    case "none": mods = []
                    case "ctrl": mods = [.control]
                    case "ctrl+shift": mods = [.control, .shift]
                    case "cmd+shift": mods = [.command, .shift]
                    default: break
                    }
                    let named: [String: String] = ["esc": "\u{1b}", "tab": "\t", "left": "\u{f702}", "right": "\u{f703}", "return": "\r"]
                    let chars = named[k] ?? (req.json["shift"] as? Bool == true ? k.uppercased() : k)
                    if let w, let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: w.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                                        isARepeat: false, keyCode: 0) {
                        handled = panes.handleKey(ev)
                    }
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            }
            var out = SessionsAPI.browserState(ws, window: controller.window)
            out["key_handled"] = handled
            if let youFocused { out["you_focused"] = youFocused }
            out["opened"] = SessionsLinkOpener.lastOpened   // a test copy: "system …" went to your own browser
            out["report"] = SessionsDocPanes.shared.browsers[ws]?.front?.lastReport ?? ""
            // {"slotplan": url}: the slot, folder and command a slot page's server would start with.
            if let s = req.json["slotplan"] as? String, let u = URL(string: s) {
                out["slotplan"] = SlotServer.plan(for: u).map { ["slot": $0.slot, "folder": $0.folder, "command": $0.command, "running": SlotServer.running($0.slot)] as [String: Any] } ?? NSNull()
            }
            out["log"] = DocPage.logged   // a test copy: the lines it wrote to browser.log
            return (200, out)
        case ("POST", "/sb/docpane"):
            // For checks: open a page next to the session of a terminal (?id), as a Doc link does.
            guard let view = surface(req.json["id"] as? String),
                  let controller = BaseTerminalController.controller(owning: view) as? TerminalController,
                  let url = URL(string: req.json["url"] as? String ?? "about:blank") else { return (404, ["error": "no such terminal"]) }
            if req.json["close"] as? Bool == true { SessionsDocPanes.shared.close(session: controller.sessionsWorkspace) }
            else if let q = req.json["find"] as? String, let page = SessionsDocPanes.shared.pages[controller.sessionsWorkspace] {
                // Find on the page as the find bar does: {"find": text, "back": true} (no url needed).
                page.openFind()
                page.findText = q
                page.find(backwards: req.json["back"] as? Bool == true)
            } else if req.json["endfind"] as? Bool == true { SessionsDocPanes.shared.pages[controller.sessionsWorkspace]?.closeFind() }
            else { SessionsDocPanes.shared.open(url, session: controller.sessionsWorkspace) }
            return (200, ["session": controller.sessionsWorkspace, "tool": SessionsDocPanes.shared.tool ?? ""])
        case ("POST", "/sb/pagemouse"):
            // For checks: real mouse events in the session's page, at points of the page (CSS
            // pixels from its top left): {"path": [[x, y], ...]} presses at the first point, drags
            // through the others and lets go at the last; {"hold_ms": n} waits before it lets go;
            // {"move": true} only moves the mouse along the path (no press).
            guard let view = surface(req.json["id"] as? String),
                  let controller = BaseTerminalController.controller(owning: view) as? TerminalController,
                  let doc = SessionsDocPanes.shared.pages[controller.sessionsWorkspace], let shown = doc.currentView,
                  let web = doc.engine == .chrome ? doc.keyView : shown,
                  let w = web.window else { return (404, ["error": "no page"]) }
            let path = (req.json["path"] as? [[Double]] ?? []).filter { $0.count == 2 }
            guard let first = path.first else { return (400, ["error": "no path"]) }
            let zoom = doc.zoom
            func point(_ xy: [Double]) -> NSPoint {
                let x = CGFloat(xy[0]) * zoom, y = CGFloat(xy[1]) * zoom
                return shown.convert(NSPoint(x: x, y: shown.isFlipped ? y : shown.bounds.height - y), to: nil)
            }
            // Event times 16 ms apart (a 60 Hz mouse), whatever the test machine's load.
            let t0 = ProcessInfo.processInfo.systemUptime
            var tick = 0.0
            func ev(_ type: NSEvent.EventType, _ xy: [Double]) -> NSEvent? {
                tick += 0.016
                return NSEvent.mouseEvent(with: type, location: point(xy), modifierFlags: [], timestamp: t0 + tick,
                                   windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                   pressure: type == .leftMouseUp || type == .mouseMoved ? 0 : 1)
            }
            func wait(_ ms: Double) { RunLoop.current.run(until: Date().addingTimeInterval(ms / 1000)) }
            if req.json["move"] as? Bool == true {
                for xy in path { if let e = ev(.mouseMoved, xy) { web.mouseMoved(with: e) }; wait(30) }
            } else {
                if let e = ev(.mouseMoved, first) { web.mouseMoved(with: e) }
                wait(30)
                if let e = ev(.leftMouseDown, first) { web.mouseDown(with: e) }
                wait(30)
                for xy in path.dropFirst() { if let e = ev(.leftMouseDragged, xy) { web.mouseDragged(with: e) }; wait(16) }
                if let ms = req.json["hold_ms"] as? Double { wait(ms); tick += ms / 1000 }
                if let e = ev(.leftMouseUp, path.last ?? first) { web.mouseUp(with: e) }
            }
            wait(250)
            return (200, ["ok": true, "zoom": Double(zoom)])
        case ("POST", "/sb/sendyou"):
            // For checks: ⌘↩ in your part of the note of a session's browser by its key ({"k"}),
            // also when that session does not run; {"you": text} first.
            guard let k = req.json["k"] as? String, let b = SessionsDocPanes.shared.browsers.values.first(where: { $0.key == k }) else {
                return (404, ["error": "no browser"])
            }
            if let y = req.json["you"] as? String { b.noteYou = y }
            let ok = b.sendYou()
            return (200, ["sent_now": ok, "you": b.noteYou, "sent": b.front?.noteSent ?? "", "problem": b.noteSendProblem ?? ""])
        case ("POST", "/sb/edgecheck"):
            // For checks: the browser's width handles ("normal", "bigger") in the front window.
            // {"name": n, "hover": true}: the mouse moves onto it. {"name": n, "drag": dx, "at": 0...1}:
            // a real mouse drag from that point across the handle (0 = its left edge, 1 = its right).
            let front = SessionsAPI.mainWindow() ?? NSApp.keyWindow
            let handles = EdgeHandleView.all.allObjects.filter { $0.window != nil && $0.window === front }
            func list() -> [[String: Any]] { EdgeHandleView.all.allObjects.filter { $0.window != nil }.map { h in
                var c = h.check
                c["window_width"] = Double(h.window?.contentView?.bounds.width ?? 0)
                return c } }
            guard let name = req.json["name"] as? String else {
                return (200, ["handles": list(), "tool_panes": SessionsAPI.toolHolders(front), "tool": SessionsDocPanes.shared.tool ?? ""])
            }
            guard let h = handles.first(where: { $0.name == name }), let w = h.window else { return (404, ["error": "no handle \(name)", "handles": list()]) }
            let f = h.convert(h.bounds, to: nil)
            let at = CGFloat(req.json["at"] as? Double ?? 0.5)
            let start = NSPoint(x: f.minX + 0.5 + (f.width - 1) * at, y: f.midY)
            let hit = w.contentView?.superview?.hitTest(start)
            func mouse(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            }
            var out: [String: Any] = ["start_x": Double(start.x), "hit": hit.map { String(describing: type(of: $0)) } ?? "none",
                                      "hit_is_handle": hit === h, "before": h.check]
            if req.json["hover"] as? Bool == true, let e = mouse(.mouseMoved, start) {
                h.mouseMoved(with: e)
                out["hovered"] = h.check
            }
            if let dx = req.json["drag"] as? Double {
                // A test copy is never the active app, and a window of an app in the background
                // takes no mouse press: the events go to the handle that the window hit-tests.
                let to: NSView = hit ?? h
                let steps = 12
                if let e = mouse(.leftMouseDown, start) { to.mouseDown(with: e) }
                for i in 1...steps {
                    if let e = mouse(.leftMouseDragged, NSPoint(x: start.x + CGFloat(dx) * CGFloat(i) / CGFloat(steps), y: start.y)) { to.mouseDragged(with: e) }
                    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
                }
                out["while_dragging"] = h.check
                if let e = mouse(.leftMouseUp, NSPoint(x: start.x + CGFloat(dx), y: start.y)) { to.mouseUp(with: e) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
            out["after"] = h.check
            out["handles"] = list()
            // A tool page's place (In this session, Changes, File) in the front window: [[left x, width]].
            out["tool_panes"] = SessionsAPI.toolHolders(front)
            out["session_width_saved"] = UserDefaults.standard.double(forKey: "sessions.sessionpane.width")
            out["pane_width_saved"] = UserDefaults.standard.double(forKey: "sessions.docpane.width")
            out["big_width_saved"] = UserDefaults.standard.double(forKey: "sessions.browser.bigwidth")
            return (200, out)
        case ("POST", "/sb/notecursor"):
            // For checks: the mouse moves onto a part of the session's note ({"at": "close" | "fold" |
            // "header" | "text"}): the pointer the note sets, and the hover of ✕ and −.
            guard let view = surface(req.json["id"] as? String),
                  let controller = BaseTerminalController.controller(owning: view) as? TerminalController,
                  let b = SessionsDocPanes.shared.browser(controller.sessionsWorkspace, create: false),
                  let w = b.noteView.window else { return (404, ["error": "no note"]) }
            let note = b.noteView
            let at = req.json["at"] as? String ?? "text"
            var r = b.noteZones[at] ?? .zero
            if at == "text" { let h = b.noteZones["header"] ?? .zero; r = CGRect(x: 20, y: h.maxY + 12, width: 100, height: 8) }
            let top = NSPoint(x: r.midX, y: r.midY)
            let local = note.isFlipped ? top : NSPoint(x: top.x, y: note.bounds.height - top.y)
            let p = note.convert(local, to: nil)
            guard let e = NSEvent.mouseEvent(with: .mouseMoved, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { return (500, ["error": "no event"]) }
            // What is under the note at that point (a page, a terminal).
            note.isHidden = true
            let under = w.contentView?.superview?.hitTest(p)
            note.isHidden = false
            note.mouseMoved(with: e)
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let names: [(NSCursor, String)] = [(.pointingHand, "pointingHand"), (.openHand, "openHand"), (.closedHand, "closedHand"), (.iBeam, "iBeam"), (.arrow, "arrow")]
            return (200, ["zone": note.zone(at: local), "pointer": note.lastPointer,
                          "current": names.first { $0.0 == NSCursor.current }?.1 ?? "other",
                          "hover": b.noteHover ?? "", "under": under.map { String(describing: type(of: $0)) } ?? "none",
                          "zones": b.noteZones.mapValues { [$0.minX, $0.minY, $0.width, $0.height] }])
        case ("POST", "/sb/dragcheck"):
            // For checks: drag the page pane's divider by dx points with real mouse events.
            guard let view = surface(req.json["id"] as? String),
                  let controller = BaseTerminalController.controller(owning: view) as? TerminalController,
                  let page = SessionsDocPanes.shared.pages[controller.sessionsWorkspace],
                  let pv = page.currentView, let w = pv.window else { return (404, ["error": "no pane"]) }
            let dx = CGFloat(req.json["dx"] as? Double ?? -200)
            let paneFrame = pv.convert(pv.bounds, to: nil)
            var start = NSPoint(x: paneFrame.minX - 3.5, y: paneFrame.midY)   // the middle of the 7-point handle
            if req.json["sidebar"] as? Bool == true {
                let side = SessionsWeb.shared.webView
                let f = side.convert(side.bounds, to: nil)
                start = NSPoint(x: f.maxX + 3.5, y: f.midY)
            }
            if let x = req.json["x"] as? Double { start.x = CGFloat(x) }
            let hit = w.contentView?.superview?.hitTest(start) ?? w.contentView?.hitTest(start)
            let before = paneFrame.width
            func mouse(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            }
            if let e = mouse(.leftMouseDown, start) { w.sendEvent(e) }
            for i in 1...10 { if let e = mouse(.leftMouseDragged, NSPoint(x: start.x + dx * CGFloat(i) / 10, y: start.y)) { w.sendEvent(e) } }
            if let e = mouse(.leftMouseUp, NSPoint(x: start.x + dx, y: start.y)) { w.sendEvent(e) }
            return (200, ["before": before, "divider_x": start.x, "hit": hit.map { String(describing: type(of: $0)) } ?? "none",
                          "sidebar_width": UserDefaults.standard.double(forKey: "sessions.sidebar.width"),
                          "pane_width_saved": UserDefaults.standard.double(forKey: "sessions.docpane.width")])
        case ("GET", "/sb/docpane"):
            // For checks: the page next to a terminal's session, its size, and the terminal's grid.
            guard let view = surface(req.query["id"]),
                  let controller = BaseTerminalController.controller(owning: view) as? TerminalController else { return (404, ["error": "no such terminal"]) }
            let page = SessionsDocPanes.shared.pages[controller.sessionsWorkspace]
            return (200, ["open": page != nil, "title": page?.title ?? "", "url": page?.liveURL?.absoluteString ?? "", "engine": page?.engine.rawValue ?? "",
                          "finding": page?.finding ?? false, "find_text": page?.findText ?? "", "find_result": page?.findResult ?? "",
                          "keyboard": SessionsAPI.keyboardOwner(controller.window),
                          "find_selection": SessionsAPI.selection(controller.window),
                          "in_window": page?.currentView?.window === controller.window,
                          "pane_width": page?.currentView?.frame.width ?? 0,
                          "grid": SessionsAPI.gridSize(view).map { [$0.cols, $0.rows] } ?? []])
        case ("POST", "/sb/keytrace"):
            // For checks: who has the keyboard in the front tab, every 50 ms for {"ms": 2000}.
            SessionsAPI.keyTrace = []
            // {"give": "panel" | "sidebar"}: that page has the keyboard first, as after a click in it.
            if let give = req.json["give"] as? String {
                let web = give == "panel" ? SessionsWeb.banner.webView : SessionsWeb.shared.webView
                web.window?.makeFirstResponder(web)
            }
            // {"then": "newtab"}: a new tab in the front session, as + in the panel does.
            if req.json["then"] as? String == "newtab", let appDelegate = NSApp.delegate as? AppDelegate,
               let w = SessionsAPI.mainWindow() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    _ = TerminalController.newTab(appDelegate.ghostty, from: w.tabGroup?.selectedWindow ?? w)
                }
            }
            let start = Date()
            let ms = req.json["ms"] as? Double ?? 2000
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { t in
                MainActor.assumeIsolated {
                    let el = Date().timeIntervalSince(start) * 1000
                    if el > ms { t.invalidate(); return }
                    let w = SessionsAPI.mainWindow()
                    let sel = w?.tabGroup?.selectedWindow ?? w
                    let line = "\(Int(el)) tab \(sel?.windowNumber ?? 0) key \(NSApp.keyWindow?.windowNumber ?? 0): \(SessionsAPI.responderName(sel?.firstResponder))"
                    if SessionsAPI.keyTrace.last.map({ $0.split(separator: " ", maxSplits: 1).last.map(String.init) != line.split(separator: " ", maxSplits: 1).last.map(String.init) }) ?? true {
                        SessionsAPI.keyTrace.append(line)
                    }
                }
            }
            return (200, ["ok": true])
        case ("GET", "/sb/keytrace"):
            let w = SessionsAPI.mainWindow()
            let sel = w?.tabGroup?.selectedWindow ?? w
            let surf = (sel?.windowController as? BaseTerminalController)?.surfaceTree.root?.leaves().map { String($0.id.uuidString.prefix(8)) } ?? []
            return (200, ["trace": SessionsAPI.keyTrace, "now": SessionsAPI.responderName(sel?.firstResponder), "tab_terminals": surf,
                          "app_keys": Array(SessionsStore.shared.appKeysDone.suffix(10)), "new_tab_keys": SessionsStore.shared.newTabKeys])
        case ("GET", "/sb/limits"), ("POST", "/sb/limits"):
            // For checks: the logins almost out, the logins signed out and the login with room.
            // POST {"use": {login: {"wk": {"p", "r"}, "h5": {"p"}}}} sets plan usage, and
            // {"signin": {login: {"se": epoch seconds or null, "out": true/false}}} when a sign-in
            // ends and whether it is signed out, until the next fetch (3 minutes).
            let sb = Switchboard.shared
            if req.method == "POST", let u = req.json["use"] as? [String: Any] { sb.setUsageForCheck(u) }
            if req.method == "POST", let x = req.json["signin"] as? [String: Any] { sb.setSignInForCheck(x) }
            // {"ause": [{"id", "n", "pr", "ag", "em", "wk": {"p", "r"}, "h5", "hist", "at", "end"}]}: the
            // Codex, Grok and agy cards, instead of the real ones, for 10 minutes.
            if req.method == "POST", let x = req.json["ause"] as? [[String: Any]] { SBAgentUsage.shared.setForCheck(x) }
            return (200, ["full": sb.fullLogins, "out": sb.signedOutLogins, "leaving": sb.leavingLogins,
                          "se": sb.signInEnds.mapValues { Int($0) }, "room": (sb.loginWithRoom as Any?) ?? NSNull()])
        case ("GET", "/sb/alerts"), ("POST", "/sb/alerts"):
            // For checks: each open session's blocked state and the phone alerts sent and
            // dismissed (SBAlerts). POST {"after": {"approval": s, "stuck": s}, "at_mac": true |
            // false | null, "reset": true} changes the waits and whether you count as at the Mac.
            if req.method == "POST" { SBAlerts.shared.setForCheck(req.json) }
            return (200, SBAlerts.shared.checkInfo())
        case ("GET", "/sb/switchlog"):
            // For checks: the end of the log of session switches, and the sidebar's away state.
            let text = (try? String(contentsOfFile: SessionSwitchLog.path, encoding: .utf8)) ?? ""
            return (200, ["lines": Array(text.split(separator: "\n").suffix(20).map(String.init)),
                          "moved_while_away": SessionsWebView.listMovedWhileAway,
                          "first_mouse": SessionsWeb.shared.webView.acceptsFirstMouse(for: nil),
                          "focused": (SessionsStore.shared.focusedSurfaceID as Any?) ?? NSNull()])
        case ("GET", "/sb/menukeys"):
            // For checks: the menu items that switch tabs (each session is a tab of the one window).
            var rows: [String] = []
            func walk(_ m: NSMenu, _ path: String) {
                for it in m.items {
                    let act = it.action.map { NSStringFromSelector($0) } ?? ""
                    if it.keyEquivalent == "\t" || act.lowercased().contains("tab") {
                        var mods = ""
                        if it.keyEquivalentModifierMask.contains(.control) { mods += "⌃" }
                        if it.keyEquivalentModifierMask.contains(.shift) { mods += "⇧" }
                        if it.keyEquivalentModifierMask.contains(.command) { mods += "⌘" }
                        rows.append("\(path) › \(it.title)  [\(mods)\(it.keyEquivalent == "\t" ? "⇥" : it.keyEquivalent)]  \(act)")
                    }
                    if let sub = it.submenu { walk(sub, path + " › " + it.title) }
                }
            }
            if let m = NSApp.mainMenu { walk(m, "") }
            if let wm = NSApp.windowsMenu {
                wm.update()
                for it in wm.items where !it.isSeparatorItem {
                    rows.append("Window › \(it.title) [\(it.keyEquivalentModifierMask.rawValue):\(it.keyEquivalent.unicodeScalars.map { String($0.value) }.joined(separator: ","))] \(it.action.map { NSStringFromSelector($0) } ?? "")")
                }
            }
            return (200, ["items": rows])
        case ("GET", "/sb/history"), ("POST", "/sb/history"):
            // For checks: back and forward between sessions. POST {visit: key} | {go: "back"|"forward"} |
            // {jump_back: i} | {jump_forward: i}; the answer is the state and the History menu's lines.
            // {min_stay: s}: how long a stay counts as a visit (1 s; checks set more, so slow calls
            // do not count as a stay). {reset: true}: an empty history (the session in front is current). {type_in: terminal id,
            // key: "y"}: that terminal gets the keyboard and a key goes through the app's key path.
            // {titlebar: "back"|"forward", do: "click"|"pick", i: n}: the title bar button's click,
            // or item n of its menu. The answer also has the title bar buttons: on, tooltip, menu.
            let h = SessionHistory.shared
            var buttons = SessionsAPI.mainWindow().map { ($0.tabGroup?.selectedWindow ?? $0).sessionsHistoryButtons } ?? []
            if req.method == "POST" {
                if let m = req.json["min_stay"] as? Double { SessionHistory.minStay = m }
                if req.json["reset"] as? Bool == true {
                    let f = SessionsStore.shared.focusedSurfaceID
                    h.resetForCheck(current: SessionsStore.shared.payload?.s.first { $0.sf == f && $0.isOpen }?.k)
                }
                if let k = req.json["visit"] as? String { h.visited(k) }
                switch req.json["go"] as? String { case "back": h.goBack("check: back"); case "forward": h.goForward("check: forward"); default: break }
                if let i = req.json["jump_back"] as? Int { h.jump(toBack: i, via: "check: History") }
                if let i = req.json["jump_forward"] as? Int { h.jump(toForward: i, via: "check: History") }
                if let tid = req.json["type_in"] as? String, let tv = surface(tid), let w = tv.window {
                    w.makeFirstResponder(tv)
                    let ch = req.json["key"] as? String ?? "y"
                    if let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: w.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch,
                                                 isARepeat: false, keyCode: 16) {
                        // Into the event queue, as a key press comes: the app's key monitors see it.
                        NSApp.postEvent(ev, atStart: false)
                    }
                }
                if let which = req.json["titlebar"] as? String, let b = buttons.first(where: { $0.isBack == (which == "back") }) {
                    if req.json["do"] as? String == "pick" {
                        let m = b.buildMenu()
                        if let i = req.json["i"] as? Int, m.items.indices.contains(i), m.items[i].isEnabled { m.performActionForItem(at: i) }
                    } else if b.isEnabled {
                        b.step()
                    }
                }
                buttons = SessionsAPI.mainWindow().map { ($0.tabGroup?.selectedWindow ?? $0).sessionsHistoryButtons } ?? []
            }
            func info(_ b: SessionsHistoryButton) -> [String: Any] {
                b.refresh()
                return ["enabled": b.isEnabled, "tooltip": b.toolTip ?? "", "menu": b.buildMenu().items.map { ($0.isEnabled ? "" : "(off) ") + $0.title },
                        "frame": [Int(b.frame.minX), Int(b.frame.minY), Int(b.frame.width), Int(b.frame.height)], "in_window": b.window != nil]
            }
            var bar: [String: Any] = [:]
            for b in buttons { bar[b.isBack ? "back" : "forward"] = info(b) }
            let menu = h.menu { title, checked, _ in let m = NSMenuItem(title: title, action: nil, keyEquivalent: ""); m.state = checked ? .on : .off; return m }
            return (200, ["back": h.back, "forward": h.forward, "current": (h.current as Any?) ?? NSNull(),
                          "can_back": h.canGoBack, "can_forward": h.canGoForward, "used": h.currentIsUsed, "titlebar": bar,
                          "visited_at": h.visitedAt, "min_stay": SessionHistory.minStay,
                          "focused": (SessionsStore.shared.focusedSurfaceID as Any?) ?? NSNull(),
                          "menu": menu.items.map { $0.isSeparatorItem ? "—" : ($0.state == .on ? "✓ " : "") + $0.title }])
        case ("POST", "/sb/framecheck"):
            // For checks: the Switchboard window's frame (the tab in front and every tab), and a
            // way to move it the way a person would ({"set": [x, y, w, h]}) or to ask for a
            // spare like the new-session form does ({"want": login dir, "" for none}).
            guard let main = SessionsAPI.mainWindow() else { return (404, ["error": "no window"]) }
            let front = main.tabGroup?.selectedWindow ?? main
            if let f = req.json["set"] as? [Double], f.count == 4 {
                front.setFrame(NSRect(x: f[0], y: f[1], width: f[2], height: f[3]), display: true)
            }
            if let l = req.json["want"] as? String { SBSpares.shared.want(l.isEmpty ? nil : l) }
            // {"activate": true}: the app comes to the front and this window becomes key, as for a
            // person at the Mac (only for checks on a QA machine: a key event then reaches it).
            if req.json["activate"] as? Bool == true {
                NSApp.activate(ignoringOtherApps: true)
                front.makeKeyAndOrderFront(nil)
            }
            if let a = req.json["appearance"] as? String {   // "dark", "light", "" (the system's)
                NSApp.appearance = a == "dark" ? NSAppearance(named: .darkAqua) : a == "light" ? NSAppearance(named: .aqua) : nil
                front.appearance = NSApp.appearance   // Ghostty gives the window its theme's look
            }
            // {"hit": [x, y]} (points from the content's top left): the view a click there reaches;
            // {"click": true} also clicks it there (a real mouse down and up on that view).
            // In the window that shows the sidebar now (it moves to the tab in front).
            var hit: String?
            let sideWindow = SessionsWeb.shared.webView.window ?? front
            if let xy = req.json["hit"] as? [Double], xy.count == 2, let content = sideWindow.contentView {
                let p = NSPoint(x: xy[0], y: content.bounds.height - xy[1])
                let wp = content.convert(p, to: nil)
                let root = content.superview ?? content
                let target = root.hitTest(root.convert(wp, from: nil))
                hit = target.map { String(describing: type(of: $0)) } ?? "nothing"
                if req.json["click"] as? Bool == true {
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let ev = NSEvent.mouseEvent(with: type, location: wp, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: sideWindow.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                            sideWindow.sendEvent(ev)
                        }
                        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                    }
                    RunLoop.current.run(until: Date().addingTimeInterval(0.4))
                }
            }
            func r(_ w: NSWindow) -> [Int] { [Int(w.frame.minX), Int(w.frame.minY), Int(w.frame.width), Int(w.frame.height)] }
            let side = SessionsWeb.shared.webView
            return (200, ["front": r(front), "key": front.isKeyWindow, "active": NSApp.isActive, "tabs": (front.tabGroup?.windows ?? [front]).map(r),
                          "sidebar_web": side.window == nil ? [] : { let f = side.convert(side.bounds, to: nil); return [Int(f.minX), Int(f.minY), Int(f.width), Int(f.height)] }(),
                          "form_open": SessionsFormState.shared.open, "page_wide": Double(SessionsFormState.shared.wide), "hit": hit as Any? ?? NSNull(),
                          "spares": SBSpares.shared.spares.values.compactMap { $0.controller.window }.map(r)])
        case ("GET", "/sb/spares"):
            // For checks: the spares (Claude started ahead of time, one per login).
            return (200, ["spares": SBSpares.shared.checkInfo()])
        case ("POST", "/sb/pastecheck"):
            // For checks: what a paste in the new-session form attaches, from a private
            // pasteboard (never the clipboard you use). {"png": base64} or {"paths": [...]}
            let pb = NSPasteboard(name: NSPasteboard.Name("switchboard-check"))
            pb.clearContents()
            if let paths = req.json["paths"] as? [String] { pb.writeObjects(paths.map { URL(fileURLWithPath: $0) as NSURL }) }
            if let b64 = req.json["png"] as? String, let data = Data(base64Encoded: b64) { pb.setData(data, forType: .png) }
            return (200, ["has_files": SessionsAttachments.hasFiles(pb), "paths": SessionsAttachments.fromPasteboard(pb)])
        case ("POST", "/merge"):
            return (200, ["moved": SessionsAPI.mergeAll()])
        case ("GET", "/screenshot"):
            // For checking the sidebar without taking the user's screen: renders a window to PNG.
            // The tab in front of the one window (background tabs also count as "visible"),
            // or the window of a given terminal (?id=).
            let windows = SessionsAPI.allControllers().compactMap { $0.window }.filter { $0.isVisible }
            let chosen = surface(req.query["id"]).flatMap { BaseTerminalController.controller(owning: $0)?.window }
            guard let window = chosen ?? windows.first(where: { $0.isKeyWindow })
                    ?? SessionsAPI.mainWindow().map({ $0.tabGroup?.selectedWindow ?? $0 }) ?? windows.first,
                  let view = window.contentView?.superview ?? window.contentView else { return (404, ["error": "no window"]) }
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return (500, ["error": "no image"]) }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { return (500, ["error": "no png"]) }
            return (200, ["png": png.base64EncodedString(), "width": view.bounds.width, "height": view.bounds.height])
        default:
            return (404, ["error": "unknown endpoint"])
        }
    }

    // MARK: Terminals

    /// The app's terminal windows, without spares (SBSpares): those are not sessions yet.
    static func allControllers() -> [BaseTerminalController] {
        NSApp.windows.compactMap { $0.windowController as? BaseTerminalController }
            .filter { ($0 as? TerminalController)?.sessionsSpare != true }
    }

    static func allSurfaces() -> [Ghostty.SurfaceView] {
        allControllers().flatMap { $0.surfaceTree.root?.leaves() ?? [] }
    }

    private func surface(_ id: String?) -> Ghostty.SurfaceView? { SessionsAPI.surface(id: id) }

    // MARK: One window, every session a set of tabs in it

    /// The tab of each session you used last (session id → window number).
    static var lastActive: [String: Int] = [:]

    static func trackActiveTabs() {
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow,
                      let controller = window.windowController as? TerminalController else { return }
                lastActive[controller.sessionsWorkspace] = window.windowNumber
                // A second window (Dock "New Window", a file dropped on the Dock icon, …)
                // joins the one window as its own session.
                if let main = mainWindow(), let group = main.tabGroup, window.tabGroup !== group {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        MainActor.assumeIsolated { _ = mergeAll() }
                    }
                }
            }
        }
    }

    /// Tab n of this session (9: its last tab), for the local API's "tab" route.
    static func gotoSessionTab(_ n: Int, from controller: TerminalController) {
        let tabs = controller.sessionTabWindows
        guard let target = n == 9 ? tabs.last : (n >= 1 && n <= tabs.count ? tabs[n - 1] : nil),
              target !== controller.window else { return }
        bringForward(target)
    }

    /// Bring a session's window forward: its tab in front, the window key. A tab that was
    /// minimized (⌘M, or a double-click on the title bar) comes back first. Selected while
    /// still minimized, it took the whole window down to the Dock, and no session showed.
    static func bringForward(_ w: NSWindow) {
        if w.isMiniaturized { w.deminiaturize(nil) }
        // A session that sits in a window of its own (minimized on its own, say) joins the
        // Switchboard window, so it shows where the others are.
        let others = allControllers().compactMap { $0 as? TerminalController }.compactMap(\.window).filter { $0 !== w }
        if let tc = w.windowController as? TerminalController, !tc.sessionsSpare,
           (w.tabGroup?.windows.count ?? 1) <= 1,
           let main = others.max(by: { ($0.tabGroup?.windows.count ?? 1) < ($1.tabGroup?.windows.count ?? 1) }),
           let group = main.tabGroup, group.windows.count > 1, !group.windows.contains(w) {
            SessionSwitchLog.line("A session was in a window of its own\(w.isMiniaturized ? " (minimized)" : ""): it joins the Switchboard window")
            _ = (group.windows.last ?? main).addTabbedWindowSafely(w, ordered: .above)
        }
        w.tabGroup?.selectedWindow = w
        w.makeKeyAndOrderFront(nil)
        if NSApp.isActive, !w.isVisible { w.orderFrontRegardless() }
        // A tab that went to the Dock while it was in front can come back as the tab in
        // front, yet stay off the screen. Look again once AppKit has settled. Only while
        // Switchboard is the app in front: it never covers another app.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard NSApp.isActive, w.tabGroup.map({ $0.selectedWindow === w }) ?? true, !w.isVisible else { return }
            SessionSwitchLog.line("The tab in front was not on the screen (it had been minimized): shown again")
            w.deminiaturize(nil)
            w.orderFrontRegardless()
            w.makeKeyAndOrderFront(nil)
        }
    }

    /// Run a close without registering Undo (the terminals end now).
    static func withoutUndo(_ controller: BaseTerminalController, _ body: () -> Void) {
        var managers: [UndoManager] = []
        for c in [controller] + allControllers() {
            if let u = c.undoManager, !managers.contains(where: { $0 === u }) { managers.append(u) }
        }
        managers.forEach { $0.disableUndoRegistration() }
        body()
        managers.forEach { $0.enableUndoRegistration() }
    }

    /// The tabs of one session, in tab order.
    static func windows(ofWorkspace id: String) -> [NSWindow] {
        let all = allControllers().compactMap { $0 as? TerminalController }.filter { $0.sessionsWorkspace == id }.compactMap { $0.window }
        guard let order = all.first?.tabGroup?.windows else { return all }
        return order.filter { w in all.contains { $0 === w } } + all.filter { w in !order.contains { $0 === w } }
    }

    /// The Switchboard window: the tab group that holds the sessions (the biggest one,
    /// if something opened a second window), as its tab in front. Only that tab has the
    /// frame you see: a tab in the background keeps the frame it had when it was last in
    /// front, so a spare sized like it was too small, and a frame taken from it was old.
    /// A window picture with the Phone touch mark at a window point (for checks).
    static func drawTouchMark(on png: Data, at p: NSPoint, window w: NSWindow) -> Data? {
        guard let rep = NSBitmapImageRep(data: png),
              let markData = Data(base64Encoded: TouchMode.cursorURL.replacingOccurrences(of: "data:image/png;base64,", with: "")),
              let markImage = NSImage(data: markData) else { return nil }
        let scale = CGFloat(rep.pixelsWide) / w.frame.width
        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        out.size = NSSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        rep.draw(in: NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
        let side = 24 * scale
        markImage.draw(in: NSRect(x: p.x * scale - side / 2, y: p.y * scale - side / 2, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        return out.representation(using: .png, properties: [:])
    }

    static func mainWindow() -> NSWindow? {
        let all = allControllers().filter { $0 is TerminalController }.compactMap { $0.window }
        // Visible windows first; while the app starts hidden (a restart in the background),
        // any terminal window, so new sessions still join one window.
        let shown = all.filter { $0.isVisible || $0.isMiniaturized }
        let biggest = (shown.isEmpty ? all : shown).max { ($0.tabGroup?.windows.count ?? 1) < ($1.tabGroup?.windows.count ?? 1) }
        return biggest.map { $0.tabGroup?.selectedWindow ?? $0 }
    }

    /// Show a session: the tab of it you used last (a shell tab, say), else its own terminal.
    static func focus(_ view: Ghostty.SurfaceView) {
        guard let controller = BaseTerminalController.controller(owning: view) else { return }
        if let tc = controller as? TerminalController, let n = lastActive[tc.sessionsWorkspace],
           let last = NSApp.window(withWindowNumber: n), last !== controller.window,
           (last.windowController as? TerminalController)?.sessionsWorkspace == tc.sessionsWorkspace {
            bringForward(last)
            // The window may already be key (you clicked the sidebar in it): give the keyboard
            // back to its terminal, not the sidebar.
            if let lc = last.windowController as? BaseTerminalController, let sv = lc.focusedSurface { lc.focusSurface(sv) }
            return
        }
        if let window = controller.window { bringForward(window) }
        controller.focusSurface(view)
    }

    /// Put every terminal window into the main window, each as its own session (a
    /// window from before the one-window model, or one something else opened).
    static func mergeAll() -> Int {
        guard let main = mainWindow(), let mainGroup = main.tabGroup else { return 0 }
        var moved = 0
        for controller in allControllers().compactMap({ $0 as? TerminalController }) {
            guard let window = controller.window, window.isVisible, window.tabGroup !== mainGroup else { continue }
            for w in window.tabGroup?.windows ?? [window] {
                guard let last = mainGroup.windows.last, last.addTabbedWindowSafely(w, ordered: .above) else { continue }
                moved += 1
            }
        }
        return moved
    }

    /// For checks: the window of a terminal (minimized, shown, its tab group).
    private func windowInfo(_ id: String) -> [String: Any] {
        guard let w = surface(id)?.window else { return [:] }
        let group: [NSWindow] = w.tabGroup?.windows ?? []
        var info: [String: Any] = ["minimized": w.isMiniaturized, "visible": w.isVisible, "number": w.windowNumber]
        info["tabs"] = group.count
        info["in_group"] = group.contains(w)
        info["group_selected"] = w.tabGroup?.selectedWindow?.windowNumber ?? 0
        return info
    }

    private func terminals() -> [[String: Any]] {
        SessionsAPI.terminalList().map { t in
            ["id": t.id, "tab": t.tab, "ws": t.ws, "tab_title": t.tabTitle, "title": t.title,
             "program_title": t.programTitle, "tty": t.tty, "pid": t.pid, "cwd": t.cwd,
             "focused": t.focused, "selected": t.selected, "surfaces_in_tab": t.surfacesInTab,
             "first_responder": surface(t.id).map { $0.window?.firstResponder === $0 } ?? false,
             "win": windowInfo(t.id),
             "grid": surface(t.id).flatMap(SessionsAPI.gridSize).map { [$0.cols, $0.rows] } ?? []]
        }
    }

    /// One terminal of the app, as the session tracker sees it.
    struct Terminal {
        let id: String
        /// The tab (window) it is in. Stable while the tab lives.
        let tab: String
        /// The session it belongs to (its tabs share this id).
        let ws: String
        let tabTitle: String
        let title: String
        /// What the program in the terminal set (Claude's own title), even under a fixed title.
        let programTitle: String
        let tty: String
        let pid: Int
        let cwd: String
        let focused: Bool
        let selected: Bool
        let surfacesInTab: Int
        /// Its width in characters (0 when unknown).
        let cols: Int
    }

    static func terminalList() -> [Terminal] {
        let key = NSApp.keyWindow
        var out: [Terminal] = []
        for controller in allControllers() {
            let tab = ScriptTab.stableID(controller: controller)
            let ws = (controller as? TerminalController)?.sessionsWorkspace ?? ""
            let tabTitle = controller.window?.title ?? ""
            let leaves = controller.surfaceTree.root?.leaves() ?? []
            for view in leaves {
                out.append(Terminal(
                    id: view.id.uuidString, tab: tab, ws: ws, tabTitle: tabTitle,
                    title: view.titleOverride ?? view.title, programTitle: view.title,
                    tty: view.surfaceModel?.ttyName ?? "", pid: view.surfaceModel?.foregroundPID ?? 0,
                    cwd: view.pwd ?? "",
                    focused: controller.window === key && controller.focusedSurface === view,
                    selected: controller.window.map { $0.tabGroup?.selectedWindow ?? $0 } === controller.window,
                    surfacesInTab: leaves.count, cols: gridSize(view)?.cols ?? 0))
            }
        }
        return out
    }

    static func surface(id: String?) -> Ghostty.SurfaceView? {
        guard let id else { return nil }
        return allSurfaces().first(where: { $0.id.uuidString == id })
    }

    /// For checks: where the tool pages' holders are in a window ([left x, width] each, left to right).
    static func toolHolders(_ w: NSWindow?) -> [[Double]] {
        var out: [[Double]] = []
        func walk(_ v: NSView) {
            if v is ToolWebHolder, !v.isHiddenOrHasHiddenAncestor {
                let f = v.convert(v.bounds, to: nil)
                out.append([Double(f.minX), Double(f.width)])
                return
            }
            for s in v.subviews { walk(s) }
        }
        if let root = w?.contentView?.superview ?? w?.contentView { walk(root) }
        return out.sorted { $0[0] < $1[0] }
    }

    /// The screen text of a terminal (with scrollback), the last `lines` lines.
    static func screenText(_ id: String, lines: Int = 120) -> String? {
        guard let view = surface(id: id) else { return nil }
        return lines > 0 ? tailText(of: view, lines: lines) : view.cachedScreenContents.get()
    }

    /// The last `lines` lines of a terminal, scrollback included. It reads only the last rows,
    /// not the whole scrollback (a long session has tens of thousands of rows: copying them all
    /// to keep 120 cost megabytes and milliseconds each time). Soft-wrapped rows join into one
    /// line, so it reads 4 rows per line, and more if long lines leave it short.
    static func tailText(of view: Ghostty.SurfaceView, lines: Int) -> String {
        guard let s = view.surface, lines > 0 else { return "" }
        var rows = max(lines * 4, 64)
        var parts: [Substring] = []
        // A second, larger read only when very long lines left the first one short (or the
        // session is shorter than asked; reading past its top costs nothing).
        for _ in 0..<2 {
            var text = ghostty_text_s()
            guard ghostty_surface_read_text_tail(s, UInt32(rows), &text) else { break }
            let all = String(cString: text.text)
            ghostty_surface_free_text(s, &text)
            parts = all.split(separator: "\n", omittingEmptySubsequences: false)
            if parts.count >= lines { break }
            rows *= 8
        }
        return parts.suffix(lines).joined(separator: "\n")
    }

    /// The active area of a terminal (its last screenful, whatever is scrolled into view).
    /// Cheap: it does not copy the scrollback.
    static func activeText(_ id: String) -> String? {
        surface(id: id).flatMap(activeText(of:))
    }

    static func activeText(of view: Ghostty.SurfaceView) -> String? {
        guard let s = view.surface else { return nil }
        var text = ghostty_text_s()
        let sel = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false)
        guard ghostty_surface_read_text(s, sel, &text) else { return nil }
        defer { ghostty_surface_free_text(s, &text) }
        return String(cString: text.text)
    }

    private static let cupRE = try! NSRegularExpression(pattern: "\u{1b}\\[(\\d+);(\\d+)H")

    /// Where the cursor is in the active area (row and column, from 0). The terminal's saved
    /// state ends with the cursor position (CUP, the last one in it), then modes.
    static func cursor(of view: Ghostty.SurfaceView) -> (row: Int, col: Int)? {
        guard let s = view.surface else { return nil }
        let state = ghostty_surface_dump_vt(s)
        defer { ghostty_string_free(state) }
        guard let p = state.ptr, state.len > 0 else { return nil }
        let n = Int(state.len), from = max(0, n - 65_536)
        let tail = String(decoding: UnsafeRawBufferPointer(start: UnsafeRawPointer(p + from), count: n - from), as: UTF8.self)
        guard let m = cupRE.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
              let r = Range(m.range(at: 1), in: tail), let c = Range(m.range(at: 2), in: tail),
              let row = Int(tail[r]), let col = Int(tail[c]), row >= 1, col >= 1 else { return nil }
        return (row - 1, col - 1)
    }

    /// One row of the active area, as text.
    static func rowText(of view: Ghostty.SurfaceView, _ row: Int) -> String? {
        guard let s = view.surface, row >= 0 else { return nil }
        let cols = Int(ghostty_surface_size(s).columns)
        guard cols > 0 else { return nil }
        var text = ghostty_text_s()
        let sel = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: UInt32(row)),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_EXACT, x: UInt32(cols - 1), y: UInt32(row)),
            rectangle: false)
        guard ghostty_surface_read_text(s, sel, &text) else { return nil }
        defer { ghostty_surface_free_text(s, &text) }
        return String(cString: text.text)
    }

    /// Type text into a terminal, then Enter if asked.
    static func sendInput(_ id: String, text: String, enter: Bool) -> Bool {
        guard let view = surface(id: id), let model = view.surfaceModel else { return false }
        if !text.isEmpty { model.sendText(text) }
        if enter {
            let delay = text.isEmpty ? 0 : 0.25
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                model.sendKeyEvent(Ghostty.Input.KeyEvent(synthesizing: .enter, action: .press, mods: [], translationMods: []))
                model.sendKeyEvent(Ghostty.Input.KeyEvent(synthesizing: .enter, action: .release, mods: [], translationMods: []))
            }
        }
        return true
    }

    /// Put the keyboard in this terminal: its own tab in front (not the tab of its session
    /// you used last), and it keeps the keyboard while the tab settles (see keepKeyboard).
    static func focusTerminal(_ id: String) {
        guard let view = surface(id: id), let controller = BaseTerminalController.controller(owning: view) else { return }
        if let window = controller.window { bringForward(window) }
        controller.focusSurface(view)
        view.window?.makeFirstResponder(view)
        keepKeyboard(id)
    }

    private static var lastClick = Date.distantPast
    private static var clickMonitor: Any?

    /// For a moment after Switchboard opens or selects a terminal, the keyboard stays in it.
    /// The sidebar and panel pages move into the window in front, and the page you clicked
    /// (+ in the panel, a row, a menu) can take the keyboard back while the new tab settles;
    /// a window that was key already does not hand it on by itself. Only from those pages, or
    /// from nothing: a click of yours after it opened, another tab, or the new-session form
    /// ends it.
    static func keepKeyboard(_ id: String, for seconds: Double = 1.2) {
        if clickMonitor == nil {
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
                lastClick = Date()
                return event
            }
        }
        let start = Date()
        func again() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { check() } } }
        func check() {
            guard Date().timeIntervalSince(start) < seconds, lastClick < start, let v = surface(id: id) else { return }
            // A new tab's terminal joins its window a moment later (SwiftUI lays the tab out first):
            // wait for it. Before, the check ended here at once, and after ⌘T nothing had the keyboard
            // until Ghostty focused the terminal by itself (2026-12-12).
            guard let w = v.window else { return again() }
            guard (w.tabGroup?.selectedWindow ?? w) === w else { return }
            if w.firstResponder !== v, !SessionsWebView.newFormOpen {
                let r = w.firstResponder
                let pages: [NSView] = [SessionsWeb.shared.webView, SessionsWeb.banner.webView]
                let ours = r == nil || r === w || pages.contains { p in (r as? NSView).map { $0 === p || $0.isDescendant(of: p) } == true }
                guard ours else { return }     // a field or a terminal you chose: leave it there
                w.makeFirstResponder(v)
            }
            again()
        }
        check()
    }

    /// A spare (SBSpares, Claude already at its prompt) becomes a new session: the last
    /// tab of the one window, in front. Like `openTab`, without the wait for Claude.
    static func adoptSpare(_ controller: TerminalController) -> (id: String, tab: String, ws: String)? {
        guard let window = controller.window, let view = controller.surfaceTree.root?.leaves().first,
              let host = mainWindow() else { return nil }
        // The window keeps the place and size you gave it: the spare joins with that frame.
        let frame = host.frame
        if window.frame != frame { window.setFrame(frame, display: false) }
        let last = host.tabGroup?.windows.last ?? host
        guard last.addTabbedWindowSafely(window, ordered: .above) else { return nil }
        controller.sessionsWorkspace = UUID().uuidString
        SessionSwitchLog.because("a new session")
        last.tabGroup?.selectedWindow = window
        controller.showWindowSafely(nil)
        if window.frame != frame { window.setFrame(frame, display: true) }
        controller.focusSurface(view)
        TerminalController.closeEmptyWindows()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { controller.relabelTabs() }
        return (view.id.uuidString, ScriptTab.stableID(controller: controller), controller.sessionsWorkspace)
    }

    /// What a terminal last drew, as PNG: the renderer puts each frame in an IOSurface as
    /// its layer's contents.
    static func drawnPicture(_ view: Ghostty.SurfaceView) -> Data? {
        var stack = [view.layer].compactMap { $0 }
        while let l = stack.popLast() {
            if let c = l.contents, CFGetTypeID(c as CFTypeRef) == IOSurfaceGetTypeID() {
                let ci = CIImage(ioSurface: c as! IOSurfaceRef)
                guard let cg = CIContext().createCGImage(ci, from: ci.extent) else { return nil }
                return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
            }
            stack += l.sublayers ?? []
        }
        return nil
    }

    /// Columns and rows of a terminal.
    /// For checks: what has the keyboard in a window ("find field", "page", "terminal", or the view's type).
    static var keyTrace: [String] = []

    /// For checks: who has the keyboard, in words.
    static func responderName(_ r: NSResponder?) -> String {
        guard let r else { return "nothing" }
        if let v = r as? Ghostty.SurfaceView { return "terminal " + v.id.uuidString.prefix(8) }
        if let v = r as? NSView {
            if v === SessionsWeb.shared.webView || v.isDescendant(of: SessionsWeb.shared.webView) { return "sidebar page" }
            if v === SessionsWeb.banner.webView || v.isDescendant(of: SessionsWeb.banner.webView) { return "panel page" }
            if v is DocWebView || v.enclosingDocWebView != nil || SessionsDocPanes.shared.allPages.contains(where: { $0.hasPage(v) }) { return "doc page" }
        }
        if r is NSWindow { return "the window" }
        return String(describing: type(of: r))
    }

    static func keyboardOwner(_ w: NSWindow?) -> String {
        guard let r = w?.firstResponder else { return "nothing" }
        if let editor = r as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSTextField {
            return field.placeholderString == "Find on this page" ? "find field" : "field \(field.placeholderString ?? "")"
        }
        if let v = r as? NSView, v is DocWebView || v.enclosingDocWebView != nil || SessionsDocPanes.shared.allPages.contains(where: { $0.hasPage(v) }) { return "page" }
        if r is Ghostty.SurfaceView { return "terminal" }
        return String(describing: type(of: r))
    }

    /// For checks: the selected range in the text that has the keyboard.
    static func selection(_ w: NSWindow?) -> [Int] {
        guard let t = w?.firstResponder as? NSTextView else { return [] }
        let r = t.selectedRange()
        return [r.location, r.length]
    }

    static func gridSize(_ view: Ghostty.SurfaceView) -> (cols: Int, rows: Int)? {
        guard let s = view.surface else { return nil }
        let size = ghostty_surface_size(s)
        return (Int(size.columns), Int(size.rows))
    }

    /// Close one terminal, without asking and without Undo (the process ends now
    /// instead of living on for the Undo timeout).
    static func closeTerminal(_ id: String) -> Bool {
        guard let view = surface(id: id), let controller = BaseTerminalController.controller(owning: view) else { return false }
        withoutUndo(controller) { controller.closeSurface(view, withConfirmation: false) }
        return true
    }

    /// Close every tab of the session this terminal belongs to, without asking.
    /// The other sessions in the window stay.
    static func closeSession(_ id: String) -> Bool {
        guard let view = surface(id: id),
              let controller = BaseTerminalController.controller(owning: view) as? TerminalController else { return false }
        withoutUndo(controller) {
            for window in windows(ofWorkspace: controller.sessionsWorkspace) {
                (window.windowController as? TerminalController)?.closeTabImmediately(registerRedo: false)
            }
        }
        return true
    }

    /// Open a terminal: a new session (a new tab at the end of the one window), or with
    /// `tabOf` (a terminal id) a new tab of that terminal's session.
    /// A terminal whose program already runs: its pty handed over by the app that ran
    /// before an update.
    struct AdoptPTY {
        let fd: Int32
        let pid: Int32
        let replay: Data?

        var config: Ghostty.SurfaceConfiguration {
            var c = Ghostty.SurfaceConfiguration()
            c.ptyFD = fd
            c.ptyPID = pid
            c.ptyReplay = replay
            return c
        }
    }

    static func openTab(cwd: String?, input: String?, env: [String: String], focus: Bool,
                        split: Bool = false, tabOf: String? = nil, title: String? = nil,
                        adopt: AdoptPTY? = nil, ws: String? = nil) -> (id: String, tab: String, ws: String)? {
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return nil }
        var config = adopt?.config ?? Ghostty.SurfaceConfiguration()
        if let cwd, !cwd.isEmpty { config.workingDirectory = cwd }
        if let input, !input.isEmpty { config.initialInput = input }
        config.environmentVariables = env
        // One window holds every session, like cmux: a new session is a new tab at the
        // end of it (the macOS tab bar is hidden; the sidebar and the panel show them).
        let parent = surface(id: tabOf).flatMap { BaseTerminalController.controller(owning: $0)?.window }
        let host = parent ?? mainWindow()
        SessionSwitchLog.did(parent == nil ? "a new session tab" : "a new tab in a session")
        let controller: TerminalController
        if let host, let tab = TerminalController.newTab(appDelegate.ghostty, from: parent ?? host.tabGroup?.windows.last ?? host,
                                                          withBaseConfig: config, select: focus) {
            controller = tab
        } else {
            controller = TerminalController.newWindow(appDelegate.ghostty, withBaseConfig: config)
        }
        // newTab gave it the session of its parent; a new session gets its own id
        // (or keeps the one it had, after an update).
        if let ws, !ws.isEmpty { controller.sessionsWorkspace = ws } else if parent == nil { controller.sessionsWorkspace = UUID().uuidString }
        guard let view = controller.surfaceTree.root?.leaves().first else { return nil }
        if let title, !title.isEmpty { view.titleOverride = title }
        if split {
            var shell = Ghostty.SurfaceConfiguration()
            shell.workingDirectory = config.workingDirectory
            _ = controller.newSplit(at: view, direction: .right, baseConfig: shell)
            controller.focusSurface(view)
        }
        return (view.id.uuidString, ScriptTab.stableID(controller: controller), controller.sessionsWorkspace)
    }

    /// A split next to a terminal, taking over a handed-over pty.
    static func adoptSplit(nextTo id: String, adopt: AdoptPTY) -> String? {
        guard let view = surface(id: id), let controller = BaseTerminalController.controller(owning: view),
              let made = controller.newSplit(at: view, direction: .right, baseConfig: adopt.config) else { return nil }
        return made.id.uuidString
    }
}


extension SessionsAPI {
    /// For /sb/dropcheck: the first terminal in a window.
    static func firstSurface(in v: NSView?) -> Ghostty.SurfaceView? {
        guard let v else { return nil }
        if let s = v as? Ghostty.SurfaceView { return s }
        for c in v.subviews { if let s = firstSurface(in: c) { return s } }
        return nil
    }
}

/// For /sb/dropcheck: a drag as AppKit hands it to the view under the pointer.
final class SBFakeDrag: NSObject, NSDraggingInfo {
    let window: NSWindow
    let location: NSPoint
    let pasteboard: NSPasteboard
    init(window: NSWindow, location: NSPoint, pasteboard: NSPasteboard) {
        self.window = window; self.location = location; self.pasteboard = pasteboard
    }
    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .link, .generic, .move, .delete] }
    var draggingLocation: NSPoint { location }
    var draggedImageLocation: NSPoint { location }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { pasteboard }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 4242 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
