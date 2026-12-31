import AppKit
import Foundation
import WebKit

/// The review list: what each agent session says you should look at, written by the session
/// itself (`switchboard review add …`), not read out of its conversation.
///
/// Each item belongs to one session: a title, the page to look at (url), what to check there (the
/// "Review:" line), a screenshot, and a kind: review (it waits on your review), decision (it needs
/// your answer), planned (not started: the list offers Start now and Write a PRD) or working (in
/// progress, nothing for you yet). You check items off and send
/// feedback on one from the list (SBReviewPane); the session gets it as a message that names the
/// item, and reads your checks and feedback back with `switchboard review list`.
///
/// Kept in review.json in Switchboard's data folder; screenshots and recordings in review/.
struct SBReviewFeedback: Codable {
    var at: Double
    var text: String
    /// A screen recording of the browser sent with it (its path on this Mac).
    var video: String?
    var sent: Bool
    /// Why it was not sent.
    var problem: String?
}

struct SBReviewItem: Codable {
    var id: String
    /// The session it belongs to.
    var k: String
    var title: String
    var url: String?
    /// What to check there.
    var check: String?
    /// More for the sticky note on the page (`--note`): what the card does not already say. The
    /// note never repeats the check (Calvin, 2026-12-31: "make sure the Post-it note doesn't …
    /// double-repeat what's already on the task itself … the session, when it creates the thing
    /// with the card … can also put additional stuff on a Post-it … This should be the same system").
    var note: String?
    /// The screenshot's file name in review/.
    var shot: String?
    /// review | decision | planned | working (working: in progress)
    var kind: String
    /// open | done | feedback (feedback sent; the session works on it)
    var status: String
    var created: Double
    var updated: Double
    /// Who checked it off: "you" (in the list) or "agent" (`switchboard review done`).
    var doneBy: String?
    var feedback: [SBReviewFeedback]?
    /// The answers to pick from on a decision (A, B, C…). Without them the page reads them from
    /// the check text ("- A (my pick): …" lines).
    var options: [SBReviewOption]?
    /// Is there something to ship (a code change)? The session says so (`--ship`); the card then
    /// has a Ship it button. nil (an item from before): only an "Uncommitted: …" review item has it.
    var ship: Bool?

    /// Does the card offer Ship it? Asked 2026-12-30: "If it's just an answer to a question and
    /// there's no code change related to it, don't have a Ship It button". The page has the same
    /// rule (switchboard-review.js, canShip).
    var canShip: Bool {
        if let ship { return ship }
        return kind == "review" && title.lowercased().hasPrefix("uncommitted:")
    }
}

struct SBReviewOption: Codable {
    var label: String
    var text: String
    var pick: Bool?
}

@MainActor
final class SBReviewList {
    static let shared = SBReviewList()
    static let kinds = ["review", "decision", "planned", "working"]
    static var dir: String { SBPaths.data + "/review" }
    static var path: String { SBPaths.data + "/review.json" }

    private(set) var items: [SBReviewItem] = []
    /// Goes up with each change. Pages drop a list older than the one they show.
    private(set) var rev = 0
    /// The pages that show the list (the left pane, its window, In this session).
    private let pages = NSHashTable<WKWebView>.weakObjects()

    private init() {
        try? FileManager.default.createDirectory(atPath: Self.dir, withIntermediateDirectories: true)
        if let d = FileManager.default.contents(atPath: Self.path),
           let list = try? JSONDecoder().decode([SBReviewItem].self, from: d) {
            items = list
        }
    }

    // MARK: Changes

