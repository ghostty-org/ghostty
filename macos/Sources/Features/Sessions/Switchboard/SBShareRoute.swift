import Foundation

/// The phone's share sheet (and its camera button) with "Switchboard decides": a photo or a
/// screenshot and a note, and Switchboard picks the session it belongs to, or starts a new one.
///
/// It reads every session that is open or was used in the last three days (its name, folder,
/// branch, machine, agent, the brief's goal and open items, its review items, the last thing it
/// said), shows that list and the pictures to Claude (`claude -p`, Sonnet, on the login with the
/// most room), and gets back one key or "new". Then it types the note and the file paths into that
/// session, as a message from the phone, or starts the new session on om01 (a Simplero slot when
/// it is Simplero work). Each decision is one line in share-route.log, with its reason.
enum SBShareRoute {
    struct Decision {
        var ok: Bool
        var message: String
        /// The session it went to (its key now).
        var key: String?
        var name: String?
        /// The new session's terminal, when it started one.
        var surface: String?
        var started = false
        var reason = ""
        /// What the session got.
        var text: String?
    }

    static let logPath = SBPaths.data + "/share-route.log"
    /// A test copy can point the router at a fake session list (a JSON array of candidates): it then
    /// never starts a session, and types only into its own real sessions.
    static var dryRunList: String? { ProcessInfo.processInfo.environment["SWITCHBOARD_ROUTE_DRYRUN"] }

    // MARK: The candidates

    struct Candidate: Codable {
        var key: String
        var name: String
        var agent: String
        var machine: String
        var folder: String
        var branch: String?
        var state: String
        var lastActive: String
        var goal: String?
        var now: String?
        var open: [String]
        var review: [String]
        var lastSaid: String?
        var doing: String?
    }

    @MainActor
    static func candidates() -> [Candidate] {
        let sb = Switchboard.shared
        let now = Date().timeIntervalSince1970
        let briefs = SBLinks.loadBriefs()
        let review = SBReviewList.shared.items.filter { $0.status != "done" }
        let rows = sb.reg.sessions.values.filter { e in
            guard e.agent != "shell", e.archived != true else { return false }
            return e.isOpen || now - (e.last_activity ?? e.last_seen ?? 0) < 3 * 86400
        }
        .sorted { ($0.last_activity ?? 0) > ($1.last_activity ?? 0) }
        .prefix(50)
        let fmt = DateFormatter()
        fmt.dateFormat = "MMM d HH:mm"
        fmt.timeZone = TimeZone(identifier: "America/Los_Angeles")
        func clip(_ s: String?, _ n: Int) -> String? {
            guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s.count > n ? String(s.prefix(n)) + "…" : s
        }
        return rows.map { e in
            let b = e.session_id.flatMap { briefs[$0] }
            return Candidate(
                key: e.key, name: e.name ?? e.tab_title ?? "Untitled", agent: e.agent ?? "claude",
                machine: e.machine ?? "mac", folder: SBPaths.tilde(e.cwd ?? ""), branch: e.branch,
                state: e.isOpen ? (e.state ?? "open") : (e.parked == true ? "parked" : "closed"),
                lastActive: fmt.string(from: Date(timeIntervalSince1970: e.last_activity ?? e.last_seen ?? 0)),
                goal: clip(b?.goal, 200), now: clip(b?.now, 200),
                open: (b?.open ?? []).prefix(5).map { String($0.text.prefix(160)) },
                review: review.filter { $0.k == e.key }.prefix(6).map { String($0.title.prefix(120)) },
                lastSaid: clip(e.summary?.said ?? e.last_message, 300),
                doing: clip(e.summary?.title ?? e.working_line, 160))
        }
    }

    // MARK: Asking Claude

    struct Answer: Codable {
        /// A candidate's key, or "new".
        var pick: String
        var reason: String
        /// For "new": a short kebab-case topic name.
        var name: String?
        /// For "new": true when the work is in the Simplero app (it gets a slot on om01).
        var simplero: Bool?
        /// For "new": a folder on om01 when it is not Simplero work (nil: home).
        var folder: String?
    }

