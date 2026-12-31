import AppKit
import CryptoKit
import Foundation
import GhosttyKit
import Network

/// The Switchboard iPhone app's way in: it sees every session, reads the conversations,
/// and types into them, from anywhere on your Tailscale network.
///
/// - A WebSocket server on port 4480 (SWITCHBOARD_REMOTE_PORT). Only this Mac
///   (loopback) and Tailscale devices of this Mac's own Tailscale login get in
///   (`tailscale whois`); everyone else on the network or the tailnet is cut off at once.
/// - The phone then signs in with its Simplero login (the mobile API key). The Mac asks
///   Simplero who that is (GET /api/mobile/v1/users/me) and lets in only its owner: the
///   first Simplero person who connects from one of your devices (remote.json).
/// - Messages are JSON. Phone → Mac: hello, watch, screen (on/off), send, keys, op, new,
///   put (a file from the phone, in parts: photos, videos, files; send and new name them),
///   devcheck (a dev page did not load in the phone's browser: does this Mac reach it? SBDevProxy).
///   A send with a "cid" (the phone's id for the message) is typed once: the phone sends it
///   again until it hears the answer, and the Mac answers a repeat without typing it again.
///   Mac → phone: welcome / denied, sessions (the full list first, then only changed rows
///   and the keys that left), conv (the watched conversation: the end first, then what is
///   added), screen (the watched terminal, while the phone shows it), moved (the watched
///   session's key changed), r (the answer to a request with an id).
/// - Protocol v2 (`version`): the welcome also has the Board's columns, Class and Labels, usage,
///   moves and deploys (`parts`), and `sessions` has each again when it changed. `op` does every
///   action of the sidebar's menus (`ops`). A phone reads only the fields it knows.
/// - Conversations: Claude's, Codex's, Grok's and Antigravity's (welcome "conv"), also of sessions
///   on another machine (read there over ssh). A Codex, Grok or Antigravity session with no file
///   after about 10 s gets a conv with "none": the phone shows its terminal until the file comes.
@MainActor
final class SBRemote {
    static let shared = SBRemote()

    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var timer: Timer?
    private var pushScheduled = false
    private var startedListening = false

    private static let env = ProcessInfo.processInfo.environment
    static let port = UInt16(env["SWITCHBOARD_REMOTE_PORT"] ?? "") ?? 4480
    /// A test copy listens on 127.0.0.1 only.
    static let loopbackOnly = env["SWITCHBOARD_REMOTE_LOOPBACK"] != nil
    /// Simplero hosts whose sign-ins count: production, plus a development host for a test copy.
    static let servers: [String] = ["https://simplero.com"] + [env["SWITCHBOARD_REMOTE_SIMPLERO"]].compactMap { $0 }.filter { !$0.isEmpty }
    static let ownerFile = SBPaths.data + "/remote.json"
    static let conversationQueue = DispatchQueue(label: "switchboard.remote.conversations", qos: .utility)
    /// Conversations on other machines (ssh, slow): apart, so they never hold up the ones here.
    static let remoteConversationQueue = DispatchQueue(label: "switchboard.remote.conversations.ssh", qos: .utility, attributes: .concurrent)

    struct Person: Codable, Equatable {
        var id: Int
        var name: String
        var server: String
    }

    final class Client: @unchecked Sendable {
        let conn: NWConnection
        var person: Person?
        var device = ""
        var watch: Watch?
        var helloSeen = false
        /// Each session row as this phone last got it, so later messages carry only the changes
        /// (a working session changes every second; the whole list every time would be a lot on cellular).
        var sentRows: [String: Data] = [:]
        /// The other parts of the list (usage, machines, the Board's columns, …) as this phone last
        /// got them, by name: each goes again only when it changed.
        var sentParts: [String: Data] = [:]
        /// Files coming from the phone, by upload id: where each one goes and the part expected next.
        var uploads: [String: (path: String, next: Int, size: Int)] = [:]
        init(_ conn: NWConnection) { self.conn = conn }
    }

    /// The session the phone has open: its conversation and its terminal screen.
    final class Watch: @unchecked Sendable {
        var key: String
        var surface: String?
        var sid: String?
        var reader: SBConversation.Reader?
        var busy = false
        var lookedAt: Double = 0
        /// Codex, Grok, Antigravity: the agent whose file the reader reads, since when the Mac
        /// looks for it, whether the phone heard there is none, and the last read over ssh.
        var kind: String?
        var since = Date().timeIntervalSince1970
        var noneSent = false
        var polledAt: Double = 0
        var screen = ""
        /// The phone shows the terminal (its Terminal view, or a session with no conversation).
        var wantsScreen: Bool
        init(key: String, surface: String?, screen: Bool = true) {
            self.key = key
            self.surface = surface
            self.wantsScreen = screen
        }
    }

    // MARK: Start

    func start() {
        guard !startedListening, UserDefaults.standard.object(forKey: "SwitchboardRemote") as? Bool != false else { return }
        startedListening = true
        listen()
        // The phone's in-app browser for dev pages goes through this Mac (SBDevProxy).
        SBDevProxy.shared.start()
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { _ in
            MainActor.assumeIsolated { SBRemote.shared.pollWatches() }
        }
    }

    private func listen() {
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 1 << 20
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        let port = NWEndpoint.Port(rawValue: Self.port)!
        let made: NWListener?
        if Self.loopbackOnly {
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
            made = try? NWListener(using: params)
        } else {
            made = try? NWListener(using: params, on: port)
        }
        guard let l = made else { retryListen(); return }
        l.newConnectionHandler = { conn in
            Task { @MainActor in SBRemote.shared.accept(conn) }
        }
        l.stateUpdateHandler = { state in
            Task { @MainActor in
                if case .failed = state {
                    // The port is still held (the app before an update is still quitting): try again.
                    l.cancel()
                    if SBRemote.shared.listener === l { SBRemote.shared.listener = nil }
                    SBRemote.shared.retryListen()
                }
            }
        }
        listener = l
        l.start(queue: .main)
    }