    private func save(push: Bool = true) {
        rev += 1
        // At most 500 items: the oldest checked-off ones go first.
        if items.count > 500 {
            let drop = items.enumerated().filter { $0.element.status == "done" }
                .sorted { $0.element.updated < $1.element.updated }.prefix(items.count - 500).map(\.offset)
            for i in drop.sorted(by: >) { removeFiles(items[i]); items.remove(at: i) }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let d = try? enc.encode(items) {
            let path = Self.path
            SBFiles.queue.async { _ = SBFiles.writeAtomic(d, path) }
        }
        if push { pushAll() }
    }

    private func index(_ id: String) -> Int? { items.firstIndex { $0.id == id } }

    private func newID() -> String {
        let chars = Array("abcdefghjkmnpqrstuvwxyz23456789")
        while true {
            let id = "r" + String((0..<5).map { _ in chars.randomElement()! })
            if index(id) == nil { return id }
        }
    }

    /// A card links only to a page Calvin looks at (a review URL, a Doc section), never to a PR or
    /// another GitHub page (2026-12-31: "Don't link to PRs on these cards. Only link to something if
    /// I'm supposed to look at the thing. I'm not going to look at a PR in GitHub.").
    static let noLinkWhy = "A card links only to a page Calvin looks at (a review URL or a Doc section), never to a PR or GitHub: the item is saved without that url."
    static func lookable(_ u: String?) -> Bool {
        guard let u, let h = URL(string: u)?.host?.lowercased() else { return true }
        return !(h == "github.com" || h.hasSuffix(".github.com"))
    }

    private static func clean(_ s: Any?, _ n: Int) -> String? {
        guard let s = s as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(n))
    }

    /// {"options": [{"label": "A", "text": "…", "pick": true}, …]}: at most 8, a label of 1–3
    /// characters each. [] takes them away; nil: not given.
    private static func options(_ v: Any?) -> [SBReviewOption]? {
        guard let a = v as? [Any] else { return nil }
        return a.prefix(8).compactMap { x -> SBReviewOption? in
            guard let d = x as? [String: Any], let l = clean(d["label"], 3), let t = clean(d["text"], 600) else { return nil }
            return SBReviewOption(label: l, text: t, pick: d["pick"] as? Bool == true ? true : nil)
        }
    }

    /// A screenshot sent as base64 (PNG, JPEG, GIF or WebP, at most 8 MB): its file name in review/.
    private func saveShot(_ b64: String, id: String) -> (name: String?, problem: String?) {
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !data.isEmpty else { return (nil, "The screenshot is not base64.") }
        guard data.count <= 8 << 20 else { return (nil, "The screenshot is bigger than 8 MB.") }
        let b = [UInt8](data.prefix(12))
        let ext: String
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { ext = "png" }
        else if b.starts(with: [0xFF, 0xD8, 0xFF]) { ext = "jpg" }
        else if b.starts(with: [0x47, 0x49, 0x46]) { ext = "gif" }
        else if b.count >= 12, b[0...3] == [0x52, 0x49, 0x46, 0x46], b[8...11] == [0x57, 0x45, 0x42, 0x50] { ext = "webp" }
        else { return (nil, "The screenshot is not a PNG, JPEG, GIF or WebP picture.") }
        let name = "\(id)-\(Int(Date().timeIntervalSince1970 * 1000)).\(ext)"
        guard FileManager.default.createFile(atPath: Self.dir + "/" + name, contents: data) else { return (nil, "Switchboard could not save the screenshot.") }
        return (name, nil)
    }

    private func removeFiles(_ it: SBReviewItem) {
        if let s = it.shot { try? FileManager.default.removeItem(atPath: Self.dir + "/" + s); SBReviewShots.removeThumbnails(of: s) }
    }