    static func prompt(_ note: String, images: [String], list: [Candidate]) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = (try? enc.encode(list)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        let pics = images.isEmpty ? "No pictures." : "Pictures (read each one with the Read tool before you decide):\n" + images.joined(separator: "\n")
        return """
        You route one item that the user shared from their iPhone to the coding session it belongs to.
        The user runs many AI coding sessions at once in Switchboard. Each session below has a key, a name, \
        a folder or Simplero slot, a branch, the goal and open items of its brief, its review items \
        (links it asked the user to check), and what it said last.

        Their note (may be empty or a voice transcript):
        <note>
        \(note.isEmpty ? "(no note)" : note)
        </note>

        \(pics)

        Sessions (newest activity first):
        \(json)

        Decide:
        - Pick the one session whose current work this item is about: the same screen, page, feature, \
        bug, PR, app or topic. Match what the picture shows (page titles, URLs, app names, error text, \
        UI) and what the note says against each session's name, goal, open items, review items and \
        last words. A review item or open item that names the same page is a strong match.
        - If no session clearly works on this, answer "new". New work gets a new session. Do not force \
        a weak match.
        - For "new": name it in 1-3 lowercase words joined with hyphens, for its topic \
        (like "invoice-totals"). simplero = true when it is about the Simplero web app (admin pages, \
        member sites, the simplero.com product, its code); false for other projects (Switchboard \
        itself, a native app outside Simplero, personal things).

        Answer with only one JSON object, no other text:
        {"pick": "<a key from the list, or new>", "reason": "<one short sentence, plain words, why>", \
        "name": "<for new only>", "simplero": <true|false, for new only>}
        """
    }

    /// Ask Sonnet (with the pictures it may read) for the decision. Nil when no login answered.
    static func ask(_ note: String, images: [String], list: [Candidate]) -> Answer? {
        let env = ProcessInfo.processInfo.environment
        let claude = env["SWITCHBOARD_OWN_CLAUDE"].flatMap { $0.isEmpty ? nil : $0 } ?? SBPaths.home + "/.local/bin/claude"
        let dirs = Array(Set(images.map { ($0 as NSString).deletingLastPathComponent }))
        var args = ["-p", "--model", "sonnet", "--no-session-persistence", "--setting-sources", "", "--strict-mcp-config",
                    "--allowedTools", "Read"]
        for d in dirs { args += ["--add-dir", d] }
        let input = prompt(note, images: images, list: list)
        for login in SBBackground.ownLogins() {
            var e = SBBackground.toolEnv(dropping: ["CLAUDE_CONFIG_DIR", "ANTHROPIC_API_KEY"])
            if login != "~/.claude" { e["CLAUDE_CONFIG_DIR"] = SBPaths.expand(login) }
            guard let r = SBBackground.run(claude, args, input: input, env: e, timeout: 150) else { return nil }
            let low = r.out.lowercased()
            if r.code != 0 && (low.contains("limit") || low.contains("not logged in") || low.contains("/login")) { continue }
            return parse(r.out)
        }
        return nil
    }

    static func parse(_ out: String) -> Answer? {
        guard let open = out.firstIndex(of: "{"), let close = out.lastIndex(of: "}"), open < close else { return nil }
        return try? JSONDecoder().decode(Answer.self, from: Data(out[open...close].utf8))
    }

    // MARK: Routing

    /// Decide and deliver. `files`: paths of files the phone sent (`put`).
    @MainActor
    static func route(text: String, files: [String]) async -> Decision {
        let images = files.filter { ["png", "jpg", "jpeg", "heic", "gif", "webp"].contains(($0 as NSString).pathExtension.lowercased()) }
        var list: [Candidate]
        if let fake = dryRunList, let d = FileManager.default.contents(atPath: fake) {
            list = (try? JSONDecoder().decode([Candidate].self, from: d)) ?? []
        } else {
            list = candidates()
        }
        let answer = await Task.detached { ask(text, images: images, list: list) }.value
        guard let answer else {
            log(["ok": false, "why": "no answer", "note": String(text.prefix(200))])
            return Decision(ok: false, message: "Switchboard could not decide (Claude did not answer). Pick a session and send it again.")
        }
        let picked = list.first { $0.key == answer.pick }
        log(["ok": true, "pick": answer.pick, "name": picked?.name ?? answer.name ?? "", "reason": answer.reason,
             "note": String(text.prefix(200)), "files": files.count, "dry": dryRunList != nil])
        // A test copy's fake list: a pick that is a real session of this copy still gets the message;
        // anything else (a fake key, or new) stops here.
        if dryRunList != nil, picked.map({ Switchboard.shared.reg.sessions[$0.key] == nil }) ?? true {
            return Decision(ok: true, message: "Dry run.", key: picked?.key, name: picked?.name ?? slug(answer.name),
                            started: picked == nil, reason: answer.reason)
        }
        if let picked {
            let r = await deliver(key: picked.key, text: text, files: files)
            return Decision(ok: r.ok, message: r.ok ? "Sent to \(picked.name)." : r.message, key: picked.key, name: picked.name,
                            surface: r.surface, reason: answer.reason, text: r.text)
        }
        return await startNew(answer, text: text, files: files)
    }

