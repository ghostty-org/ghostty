import CryptoKit
import Foundation
import SQLite3

/// Slow work for the session tracker, done off the main thread: finding the agent
/// processes in the app's terminals, reading Claude's transcripts, asking Haiku for
/// a summary, reading plan usage, and indexing artifact links.
enum SBBackground {
    // MARK: Agent processes

    /// One coding agent running in one of the app's terminals.
    struct Agent {
        let pid: Int
        let kind: String
        let tty: String
        let loginDir: String
        /// The conversation id: Claude's session file, else --resume / --session-id.
        let sid: String?
        let cwd: String?
        let branch: String?
        /// The /rename name of a Claude conversation.
        let transcriptTitle: String?
        let transcriptMtime: Double?
        /// A program the Claude app runs (no terminal), not one in a terminal.
        var inClaudeApp = false
        /// Runs on another machine (SBMachines): this is the ssh that shows it here.
        var machine: String? = nil
        /// Runs in tmux on this Mac (SBLocalTmux): the id of the tmux session (sb-<id>) the terminal shows.
        var tmux: String? = nil
        /// The model of its last answer and the folder it last worked in (from its transcript).
        var model: String? = nil
        var lastCwd: String? = nil
    }

    private static let lock = NSLock()
    private static var slowCache: [Int: (at: Double, cwd: String?, branch: String?)] = [:]
    private static var transcriptCache: [String: (path: String, mtime: Double, title: String?, model: String?, cwd: String?)] = [:]

    /// The agents running in terminals with these tty names (one per terminal: the oldest).
    static func agents(onTTYs ttys: [String]) -> [Agent] {
        var devToTTY: [UInt32: String] = [:]
        for t in ttys { if let d = SBProcesses.deviceOf(ttyPath: t) { devToTTY[d] = t } }
        guard !devToTTY.isEmpty else { return [] }
        // A session in tmux on this Mac: the terminal runs tmux's client, the agent runs on the
        // pane's terminal. That pane counts as the terminal that shows it.
        var paneDevs: [UInt32: String] = [:]
        let snap = SBLocalTmux.snapshot()
        for (client, id) in snap.clients {
            guard let cd = SBProcesses.deviceOf(ttyPath: client), let tty = devToTTY[cd],
                  let pane = snap.panes[id], let pd = SBProcesses.deviceOf(ttyPath: pane), devToTTY[pd] == nil else { continue }
            devToTTY[pd] = tty
            paneDevs[pd] = id
        }
        var inTmux: [String: String] = [:]
        var best: [String: (pid: pid_t, kind: String, args: [String], env: [String: String])] = [:]
        var remote: [String: (pid: pid_t, a: SBMachines.Attached)] = [:]
        for pid in SBProcesses.allPIDs() {
            guard let dev = SBProcesses.ttyDevice(pid), let tty = devToTTY[dev],
                  let (args, env) = SBProcesses.argsAndEnv(pid) else { continue }
            // A session on another machine: the ssh that shows it.
            if let a = SBMachines.parseAttach(args) {
                if let cur = remote[tty], cur.pid < pid { continue }
                remote[tty] = (pid, a)
                continue
            }
            guard let kind = SBProcesses.agentKind(args) else { continue }
            if let cur = best[tty], cur.pid < pid { continue }
            best[tty] = (pid, kind, args, env)
            inTmux[tty] = paneDevs[dev]
        }
        let now = Date().timeIntervalSince1970
        lock.lock()
        let live = Set(best.values.map { Int($0.pid) })
        slowCache = slowCache.filter { live.contains($0.key) }
        lock.unlock()
        var out: [Agent] = []
        for (tty, p) in best {
            let pid = Int(p.pid)
            let loginDir = loginOf(kind: p.kind, p.env)
            let argSid = sessionIDArgument(kind: p.kind, p.args)
            let fileSid = liveSessionID(kind: p.kind, loginDir: loginDir, pid: p.pid, env: p.env)
            let sid = fileSid ?? argSid
            lock.lock()
            var slow = slowCache[pid]
            lock.unlock()
            if slow == nil || now - slow!.at >= 30 {
                let cwd = SBProcesses.cwd(p.pid)
                slow = (now, cwd, SBProcesses.gitBranch(cwd))
                lock.lock()
                slowCache[pid] = slow
                lock.unlock()
            }
            let pi = p.kind == "pi" ? piSession(sid) : nil
            let t: (title: String?, mtime: Double?) = p.kind == "claude" ? transcript(sid) : p.kind == "agy" ? (agyTitle(sid), agyMtime(sid))
                : p.kind == "pi" ? (pi?.title, pi?.mtime) : (nil, nil)
            let more: (model: String?, cwd: String?) = p.kind == "claude" ? transcriptDetails(sid) : p.kind == "pi" ? (pi?.model, nil) : (nil, nil)
            out.append(Agent(pid: pid, kind: p.kind, tty: tty, loginDir: loginDir, sid: sid, cwd: slow?.cwd,
                             branch: slow?.branch, transcriptTitle: t.title, transcriptMtime: t.mtime,
                             tmux: inTmux[tty], model: more.model, lastCwd: more.cwd))
        }
        let machines = SBMachines.all
        for (tty, r) in remote where best[tty] == nil {
            let name = machines.first(where: { $0.host == r.a.host })?.name ?? r.a.host
            if r.a.kind == "pi" {
                // Pi there: it starts on the id Switchboard made (--session-id), with the login it was given.
                // Its session file stays there: the name is the one you gave, its screen says how it is.
                out.append(Agent(pid: Int(r.pid), kind: "pi", tty: tty, loginDir: SBLogins.norm(r.a.login), sid: r.a.sid,
                                 cwd: r.a.folder, branch: nil, transcriptTitle: nil, transcriptMtime: nil, machine: name))
                continue
            }
            if r.a.kind != "claude" {
                // Codex, Grok or Antigravity there: its own id once the helper there found it
                // (until then the terminal is the session). Its history syncs back, its screen is here.
                // Resumed (reopened, or moved there): it runs under its own id, the one it attached with.
                let sid = SBMachines.alias(host: r.a.host, r.a.sid) ?? (r.a.mode == "resume" ? r.a.sid : nil)
                out.append(Agent(pid: Int(r.pid), kind: r.a.kind, tty: tty, loginDir: SBLogins.norm(nil),
                                 sid: sid, cwd: r.a.folder, branch: nil,
                                 // A resumed one runs under its own id (no alias): its name is under that id.
                                 transcriptTitle: r.a.kind == "agy" ? SBMachines.title(host: r.a.host, sid ?? r.a.sid) : nil,
                                 transcriptMtime: nil, machine: name))
                continue
            }
            // Its conversation comes back here through the synced projects folder.
            let t = transcript(r.a.sid)
            let more = transcriptDetails(r.a.sid)
            out.append(Agent(pid: Int(r.pid), kind: "claude", tty: tty, loginDir: SBLogins.norm(r.a.login), sid: r.a.sid,
                             cwd: r.a.folder, branch: nil, transcriptTitle: t.title, transcriptMtime: t.mtime, machine: name,
                             model: more.model, lastCwd: more.cwd))
        }
        return out
    }

