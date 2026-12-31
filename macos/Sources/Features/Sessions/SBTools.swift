import AppKit
import Combine
import SwiftUI
import WebKit

/// Switchboard's own pages in the pane on the right (instead of a Doc while one is open):
///
/// - The Board (⌘⇧B): every session is a card in a column you name and order yourself (Now,
///   Waiting, Later…), so a session that waits for a deploy is parked, not forgotten.
/// - The Map (⌘⇧I): every running session, here and on the other machines, as a little building
///   on an island, one district per machine. Drag one to move it; it stays there (map.json).
/// - In this session (⌘I): the review list of the session in front, as the session wrote it
///   (`switchboard review add`): what to look at, check or answer (SBReviewList, SBReviewPane).
///
/// - Changes (a click on the files chip in the panel): what the session changed, file by file,
///   as on GitHub: a file tree, the diff of each file, search.
/// - File (a click on a file link in a terminal, SBTermLinks): one file, read-only, at its line.
///
/// Each is one page (Pages/switchboard-board.html, switchboard-session.html) that moves into
/// the window in front, like the sidebar. The same key again closes it.
@MainActor
final class SBToolPage: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    enum Kind: String { case board, session, diff, file, map, display }
    let kind: Kind
    let webView: WKWebView
    private var loaded = false

    init(_ kind: Kind) {
        self.kind = kind
        let config = WKWebViewConfiguration()
        // In this session shows the review list of the session in front, with its screenshots.
        if kind == .session { SBReviewShots.register(config) }
        let web = kind == .session ? SBReviewWebView(frame: .zero, configuration: config) : WKWebView(frame: .zero, configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        webView = web
        super.init()
        config.userContentController.add(WeakHandler(self), name: "sessions")
        web.navigationDelegate = self
        if let url = Bundle.main.url(forResource: "switchboard-\(kind.rawValue)", withExtension: "html") {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    var title: String {
        switch kind {
        case .board: return "Board"
        case .map: return "Map"
        case .diff: return "Changes"
        case .file: return "File"
        case .display: return "Display"
        case .session: return "In this session"
        }
    }

    /// The key that closes the page, for its header.
    var closeKey: String { kind == .board ? "⌘⇧B" : kind == .map ? "⌘⇧I" : kind == .diff || kind == .file || kind == .display ? "esc" : "⌘I" }

    /// The Board and the Map take the whole window (the sessions stay underneath).
    var coversWindow: Bool { kind == .board || kind == .map }

    /// File: the file it shows (sent to the page when it is ready). A newer link wins over an
    /// older one that is still being read.
    private(set) var file: [String: Any]?
    private var fileGen = 0

    func nextFile() -> Int { fileGen += 1; return fileGen }

    func setFile(_ f: [String: Any], gen: Int) {
        guard gen == fileGen else { return }
        file = f
        sendFile()
    }

    private func sendFile() {
        guard loaded, let f = file, let d = try? JSONSerialization.data(withJSONObject: f) else { return }
        webView.callPage("SB", "setFile", json: [String(decoding: d, as: UTF8.self)])
    }

    /// Changes: the session it shows, and its changes once read (sent to the page when it is ready).
    var changesKey: String?
    private var changes: [String: Any]?
    private var changesGen = 0

    /// Read the changes of the session again and show them.
    func loadChanges() {
        guard let k = changesKey else { return }
        changesGen += 1
        let gen = changesGen
        changes = nil
        sendChanges(["k": k, "loading": true, "name": Switchboard.shared.entry(k)?.name ?? "Session"])
        Task {
            let r = await Switchboard.shared.changes(k)
            guard gen == self.changesGen else { return }   // another session's, asked for since
            self.changes = r
            self.sendChanges(r)
        }
    }

    private func sendChanges(_ r: [String: Any]) {
        guard loaded, let d = try? JSONSerialization.data(withJSONObject: r) else { return }
        webView.callPage("SB", "setChanges", json: [String(decoding: d, as: UTF8.self)])
    }

    /// Display: the session it shows, updated live via SBState merge patches.
    var displayKey: String?
    private var pendingDisplayPatch: [String: Any]?

    func sendDisplay(state: [String: Any]? = nil, patch: [String: Any]? = nil) {
        guard let k = displayKey else { return }
        guard loaded else {
            pendingDisplayPatch = patch
            return
        }
        let st = state ?? SBState.shared.read(k)
        let p = patch ?? pendingDisplayPatch ?? [:]
        pendingDisplayPatch = nil
        guard let kd = try? JSONSerialization.data(withJSONObject: [k]),
              let sd = try? JSONSerialization.data(withJSONObject: st),
              let pd = try? JSONSerialization.data(withJSONObject: p) else { return }
        let kJSON = String(decoding: kd, as: UTF8.self)
        let sJSON = String(decoding: sd, as: UTF8.self)
        let pJSON = String(decoding: pd, as: UTF8.self)
        webView.evaluateJavaScript("window.SB && SB.setDisplay((\(kJSON))[0], \(sJSON), \(pJSON))")
    }

    /// The sessions, the board and the session in front, for the page.
    func push() {
        guard loaded, let json = Switchboard.shared.currentJSON() else { return }
        var extra: [String: Any] = ["board": SBBoard.shared.json, "boardRev": SBBoard.shared.rev, "front": SessionsStore.shared.focusedSurfaceID ?? ""]
        extra["now"] = Int(Date().timeIntervalSince1970)
        if kind == .map {
            extra["map"] = SBMap.shared.json
            extra["mapRev"] = SBMap.shared.rev
        }
        guard let e = try? JSONSerialization.data(withJSONObject: extra) else { return }
        webView.callPage("SB", "setData", json: [json, String(decoding: e, as: UTF8.self)])
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        let store = SessionsStore.shared
        switch type {
        case "ready":
            loaded = true
            push()
            if kind == .diff { if let changes { sendChanges(changes) } else { loadChanges() } }
            if kind == .file { sendFile() }
            if kind == .display { sendDisplay() }
        case "displayClient":
            // Silent client-owned state patch from the Display pane: starts no turn.
            if let k = body["k"] as? String, !k.isEmpty, let patch = body["patch"] as? [String: Any] {
                SBState.shared.patch(k, ["client": patch])
            }
        case "displayPrompt":
            // Explicit user-gesture prompt (or image tap x,y) from the Display pane.
            if let k = body["k"] as? String, !k.isEmpty, let text = body["text"] as? String, !text.isEmpty {
                SessionSwitchLog.because("display pane: prompt")
                store.send(["op": "send", "k": k, "text": text, "focus": false])
            }
        case "refresh":
            if kind == .diff { loadChanges() }
        case "editor":
            // Open the work tree (or one file in it) in your editor: Zed unless you set another
            // (defaults write <Switchboard> sessions.editorApp "Visual Studio Code").
            guard let top = body["top"] as? String, !top.isEmpty else { return }
            let file = (body["file"] as? String).map { top + "/" + $0 } ?? top
            let app = UserDefaults.standard.string(forKey: "sessions.editorApp") ?? "Zed"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-a", app, top] + (file == top ? [] : [file])
            try? p.run()
        case "open":
            // Go to that session. The Board and the Map cover the window, so they step aside.
            if coversWindow, SessionsDocPanes.shared.tool == kind.rawValue { SessionsDocPanes.shared.tool = nil }
            if let k = body["k"] as? String { store.open(key: k, via: "the \(title.lowercased())") }
        case "peerOpen":
            // The Map: a session of another machine. Its conversation shows in place of the
            // terminal, as a click on its row in the sidebar does.
            guard let k = body["k"] as? String, SBPeers.isPeer(k) else { return }
            if coversWindow, SessionsDocPanes.shared.tool == kind.rawValue { SessionsDocPanes.shared.tool = nil }
            SessionSwitchLog.because("the \(title.lowercased()): open a session of another machine")
            SBPeers.shared.open(k)
        case "map":
            // The Map: where each session stands (the page sends all of it after a drag or a new spot).
            if let state = body["map"] as? [String: Any] { SBMap.shared.save(state) }
        case "board":
            if let state = body["board"] as? [String: Any] {
                SBBoard.shared.save(state)
                SessionsDocPanes.shared.pushTools(except: self)
            }
        case "op":
            guard let o = body["o"] as? [String: Any], let op = o["op"] as? String, ["send", "draft", "new", "done", "close", "pin_off", "ack"].contains(op) else { return }
            if let k = o["k"] as? String, let action = ["done": "Archive", "close": "Close", "pin_off": "Turn off"][op], !store.confirmClose(k, action: action) { return }
            SessionSwitchLog.because("the \(title.lowercased()): \(op)")
            // Ask about it: the keys go to the terminal, not to this page.
            if op == "draft" { store.pageHasYou = false }
            store.send(o)
        case "link":
            // A web page opens in the session's browser, so the tool page makes room for it. In
            // this session (⌘I) stays: it shows next to the browser.
            guard let s = body["url"] as? String, let url = URL(string: s) else { return }
            if SessionsDocPanes.belongsInBrowser(url), kind != .session { SessionsDocPanes.shared.tool = nil }
            SessionsLinkOpener.open(url)
        case "close":
            SessionsDocPanes.shared.tool = nil
        case "topic":
            // In this session: Calvin's state for a topic (right-click, drag), or a topic's turns
            // (a click on its card).
            guard let k = body["k"] as? String, let id = body["i"] as? String else { return }
            let sb = Switchboard.shared
            if body["op"] as? String == "set" {
                sb.setTopicState(k, id, body["s"] as? String)
            } else if body["op"] as? String == "show" {
                // Show in conversation: the session's conversation view, at that message.
                let u = body["u"] as? String ?? ""
                let at = (body["at"] as? NSNumber)?.intValue ?? 0
                SBConvView.shared.show(k, at: "\(u)@\(at)")
            } else if body["op"] as? String == "turns" {
                Task {
                    let r = await sb.topicTurns(k, id)
                    guard let d = try? JSONSerialization.data(withJSONObject: r) else { return }
                    _ = try? await self.webView.evaluateJavaScript("window.SB && SB.setTurns(\(String(decoding: d, as: UTF8.self)))")
                }
            }
        case "review":
            // In this session: the review list of the session in front (SBReviewPane).
            SBReviewPane.handle(body, web: webView)
        default:
            break
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        // The page itself loads from the app; any link goes through "link" above.
        if action.navigationType == .linkActivated, let url = action.request.url {
            decisionHandler(.cancel)
            if url.scheme == "http" || url.scheme == "https" { SessionsLinkOpener.open(url) }
            return
        }
        decisionHandler(.allow)
    }

    /// WKUserContentController keeps its handler: a weak one, so nothing stays alive by it.
    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: SBToolPage?
        init(_ t: SBToolPage) { target = t }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            MainActor.assumeIsolated { target?.userContentController(c, didReceive: m) }
        }
    }
}

/// The Board's columns and cards (board.json in Switchboard's data folder). The page edits it
/// and sends the whole of it back; Switchboard keeps it and gives it to every page.
@MainActor
final class SBBoard {
    static let shared = SBBoard()
    static var path: String { SBPaths.data + "/board.json" }
    private(set) var json: [String: Any] { didSet { ready() } }
    /// Goes up with each save. A page drops a board older than its own last change.
    private(set) var rev = 0
    /// Goes up with every change of `json` (rows made from the Board are made again).
    private(set) var version = 0

    static let start: [String: Any] = [
        "cols": [
            ["id": "now", "name": "Now", "color": "blue"],
            ["id": "waiting", "name": "Waiting", "color": "yellow"],
            ["id": "later", "name": "Later", "color": "violet"],
        ],
        "cards": [String: Any](),
        "collapsed": [String](),
    ]

    private init() {
        if let d = FileManager.default.contents(atPath: Self.path),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], j["cols"] is [Any] {
            json = j
        } else {
            json = Self.start
        }
        ready()
    }

    /// The cards and columns as Swift values, made once each time `json` changes. The sidebar
    /// asks for a session's card three times for each of its rows at every scan; converting
    /// board.json for each ask was a third of the main thread (2026-12-30).
    private var cards: [String: [String: Any]] = [:]
    private var rawCols: [[String: Any]] = []
    /// The columns a card can go to, in the Board's order: [id, name, color].
    private(set) var columns: [[String: String]] = []
    private var columnIDs = Set<String>()
    private var columnByID: [String: [String: String]] = [:]
    private var prioColumnName: [String: String] = [:]

    private func ready() {
        version &+= 1
        cards = (json["cards"] as? [String: [String: Any]]) ?? [:]
        rawCols = (json["cols"] as? [[String: Any]]) ?? []
        columns = rawCols.compactMap { c in
            guard let id = c["id"] as? String, id != Self.pinned else { return nil }
            return ["id": id, "name": c["name"] as? String ?? "Column", "color": c["color"] as? String ?? "gray"]
        }
        columnIDs = Set(columns.compactMap { $0["id"] })
        columnByID = Dictionary(columns.compactMap { c in c["id"].map { ($0, c) } }, uniquingKeysWith: { a, _ in a })
        var prio: [String: String] = [:]
        var seen = Set<String>()
        for c in rawCols {
            guard let id = c["id"] as? String, seen.insert(id).inserted else { continue }
            if c["prio"] as? Bool == true { prio[id] = c["name"] as? String ?? "Column" }
        }
        prioColumnName = prio
    }

    /// Only what a board has: columns (id, name, color), cards by session key, folded columns.
    func save(_ state: [String: Any]) {
        rev += 1
        guard let cols = state["cols"] as? [[String: Any]], !cols.isEmpty else { return }
        let clean: [[String: Any]] = cols.prefix(12).compactMap { c in
            guard let id = c["id"] as? String, !id.isEmpty else { return nil }
            var col: [String: Any] = ["id": String(id.prefix(40)), "name": String((c["name"] as? String ?? "Column").prefix(40)),
                                      "color": String((c["color"] as? String ?? "blue").prefix(20))]
            if c["prio"] as? Bool == true { col["prio"] = true }
            return col
        }
        let ids = Set(clean.compactMap { $0["id"] as? String })
        var cards: [String: Any] = [:]
        for (k, v) in (state["cards"] as? [String: Any]) ?? [:] {
            guard var c = v as? [String: Any], let col = c["col"] as? String, ids.contains(col) else { continue }
            c["note"] = String((c["note"] as? String ?? "").prefix(2000))
            c["linear"] = String((c["linear"] as? String ?? "").prefix(300))
            c["waits"] = ((c["waits"] as? [String]) ?? []).prefix(8).map { String($0.prefix(120)) }
            c["pos"] = (c["pos"] as? NSNumber)?.doubleValue ?? 0
            cards[String(k.prefix(120))] = c
        }
        let prioBefore = rawCols.filter { $0["prio"] as? Bool == true }.compactMap { $0["name"] as? String }
        json = ["cols": clean, "cards": cards, "collapsed": ((state["collapsed"] as? [String]) ?? []).filter { ids.contains($0) }]
        // board.log: when the priority columns change, so a mark that did not stay can be traced.
        let prioAfter = clean.filter { $0["prio"] as? Bool == true }.compactMap { $0["name"] as? String }
        if prioBefore != prioAfter {
            let line = "\(ISO8601DateFormatter().string(from: Date())) priority columns: \(prioBefore) → \(prioAfter)\n"
            SBFiles.queue.async {
                let path = SBPaths.data + "/board.log"
                if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
                else { FileManager.default.createFile(atPath: path, contents: Data(line.utf8)) }
            }
        }
        if let d = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) {
            SBFiles.queue.async { _ = SBFiles.writeAtomic(d, Self.path) }
        }
        // The panel above the terminal shows the column of its session.
        SessionsWeb.banner.pushBannerContext()
        // Priority sessions go first in the sidebar.
        Switchboard.shared.publish()
        // The phones: card notes are not in the sidebar's data, so publish() may see no change.
        SBRemote.shared.sessionsChanged()
    }

    // MARK: Priority
    // A session is a priority when you mark it, or when its column is a priority column.
    // Priority sessions come first in every list of the sidebar, in any sort order.

    /// You marked the session itself.
    func markedPriority(_ k: String) -> Bool { cards[k]?["prio"] as? Bool == true }

    /// The priority column the session is in, if any. `onBoard`: a session without a card
    /// is in the first column (a running session that is not a shell, as the Board shows it).
    func priorityColumn(_ k: String, onBoard: Bool) -> String? {
        let col: String?
        if let c = cards[k] {
            if c["hidden"] as? Bool == true { return nil }
            col = c["col"] as? String
        } else {
            col = onBoard ? columns.first?["id"] : nil
        }
        guard let col else { return nil }
        return prioColumnName[col]
    }

    func isPriority(_ k: String, onBoard: Bool) -> Bool {
        markedPriority(k) || priorityColumn(k, onBoard: onBoard) != nil
    }

    /// Mark or unmark the session itself. A session without a card gets one in the first column.
    func setPriority(_ k: String, _ on: Bool) {
        var state = json
        var all = (state["cards"] as? [String: Any]) ?? [:]
        var c = (all[k] as? [String: Any]) ?? ["col": columns.first?["id"] ?? "", "at": Int(Date().timeIntervalSince1970)]
        if on { c["prio"] = true } else { c.removeValue(forKey: "prio") }
        all[k] = c
        state["cards"] = all
        save(state)
        SessionsDocPanes.shared.pushTools()
    }

    /// The card's note (the Board's card editor), "" when it has none.
    func note(of k: String) -> String { cards[k]?["note"] as? String ?? "" }

    /// Set a card's note, as the Board's card editor does (the phone's Note…). A session without
    /// a card gets one in the first column.
    func setNote(_ k: String, _ note: String) {
        var state = json
        var all = (state["cards"] as? [String: Any]) ?? [:]
        var c = (all[k] as? [String: Any]) ?? ["col": columns.first?["id"] ?? "", "at": Int(Date().timeIntervalSince1970)]
        c["note"] = note
        all[k] = c
        state["cards"] = all
        save(state)
        SessionsDocPanes.shared.pushTools()
    }

    /// The columns for the phone: id, name, color, and whether it is a priority column.
    var phoneColumns: [[String: Any]] {
        rawCols.compactMap { c in
            guard let id = c["id"] as? String, id != Self.pinned else { return nil }
            return ["i": id, "n": c["name"] as? String ?? "Column", "c": c["color"] as? String ?? "gray", "prio": c["prio"] as? Bool == true]
        }
    }

    /// The Pinned column is the page's own (it shows the pins); a card cannot go there.
    static let pinned = "__pinned"

    /// For the panel: the columns, and each card's column ("" = taken off the Board). A running
    /// session without a card is in the first column, as on the Board.
    var summary: [String: Any] {
        let cols = columns, ids = Set(cols.compactMap { $0["id"] })
        var cards: [String: String] = [:]
        for (k, v) in (json["cards"] as? [String: Any]) ?? [:] {
            guard let c = v as? [String: Any] else { continue }
            if c["hidden"] as? Bool == true { cards[k] = ""; continue }
            if let col = c["col"] as? String, ids.contains(col) { cards[k] = col }
        }
        return ["cols": cols, "cards": cards]
    }

    /// The column the session is in on the Board ("" = not on the Board). `onBoard`: a session
    /// without a card is in the first column (a running session that is not a shell).
    func column(of k: String, onBoard: Bool) -> String {
        if let c = cards[k] {
            if c["hidden"] as? Bool == true { return "" }
            if let col = c["col"] as? String, columnIDs.contains(col) { return col }
            return columns.first?["id"] ?? ""
        }
        return onBoard ? columns.first?["id"] ?? "" : ""
    }

    /// The column the session is in, for the sidebar: its name and color (nil = not on the Board).
    func columnInfo(of k: String, onBoard: Bool) -> [String: String]? {
        let id = column(of: k, onBoard: onBoard)
        guard !id.isEmpty, let c = columnByID[id] else { return nil }
        return ["n": c["name"] ?? "Column", "c": c["color"] ?? "gray", "i": id]
    }

    /// A session's key changed (its conversation id arrived): its card goes with it, also while
    /// the Board page is not open (the page does the same when it loads).
    /// It runs while the sessions are read, so it only saves: the sidebar hears of it after that.
    func follow(_ old: String, to new: String) {
        SBMap.shared.follow(old, to: new)
        SBReviewList.shared.follow(old, to: new)
        var cards = (json["cards"] as? [String: Any]) ?? [:]
        guard old != new, let c = cards[old], cards[new] == nil else { return }
        cards[new] = c
        cards[old] = nil
        json["cards"] = cards
        rev += 1
        let path = Self.path
        if let d = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) {
            SBFiles.queue.async { _ = SBFiles.writeAtomic(d, path) }
        }
    }

    /// Put a session's card at the end of a column (nil: take it off the Board), as a drag on
    /// the Board does.
    func move(_ k: String, to col: String?) {
        var state = json
        var cards = (state["cards"] as? [String: Any]) ?? [:]
        let home = columns.first?["id"] ?? ""
        var c = (cards[k] as? [String: Any]) ?? ["col": home, "at": Int(Date().timeIntervalSince1970)]
        if let col {
            let last = cards.values.compactMap { $0 as? [String: Any] }
                .filter { ($0["col"] as? String) == col && ($0["hidden"] as? Bool) != true }
                .compactMap { ($0["pos"] as? NSNumber)?.doubleValue }.max() ?? -1
            if (c["col"] as? String) != col || c["hidden"] as? Bool == true { c["at"] = Int(Date().timeIntervalSince1970) }
            c["col"] = col
            c["pos"] = last + 1
            c["hidden"] = false
        } else {
            c["hidden"] = true
        }
        cards[k] = c
        state["cards"] = cards
        save(state)
        SessionsDocPanes.shared.pushTools()
    }
}