    /// Add an item, or update the one the session already has for that page (same session and
    /// url; with no url, the same title): an agent can add the same link again without a copy.
    /// Added again, an item is open again (it asks for another look).
    func add(_ j: [String: Any]) -> (item: SBReviewItem?, problem: String?, updated: Bool) {
        guard let k = Self.clean(j["k"], 300) else { return (nil, "Which session? (k)", false) }
        guard let title = Self.clean(j["title"], 300) else { return (nil, "An item needs a title.", false) }
        let given = Self.clean(j["url"], 4000)
        let url = Self.lookable(given) ? given : nil
        let kind = Self.clean(j["kind"], 20) ?? "review"
        guard Self.kinds.contains(kind) else { return (nil, "kind is review, decision, planned or working.", false) }
        let now = Date().timeIntervalSince1970
        let same = items.firstIndex { $0.k == k && (url != nil ? $0.url == url : ($0.url == nil && $0.title == title)) }
        if let i = same {
            var it = items[i]
            it.title = title
            if let c = Self.clean(j["check"], 2000) { it.check = c }
            if let n = j["note"] as? String { it.note = Self.clean(n, 2000) }
            if let o = Self.options(j["options"]) { it.options = o.isEmpty ? nil : o }
            if let b = j["ship"] as? Bool { it.ship = b }
            it.kind = kind
            it.status = "open"
            it.doneBy = nil
            it.updated = now
            if let b = j["shot"] as? String, !b.isEmpty {
                let s = saveShot(b, id: it.id)
                guard let name = s.name else { return (nil, s.problem, false) }
                removeFiles(it)
                it.shot = name
            }
            items[i] = it
            save()
            SessionsDocPanes.shared.reviewItemChanged(it)
            return (it, nil, true)
        }
        let id = newID()
        var it = SBReviewItem(id: id, k: k, title: title, url: url, check: Self.clean(j["check"], 2000), shot: nil,
                              kind: kind, status: "open", created: now, updated: now, doneBy: nil, feedback: nil)
        it.note = Self.clean(j["note"], 2000)
        if let o = Self.options(j["options"]), !o.isEmpty { it.options = o }
        if let b = j["ship"] as? Bool { it.ship = b }
        if let b = j["shot"] as? String, !b.isEmpty {
            let s = saveShot(b, id: id)
            guard let name = s.name else { return (nil, s.problem, false) }
            it.shot = name
        }
        items.append(it)
        save()
        SessionsDocPanes.shared.reviewItemChanged(it)
        return (it, nil, false)
    }

    /// Change an item's title, url, check, note, kind, ship or screenshot. `reopen`: open again (another look).
    /// "" for url, check, note or shot takes it away.
    func update(_ j: [String: Any]) -> (item: SBReviewItem?, problem: String?) {
        guard let id = j["id"] as? String, let i = index(id) else { return (nil, "No review item with that id.") }
        var it = items[i]
        if let t = Self.clean(j["title"], 300) { it.title = t }
        if let u = j["url"] as? String { let c = Self.clean(u, 4000); it.url = Self.lookable(c) ? c : nil }
        if let c = j["check"] as? String { it.check = Self.clean(c, 2000) }
        if let n = j["note"] as? String { it.note = Self.clean(n, 2000) }
        if let o = Self.options(j["options"]) { it.options = o.isEmpty ? nil : o }
        if let b = j["ship"] as? Bool { it.ship = b }
        if let kind = Self.clean(j["kind"], 20) {
            guard Self.kinds.contains(kind) else { return (nil, "kind is review, decision, planned or working.") }
            it.kind = kind
        }
        if let b = j["shot"] as? String {
            if b.isEmpty {
                removeFiles(it)
                it.shot = nil
            } else {
                let s = saveShot(b, id: it.id)
                guard let name = s.name else { return (nil, s.problem) }
                removeFiles(it)
                it.shot = name
            }
        }
        if j["reopen"] as? Bool == true { it.status = "open"; it.doneBy = nil }
        it.updated = Date().timeIntervalSince1970
        items[i] = it
        save()
        SessionsDocPanes.shared.reviewItemChanged(it)
        return (it, nil)
    }

    /// Check an item off (`by`: "you" or "agent"), or open it again.
    func setDone(_ id: String, _ done: Bool, by: String) -> SBReviewItem? {
        guard let i = index(id) else { return nil }
        items[i].status = done ? "done" : "open"
        items[i].doneBy = done ? by : nil
        items[i].updated = Date().timeIntervalSince1970
        save()
        return items[i]
    }

    func remove(_ id: String) -> Bool {
        guard let i = index(id) else { return false }
        removeFiles(items[i])
        items.remove(at: i)
        save()
        return true
    }