    /// The agents in terminals that are not Switchboard's (cmux, Terminal, an editor): one per
    /// terminal (the oldest), only those with a conversation id. Processes without a terminal
    /// (`claude -p`) are not sessions and are skipped; the Claude app's are in SBClaudeApp.
    static func agentsElsewhere(notOn ttys: [String]) -> [Agent] {
        // The agents in Switchboard's tmux on this Mac are its own sessions (shown or not).
        let ours = Set(ttys.compactMap { SBProcesses.deviceOf(ttyPath: $0) }).union(SBLocalTmux.paneDevices())
        var best: [UInt32: (pid: pid_t, kind: String, args: [String], env: [String: String])] = [:]
        for pid in SBProcesses.allPIDs() {
            guard let dev = SBProcesses.ttyDevice(pid), !ours.contains(dev),
                  let (args, env) = SBProcesses.argsAndEnv(pid), let kind = SBProcesses.agentKind(args) else { continue }
            if let cur = best[dev], cur.pid < pid { continue }
            best[dev] = (pid, kind, args, env)
        }
        return best.compactMap { dev, p in
            let pid = Int(p.pid)
            let loginDir = loginOf(kind: p.kind, p.env)
            let fileSid = liveSessionID(kind: p.kind, loginDir: loginDir, pid: p.pid, env: p.env)
            guard let sid = fileSid ?? sessionIDArgument(kind: p.kind, p.args) else { return nil }
            let pi = p.kind == "pi" ? piSession(sid) : nil
            let t: (title: String?, mtime: Double?) = p.kind == "claude" ? transcript(sid) : p.kind == "pi" ? (pi?.title, pi?.mtime) : (nil, nil)
            return Agent(pid: pid, kind: p.kind, tty: "dev:\(dev)", loginDir: loginDir, sid: sid, cwd: SBProcesses.cwd(p.pid),
                         branch: nil, transcriptTitle: t.title, transcriptMtime: t.mtime)
        }
    }

    /// The folder that has the .codex, .grok and .gemini folders of the agents on this Mac: the
    /// home folder, or SWITCHBOARD_AGENT_HOME (a test copy, with stand-ins for the agents).
    static let agentHome: String = {
        let h = ProcessInfo.processInfo.environment["SWITCHBOARD_AGENT_HOME"] ?? ""
        return h.isEmpty ? SBPaths.home : SBPaths.expand(h)
    }()

    /// The conversation an agent process runs now, from a file it keeps: Claude's session file,
    /// Antigravity's presence lock, Codex's thread lock, Grok's list of running sessions.
    /// A new Codex or Grok session has no id on its command line, so this is how its row gets one.
    static func liveSessionID(kind: String, loginDir: String, pid: pid_t, env: [String: String] = [:]) -> String? {
        switch kind {
        case "claude": return claudeSessionFile(loginDir, Int(pid))
        case "agy": return SBProcesses.agyConversation(pid)
        case "codex": return codexSession(pid, env)
        case "grok": return grokSession(pid)
        case "pi": return piSessionID(pid, env)
        default: return nil
        }
    }

    /// The login an agent process runs with. Pi's Claude login is PI_CLAUDE_CODE_CONFIG_DIR (the
    /// pi-claude-code extension passes it on as CLAUDE_CONFIG_DIR), else the one it inherited.
    static func loginOf(kind: String, _ env: [String: String]) -> String {
        if kind == "pi", let d = env["PI_CLAUDE_CODE_CONFIG_DIR"], !d.isEmpty { return SBLogins.norm(d) }
        return SBLogins.norm(env["CLAUDE_CONFIG_DIR"])
    }

    // MARK: Pi

    /// Pi's sessions: ~/.pi/agent/sessions/--<folder>--/<time>_<id>.jsonl.
    static var piRoot: String { agentHome + "/.pi/agent/sessions" }