    /// A new session for it: on om01 in a fresh Simplero slot, or in its folder there.
    @MainActor
    static func startNew(_ a: Answer, text: String, files: [String]) async -> Decision {
        let name = slug(a.name)
        let simplero = a.simplero ?? true
        let onOm01 = SBMachines.all.contains { $0.name == "om01" }
        var first = ""
        if simplero {
            first = "Before your first edit, run `simplero-slot` and work only in the slot it gives you.\n\n"
        }
        first += text.isEmpty ? "Shared from the iPhone: the picture below." : text
        first += "\n\n(Switchboard started this session from the iPhone share sheet: \(a.reason))"
        var m: [String: Any] = ["agent": "claude", "login": "~/.claude", "select": false, "files": files,
                                "prompt": first, "name": name, "cwd": simplero ? "~/Simplero" : (a.folder ?? "~")]
        if onOm01 { m["machine"] = "om01" }
        let r = await Switchboard.shared.newSession(m)
        return Decision(ok: r.ok, message: r.ok ? "Started a new session “\(m["name"]!)”." : r.message,
                        key: r.surface.map { "surface:" + $0 }, name: m["name"] as? String, surface: r.surface,
                        started: true, reason: a.reason)
    }

    /// A session name from Claude's: "SSD Warranty!" → "ssd-warranty".
    static func slug(_ s: String?) -> String {
        let n = String((s ?? "").lowercased()
            .replacingOccurrences(of: "[^a-z0-9-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(40))
        return n.isEmpty ? "shared" : n
    }

    /// Type the note and the file paths into a session, as the phone's `send` does: a session that
    /// does not run starts out of sight first, and the message waits for its prompt.
    @MainActor
    static func deliver(key: String, text: String, files: [String]) async -> (ok: Bool, message: String, text: String?, surface: String?) {
        let sb = Switchboard.shared
        guard let e = sb.reg.sessions[key] else { return (false, "That session is gone.", nil, nil) }
        var sf: String
        if e.isOpen, let s = e.surface_id, SessionsAPI.surface(id: s) != nil {
            sf = s
        } else {
            let r = sb.wakeForPhone(key)
            guard r.ok, let s = r.surface else { return (false, r.message, nil, nil) }
            sf = s
        }
        let (paths, problem) = await sb.filesFor(surface: sf, files)
        guard let paths else { return (false, problem, nil, nil) }
        let all = Switchboard.firstMessage(text.isEmpty ? "Shared from the iPhone:" : text, files: paths)
        if sb.phoneMustWait(key) {
            return await withCheckedContinuation { c in
                sb.typeForPhone(key, sf, all, agent: e.agent ?? "claude",
                                sent: { c.resume(returning: (true, "Sent.", all, sf)) },
                                failed: { c.resume(returning: (false, "It started, but its prompt did not show within 90 seconds.", nil, nil)) })
            }
        }
        let ok = SessionsAPI.sendInput(sf, text: all, enter: true)
        return (ok, ok ? "Sent." : "That terminal is gone.", ok ? all : nil, ok ? sf : nil)
    }

    static func log(_ fields: [String: Any]) {
        var f = fields
        f["at"] = ISO8601DateFormatter().string(from: Date())
        guard let d = try? JSONSerialization.data(withJSONObject: f, options: [.sortedKeys]) else { return }
        let line = d + Data("\n".utf8)
        if let h = FileHandle(forWritingAtPath: logPath) {
            h.seekToEndOfFile()
            h.write(line)
            h.closeFile()
        } else {
            FileManager.default.createFile(atPath: logPath, contents: line)
        }
    }
}