/// The Map's spots (map.json in Switchboard's data folder): for each session key, the tile it
/// stands on ("x", "y") and when it got there ("t"). The page places new sessions and sends the
/// whole of it back after a change; Switchboard keeps it and gives it to the page.
@MainActor
final class SBMap {
    static let shared = SBMap()
    static var path: String { SBPaths.data + "/map.json" }
    private(set) var json: [String: Any]
    /// Goes up with each save. The page drops a map older than its own last change.
    private(set) var rev = 0

    private init() {
        if let d = FileManager.default.contents(atPath: Self.path),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], j["pos"] is [String: Any] {
            json = j
        } else {
            json = ["pos": [String: Any]()]
        }
    }

    /// Only what a map has: whole tiles by session key, at most 3,000 (the oldest go first).
    func save(_ state: [String: Any]) {
        rev += 1
        var pos: [String: [String: Int]] = [:]
        for (k, v) in (state["pos"] as? [String: Any]) ?? [:] {
            guard !k.isEmpty, k.count <= 200, let p = v as? [String: Any],
                  let x = (p["x"] as? NSNumber)?.doubleValue, let y = (p["y"] as? NSNumber)?.doubleValue,
                  x.isFinite, y.isFinite, abs(x) < 100_000, abs(y) < 100_000 else { continue }
            pos[k] = ["x": Int(x.rounded()), "y": Int(y.rounded()), "t": (p["t"] as? NSNumber)?.intValue ?? 0]
        }
        if pos.count > 3000 {
            let keep = pos.sorted { ($0.value["t"] ?? 0) > ($1.value["t"] ?? 0) }.prefix(3000)
            pos = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        json = ["pos": pos]
        write()
    }

    /// A session's key changed (its conversation id arrived): its spot goes with it.
    func follow(_ old: String, to new: String) {
        var pos = (json["pos"] as? [String: Any]) ?? [:]
        guard old != new, let p = pos[old], pos[new] == nil else { return }
        pos[new] = p
        pos[old] = nil
        json["pos"] = pos
        rev += 1
        write()
    }

    private func write() {
        let path = Self.path
        if let d = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) {
            SBFiles.queue.async { _ = SBFiles.writeAtomic(d, path) }
        }
    }
}