    /// The conversation a Pi process runs. Switchboard starts Pi with --session-id <id> and the same
    /// id in SWITCHBOARD_PI_SESSION: on a Mac Pi blanks its command line, its environment stays.
    /// Else (a Pi you started yourself): the newest session file of its folder since it started.
    static func piSessionID(_ pid: pid_t, _ env: [String: String]) -> String? {
        if let s = env["SWITCHBOARD_PI_SESSION"], SBConversation.safeID(s) { return s }
        guard let cwd = SBProcesses.cwd(pid), let started = SBProcesses.startTime(pid) else { return nil }
        let dir = piRoot + "/--" + String(cwd.drop(while: { $0 == "/" })).replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-") + "--"
        let fm = FileManager.default
        var best: (id: String, mtime: Double)?
        for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".jsonl") {
            guard let us = f.firstIndex(of: "_"),
                  let m = ((try? fm.attributesOfItem(atPath: dir + "/" + f))?[.modificationDate] as? Date)?.timeIntervalSince1970,
                  m >= started - 2, best == nil || m > best!.mtime else { continue }
            let id = String(f[f.index(after: us)...].dropLast(".jsonl".count))
            if SBConversation.safeID(id) { best = (id, m) }
        }
        return best?.id
    }

    nonisolated(unsafe) private static var piPaths: [String: (path: String?, at: Double)] = [:]
    nonisolated(unsafe) private static var piCache: [String: (mtime: Double, title: String?, model: String?)] = [:]

    /// A Pi conversation's file on this Mac.
    static func piFile(_ sid: String) -> String? {
        guard SBConversation.safeID(sid) else { return nil }
        let fm = FileManager.default
        let now = Date().timeIntervalSince1970
        lock.lock()
        let hit = piPaths[sid]
        lock.unlock()
        if let p = hit?.path, fm.fileExists(atPath: p) { return p }
        if let hit, hit.path == nil, now - hit.at < 10 { return nil }   // looked a moment ago
        let suffix = "_" + sid + ".jsonl"
        var found: String?
        for d in (try? fm.contentsOfDirectory(atPath: piRoot)) ?? [] {
            if let f = ((try? fm.contentsOfDirectory(atPath: piRoot + "/" + d)) ?? []).first(where: { $0.hasSuffix(suffix) }) {
                found = piRoot + "/" + d + "/" + f
                break
            }
        }
        lock.lock()
        if piPaths.count > 200 { piPaths = [:] }
        piPaths[sid] = (found, now)
        lock.unlock()
        return found
    }

    private static let piNameRE = try! NSRegularExpression(pattern: #""type":"session_info"[^\n]*?"name":"((?:[^"\\]|\\.)*)""#)

    /// A Pi conversation's name (/name, --name: its last session_info), the model of its last
    /// answer, and when its file last changed.
    static func piSession(_ sid: String?) -> (title: String?, model: String?, mtime: Double)? {
        guard let sid, let path = piFile(sid),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let m = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 else { return nil }
        lock.lock()
        let hit = piCache[sid]
        lock.unlock()
        if let hit, hit.mtime == m { return (hit.title, hit.model, m) }
        var title: String?, model: String?
        if let fh = FileHandle(forReadingAtPath: path) {
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            // The name is near the start (--name) or anywhere after it (/name): the start and the end.
            let head = String(decoding: (try? fh.read(upToCount: 65_536)) ?? Data(), as: UTF8.self)
            try? fh.seek(toOffset: size > 300_000 ? size - 300_000 : 0)
            let tail = size > 65_536 ? String(decoding: fh.readDataToEndOfFile(), as: UTF8.self) : ""
            try? fh.close()
            title = lastMatch(piNameRE, tail) ?? lastMatch(piNameRE, head)
            model = lastMatch(modelRE, tail) ?? lastMatch(modelRE, head)
        }
        lock.lock()
        if piCache.count > 200 { piCache = [:] }
        piCache[sid] = (m, title, model)
        lock.unlock()
        return (title, model, m)
    }

    nonisolated(unsafe) private static var codexIDs: [pid_t: (locks: [String], id: String?, at: Double)] = [:]

    /// The Codex conversation of a Codex process: the thread it keeps a lock on, once that thread
    /// has its file (Codex writes it with the first message). A sub-agent's thread counts as the
    /// conversation it belongs to. Without a lock: the conversation Codex's own list says the
    /// process started (`codexThread(startedBy:)`). Nil until then.
    static func codexSession(_ pid: pid_t, _ env: [String: String] = [:]) -> String? {
        let locks = SBProcesses.codexThreads(pid)
        let now = Date().timeIntervalSince1970
        lock.lock()
        let hit = codexIDs[pid]
        lock.unlock()
        if let hit, hit.locks == locks, hit.id != nil || now - hit.at < 5 { return hit.id }
        var best: (id: String, mtime: Double)?
        for l in locks {
            guard let path = SBConversation.localFile(kind: "codex", sid: l) else { continue }
            let root = codexRoot(path) ?? l
            let mtime = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            if best == nil || mtime > best!.mtime { best = (root, mtime) }
        }
        // Codex on this Mac often keeps no lock in the terminal's process tree (its app server holds
        // it), so most Codex sessions here never got an id, and once closed they could not be
        // resumed: "No way to resume this session" (Calvin, 2026-12-29, "canvas").
        let id = best?.id ?? codexThread(startedBy: pid, env: env)
        lock.lock()
        if codexIDs.count > 40 { codexIDs = codexIDs.filter { SBProcesses.isAlive(Int($0.key)) } }
        codexIDs[pid] = (locks, id, now)
        lock.unlock()
        return id
    }

    /// One of Codex's own databases: <CODEX_HOME>/<name>_<n>.sqlite (the highest n). "state" lists
    /// the conversations (table threads); "logs" has a line for each step, with its conversation.
    static func codexDB(_ name: String, _ env: [String: String] = [:]) -> String? {
        let home = env["CODEX_HOME"].flatMap { $0.isEmpty ? nil : SBPaths.expand($0) } ?? agentHome + "/.codex"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        let pre = name + "_"
        let best = names.compactMap { n -> (Int, String)? in
            guard n.hasPrefix(pre), n.hasSuffix(".sqlite"), let v = Int(n.dropFirst(pre.count).dropLast(7)) else { return nil }
            return (v, home + "/" + n)
        }.max { $0.0 < $1.0 }
        return best?.1
    }

    /// Conversations a person started in Codex (not `codex exec`, not sub-agents) in a folder,
    /// with when each started and last changed. Archived ones too: they still resume.
    static func codexThreads(cwd: String, env: [String: String] = [:]) -> [(id: String, created: Double, updated: Double)] {
        guard let path = codexDB("state", env), let db = SBHistory.open(path, readOnly: true) else { return [] }
        defer { sqlite3_close(db) }
        var out: [(id: String, created: Double, updated: Double)] = []
        SBHistory.query(db, """
            select id, created_at, updated_at from threads
            where cwd = ? and source not like '{%' and source != 'exec'
            """, [cwd]) { row in
            let id = SBHistory.text(row, 0)
            if !id.isEmpty { out.append((id, sqlite3_column_double(row, 1), sqlite3_column_double(row, 2))) }
        }
        return out
    }

    /// The conversation a Codex process started: Codex makes it in the process's folder when it
    /// starts (within a second or two); the one made closest to the start, within a minute.
    static func codexThread(startedBy pid: pid_t, env: [String: String]) -> String? {
        guard let start = SBProcesses.startTime(pid), let cwd = SBProcesses.cwd(pid) else { return nil }
        return codexThreads(cwd: cwd, env: env)
            .filter { $0.created >= start - 5 && $0.created <= start + 60 }
            .min { abs($0.created - start) < abs($1.created - start) }?.id
    }

    /// The conversation of a closed Codex row that never learned its id: the one Codex made in its
    /// folder when the row first showed. Else (a row that resumed an older conversation) the only
    /// older one of that folder that Codex's log shows at work while the row was open. Not sure: nil.
    static func codexThread(cwd: String, from: Double, to: Double) -> String? {
        let all = codexThreads(cwd: cwd)
        if let made = all.filter({ $0.created >= from - 10 && $0.created <= from + 60 })
            .min(by: { abs($0.created - from) < abs($1.created - from) }) { return made.id }
        let older = all.filter { $0.created < from && $0.updated >= from }
        guard !older.isEmpty, let path = codexDB("logs"), let db = SBHistory.open(path, readOnly: true) else { return nil }
        defer { sqlite3_close(db) }
        let busy = older.filter { t in
            var hit = false
            SBHistory.query(db, "select 1 from logs where thread_id = ? and ts between ? and ? limit 1",
                            [t.id, Int64(from), Int64(to)]) { _ in hit = true }
            return hit
        }
        return busy.count == 1 ? busy[0].id : nil
    }

    /// The conversation a Codex file belongs to (its first line, session_meta: session_id).
    static func codexRoot(_ path: String) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 1 << 20), let nl = head.firstIndex(of: 0x0A),
              let j = try? JSONSerialization.jsonObject(with: head[..<nl]) as? [String: Any],
              let id = (j["payload"] as? [String: Any])?["session_id"] as? String, !id.isEmpty else { return nil }
        return id
    }

    nonisolated(unsafe) private static var grokActive: (mtime: Double, list: [(sid: String, pid: Int)]) = (-1, [])

    /// The Grok conversation of a Grok process: Grok lists its running sessions with their
    /// process in ~/.grok/active_sessions.json.
    static func grokSession(_ pid: pid_t) -> String? {
        let path = agentHome + "/.grok/active_sessions.json"
        let mtime = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        lock.lock()
        var active = grokActive
        lock.unlock()
        if active.mtime != mtime {
            let rows = (FileManager.default.contents(atPath: path).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[String: Any]]) ?? []
            active = (mtime, rows.compactMap { r in
                guard let s = r["session_id"] as? String, !s.isEmpty, let p = (r["pid"] as? NSNumber)?.intValue else { return nil }
                return (s, p)
            })
            lock.lock()
            grokActive = active
            lock.unlock()
        }
        guard !active.list.isEmpty else { return nil }
        if let hit = active.list.first(where: { $0.pid == Int(pid) }) { return hit.sid }
        // The process Grok names may be a child of the one on the terminal.
        let family = Set(SBProcesses.withChildren(pid).map(Int.init))
        return active.list.first(where: { family.contains($0.pid) })?.sid
    }

    /// Antigravity's own name for a conversation on this Mac (its /rename). Its annotations file
    /// first: Antigravity writes a /rename there at once, while a long-running Antigravity can
    /// keep the old title in conversation_summaries.db for days. Then the summaries database.
    static func agyTitle(_ sid: String?) -> String? {
        guard let sid else { return nil }
        return agyAnnotationTitle(sid) ?? agySummaryTitle(sid)
    }

    /// The title in ~/.gemini/antigravity-cli/annotations/<id>.pbtxt (`title:"…"`, protobuf text
    /// format). Read again only when that file changes.
    nonisolated(unsafe) private static var agyAnnotations: [String: (at: Double, title: String?)] = [:]
    static func agyAnnotationTitle(_ sid: String) -> String? {
        guard isUUID(sid) else { return nil }
        let path = SBPaths.home + "/.gemini/antigravity-cli/annotations/" + sid + ".pbtxt"
        guard let at = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?.timeIntervalSince1970 else { return nil }
        lock.lock()
        let cached = agyAnnotations[sid]
        lock.unlock()
        if let cached, cached.at == at { return cached.title }
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let title = pbtxtString([UInt8](data), field: "title")?
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let t = (title?.isEmpty ?? true) ? nil : title
        lock.lock()
        agyAnnotations[sid] = (at, t)
        lock.unlock()
        return t
    }

    /// The string value of a top-level `field:"…"` in protobuf text format, with its escapes
    /// (\" \\ \' \n \r \t, octal \ooo and hex \xHH bytes of UTF-8) undone.
    static func pbtxtString(_ b: [UInt8], field: String) -> String? {
        let key = [UInt8](field.utf8)
        var i = 0
        while i < b.count {
            // The field name (not the end of a longer name: "subtitle"), then spaces, ':' and '"'.
            let p = i > 0 ? b[i - 1] : 0x20
            let wordBefore = (0x30...0x39).contains(p) || (0x41...0x5A).contains(p) || (0x61...0x7A).contains(p) || p == 0x5F
            if !wordBefore, i + key.count < b.count, Array(b[i..<(i + key.count)]) == key {
                var j = i + key.count
                while j < b.count, b[j] == 0x20 { j += 1 }
                if j < b.count, b[j] == 0x3A {
                    j += 1
                    while j < b.count, b[j] == 0x20 { j += 1 }
                    if j < b.count, b[j] == 0x22 {
                        j += 1
                        var out: [UInt8] = []
                        while j < b.count, b[j] != 0x22 {
                            if b[j] == 0x5C, j + 1 < b.count {
                                j += 1
                                let c = b[j]
                                switch c {
                                case 0x6E: out.append(0x0A); j += 1
                                case 0x72: out.append(0x0D); j += 1
                                case 0x74: out.append(0x09); j += 1
                                case 0x78:   // \xHH
                                    var v = 0, n = 0
                                    j += 1
                                    while n < 2, j < b.count, let d = Int(String(UnicodeScalar(b[j])), radix: 16) { v = v * 16 + d; j += 1; n += 1 }
                                    out.append(UInt8(v & 0xFF))
                                case 0x30...0x37:   // \ooo
                                    var v = 0, n = 0
                                    while n < 3, j < b.count, (0x30...0x37).contains(b[j]) { v = v * 8 + Int(b[j] - 0x30); j += 1; n += 1 }
                                    out.append(UInt8(v & 0xFF))
                                default: out.append(c); j += 1
                                }
                            } else {
                                out.append(b[j]); j += 1
                            }
                        }
                        return String(decoding: out, as: UTF8.self)
                    }
                }
            }
            i += 1
        }
        return nil
    }

    /// The title in Antigravity's conversation_summaries.db. Read again only when that file
    /// changes, and on the next look when it could not be read.
    nonisolated(unsafe) private static var agyTitles: (at: Double, titles: [String: String]) = (0, [:])
    static func agySummaryTitle(_ sid: String) -> String? {
        let db = SBPaths.home + "/.gemini/antigravity-cli/conversation_summaries.db"
        let at = [db, db + "-wal"].compactMap {
            (try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date)?.timeIntervalSince1970
        }.max() ?? 0
        guard at > 0 else { return nil }
        lock.lock()
        let cached = agyTitles
        lock.unlock()
        if cached.at == at { return cached.titles[sid] }
        var found: [String: String] = [:]
        var complete = false
        func read(_ path: String, _ flags: Int32) {
            found = [:]
            var handle: OpaquePointer?
            defer { sqlite3_close(handle) }
            guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else { return }
            sqlite3_busy_timeout(handle, 500)
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(handle, "select conversation_id, title from conversation_summaries where title != ''", -1, &stmt, nil) == SQLITE_OK else { return }
            var rc = sqlite3_step(stmt)
            while rc == SQLITE_ROW {
                if let a = sqlite3_column_text(stmt, 0), let b = sqlite3_column_text(stmt, 1) {
                    let title = String(cString: b).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    if !title.isEmpty { found[String(cString: a)] = title }
                }
                rc = sqlite3_step(stmt)
            }
            complete = rc == SQLITE_DONE
        }
        read(db, SQLITE_OPEN_READONLY)
        // A WAL database whose -wal and -shm files are gone (Antigravity's SQLite deletes them when
        // it closes) does not open read-only: "unable to open database file", nearly every time.
        // Then all of it is in the database file itself: read that file as it is.
        if !complete, !FileManager.default.fileExists(atPath: db + "-wal") {
            read("file:" + db + "?immutable=1", SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)
        }
        // Busy or not readable just now: the titles read before stay, and the next look tries again.
        guard complete else { return cached.titles[sid] }
        lock.lock()
        agyTitles = (at, found)
        lock.unlock()
        return found[sid]
    }

    /// When an Antigravity CLI conversation last changed (its database and its log).
    static func agyMtime(_ sid: String?) -> Double? {
        guard let sid else { return nil }
        let base = SBPaths.home + "/.gemini/antigravity-cli/conversations/" + sid + ".db"
        let times = [base, base + "-wal"].compactMap {
            (try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date)?.timeIntervalSince1970
        }
        return times.max()
    }

    /// The conversation id in an agent's command line: claude --resume / --session-id <uuid>,
    /// codex resume <id>, opencode --session / -s <id>, agy --conversation <id>.
    static func sessionIDArgument(kind: String, _ args: [String]) -> String? {
        var found: String?
        for (i, a) in args.enumerated() {
            let next = i + 1 < args.count ? args[i + 1] : nil
            switch kind {
            case "claude":
                if a == "--resume" || a == "--session-id", let n = next, isUUID(n) { found = n }
                for pre in ["--resume=", "--session-id="] where a.hasPrefix(pre) && isUUID(String(a.dropFirst(pre.count))) {
                    found = String(a.dropFirst(pre.count))
                }
            case "codex":
                if a == "resume", let n = next, !n.hasPrefix("-"), n.count >= 8 { found = n }
            case "grok":
                if a == "--resume" || a == "-r", let n = next, !n.hasPrefix("-") { found = n }
            case "agy":
                if a == "--conversation", let n = next, !n.hasPrefix("-") { found = n }
                if a.hasPrefix("--conversation=") { found = String(a.dropFirst("--conversation=".count)) }
            case "pi":
                if a == "--session-id" || a == "--session", let n = next, !n.hasPrefix("-"), SBConversation.safeID(n) { found = n }
            case "opencode":
                if a == "--session" || a == "-s", let n = next, !n.hasPrefix("-") { found = n }
                if a.hasPrefix("--session=") { found = String(a.dropFirst("--session=".count)) }
            default:
                break
            }
        }
        return found
    }

    /// A process of this agent kind running this conversation, on a terminal that is not one
    /// of `notOn` (tty devices). `hint` (the pid last seen) is checked first.
    static func findAgent(kind: String, sid: String, notOn: Set<UInt32>, hint: Int?) -> Int? {
        // An agent in Switchboard's tmux on this Mac is not elsewhere: attaching shows it.
        let notOn = notOn.union(SBLocalTmux.paneDevices())
        func matches(_ pid: pid_t) -> Bool {
            if let dev = SBProcesses.ttyDevice(pid), notOn.contains(dev) { return false }
            guard let (args, env) = SBProcesses.argsAndEnv(pid), SBProcesses.agentKind(args) == kind else { return false }
            if sessionIDArgument(kind: kind, args) == sid { return true }
            if kind == "pi" { return env["SWITCHBOARD_PI_SESSION"] == sid }
            return kind == "claude" && claudeSessionFile(SBLogins.norm(env["CLAUDE_CONFIG_DIR"]), Int(pid)) == sid
        }
        if let h = hint, h > 0, SBProcesses.isAlive(h), matches(pid_t(h)) { return h }
        return SBProcesses.allPIDs().first(where: matches).map(Int.init)
    }

    static func isUUID(_ s: String) -> Bool {
        s.range(of: #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#, options: .regularExpression) != nil
    }

    /// Claude writes <config>/sessions/<pid>.json with the live session id.
    static func claudeSessionFile(_ loginDir: String, _ pid: Int) -> String? {
        let path = SBPaths.expand(loginDir) + "/sessions/\(pid).json"
        return (SBFiles.readJSON(path) as? [String: Any])?["sessionId"] as? String
    }

    /// All logins share one projects folder (~/.claude-ccl/projects links to ~/.claude/projects).
    /// A test copy can use its own (SWITCHBOARD_CLAUDE_PROJECTS), so moving a session to another
    /// folder never touches the real conversations.
    static var projectRoots: [String] {
        if let p = ProcessInfo.processInfo.environment["SWITCHBOARD_CLAUDE_PROJECTS"], !p.isEmpty { return [p] }
        var seen = Set<String>()
        var out: [String] = []
        for d in SBLogins.dirs {
            let p = (SBPaths.expand(d) + "/projects" as NSString).resolvingSymlinksInPath
            if seen.insert(p).inserted { out.append(p) }
        }
        return out
    }

    /// Every transcript file by conversation id, from one pass over the project folders: one
    /// listing per folder, where looking up each of ~500 conversations alone checked every
    /// project folder for it (tens of thousands of file checks a minute).
    static func transcriptIndex() -> [String: String] {
        let fm = FileManager.default
        var out: [String: String] = [:]
        for root in projectRoots {
            for dir in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
                for f in (try? fm.contentsOfDirectory(atPath: root + "/" + dir)) ?? [] where f.hasSuffix(".jsonl") {
                    let sid = String(f.dropLast(6))
                    if out[sid] == nil { out[sid] = root + "/" + dir + "/" + f }
                }
            }
        }
        return out
    }

    /// The transcript file of a conversation id.
    static func transcriptPath(_ sid: String) -> String? {
        let fm = FileManager.default
        for root in projectRoots {
            for dir in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
                let f = root + "/" + dir + "/" + sid + ".jsonl"
                if fm.fileExists(atPath: f) { return f }
            }
        }
        return nil
    }

    /// The /rename name of a Claude conversation (read from the end of its transcript)
    /// and when the transcript last changed.
    static func transcript(_ sid: String?) -> (title: String?, mtime: Double?) {
        guard let sid else { return (nil, nil) }
        lock.lock()
        var hit = transcriptCache[sid]
        lock.unlock()
        let fm = FileManager.default
        if hit == nil || !fm.fileExists(atPath: hit!.path) {
            guard let p = transcriptPath(sid) else { return (nil, nil) }
            hit = (p, 0, nil, nil, nil)
        }
        guard var h = hit,
              let attrs = try? fm.attributesOfItem(atPath: h.path),
              let m = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 else { return (hit?.title, nil) }
        if m != h.mtime, let fh = FileHandle(forReadingAtPath: h.path) {
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            try? fh.seek(toOffset: size > 300_000 ? size - 300_000 : 0)
            let tail = String(decoding: fh.readDataToEndOfFile(), as: UTF8.self)
            try? fh.close()
            if let title = lastCustomTitle(tail) { h.title = title }
            if let model = lastMatch(modelRE, tail) { h.model = model }
            if let cwd = lastMatch(cwdRE, tail) { h.cwd = cwd }
            h.mtime = m
        }
        lock.lock()
        transcriptCache[sid] = h
        lock.unlock()
        return (h.title, m)
    }

    private static let customTitleRE = try! NSRegularExpression(pattern: #""customTitle":"((?:[^"\\]|\\.)*)""#)
    private static let modelRE = try! NSRegularExpression(pattern: #""model":"(claude-[A-Za-z0-9.\[\]-]+)""#)
    private static let cwdRE = try! NSRegularExpression(pattern: #""cwd":"((?:[^"\\]|\\.)*)""#)

    private static func lastMatch(_ re: NSRegularExpression, _ text: String) -> String? {
        guard let m = re.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(("\"" + text[r] + "\"").utf8), options: .fragmentsAllowed)) as? String
    }

    /// The model of a Claude conversation's last answer and the folder it last worked in
    /// (read with `transcript`, from the same end of the file).
    static func transcriptDetails(_ sid: String?) -> (model: String?, cwd: String?) {
        guard let sid else { return (nil, nil) }
        _ = transcript(sid)
        lock.lock()
        defer { lock.unlock() }
        return (transcriptCache[sid]?.model, transcriptCache[sid]?.cwd)
    }

    /// "claude-opus-5-5" → "Opus 5.5", "claude-sonnet-4-5-20250929" → "Sonnet 4.5".
    static func modelName(_ id: String?) -> String? {
        guard var s = id, s.hasPrefix("claude-") else { return nil }
        var long = ""
        if let r = s.range(of: "[1m]") { s.removeSubrange(r); long = " 1M" }
        let parts = s.dropFirst("claude-".count).split(separator: "-").map(String.init)
            .filter { !($0.count == 8 && Int($0) != nil) }
        guard let name = parts.first, !name.isEmpty else { return nil }
        let version = parts.dropFirst().joined(separator: ".")
        return name.prefix(1).uppercased() + name.dropFirst() + (version.isEmpty ? "" : " " + version) + long
    }

    static func lastCustomTitle(_ text: String) -> String? {
        let ms = customTitleRE.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard let m = ms.last, let r = Range(m.range(at: 1), in: text) else { return nil }
        let raw = "\"" + text[r] + "\""
        return (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed)) as? String
    }

    /// Claude's own name for a copy it makes of a conversation: "<its first message> (Branch)",
    /// "Branched session (Branch 2)". Claude Code copies a conversation to a new id when it
    /// resumes under another account (a login switch), and on /branch without a name. That
    /// name is not the one the conversation had: it never replaces the name of a session.
    static func isAutoBranchTitle(_ t: String?) -> Bool {
        guard let t else { return false }
        return t.range(of: #"^.+ \(Branch(?: \d+)?\)$"#, options: .regularExpression) != nil
    }

    private static let forkedFromRE = try! NSRegularExpression(pattern: #""forkedFrom":\{"sessionId":"([0-9a-f-]{36})""#)

    /// The conversation a Claude conversation is a copy of ("forkedFrom" on its first messages),
    /// read from the start of its transcript.
    static func forkedFrom(_ sid: String) -> String? {
        guard let f = transcriptPath(sid), let fh = FileHandle(forReadingAtPath: f) else { return nil }
        defer { try? fh.close() }
        let head = String(decoding: fh.readData(ofLength: 2_000_000), as: UTF8.self)
        guard let m = forkedFromRE.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
              let r = Range(m.range(at: 1), in: head) else { return nil }
        return String(head[r])
    }

    /// Find a Claude conversation on this Mac by its id: its folder, title, first ask
    /// and the account it last ran with.
    typealias Conversation = (cwd: String?, title: String?, firstAsk: String?, account: String?)

    static func lookupConversation(_ sid: String, path: String? = nil) -> Conversation? {
        guard let f = path ?? transcriptPath(sid), let fh = FileHandle(forReadingAtPath: f) else { return nil }
        defer { try? fh.close() }
        let size = (try? FileManager.default.attributesOfItem(atPath: f)[.size] as? NSNumber)?.uint64Value ?? 0
        let head = String(decoding: fh.readData(ofLength: 400_000), as: UTF8.self)
        try? fh.seek(toOffset: size > 2_000_000 ? size - 2_000_000 : 0)
        let tail = String(decoding: fh.readDataToEndOfFile(), as: UTF8.self)
        var cwd: String?, title: String?, owner: String?, firstAsk: String?
        for line in SBScreen.lines(head) + SBScreen.lines(tail) {
            guard line.contains("\"cwd\"") || line.contains("\"customTitle\"") || line.contains("\"accountUuid\"")
                    || line.contains("\"type\":\"user\"") else { continue }
            guard let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            cwd = (j["cwd"] as? String) ?? cwd
            title = (j["customTitle"] as? String) ?? title
            if firstAsk == nil, j["type"] as? String == "user",
               let text = (j["message"] as? [String: Any])?["content"] as? String {
                let t = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                if !t.isEmpty && !t.hasPrefix("<") { firstAsk = String(t.prefix(70)) }
            }
            owner = (j["accountUuid"] as? String) ?? owner      // the last one wins: the login it ran with last
        }
        return (cwd, title, firstAsk, owner)
    }

    // MARK: Summaries (Haiku)

    /// The summary each session waits for now (session key → summary key), so a queued
    /// request for an older screen of the session is skipped.
    final class SummaryWants: @unchecked Sendable {
        static let shared = SummaryWants()
        private let lock = NSLock()
        private var bySession: [String: String] = [:]
        func set(_ session: String, _ key: String) { lock.lock(); bySession[session] = key; lock.unlock() }
        func wanted(_ key: String) -> Bool { lock.lock(); defer { lock.unlock() }; return bySession.values.contains(key) }
    }

    static let summaryQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .utility
        return q
    }()

    /// The summary prompt: in switchboard-rules.json, which the Switchboard node on another machine reads too.
    static var prompt: String { SBRules.summaryPrompt }

    /// Environment for programs we start: the app's, without terminal-session variables,
    /// with the usual tool folders on PATH.
    static func toolEnv(dropping: Set<String> = []) -> [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CMUX_") && !dropping.contains($0.key) }
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", SBPaths.home + "/.local/bin"]
        let path = (extra + (env["PATH"] ?? "").split(separator: ":").map(String.init)).filter { !$0.contains("cmux") }
        var seen = Set<String>()
        env["PATH"] = path.filter { seen.insert($0).inserted }.joined(separator: ":")
        return env
    }

    /// Run a program; its output, or nil after `timeout` seconds or on failure to start.
    static func run(_ exe: String, _ args: [String], input: String? = nil, env: [String: String]? = nil, timeout: Double = 10) -> (code: Int32, out: String)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = env ?? toolEnv()
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let inPipe = Pipe()
        p.standardInput = input == nil ? FileHandle.nullDevice : inPipe
        do { try p.run() } catch { return nil }
        if let input {
            DispatchQueue.global(qos: .utility).async {
                inPipe.fileHandleForWriting.write(Data(input.utf8))
                try? inPipe.fileHandleForWriting.close()
            }
        }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Ask Haiku what the end of a terminal says (no MCP, no hooks).
    static func summarize(_ tail: String) -> SBSummary? {
        guard let out = ask("haiku", prompt + tail, timeout: 90),
              let open = out.firstIndex(of: "{"), let close = out.lastIndex(of: "}"), open < close else { return nil }
        return try? JSONDecoder().decode(SBSummary.self, from: Data(out[open...close].utf8))
    }

    // MARK: The login for Switchboard's own Claude calls

    private static let ownLock = NSLock()
    /// Plan usage per login, as the panel shows it ({"h5": {"p"}, "wk": {"p"}}).
    private static var ownUsage: [String: [String: Any]] = [:]
    /// When each login last answered "you've hit your limit".
    private static var ownOut: [String: Double] = [:]
    private static var lastLogin: String?
    /// The login the last call used.
    static var ownLast: String? { ownLock.lock(); defer { ownLock.unlock() }; return lastLogin }

    static func setOwnUsage(_ usage: [String: Any]) {
        ownLock.lock(); defer { ownLock.unlock() }
        ownUsage = usage.compactMapValues { $0 as? [String: Any] }
    }

    /// The logins to try, most room first: the lowest weekly use, logins at 100% (5-hour or
    /// weekly) last. A login that hit its limit in the last 15 minutes is left out.
    static func ownLogins() -> [String] {
        ownLock.lock(); defer { ownLock.unlock() }
        let now = Date().timeIntervalSince1970
        func pct(_ d: String, _ k: String) -> Int? { (ownUsage[d]?[k] as? [String: Any])?["p"] as? Int }
        func full(_ d: String) -> Bool { (pct(d, "h5") ?? 0) >= 100 || (pct(d, "wk") ?? 0) >= 100 }
        return SBLogins.dirs.enumerated()
            .filter { now - (ownOut[$0.element] ?? 0) > 900 }
            .sorted { a, b in
                let ka = (full(a.element) ? 1 : 0, pct(a.element, "wk") ?? 100, a.offset)
                let kb = (full(b.element) ? 1 : 0, pct(b.element, "wk") ?? 100, b.offset)
                return ka < kb
            }
            .map(\.element)
    }

    /// Run `claude -p` on the login with the most room. When a login is at its limit (or not
    /// signed in), the next one takes the call. The output, or nil.
    static func ask(_ model: String, _ input: String, timeout: Double) -> String? {
        let env = ProcessInfo.processInfo.environment
        let claude = env["SWITCHBOARD_OWN_CLAUDE"].flatMap { $0.isEmpty ? nil : $0 } ?? SBPaths.home + "/.local/bin/claude"
        for login in ownLogins() {
            var e = toolEnv(dropping: ["CLAUDE_CONFIG_DIR", "ANTHROPIC_API_KEY"])
            if login != "~/.claude" { e["CLAUDE_CONFIG_DIR"] = SBPaths.expand(login) }
            guard let r = run(claude, ["-p", "--model", model, "--no-session-persistence", "--setting-sources", "", "--strict-mcp-config"],
                              input: input, env: e, timeout: timeout) else { return nil }
            let low = r.out.lowercased()
            if r.code != 0 && (low.contains("limit") || low.contains("not logged in") || low.contains("/login")) {
                ownLock.lock(); ownOut[login] = Date().timeIntervalSince1970; ownLock.unlock()
                continue
            }
            ownLock.lock(); lastLogin = login; ownLock.unlock()
            return r.out
        }
        return nil
    }

    // MARK: Plan usage per login

    static func keychainService(_ loginDir: String) -> String {
        if loginDir == "~/.claude" { return "Claude Code-credentials" }
        let full = SBPaths.expand(loginDir)
        let hash = SHA256.hash(data: Data(full.utf8)).map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-" + hash.prefix(8)
    }

    /// What one read of a login found.
    struct UsageRead {
        /// Plan usage ({"h5": {"p", "r"}, "wk": {"p", "r"}, "rs"}); nil when the API did not answer.
        var usage: [String: Any]?
        /// When the sign-in ends (refreshTokenExpiresAt, epoch seconds), if the keychain says.
        var signInEnds: Double?
        /// The API refused a token that is not out of date: the sign-in stopped working.
        var refused = false
    }

    /// Plan usage of one login, read with the token Claude Code keeps in the keychain, and when
    /// its sign-in ends. Never refreshes the token: Claude Code does that. Nil when the keychain
    /// has no sign-in for the login. Reads only the token and the two times, never prints them.
    static func fetchUsage(_ loginDir: String) -> UsageRead? {
        guard let r = run("/usr/bin/security", ["find-generic-password", "-s", keychainService(loginDir), "-w"], timeout: 5),
              let j = try? JSONSerialization.jsonObject(with: Data(SBScreen.strip(r.out).utf8)) as? [String: Any],
              let oauth = j["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String else { return nil }
        func secs(_ x: Any?) -> Double? { (x as? NSNumber).map { $0.doubleValue / 1000 } }
        var read = UsageRead(signInEnds: secs(oauth["refreshTokenExpiresAt"]))
        // A token past its time is only stale: Claude Code gets a new one when it next runs.
        let fresh = secs(oauth["expiresAt"]).map { $0 > Date().timeIntervalSince1970 + 60 } ?? false
        // cedar_ember: the limit resets the account has left. Only Claude Code's own client
        // name gets them (another name gets "ineligible: surface").
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!)
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("claude-cli/2.1.280 (external, cli)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 8
        let sem = DispatchSemaphore(value: 0)
        var body: Data?
        var status = 0
        URLSession.shared.dataTask(with: req) { d, resp, _ in
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 { body = d }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 10)
        if (status == 401 || status == 403) && fresh { read.refused = true }
        guard let body, let d = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return read }
        func part(_ x: Any?) -> Any {
            guard let x = x as? [String: Any], let u = x["utilization"] as? Double else { return NSNull() }
            return ["p": Int(u.rounded()), "r": x["resets_at"] ?? NSNull()]
        }
        // Resets left: [label, ends at, usable now, kind], one per reset.
        var resets: [[Any]] = []
        if let g = d["cedar_ember"] as? [String: Any], g["eligible"] as? Bool == true {
            let now = ISO8601DateFormatter()
            for x in g["grants"] as? [[String: Any]] ?? [] {
                // "week": a reset of the whole week. Else the model it is for (a model launch's
                // reset, which clears less), or "other".
                let label = x["label"] as? String ?? ""
                let kind = (x["clears"] as? [String] ?? []).contains("seven_day") ? "week"
                    : ["Fable", "Opus", "Sonnet", "Haiku"].first { label.contains($0) } ?? "other"
                let left = x["resets_left"] as? Int ?? 0
                let ends = x["ends_at"] as? String
                if left < 1 { continue }
                if let ends, let t = now.date(from: ends.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)), t < Date() { continue }
                for _ in 0..<left { resets.append([label, ends ?? NSNull(), x["usable_now"] as? Bool ?? false, kind]) }
            }
        }
        read.usage = ["h5": part(d["five_hour"]), "wk": part(d["seven_day"]), "rs": resets]
        return read
    }

    // MARK: Artifact links

    private static let artifactRE = try! NSRegularExpression(pattern: #"https://claude\.ai/(?:code/)?artifact/[A-Za-z0-9-]{10,}"#)

    /// Find artifact links in each tracked session's transcript, once per new byte, and
    /// record them with the session's login (so the link opener routes old links too).
    static func indexArtifacts(_ sessions: [(sid: String, loginDir: String?)]) {
        var offsets = (SBFiles.readJSON(SBPaths.artifactOffsets) as? [String: Int]) ?? [:]
        var known = Set<String>()
        if let text = try? String(contentsOfFile: SBPaths.artifacts, encoding: .utf8) {
            for line in SBScreen.lines(text) {
                if let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let id = j["id"] as? String { known.insert(id) }
            }
        }
        var new: [[String: Any]] = []
        let now = Int(Date().timeIntervalSince1970)
        let paths = transcriptIndex()
        for (sid, loginDir) in sessions {
            guard let f = paths[sid],
                  let size = (try? FileManager.default.attributesOfItem(atPath: f)[.size] as? NSNumber)?.intValue else { continue }
            let start = offsets[f] ?? 0
            guard size > start, let fh = FileHandle(forReadingAtPath: f) else { continue }
            try? fh.seek(toOffset: UInt64(start))
            while true {
                let chunk = fh.readData(ofLength: 8 << 20)
                if chunk.isEmpty { break }
                let text = String(decoding: chunk, as: UTF8.self)
                for m in artifactRE.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    guard let r = Range(m.range, in: text) else { continue }
                    let url = String(text[r])
                    let id = String(url.split(separator: "/").last ?? "")
                    if known.insert(id).inserted {
                        new.append(["url": url, "id": id, "login_dir": loginDir ?? NSNull(), "session_id": sid, "source": "transcript", "at": now])
                    }
                }
            }
            try? fh.close()
            offsets[f] = size
        }
        if !new.isEmpty {
            let lines = new.compactMap { try? JSONSerialization.data(withJSONObject: $0) }.map { String(decoding: $0, as: UTF8.self) + "\n" }.joined()
            if let fh = FileHandle(forWritingAtPath: SBPaths.artifacts) {
                fh.seekToEndOfFile()
                fh.write(Data(lines.utf8))
                try? fh.close()
            } else {
                FileManager.default.createFile(atPath: SBPaths.artifacts, contents: Data(lines.utf8))
            }
        }
        SBFiles.writeJSON(offsets, SBPaths.artifactOffsets)
    }

    /// Artifact links per conversation id, oldest first.
    static func artifactsBySession() -> [String: [String]] {
        guard let text = try? String(contentsOfFile: SBPaths.artifacts, encoding: .utf8) else { return [:] }
        var out: [String: [String]] = [:]
        for line in SBScreen.lines(text) {
            guard let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let sid = j["session_id"] as? String, let url = j["url"] as? String else { continue }
            out[sid, default: []].append(url)
        }
        return out
    }

    // MARK: The old helper

    /// Stop the Python session helper (~/code/session-inbox/server.py) if it runs: this
    /// app does its work now, and two writers would fight over the registry. Only a
    /// Python process whose script is that file is stopped.
    static func stopOldHelper() {
        var pids: [pid_t] = []
        for pid in SBProcesses.allPIDs() where pid != getpid() && isOldHelper(pid) { pids.append(pid) }
        guard !pids.isEmpty else { return }
        pids.forEach { kill($0, SIGTERM) }
        for _ in 0..<30 {
            if !pids.contains(where: { SBProcesses.isAlive(Int($0)) }) { return }
            usleep(100_000)
        }
        pids.forEach { kill($0, SIGKILL) }
    }

    static func isOldHelper(_ pid: pid_t) -> Bool {
        guard let (args, _) = SBProcesses.argsAndEnv(pid), args.count >= 2,
              (args[0] as NSString).lastPathComponent.lowercased().hasPrefix("python"),
              let script = args.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return false }
        let path = SBPaths.home + "/code/session-inbox/server.py"
        if script == path || (script as NSString).resolvingSymlinksInPath == path { return true }
        return script == "server.py" && isInSessionInbox(pid)
    }

    private static func isInSessionInbox(_ pid: pid_t) -> Bool {
        (SBProcesses.cwd(pid) ?? "").hasSuffix("/code/session-inbox")
    }
}