    /// Take away a session's items (`onlyDone`: only the checked-off ones). How many went.
    func clear(_ k: String, onlyDone: Bool) -> Int {
        let gone = items.filter { $0.k == k && (!onlyDone || $0.status == "done") }
        guard !gone.isEmpty else { return 0 }
        gone.forEach(removeFiles)
        let ids = Set(gone.map(\.id))
        items.removeAll { ids.contains($0.id) }
        save()
        return gone.count
    }

    /// A session's key changed (its conversation id arrived): its items go with it.
    func follow(_ old: String, to new: String) {
        guard old != new, items.contains(where: { $0.k == old }) else { return }
        for i in items.indices where items[i].k == old { items[i].k = new }
        // It runs while the sessions are read: the pages hear of it after that.
        save(push: false)
        DispatchQueue.main.async { SBReviewList.shared.pushAll() }
    }

    // MARK: Feedback

    /// The message a session gets for feedback on one of its items. It names the item (its id,
    /// title and page) so the session knows what it is about and can answer with
    /// `switchboard review update|done ID`.
    static func message(_ it: SBReviewItem, _ text: String) -> String {
        var head = "Feedback on review item \(it.id) “\(it.title)”"
        if let u = it.url { head += " (\(u))" }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return head + ":\n" + (body.isEmpty ? "(a screen recording, no text)" : body)
    }

    /// The quick buttons on a planned item: what each sends to its session, and the word the card
    /// keeps for it. "start": Start now; "prd": Write a PRD.
    static func quick(_ it: SBReviewItem, _ what: String) -> (message: String, label: String)? {
        switch what {
        case "start": return ("Start now on review item \(it.id) “\(it.title)”.", "Start now")
        case "prd": return ("Write a project outline (PRD) for review item \(it.id) “\(it.title)” to kick it off.", "Write a PRD")
        default: return nil
        }
    }

    /// Ship it on an item: the session merges its PR (the message `merge pr` starts that skill).
    static func shipMessage(_ it: SBReviewItem) -> String {
        "Ship it! merge pr for review item \(it.id) “\(it.title)”" + (it.url.map { " (\($0))" } ?? "")
    }

    /// Ship it: its message goes to the item's session, and the card shows it as sent.
    func sendShip(_ id: String) async -> (ok: Bool, message: String) {
        guard let it = items.first(where: { $0.id == id }) else { return (false, "No review item with that id.") }
        guard it.canShip else { return (false, "The session did not say there is something to ship here.") }
        let msg = Self.shipMessage(it)
        return await sendFeedback(id, text: msg, raw: msg)
    }

    /// An option clicked on a card (A, B…): its message goes to the item's session, and the card
    /// shows "You picked A" (a second, other pick: "You changed to B").
    func sendAnswer(_ id: String, label: String, text: String) async -> (ok: Bool, message: String) {
        guard let it = items.first(where: { $0.id == id }) else { return (false, "No review item with that id.") }
        let label = String(label.trimmingCharacters(in: .whitespaces).prefix(3))
        let text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
        guard !label.isEmpty else { return (false, "Which option?") }
        let before = (it.feedback ?? []).last { $0.sent && ($0.text.hasPrefix("You picked ") || $0.text.hasPrefix("You changed to ")) }
        let change = it.status == "feedback" && before != nil
        let msg = "Answer to review item \(it.id) “\(it.title)”: " + (change ? "changed to " : "") + label + (text.isEmpty ? "" : " — " + text)
        return await sendFeedback(id, text: (change ? "You changed to " : "You picked ") + label, raw: msg)
    }

    /// A quick button on a planned item: its message goes to the item's session.
    func sendQuick(_ id: String, _ what: String) async -> (ok: Bool, message: String) {
        guard let it = items.first(where: { $0.id == id }), let q = Self.quick(it, what) else { return (false, "No review item with that id.") }
        return await sendFeedback(id, text: q.label, raw: q.message)
    }