extension SessionsDocPanes {
    /// The tool pages, made when first opened.
    private static var made: [SBToolPage.Kind: SBToolPage] = [:]
    private static var watch: AnyCancellable?

    /// That tool page if it was made (nil: never opened).
    static func madeToolPage(_ kind: SBToolPage.Kind) -> SBToolPage? { made[kind] }

    func toolPage(_ kind: SBToolPage.Kind) -> SBToolPage {
        if let p = Self.made[kind] { return p }
        let p = SBToolPage(kind)
        Self.made[kind] = p
        // The session in front changed: In this session shows that one.
        if Self.watch == nil {
            Self.watch = SessionsStore.shared.$focusedSurfaceID.removeDuplicates().sink { _ in
                DispatchQueue.main.async { SessionsDocPanes.shared.pushTools() }
            }
        }
        return p
    }

    /// ⌘⇧B / ⌘I: open that page in the pane, or close it when it is open.
    func toggle(_ kind: SBToolPage.Kind) {
        tool = tool == kind.rawValue ? nil : kind.rawValue
        guard tool != nil else { return }
        let page = toolPage(kind)
        page.push()
        // The Board and the Map take the whole window: they get the keyboard (esc closes them).
        if page.coversWindow {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                page.webView.window?.makeFirstResponder(page.webView)
            }
        }
    }

    /// Changes of a session (the files chip in the panel): in the pane on the right, with the keyboard.
    func openChanges(_ k: String) {
        let page = toolPage(.diff)
        if page.changesKey != k || tool != SBToolPage.Kind.diff.rawValue {
            page.changesKey = k
            page.loadChanges()
        }
        tool = SBToolPage.Kind.diff.rawValue
        page.push()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            page.webView.window?.makeFirstResponder(page.webView)
        }
    }

    /// Agent-driven Display pane (HTML, image, or structured cards) for session `k`.
    func openDisplay(_ k: String, patch: [String: Any]? = nil) {
        let page = toolPage(.display)
        page.displayKey = k
        tool = SBToolPage.Kind.display.rawValue
        page.sendDisplay(state: SBState.shared.read(k), patch: patch)
    }

    /// The sessions changed: the open tool pages get them.
    func pushTools(except: SBToolPage? = nil) {
        for p in Self.made.values where p !== except && tool == p.kind.rawValue { p.push() }
    }
}