    private func retryListen() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            MainActor.assumeIsolated { if SBRemote.shared.listener == nil { SBRemote.shared.listen() } }
        }
    }

    // MARK: Connections

    enum Peer {
        case loopback
        case tailscale(String)
    }

    /// Who may connect at all: this Mac, or a Tailscale address (100.64.0.0/10, fd7a:115c:a1e0::/48).
    nonisolated static func peer(_ endpoint: NWEndpoint) -> Peer? {
        guard case let .hostPort(host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let a):
            let b = [UInt8](a.rawValue)
            guard b.count == 4 else { return nil }
            if b[0] == 127 { return .loopback }
            if b[0] == 100 && (b[1] & 0xC0) == 64 { return .tailscale("\(b[0]).\(b[1]).\(b[2]).\(b[3])") }
            return nil
        case .ipv6(let a):
            let b = [UInt8](a.rawValue)
            guard b.count == 16 else { return nil }
            if a.isLoopback { return .loopback }
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF {
                return peer(.hostPort(host: .ipv4(IPv4Address(Data(b[12..<16]))!), port: 1))
            }
            if b.starts(with: [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]) {
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                var raw = in6_addr()
                withUnsafeMutableBytes(of: &raw) { $0.copyBytes(from: b) }
                inet_ntop(AF_INET6, &raw, &buf, socklen_t(buf.count))
                return .tailscale(String(cString: buf))
            }
            return nil
        default:
            return nil
        }
    }

    private func accept(_ conn: NWConnection) {
        guard Self.peer(conn.endpoint) != nil else { conn.cancel(); return }
        let c = Client(conn)
        clients[ObjectIdentifier(c)] = c
        conn.stateUpdateHandler = { [weak c] state in
            Task { @MainActor in
                guard let c else { return }
                switch state {
                case .failed, .cancelled: SBRemote.shared.drop(c)
                default: break
                }
            }
        }
        conn.start(queue: .main)
        receive(c)
        // Sign in within 30 s (Simplero may be slow), or the connection closes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak c] in
            MainActor.assumeIsolated {
                if let c, c.person == nil { SBRemote.shared.deny(c, "Signing in took too long. Try again.") }
            }
        }
    }

    private func drop(_ c: Client) {
        c.watch = nil
        clients.removeValue(forKey: ObjectIdentifier(c))
    }

    private func receive(_ c: Client) {
        c.conn.receiveMessage { data, context, _, error in
            Task { @MainActor in
                let shared = SBRemote.shared
                guard shared.clients[ObjectIdentifier(c)] != nil else { return }
                if error != nil { c.conn.cancel(); shared.drop(c); return }
                if let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
                   meta.opcode == .close {
                    c.conn.cancel(); shared.drop(c); return
                }
                shared.receive(c)
                if let data, let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    shared.handle(c, msg)
                }
            }
        }
    }

    private func send(_ c: Client, _ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "message", metadata: [meta])
        c.conn.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func deny(_ c: Client, _ why: String) {
        send(c, ["t": "denied", "why": why])
        // A proper close (policy violation), so the phone does not just retry.
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        meta.closeCode = .protocolCode(.policyViolation)
        let context = NWConnection.ContentContext(identifier: "close", metadata: [meta])
        c.conn.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated {
                    c.conn.cancel()
                    SBRemote.shared.drop(c)
                }
            }
        })
    }

    private func reply(_ c: Client, _ msg: [String: Any], ok: Bool, _ text: String, extra: [String: Any] = [:]) {
        guard let id = msg["id"] else { return }
        send(c, ["t": "r", "id": id, "ok": ok, "msg": text].merging(extra) { a, _ in a })
    }

    // MARK: Signing in

    private func handle(_ c: Client, _ msg: [String: Any]) {
        let t = msg["t"] as? String ?? ""
        if t == "hello" {
            guard !c.helloSeen else { return }
            c.helloSeen = true
            Task { await signIn(c, msg) }
            return
        }
        guard c.person != nil else { return }
        switch t {
        case "ping": send(c, ["t": "pong"])
        case "watch": watch(c, msg)
        case "screen":
            c.watch?.wantsScreen = msg["on"] as? Bool ?? true
            c.watch?.screen = ""
            pollWatch(c)
        case "send": sendText(c, msg)
        case "keys": keys(c, msg)
        case "new": newSession(c, msg)
        case "put": put(c, msg)
        case "op": op(c, msg)
        case "search": search(c, msg)
        case "route": route(c, msg)
        case "devcheck": devCheck(c, msg)
        default: reply(c, msg, ok: false, "Unknown request “\(t)”.")
        }
    }

    private func signIn(_ c: Client, _ msg: [String: Any]) async {
        guard let key = msg["key"] as? String, !key.isEmpty else { return deny(c, "Sign in with Simplero first.") }
        let server = (msg["server"] as? String ?? "https://simplero.com").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard Self.servers.contains(server) else { return deny(c, "This Mac does not take sign-ins from \(server).") }
        c.device = String((msg["device"] as? String ?? "phone").prefix(80))

        // The device must be yours on Tailscale (or this Mac itself).
        guard let peer = Self.peer(c.conn.endpoint) else { return deny(c, "Not on Tailscale.") }
        if case .tailscale(let ip) = peer {
            let ok = await Task.detached(priority: .userInitiated) { Self.sameTailscaleOwner(ip) }.value
            guard ok else { return deny(c, "This device does not belong to this Mac's Tailscale login.") }
        }

        // Then the Simplero login must be the Mac's owner.
        let person: Person
        switch await Self.whoIs(key: key, server: server) {
        case .person(let p): person = p
        case .rejected: return deny(c, "Simplero did not accept the sign-in. Sign out and sign in again.")
        case .unreachable: return deny(c, "The Mac could not reach Simplero to check your sign-in. Try again in a moment.")
        }
        var owner = Self.readOwner()
        if owner == nil {
            owner = person
            Self.writeOwner(person)
        }
        guard let owner, owner.id == person.id, owner.server == person.server else {
            return deny(c, "This Mac's Switchboard belongs to \(owner?.name ?? "someone else")'s Simplero login.")
        }
        Self.rememberKey(key, person)
        c.person = person
        send(c, welcome(person, for: c))
        if let m = sessionsMessage(for: c) { send(c, m) }
    }

    enum Identity {
        case person(Person)
        case rejected
        case unreachable
    }

    private static var verified: [String: (person: Person, at: Double)] = [:]

    private static func keyHash(_ key: String, _ server: String) -> String {
        SHA256.hash(data: Data((server + " " + key).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Who a mobile API key belongs to, asked of Simplero at most every 6 hours. When
    /// Simplero cannot be reached, a key that worked in the last 30 days still does.
    static func whoIs(key: String, server: String) async -> Identity {
        let h = keyHash(key, server)
        let now = Date().timeIntervalSince1970
        if let hit = verified[h], now - hit.at < 6 * 3600 { return .person(hit.person) }
        var req = URLRequest(url: URL(string: server + "/api/mobile/v1/users/me")!)
        req.setValue(key, forHTTPHeaderField: "X-API-Key")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Switchboard/1", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 || status == 403 { return .rejected }
            guard status == 200, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = (j["id"] as? NSNumber)?.intValue else { return .unreachable }
            let p = Person(id: id, name: j["name"] as? String ?? "you", server: server)
            verified[h] = (p, now)
            return .person(p)
        } catch {
            if let known = knownKeys()[h], now - known.at < 30 * 86400 { return .person(known.person) }
            return .unreachable
        }
    }

    private struct OwnerFile: Codable {
        var owner: Person?
        /// Key hash → when Simplero last said it is the owner's.
        var keys: [String: Double]?
    }

    private static func readFile() -> OwnerFile {
        guard let d = FileManager.default.contents(atPath: ownerFile) else { return OwnerFile() }
        return (try? JSONDecoder().decode(OwnerFile.self, from: d)) ?? OwnerFile()
    }

    private static func writeFile(_ f: OwnerFile) {
        guard let d = try? JSONEncoder().encode(f) else { return }
        _ = SBFiles.writeAtomic(d, ownerFile)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ownerFile)
    }

    static func readOwner() -> Person? { readFile().owner }

    static func writeOwner(_ p: Person) {
        var f = readFile()
        f.owner = p
        writeFile(f)
    }

    private static func knownKeys() -> [String: (person: Person, at: Double)] {
        let f = readFile()
        guard let owner = f.owner else { return [:] }
        return (f.keys ?? [:]).mapValues { (owner, $0) }
    }

    private static func rememberKey(_ key: String, _ p: Person) {
        var f = readFile()
        var keys = f.keys ?? [:]
        keys[keyHash(key, p.server)] = Date().timeIntervalSince1970
        f.keys = keys
        writeFile(f)
    }

    // MARK: Tailscale

    nonisolated static let tailscale = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

    /// Run the Tailscale app's CLI. It acts as a command only when it sees a terminal (TERM).
    /// Without TERM, as in an app started from the Dock, it tries to start the Tailscale app
    /// and fails ("The Tailscale GUI failed to start"), so every check of a device said no.
    nonisolated static func runTailscale(_ args: [String]) -> (code: Int32, out: String)? {
        var env = SBBackground.toolEnv()
        if env["TERM"] == nil { env["TERM"] = "xterm-256color" }
        return SBBackground.run(tailscale, args, env: env, timeout: 8)
    }
    nonisolated(unsafe) private static var ownerCache: [String: (login: String, at: Double)] = [:]
    nonisolated private static let ownerLock = NSLock()

    /// True when the device at `ip` is signed in to Tailscale as the same person as this Mac.
    nonisolated static func sameTailscaleOwner(_ ip: String) -> Bool {
        guard let mine = login(of: nil), let theirs = login(of: ip) else { return false }
        return mine == theirs
    }

    /// The Tailscale login of a peer (`nil` ip: this Mac), cached for 10 minutes.
    nonisolated static func login(of ip: String?) -> String? {
        let key = ip ?? "self"
        let now = Date().timeIntervalSince1970
        ownerLock.lock()
        let hit = ownerCache[key]
        ownerLock.unlock()
        if let hit, now - hit.at < 600 { return hit.login }
        var login: String?
        if let ip {
            if let r = runTailscale(["whois", "--json", ip]), r.code == 0,
               let j = try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [String: Any] {
                login = (j["UserProfile"] as? [String: Any])?["LoginName"] as? String
            }
        } else if let r = runTailscale(["status", "--json", "--peers=false"]), r.code == 0,
                  let j = try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [String: Any],
                  let uid = ((j["Self"] as? [String: Any])?["UserID"] as? NSNumber)?.stringValue {
            login = ((j["User"] as? [String: Any])?[uid] as? [String: Any])?["LoginName"] as? String
        }
        guard let login, !login.isEmpty else { return nil }
        ownerLock.lock()
        ownerCache[key] = (login, now)
        ownerLock.unlock()
        return login
    }

    // MARK: What the phone gets

    /// The protocol's version. 2: the Board, logins with their usage, deploys, card notes, and
    /// every action of the sidebar's menus (`ops`). 3: Reopen in (`reopen_in`: machine, agent, login).
    /// A phone reads only the fields it knows.
    static let version = 3

    private func welcome(_ p: Person, for c: Client) -> [String: Any] {
        SBLogins.refresh()
        let logins = SBLogins.dirs.map { ["d": $0, "lg": SBLogins.short($0), "email": SBLogins.email($0)] }
        // The agents whose conversation this Mac sends, and the agents the phone may start.
        let agents = [["a": "claude", "n": "Claude"]] + ["codex", "grok", "agy"].compactMap { a in
            Switchboard.otherAgents[a].map { ["a": a, "n": $0.name] }
        }
        var m: [String: Any] = ["t": "welcome", "v": Self.version, "mac": Host.current().localizedName ?? "Mac", "user": p.name,
                                "logins": logins, "folders": folders(),
                                "conv": SBConversation.kinds, "agents": agents,
                                // The new-session form may offer "Keep running when Switchboard quits".
                                "tmux": SBLocalTmux.available]
        // The rest of the list's parts (the Board, usage, …): here once, then in `sessions` when they change.
        let payload = Switchboard.shared.sharedPayload()
        for (k, v) in parts(payload, rows: phoneRows(payload)) {
            m[k] = v
            c.sentParts[k] = try? JSONSerialization.data(withJSONObject: [v], options: [.sortedKeys])
        }
        return m
    }

    /// The other machines this Mac starts sessions on (machines.json): name, and whether it
    /// answered the last time Switchboard looked (null: not looked yet).
    private func machines() -> [[String: Any]] {
        SBMachines.all.map { m in
            ["n": m.name, "ok": SBMachines.status[m.name].map { $0.ok as Any } ?? NSNull()]
        }
    }

    /// Where new sessions usually start: the folders of recent sessions, the most recent first.
    private func folders() -> [String] { Switchboard.shared.usualFolders() }

    /// The rows the phone gets: not the Archive (search finds those), at most 150. Each with its
    /// card note on the Board ("cn") and the agents it can continue in ("ci"); without the
    /// panel's topics ("bt", "bl"), which the phone does not show.
    private func phoneRows(_ p: [String: Any]) -> [[String: Any]] {
        let sb = Switchboard.shared
        return ((p["s"] as? [[String: Any]]) ?? []).filter { $0["ar"] as? Bool != true }.prefix(150).map { r -> [String: Any] in
            var r = r
            for k in ["bt", "bl"] { r.removeValue(forKey: k) }
            if let k = r["k"] as? String {
                let note = SBBoard.shared.note(of: k)
                if !note.isEmpty { r["cn"] = note }
                let ci = SBContinue.targets(sb.entry(k))
                if !ci.isEmpty { r["ci"] = ci }
            }
            return r
        }
    }

    /// The list's other parts, by name. Each goes to a phone when it changed (null: it has none now).
    /// - use: each Claude login's usage ({h5: {p, r}, wk: {p, r}, rs, se, out}), lst: what each
    ///   login has left in words ("42% of the week left · resets Tue 4 PM"), lfull, lroom, lout,
    ///   lmw (Move all to: how many sessions of each login wait to move)
    /// - ause: Codex, Grok and Antigravity accounts ({id, n, pr, ag, em, wk, h5, wl, at, end})
    /// - board: the Board's columns ({i, n, c, prio, cnt}: cnt counts the phone's rows in it)
    /// - classes, labels: what Class and Labels offer
    /// - dep: the Deploy buttons; restore: sessions that vanished together ({n, at})
    /// - machines: the other machines ({n, ok})
    /// - dev: the dev-page proxy for the phone's browser ({host, port, tlds, roots}: SBDevProxy), null when it does not listen
    private func parts(_ p: [String: Any], rows: [[String: Any]]) -> [String: Any] {
        func lean(_ x: Any?) -> [String: Any] {
            var out: [String: Any] = [:]
            for (d, u) in (x as? [String: Any]) ?? [:] {
                guard var u = u as? [String: Any] else { continue }
                u.removeValue(forKey: "hist")
                out[d] = u
            }
            return out
        }
        let sb = Switchboard.shared
        var count: [String: Int] = [:]
        for r in rows { if let i = (r["bk"] as? [String: Any])?["i"] as? String { count[i, default: 0] += 1 } }
        let board = SBBoard.shared.phoneColumns.map { c -> [String: Any] in
            var c = c
            c["cnt"] = count[c["i"] as? String ?? ""] ?? 0
            return c
        }
        let ause = ((p["ause"] as? [[String: Any]]) ?? []).map { u -> [String: Any] in
            var u = u
            for k in ["hist", "ls", "cmd"] { u.removeValue(forKey: k) }
            return u
        }
        var lst: [String: Any] = [:]
        for d in SBLogins.dirs { lst[d] = sb.loginStanding(d) ?? NSNull() }
        return [
            "use": lean(p["use"]), "lst": lst,
            "lfull": p["lfull"] ?? [], "lroom": p["lroom"] ?? NSNull(), "lout": p["lout"] ?? [], "lmw": p["lmw"] ?? [:],
            "ause": ause, "board": board,
            "classes": p["classes"] ?? [], "labels": p["labels"] ?? [],
            "dep": p["dep"] ?? [], "restore": p["restore"] ?? NSNull(),
            "machines": machines(),
            "dev": SBDevProxy.shared.phoneInfo ?? NSNull(),
        ]
    }

    /// The sessions for one phone: everything the first time ("full"), then only the rows that
    /// changed and the keys that left the list, and the parts (`parts`) that changed. Nil when
    /// nothing changed.
    private func sessionsMessage(for c: Client, payload: [String: Any]? = nil) -> [String: Any]? {
        let p = payload ?? Switchboard.shared.sharedPayload()
        let rows = phoneRows(p)
        let full = c.sentRows.isEmpty
        var now: [String: Data] = [:]
        var changed: [[String: Any]] = []
        for r in rows {
            guard let k = r["k"] as? String, let d = try? JSONSerialization.data(withJSONObject: r, options: [.sortedKeys]) else { continue }
            now[k] = d
            if full || c.sentRows[k] != d { changed.append(r) }
        }
        let gone = c.sentRows.keys.filter { now[$0] == nil }
        var partsNow: [String: Any] = [:]
        for (k, v) in parts(p, rows: rows) {
            let d = try? JSONSerialization.data(withJSONObject: [v], options: [.sortedKeys])
            if full && c.sentParts[k] == nil || c.sentParts[k] != d {
                partsNow[k] = v
                c.sentParts[k] = d
            }
        }
        if !full && changed.isEmpty && gone.isEmpty && partsNow.isEmpty { return nil }
        c.sentRows = now
        var m: [String: Any] = ["t": "sessions", "full": full, "s": changed, "gone": Array(gone),
                                "at": Int(Date().timeIntervalSince1970)]
        for (k, v) in partsNow { m[k] = v }
        return m
    }

    /// The sidebar's data changed: tell the phones (at most a few times a second).
    func sessionsChanged() {
        guard !pushScheduled, clients.values.contains(where: { $0.person != nil }) else { return }
        pushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            MainActor.assumeIsolated {
                let shared = SBRemote.shared
                shared.pushScheduled = false
                let payload = Switchboard.shared.sharedPayload()
                for c in shared.clients.values where c.person != nil {
                    if let msg = shared.sessionsMessage(for: c, payload: payload) { shared.send(c, msg) }
                }
            }
        }
    }

    /// A dev page did not load in the phone's browser: does this Mac reach its host and port?
    /// ok, or the reason in words ("om01 does not answer on port 3051.").
    private func devCheck(_ c: Client, _ msg: [String: Any]) {
        let url = msg["url"] as? String ?? ""
        Task {
            let why = await SBDevProxy.shared.check(url)
            reply(c, msg, ok: why == nil, why ?? "")
        }
    }

    // MARK: The session the phone has open

    private func watch(_ c: Client, _ msg: [String: Any]) {
        guard let k = msg["k"] as? String, !k.isEmpty else { c.watch = nil; return }
        let screen = msg["screen"] as? Bool ?? true
        if let w = c.watch, w.key == k { w.wantsScreen = screen; return }
        c.watch = Watch(key: k, surface: msg["sf"] as? String, screen: screen)
        pollWatch(c)
    }

    private func pollWatches() {
        for c in clients.values where c.person != nil && c.watch != nil { pollWatch(c) }
    }

    /// The watched session's entry now. Its key changes when Claude starts a new
    /// conversation in the same terminal (or once a new session's id is known).
    private func entry(for w: Watch) -> SBEntry? {
        let sb = Switchboard.shared
        if let e = sb.entry(w.key) { return e }
        if let sf = w.surface, let e = sb.reg.sessions.values.first(where: { $0.isOpen && $0.surface_id == sf }) { return e }
        return sb.reg.sessions.values.first(where: { $0.was == w.key })
    }

    private func pollWatch(_ c: Client) {
        guard let w = c.watch else { return }
        guard let e = entry(for: w) else { return }
        if e.key != w.key {
            send(c, ["t": "moved", "from": w.key, "to": e.key])
            w.key = e.key
        }
        if e.isOpen, let sf = e.surface_id {
            w.surface = sf
            // The screen only while the phone shows it (it changes every second while the agent
            // works), and while there is no conversation to show instead.
            if w.wantsScreen || (e.agent != "claude" && w.reader == nil), let screen = SessionsAPI.activeText(sf), screen != w.screen {
                w.screen = screen
                send(c, ["t": "screen", "k": e.key, "text": screen])
            }
        }
        if let kind = e.agent, kind != "claude", SBConversation.kinds.contains(kind) { return pollOther(c, w, e, kind) }
        // The conversation: Claude's transcript.
        guard e.agent == "claude", let sid = e.session_id, !w.busy else { return }
        if w.sid != sid {
            w.sid = sid
            w.reader = nil
        }
        let now = Date().timeIntervalSince1970
        let key = e.key
        if let reader = w.reader {
            w.busy = true
            Self.conversationQueue.async {
                let changed = reader.poll()
                Task { @MainActor in
                    w.busy = false
                    guard c.watch === w, let changed, !changed.isEmpty else { return }
                    SBRemote.shared.send(c, ["t": "conv", "k": key, "items": changed.map(\.json)])
                }
            }
        } else if now - w.lookedAt > 3 {
            // No transcript yet (a new session writes it with the first message): look again in a moment.
            w.lookedAt = now
            w.busy = true
            Self.conversationQueue.async {
                let path = SBBackground.transcriptPath(sid)
                let reader = path.map { SBConversation.Reader(path: $0) }
                let items = reader?.start() ?? []
                Task { @MainActor in
                    w.busy = false
                    guard c.watch === w, w.sid == sid, let reader else { return }
                    w.reader = reader
                    SBRemote.shared.send(c, ["t": "conv", "k": key, "reset": true, "items": items.suffix(160).map(\.json)])
                }
            }
        }
    }

    /// The conversation of a Codex, Grok or Antigravity session: its file here, or for a session on
    /// another machine its file there, read over ssh (at most every 2 s). Until its id is known
    /// and its file is there, the phone shows the terminal; after about 10 s it hears "none".
    private func pollOther(_ c: Client, _ w: Watch, _ e: SBEntry, _ kind: String) {
        let now = Date().timeIntervalSince1970
        let sid = e.session_id
        if w.sid != sid || w.kind != kind {
            w.sid = sid
            w.kind = kind
            w.reader = nil
            w.lookedAt = 0
            w.since = now
            w.noneSent = false
        }
        let key = e.key
        if w.reader == nil, !w.noneSent, now - w.since >= 10 {
            w.noneSent = true
            send(c, ["t": "conv", "k": key, "reset": true, "items": [], "none": true])
        }
        guard !w.busy else { return }
        let remote = e.machine != nil
        let machine = SBMachines.named(e.machine)
        let queue = remote ? Self.remoteConversationQueue : Self.conversationQueue
        if let reader = w.reader {
            guard !remote || now - w.polledAt >= 2 else { return }
            w.polledAt = now
            w.busy = true
            queue.async {
                let changed = reader.poll()
                Task { @MainActor in
                    w.busy = false
                    guard c.watch === w, w.reader === reader, let changed, !changed.isEmpty else { return }
                    SBRemote.shared.send(c, ["t": "conv", "k": key, "items": changed.map(\.json)])
                }
            }
            return
        }
        // No file yet (a new session writes it with the first message): look again in a moment.
        guard let sid, now - w.lookedAt > 3, !remote || machine != nil else { return }
        w.lookedAt = now
        w.busy = true
        queue.async {
            let path: String?
            if let machine { path = SBConversation.remoteFile(machine, kind: kind, sid: sid) } else { path = SBConversation.localFile(kind: kind, sid: sid) }
            let reader = path.map { SBConversation.Reader(path: $0, kind: kind, machine: machine) }
            let items = reader?.start() ?? []
            Task { @MainActor in
                w.busy = false
                guard c.watch === w, w.sid == sid, w.kind == kind, let reader else { return }
                w.reader = reader
                w.polledAt = Date().timeIntervalSince1970
                SBRemote.shared.send(c, ["t": "conv", "k": key, "reset": true, "items": items.suffix(160).map(\.json)])
            }
        }
    }

    // MARK: Doing things

    private func liveSurface(_ c: Client, _ msg: [String: Any]) -> (SBEntry, String)? {
        guard let k = msg["k"] as? String else { reply(c, msg, ok: false, "Which session?"); return nil }
        let w = Watch(key: k, surface: msg["sf"] as? String)
        guard let e = entry(for: w), e.isOpen, let sf = e.surface_id, SessionsAPI.surface(id: sf) != nil else {
            reply(c, msg, ok: false, "That session is not running. Reopen it first.")
            return nil
        }
        return (e, sf)
    }

    /// Type a message into the session's terminal, then Enter (a paste, so line breaks stay in the message).
    /// Files from the phone (`put`) go below the message, as paths: for a session on another
    /// machine, Switchboard copies them there first.
    private func sendText(_ c: Client, _ msg: [String: Any]) {
        // A message the phone sends again (it did not hear the answer): answer, do not type it twice.
        let cid = (msg["cid"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
        if let cid, let seen = phoneSends[cid] {
            guard let typed = seen.text else { return reply(c, msg, ok: false, "Still sending it.", extra: ["busy": true]) }
            return reply(c, msg, ok: true, "Sent.", extra: ["text": typed, "dup": true])
        }
        let text = (msg["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let files = Self.phoneFiles(msg)
        guard !text.isEmpty || !files.isEmpty else { return reply(c, msg, ok: false, "Nothing to send.") }
        guard let k = msg["k"] as? String, let e = entry(for: Watch(key: k, surface: msg["sf"] as? String)) else {
            return reply(c, msg, ok: false, "That session is not running. Reopen it first.")
        }
        let sb = Switchboard.shared
        // Not running (Closed, Off, in the Archive): it starts here, out of sight, and the message
        // goes in once its agent shows the prompt. You do not reopen it first.
        var sf: String
        if e.isOpen, let s = e.surface_id, SessionsAPI.surface(id: s) != nil {
            sf = s
        } else {
            guard e.agent != "shell" else { return reply(c, msg, ok: false, "That terminal is closed. Reopen it on the Mac.") }
            let r = sb.wakeForPhone(e.key)
            guard r.ok, let s = r.surface else { return reply(c, msg, ok: false, r.message) }
            sf = s
        }
        let wait = sb.phoneMustWait(e.key), key = e.key, agent = e.agent ?? "claude"
        if let cid { notePhoneSend(cid, nil) }
        Task {
            let (paths, problem) = await Switchboard.shared.filesFor(surface: sf, files)
            guard let paths else {
                if let cid { phoneSends[cid] = nil }
                return reply(c, msg, ok: false, problem)
            }
            let all = Switchboard.firstMessage(text, files: paths)
            if wait {
                sb.typeForPhone(key, sf, all, agent: agent, sent: {
                    if let cid { self.notePhoneSend(cid, all) }
                    self.reply(c, msg, ok: true, "Started it and sent.", extra: ["text": all])
                }, failed: {
                    if let cid { self.phoneSends[cid] = nil }
                    self.reply(c, msg, ok: false, "It started, but its prompt did not show within 90 seconds. The message did not go yet.")
                })
                return
            }
            let ok = SessionsAPI.sendInput(sf, text: all, enter: true)
            if let cid {
                if ok { notePhoneSend(cid, all) } else { phoneSends[cid] = nil }
            }
            reply(c, msg, ok: ok, ok ? "Sent." : "That terminal is gone.", extra: ["text": all])
        }
    }

    /// The share sheet: {text, files, k?, cid?}. With "k", the same as `send`. Without, Switchboard
    /// decides where it goes (SBShareRoute): the reply names the session ("k", "name"), whether it
    /// started a new one ("started", "sf"), and why ("reason").
    private func route(_ c: Client, _ msg: [String: Any]) {
        if let k = msg["k"] as? String, !k.isEmpty { return sendText(c, msg) }
        let cid = (msg["cid"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
        if let cid, let seen = phoneSends[cid] {
            guard let typed = seen.text else { return reply(c, msg, ok: false, "Still sending it.", extra: ["busy": true]) }
            return reply(c, msg, ok: true, "Sent.", extra: ["text": typed, "dup": true])
        }
        let text = (msg["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let files = Self.phoneFiles(msg)
        guard !text.isEmpty || !files.isEmpty else { return reply(c, msg, ok: false, "Nothing to send.") }
        if let cid { notePhoneSend(cid, nil) }
        Task {
            let d = await SBShareRoute.route(text: text, files: files)
            if let cid {
                if d.ok { notePhoneSend(cid, d.message) } else { phoneSends[cid] = nil }
            }
            var extra: [String: Any] = ["reason": d.reason, "started": d.started]
            if let k = d.key { extra["k"] = k }
            if let n = d.name { extra["name"] = n }
            if let sf = d.surface { extra["sf"] = sf }
            if let t = d.text { extra["text"] = t }
            reply(c, msg, ok: d.ok, d.message, extra: extra)
        }
    }

    /// The phone's messages by their id ("cid"), for a day: what was typed (nil: still being typed).
    private var phoneSends: [String: (text: String?, at: Double)] = [:]

    private func notePhoneSend(_ cid: String, _ text: String?) {
        let now = Date().timeIntervalSince1970
        phoneSends = phoneSends.filter { now - $0.value.at < 86400 }
        phoneSends[cid] = (text, now)
    }

    // MARK: Files from the phone

    static let phoneDir = SBPaths.data + "/phone"
    /// A part is at most 1 MB as a message (maximumMessageSize): the phone sends 512 KB parts.
    static let maxPhoneFile = 500 << 20

    /// The files a request names: only files the phone sent (`put`), never any other file of this Mac.
    static func phoneFiles(_ msg: [String: Any]) -> [String] {
        let root = phoneDir + "/"
        return (msg["files"] as? [String] ?? []).filter { p in
            p.hasPrefix(root) && !p.contains("/../") && FileManager.default.fileExists(atPath: p)
        }
    }

    /// A safe file name: no folders, no hidden file, at most 120 characters.
    static func fileName(_ raw: String) -> String {
        var n = (raw as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while n.hasPrefix(".") { n.removeFirst() }
        if n.count > 120 {
            let ext = (n as NSString).pathExtension
            n = String(n.prefix(110)) + (ext.isEmpty ? "" : "." + ext)
        }
        return n.isEmpty ? "file" : n
    }

    /// One part of a file from the phone: {up: <its id>, name, seq: 0, 1, …, last, data: base64}.
    /// The reply to the last part carries the file's path here ("path").
    private func put(_ c: Client, _ msg: [String: Any]) {
        guard let up = (msg["up"] as? String)?.lowercased(), up.count == 36,
              up.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return reply(c, msg, ok: false, "Which file?") }
        let seq = (msg["seq"] as? NSNumber)?.intValue ?? -1
        guard let b64 = msg["data"] as? String, let data = Data(base64Encoded: b64) else {
            return reply(c, msg, ok: false, "That part of the file did not arrive whole.")
        }
        let fm = FileManager.default
        if seq == 0 {
            Self.cleanPhoneFiles()
            let dir = Self.phoneDir + "/" + up
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let path = dir + "/" + Self.fileName(msg["name"] as? String ?? "")
            guard fm.createFile(atPath: path, contents: nil) else { return reply(c, msg, ok: false, "The Mac could not save the file.") }
            c.uploads[up] = (path, 0, 0)
        }
        guard var u = c.uploads[up], u.next == seq else {
            c.uploads[up] = nil
            return reply(c, msg, ok: false, "A part of the file went missing. Send it again.")
        }
        u.size += data.count
        guard u.size <= Self.maxPhoneFile else {
            c.uploads[up] = nil
            try? fm.removeItem(atPath: (u.path as NSString).deletingLastPathComponent)
            return reply(c, msg, ok: false, "That file is too big (more than 500 MB).")
        }
        guard let h = FileHandle(forWritingAtPath: u.path) else { c.uploads[up] = nil; return reply(c, msg, ok: false, "The Mac could not save the file.") }
        h.seekToEndOfFile()
        h.write(data)
        h.closeFile()
        u.next += 1
        if msg["last"] as? Bool == true {
            c.uploads[up] = nil
            reply(c, msg, ok: true, "Saved.", extra: ["path": u.path])
        } else {
            c.uploads[up] = u
            reply(c, msg, ok: true, "")
        }
    }

    /// Files from the phone stay a week (a session may read them again later), then go.
    private static func cleanPhoneFiles() {
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-7 * 86400)
        for d in (try? fm.contentsOfDirectory(atPath: phoneDir)) ?? [] {
            let p = phoneDir + "/" + d
            if let at = (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date, at < old { try? fm.removeItem(atPath: p) }
        }
    }

    /// Key names the phone can press, as Ghostty `text:` actions (Zig string escapes).
    static let keyText: [String: String] = [
        "esc": "\\x1b", "enter": "\\r", "tab": "\\t", "shift-tab": "\\x1b[Z", "backspace": "\\x7f", "space": " ",
        "up": "\\x1b[A", "down": "\\x1b[B", "right": "\\x1b[C", "left": "\\x1b[D", "ctrl-c": "\\x03",
    ]

    private func keys(_ c: Client, _ msg: [String: Any]) {
        guard let (_, sf) = liveSurface(c, msg), let s = SessionsAPI.surface(id: sf)?.surface else { return }
        let names = msg["keys"] as? [String] ?? []
        for n in names {
            let text: String?
            if let t = Self.keyText[n] { text = t } else if n.count == 1, let ch = n.first, ch.isLetter || ch.isNumber, ch.isASCII { text = n } else { text = nil }
            guard let text else { return reply(c, msg, ok: false, "Unknown key “\(n)”.") }
            let action = "text:" + text
            _ = ghostty_surface_binding_action(s, action, UInt(action.utf8.count))
        }
        reply(c, msg, ok: true, "Sent.")
    }

    /// A new session, as the sidebar's new-session form starts it (`Switchboard.newSession`), with
    /// its first message and the files sent for it (`put`). With "machine", on that machine
    /// (machines.json): this Mac shows it over ssh. With "agent" (codex, grok, agy), that agent
    /// instead of Claude ("login" is only for Claude). "name": its name; "tmux": on this Mac in
    /// tmux (it keeps running when Switchboard quits); "col": its Board column, set once it shows.
    private func newSession(_ c: Client, _ msg: [String: Any]) {
        let agent = (msg["agent"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "claude"
        if agent != "claude" {
            guard Switchboard.otherAgents[agent] != nil else { return reply(c, msg, ok: false, "Switchboard cannot start “\(agent)”.") }
        } else {
            let login = msg["login"] as? String ?? "~/.claude"
            guard SBLogins.dirs.contains(login) else { return reply(c, msg, ok: false, "Unknown login \(login).") }
        }
        let col = (msg["col"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let col, !SBBoard.shared.columns.contains(where: { $0["id"] == col }) {
            return reply(c, msg, ok: false, "There is no such column on the Board.")
        }
        let prompt = (msg["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (msg["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var m: [String: Any] = ["agent": agent, "login": msg["login"] as? String ?? "~/.claude", "select": false,
                                // Only files the phone sent, never another file of this Mac.
                                "files": Self.phoneFiles(msg), "tmux": msg["tmux"] as? Bool == true]
        if !prompt.isEmpty { m["prompt"] = prompt }
        if !name.isEmpty { m["name"] = String(name.prefix(80)) }
        if let cwd = msg["cwd"] as? String, !cwd.isEmpty { m["cwd"] = cwd }
        if let machine = msg["machine"] as? String, !machine.isEmpty { m["machine"] = machine }
        Task {
            let r = await Switchboard.shared.newSession(m)
            reply(c, msg, ok: r.ok, r.message, extra: r.surface.map { ["sf": $0, "k": "surface:" + $0] } ?? [:])
            if r.ok, let col, let sf = r.surface { Self.putOnBoard(surface: sf, col: col) }
        }
    }

    /// A new session's Board column: once its row shows (up to 30 s), its card goes there. Its
    /// card follows it when its key changes later (SBBoard.follow).
    private static func putOnBoard(surface sf: String, col: String, tries: Int = 60) {
        let sb = Switchboard.shared
        if let e = sb.reg.sessions.values.first(where: { $0.isOpen && $0.surface_id == sf }) {
            SBBoard.shared.move(e.key, to: col)
            return
        }
        guard tries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            MainActor.assumeIsolated { putOnBoard(surface: sf, col: col, tries: tries - 1) }
        }
    }

    /// The sidebar's actions the phone offers, each the same code the Mac's own menus run.
    /// Nothing here moves the Mac's window.
    /// - Session ({k}): open, done, park, close, ack, rename {name}, restart, unarchive, forget,
    ///   pin, unpin, pin_off, cls {cls}, label {label}, switch {login}, continue_in {agent, login?},
    ///   move {cwd: folder | "#slot" | "@machine", now?}, move_cancel, resume_conv {key},
    ///   priority {on}, board_move {col | null: off the Board}, card_note {note}
    /// - Not one session: pin_order {keys}, move_all {from, to}, move_all_cancel {from},
    ///   new_shell {cwd?}, signin {login}, deploy {button: the Deploy button's id}, restore {keys?}
    /// - wake: start a session that does not run, out of sight (you began a message to it on the phone)
    static let ops: Set<String> = [
        "open", "done", "park", "close", "ack", "rename", "switch", "resume_conv",
        "restart", "unarchive", "forget", "pin", "unpin", "pin_off", "turn_off", "pin_order", "cls", "label",
        "continue_in", "move", "move_cancel", "priority", "board_move", "card_note",
        "move_all", "move_all_cancel", "new_shell", "signin", "deploy", "restore", "wake", "reopen_in",
    ]

    /// The phone's search, as ⌘O on the Mac: sessions by their titles, also the ones in the Archive
    /// (the list the phone has leaves those out). With "deep": also every conversation on this Mac
    /// that says the words ("Search inside all conversations"), with the words around the match.
    private func search(_ c: Client, _ msg: [String: Any]) {
        let q = (msg["q"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let deep = msg["deep"] as? Bool == true
        func lean(_ r: [String: Any]) -> [String: Any] {
            var r = r
            for k in ["bt", "bl", "lk", "pr", "op"] { r.removeValue(forKey: k) }
            return r
        }
        Task { @MainActor in
            guard !q.isEmpty else { return reply(c, msg, ok: true, "", extra: ["s": [], "conv": []]) }
            let rows = Switchboard.shared.search(q, limit: 40).map(lean)
            var conv: [[String: Any]] = []
            if deep {
                let r = await Switchboard.shared.searchConversations(q)
                conv = ((r["conv"] as? [[String: Any]]) ?? []).prefix(40).map(lean)
            }
            reply(c, msg, ok: true, "", extra: ["s": rows, "conv": conv])
        }
    }

    private func op(_ c: Client, _ msg: [String: Any]) {
        let name = msg["op"] as? String ?? ""
        guard Self.ops.contains(name) else { return reply(c, msg, ok: false, "The phone cannot do “\(name)”.") }
        if let (ok, text) = boardOrLogin(name, msg) {
            // Switch login while it works: "queued" says it waits for its turn to end ("ml" on its row too).
            let waits = name == "switch" && Switchboard.shared.loginMoves[msg["k"] as? String ?? ""] != nil
            return reply(c, msg, ok: ok, text, extra: name == "switch" ? ["queued": waits] : [:])
        }
        var m = msg
        m["focus"] = false
        // "id" is the phone's request id, never an op's own field: `dispatch` reads "id" as the
        // Deploy button (and as resume_id's conversation). A Deploy from the phone names its button
        // ("button"); with none it does nothing, never the first button.
        m.removeValue(forKey: "id")
        if name == "deploy" {
            guard let button = msg["button"] as? String, !button.isEmpty else { return reply(c, msg, ok: false, "Which Deploy button?") }
            m["id"] = button
        }
        Task {
            let (ok, text) = await Switchboard.shared.dispatch(m)
            reply(c, msg, ok: ok, text)
        }
    }

    /// The actions the Mac's menus do outside `Switchboard.dispatch`: the Board (priority, column,
    /// card note), Move all to, and Switch login while the session works (it switches when its
    /// turn ends, as Move all to does; the reply has "queued"). Nil: `dispatch` does it.
    private func boardOrLogin(_ name: String, _ msg: [String: Any]) -> (Bool, String)? {
        let sb = Switchboard.shared
        let k = msg["k"] as? String ?? ""
        switch name {
        case "priority", "board_move", "card_note":
            guard let e = sb.entry(k) else { return (false, "Unknown session.") }
            let shown = e.name ?? "This session"
            if name == "priority" {
                let on = msg["on"] as? Bool == true
                SBBoard.shared.setPriority(k, on)
                return (true, on ? "“\(shown)” is a priority." : "“\(shown)” is no longer a priority.")
            }
            if name == "card_note" {
                let note = String((msg["note"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000))
                SBBoard.shared.setNote(k, note)
                return (true, note.isEmpty ? "Note removed." : "Note saved.")
            }
            guard e.pinned == nil else { return (false, "“\(shown)” is pinned: it stays in Pinned on the Board.") }
            let col = (msg["col"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            guard let col else {
                SBBoard.shared.move(k, to: nil)
                return (true, "“\(shown)” is off the Board.")
            }
            guard let c = SBBoard.shared.columns.first(where: { $0["id"] == col }) else { return (false, "There is no such column on the Board.") }
            SBBoard.shared.move(k, to: col)
            return (true, "Moved to \(c["name"] ?? "the column").")
        case "move_all":
            let from = msg["from"] as? String ?? "", to = msg["to"] as? String ?? ""
            guard SBLogins.dirs.contains(from), SBLogins.dirs.contains(to) else { return (false, "Unknown login.") }
            guard from != to else { return (false, "That is the same login.") }
            let all = sb.loginSessions(from).count
            guard all > 0 else { return (false, "No sessions on \(SBLogins.short(from)).") }
            sb.moveAllSessions(from: from, to: to)
            let waiting = sb.loginMovesWaiting(from: from), moved = all - sb.loginSessions(from).count
            var parts: [String] = []
            if moved > 0 { parts.append("\(moved) moved to \(SBLogins.short(to))") }
            if waiting > 0 { parts.append("\(waiting) \(waiting == 1 ? "moves" : "move") when \(waiting == 1 ? "its" : "their") turn ends") }
            return (true, parts.isEmpty ? "Nothing could move now." : parts.joined(separator: ", ") + ".")
        case "move_all_cancel":
            let from = msg["from"] as? String ?? ""
            guard SBLogins.dirs.contains(from) else { return (false, "Unknown login.") }
            let waiting = sb.loginMovesWaiting(from: from)
            sb.cancelLoginMoves(from: from)
            return (true, waiting == 1 ? "The waiting session stays." : "The \(waiting) waiting sessions stay.")
        case "switch":
            // While it works, or while it already waits to switch: it switches when its turn ends.
            guard let e = sb.entry(k), let to = msg["login"] as? String,
                  (e.isOpen && e.screen == "working") || sb.loginMoves[k] != nil else { return nil }
            return sb.queueLoginMove(k, to: to)
        default:
            return nil
        }
    }
}