    /// Send your feedback on an item to its session, typed in with Return as from the reply box. A
    /// screen recording goes with it (to a session on another machine, copied there first). `raw`:
    /// this message instead of the feedback one (a quick button; `text` is what the card shows).
    func sendFeedback(_ id: String, text: String, video: String? = nil, raw: String? = nil) async -> (ok: Bool, message: String) {
        guard let it0 = items.first(where: { $0.id == id }) else { return (false, "No review item with that id.") }
        let text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(8000))
        guard !text.isEmpty || video != nil else { return (false, "Nothing to send.") }
        SessionSwitchLog.because("the review list: feedback on \(id)")
        var msg = raw ?? Self.message(it0, text)
        let files = video.map { [$0] } ?? []
        let k = currentKey(it0.k)
        var r: (ok: Bool, message: String)
        if SBPeers.isPeer(k) {
            // Another Mac's session: the file goes there first, its path below the message.
            r = await SBPeers.shared.send(k, msg, files: files)
        } else {
            var paths = files
            if !files.isEmpty, let e = Switchboard.shared.entry(k), e.isOpen, let sf = e.surface_id {
                let f = await Switchboard.shared.filesFor(surface: sf, files)
                if let p = f.paths { paths = p } else { paths = [] ; msg += "\n(The screen recording could not be copied there: \(f.problem))" }
            }
            if let v = paths.first { msg += "\nScreen recording of the browser: \(v)" }
            let s = Switchboard.shared.send(k, msg)
            r = (s.0, s.1)
        }
        guard let i = index(id) else { return r }
        var fb = items[i].feedback ?? []
        fb.append(SBReviewFeedback(at: Date().timeIntervalSince1970, text: text, video: video, sent: r.ok, problem: r.ok ? nil : r.message))
        items[i].feedback = Array(fb.suffix(30))
        if r.ok { items[i].status = "feedback"; items[i].doneBy = nil }
        items[i].updated = Date().timeIntervalSince1970
        save()
        return r
    }

    /// The key a session has now (a key that changed is in its entry's "was").
    func currentKey(_ k: String) -> String {
        let sb = Switchboard.shared
        if sb.entry(k) != nil || SBPeers.isPeer(k) { return k }
        return sb.reg.sessions.values.first { $0.was == k }?.key ?? k
    }

    // MARK: For the pages and the API

    /// The session in front: its key (another machine's session open in place of the terminal,
    /// or the agent session of the focused terminal).
    static func frontKey() -> String? {
        if let k = SBPeers.shared.openKey { return k }
        guard let sf = SessionsStore.shared.focusedSurfaceID else { return nil }
        return Switchboard.shared.agentKey(onSurfaces: [sf])
            ?? Switchboard.shared.reg.sessions.values.first { $0.isOpen && $0.surface_id == sf }?.key
    }

    /// A session's name, machine and whether it runs, for the list's headings.
    private func sessionInfo(_ k: String) -> [String: Any] {
        let key = currentKey(k)
        if SBPeers.isPeer(key) {
            let row = SBPeers.shared.row(key)?.row
            return ["n": row?["n"] as? String ?? "Session", "m": SBPeers.split(key)?.machine ?? "", "o": row?["o"] as? Bool ?? false, "peer": true]
        }
        guard let e = Switchboard.shared.entry(key) else { return ["n": "A closed session", "m": "", "o": false, "gone": true] }
        return ["n": e.name ?? "Session", "m": e.machine ?? "", "o": e.isOpen]
    }

    static func shotURL(_ it: SBReviewItem) -> String? {
        guard let s = it.shot else { return nil }
        return "sbreview://shot/\(s)"
    }

    func itemJSON(_ it: SBReviewItem, forPage: Bool) -> [String: Any] {
        var o: [String: Any] = ["id": it.id, "k": currentKey(it.k), "title": it.title, "kind": it.kind, "status": it.status,
                                "created": Int(it.created), "updated": Int(it.updated)]
        if let u = it.url, Self.lookable(u) { o["url"] = u }
        if let c = it.check { o["check"] = c }
        if let n = it.note { o["note"] = n }
        if let opts = it.options {
            o["options"] = opts.map { op -> [String: Any] in ["label": op.label, "text": op.text, "pick": op.pick == true] }
        }
        if let d = it.doneBy { o["doneBy"] = d }
        if let s = it.ship { o["ship"] = s }
        // The page gets the picture through sbreview:// (small copies for the cards); the command, its path.
        if forPage { if let s = Self.shotURL(it) { o["shot"] = s } }
        else if let s = it.shot { o["shot"] = Self.dir + "/" + s }
        // Is the link's server up (SBReviewProbe)? For the page and for `switchboard review list`.
        if let srv = SBReviewProbe.shared.pageState(it.url) { o["srv"] = srv }
        o["feedback"] = (it.feedback ?? []).map { f -> [String: Any] in
            var x: [String: Any] = ["at": Int(f.at), "text": f.text, "sent": f.sent]
            if let v = f.video { x["video"] = v }
            if let p = f.problem { x["problem"] = p }
            return x
        }
        return o
    }

    /// Everything a page shows.
    func pageJSON() -> [String: Any] {
        var sessions: [String: Any] = [:]
        for it in items { let k = currentKey(it.k); if sessions[k] == nil { sessions[k] = sessionInfo(k) } }
        var out: [String: Any] = ["rev": rev, "now": Int(Date().timeIntervalSince1970),
                                  "items": items.map { itemJSON($0, forPage: true) }, "sessions": sessions]
        out["front"] = Self.frontKey() ?? ""
        out["zoom"] = true   // a screenshot zooms over the whole window (SBReviewZoom)
        if let f = Self.frontKey(), sessions[f] == nil { out["frontInfo"] = sessionInfo(f) }
        // The recorder needs macOS 15: before, the record buttons and the microphone list stay away.
        if #available(macOS 15.0, *) {
            out["rec"] = SBReviewRecorder.shared.pageState
            out["mics"] = SBReviewRecorder.shared.micState
        }
        out["dict"] = SBReviewDictation.shared.pageState
        return out
    }

    func attach(_ web: WKWebView) {
        pages.add(web)
        push(web)
    }

    func push(_ web: WKWebView) {
        guard let d = try? JSONSerialization.data(withJSONObject: pageJSON()) else { return }
        web.evaluateJavaScript("window.SBR && SBR.set(\(String(decoding: d, as: UTF8.self)))")
    }

    func pushAll() {
        SBReviewPane.shared.waiting = waiting
        let all = pages.allObjects
        guard !all.isEmpty, let d = try? JSONSerialization.data(withJSONObject: pageJSON()) else { return }
        let js = "window.SBR && SBR.set(\(String(decoding: d, as: UTF8.self)))"
        for w in all { w.evaluateJavaScript(js) }
    }

    /// How many items wait on you (open reviews and decisions), for the pane's header.
    /// Reviews and decisions you have not answered (planned and in-progress work does not wait on you).
    var waiting: Int { items.filter { $0.status == "open" && ($0.kind == "review" || $0.kind == "decision") }.count }

    // MARK: API (/sb/review…, for the `switchboard review` command and for checks)

    /// GET /sb/review?k=KEY            the items (of that session), with your checks and feedback
    /// POST /sb/review {"op": …}       add | update | done | reopen | rm | clear | check | feedback
    /// POST /sb/review/pane, GET /sb/review/state, GET /sb/review/snap, POST /sb/review/js: checks
    func api(method: String, path: String, query: [String: String], json j: [String: Any],
             respond: @escaping @MainActor (Int, Any) -> Void) {
        switch (method, path) {
        case ("GET", "/sb/review"):
            var list = items
            if let k = query["k"], !k.isEmpty { list = list.filter { currentKey($0.k) == currentKey(k) } }
            if query["open"] == "1" { list = list.filter { $0.status != "done" } }
            respond(200, ["items": list.sorted { $0.created < $1.created }.map { itemJSON($0, forPage: false) }])
        case ("POST", "/sb/review"):
            let op = j["op"] as? String ?? ""
            switch op {
            case "add":
                let r = add(j)
                if let it = r.item {
                    SBReviewProbe.shared.changed(it)
                    var o: [String: Any] = ["ok": true, "updated": r.updated, "item": itemJSON(it, forPage: false)]
                    if !Self.lookable(j["url"] as? String) { o["warning"] = Self.noLinkWhy }
                    respond(200, o)
                }
                else { respond(400, ["ok": false, "error": r.problem ?? "no"]) }
            case "update":
                let r = update(j)
                if let it = r.item {
                    SBReviewProbe.shared.changed(it)
                    var o: [String: Any] = ["ok": true, "item": itemJSON(it, forPage: false)]
                    if !Self.lookable(j["url"] as? String) { o["warning"] = Self.noLinkWhy }
                    respond(200, o)
                }
                else { respond(400, ["ok": false, "error": r.problem ?? "no"]) }
            case "done", "reopen", "check":
                // done: the session checks it off; check: as your checkbox does ({"on": bool}).
                let on = op == "done" || (op == "check" && j["on"] as? Bool != false)
                guard let id = j["id"] as? String, let it = setDone(id, on, by: op == "check" ? "you" : "agent") else {
                    respond(400, ["ok": false, "error": "No review item with that id."]); return
                }
                respond(200, ["ok": true, "item": itemJSON(it, forPage: false)])
            case "rm":
                if remove(j["id"] as? String ?? "") { respond(200, ["ok": true]) }
                else { respond(400, ["ok": false, "error": "No review item with that id."]) }
            case "clear":
                guard let k = j["k"] as? String, !k.isEmpty else { respond(400, ["ok": false, "error": "Which session? (k)"]); return }
                respond(200, ["ok": true, "removed": clear(k, onlyDone: j["done"] as? Bool == true)])
            case "feedback":
                // As the feedback box does: {"id", "text", "video"?}.
                Task { @MainActor in
                    let r = await self.sendFeedback(j["id"] as? String ?? "", text: j["text"] as? String ?? "", video: j["video"] as? String)
                    respond(200, ["ok": r.ok, "message": r.message])
                }
            case "answer":
                // As a click on a card's option does: {"id", "label", "text"}.
                Task { @MainActor in
                    let r = await self.sendAnswer(j["id"] as? String ?? "", label: j["label"] as? String ?? "", text: j["text"] as? String ?? "")
                    respond(200, ["ok": r.ok, "message": r.message])
                }
            case "ship":
                // As the card's Ship it button does: {"id"}.
                Task { @MainActor in
                    let r = await self.sendShip(j["id"] as? String ?? "")
                    respond(200, ["ok": r.ok, "message": r.message])
                }
            default:
                respond(400, ["ok": false, "error": "op is add, update, done, reopen, rm, clear, check, feedback or ship"])
            }
        case ("POST", "/sb/review/pane"):
            // For checks: the pane on the left and the list's window, as ⌘⇧L and Float do.
            let pane = SBReviewPane.shared
            if let d = j["docked"] as? Bool { pane.setDocked(d) }
            if let f = j["floating"] as? Bool { pane.setFloating(f) }
            // {"sidebar": false}: the sessions sidebar hidden, as ⌘S does (for the width checks).
            if let v = j["sidebar"] as? Bool { UserDefaults.standard.set(v, forKey: "sessions.sidebar.visible") }
            respond(200, pane.state)
        case ("GET", "/sb/review/layout"), ("POST", "/sb/review/layout"):
            // For checks: the window's layout now (SBLayout). POST {"key": "i" | "s" | "1" | "2"}:
            // what that key does, for when a page has the keyboard (a test copy's synthetic keys do
            // not come back from a page that leaves them).
            switch j["key"] as? String ?? "" {
            case "i": SBLayout.toggleSession()
            case "s": SBLayout.toggleSidebar()
            case "1", "2": SBLayout.showSidebar(); SessionsWeb.shared.setColumns(j["key"] as? String == "1" ? 1 : 2)
            default: break
            }
            // {"frame": [x, y, w, h]}: the window you work in gets that frame (as a person drags it).
            if let f = j["frame"] as? [Double], f.count == 4, let w = SBLayout.frontWindow() {
                w.setFrame(NSRect(x: f[0], y: f[1], width: f[2], height: f[3]), display: true)
            }
            // {"appearance": "light" | "dark"}: that window's look.
            if let a = j["appearance"] as? String, let w = SBLayout.frontWindow() {
                w.appearance = NSAppearance(named: a == "dark" ? .darkAqua : .aqua)
            }
            // {"pick": key}: go to that session as a click on it in the sidebar does.
            if let k = j["pick"] as? String { SessionsStore.shared.open(key: k, via: "a check (as a click in the sidebar)") }
            respond(200, SBLayout.shared.state())
        case ("GET", "/sb/review/state"):
            var s = SBReviewPane.shared.state
            s["pages"] = pages.allObjects.count
            s["rev"] = rev
            s["front"] = Self.frontKey() ?? NSNull()
            s["dictation"] = SBReviewDictation.shared.pageState
            s["opened"] = Array(SessionsLinkOpener.lastOpened.suffix(5))
            s["zoom"] = (SBReviewZoom.current?.state as Any?) ?? NSNull()
            s["rec"] = SBReviewRecorder.shared.pageState
            s["mics"] = SBReviewRecorder.shared.micState
            s["probe"] = SBReviewProbe.shared.debugState
            respond(200, s)
        case ("GET", "/sb/review/snap"):
            // For checks: a picture of a list page (?where=dock|float|session), with
            // &appearance=dark|light the page alone in that look (back to its window's after).
            guard let web = SBReviewPane.shared.web(query["where"] ?? "dock") else { respond(404, ["error": "that page is not open"]); return }
            let look = query["appearance"].map { NSAppearance(named: $0 == "dark" ? .darkAqua : .aqua) }
            let before = web.appearance
            if let look { web.appearance = look }
            DispatchQueue.main.asyncAfter(deadline: .now() + (look == nil ? 0 : 0.6)) {
              web.takeSnapshot(with: nil) { img, _ in
                MainActor.assumeIsolated {
                    if look != nil { web.appearance = before }
                    guard let tiff = img?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                          let png = rep.representation(using: .png, properties: [:]) else { respond(500, ["error": "no image"]); return }
                    respond(200, ["png": png.base64EncodedString(), "width": web.bounds.width, "height": web.bounds.height])
                }
              }
            }
        case ("POST", "/sb/review/zoom"):
            // For checks: the big screenshot's keys ({"key": "next" | "prev" | "close"}).
            guard let z = SBReviewZoom.current else { respond(404, ["error": "no screenshot shows"]); return }
            switch j["key"] as? String ?? "" {
            case "next": z.step(1)
            case "prev": z.step(-1)
            case "close": z.close()
            default: break
            }
            var out: [String: Any] = ["zoom": (SBReviewZoom.current?.state as Any?) ?? NSNull()]
            if j["png"] as? Bool == true, let d = SBReviewZoom.current?.png() { out["png"] = d.base64EncodedString() }
            respond(200, out)
        case ("POST", "/sb/review/probe"):
            // For checks: {"k"}: check that session's first links now; {"id", "warm": true}: as a
            // click on the card's server mark; {"url"}: check one link.
            let p = SBReviewProbe.shared
            if let k = j["k"] as? String { p.check(session: currentKey(k)) }
            if let id = j["id"] as? String, j["warm"] as? Bool == true { p.warm(id) }
            if let u = j["url"] as? String { p.check(u) }
            respond(200, p.debugState)
        case ("POST", "/sb/review/js"):
            // For checks: run JS in a list page ({"where", "js"}), its result.
            guard let web = SBReviewPane.shared.web(j["where"] as? String ?? "dock") else { respond(404, ["error": "that page is not open"]); return }
            web.evaluateJavaScript(j["js"] as? String ?? "") { r, e in
                MainActor.assumeIsolated {
                    respond(200, ["result": r.map { "\($0)" } ?? NSNull(), "error": e.map { "\($0)" } ?? NSNull()])
                }
            }
        default:
            respond(404, ["error": "unknown endpoint"])
        }
    }
}