/// The pane with a tool page: its name and a close button, then the page.
struct ToolPaneView: View {
    let page: SBToolPage
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(page.title).font(.system(size: 13, weight: .semibold))
                Text(page.closeKey).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                Button(action: close) {
                    HStack(spacing: 5) {
                        Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                        Text("Close").font(.system(size: 13, weight: .semibold))
                    }
                    .padding(.horizontal, 9).frame(minHeight: 30).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close (\(page.closeKey))")
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            Divider()
            ToolWebHolderView(web: page.webView)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// Holds a tool page's web view in one window; it moves into the window in front.
struct ToolWebHolderView: NSViewRepresentable {
    let web: WKWebView
    func makeNSView(context: Context) -> ToolWebHolder { ToolWebHolder(web: web) }
    func updateNSView(_ v: ToolWebHolder, context: Context) { v.web = web; v.adoptIfFront() }
}

final class ToolWebHolder: NSView {
    var web: WKWebView
    private var observer: Any?

    init(web: WKWebView) {
        self.web = web
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        guard let window else { return }
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.adopt() }
        }
        adoptIfFront()
    }

    @MainActor func adoptIfFront() {
        guard let window else { return }
        if window.isKeyWindow || web.superview == nil { adopt() }
    }

    @MainActor func adopt() {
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
