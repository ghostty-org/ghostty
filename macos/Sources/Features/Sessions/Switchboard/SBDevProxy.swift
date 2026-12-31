import Foundation
import Network
import Security

/// Dev pages for the phone: the Switchboard iPhone and Android apps open links to dev servers
/// (.test on this Mac, .om01, .m4) in their own browser, and that browser goes through this Mac.
/// (Calvin, 2026-12-30: "if I click a .om01 domain or .test domain or whatever in the iOS app,
/// here it doesn't work … I'd like to be able to see it in that app.")
///
/// - An HTTP proxy on port 4482 (SWITCHBOARD_DEVPROXY_PORT), bound to this Mac's Tailscale address
///   only: no other network can reach it. It lets in only Tailscale devices of this Mac's own
///   Tailscale login (`tailscale whois`, as the phone link), and goes only to hosts on a dev TLD
///   (`tlds`), plus localhost on Vite's ports (a .test page loads its scripts from
///   https://localhost:<port>): it is never an open proxy. CONNECT carries https and wss; a plain http request comes
///   in absolute form. Names resolve with this Mac's resolver (puma-dev's for .test); a .om01 or .m4
///   name it cannot find goes to that machine's address (machines.json, via its ssh name).
/// - No proxy password: WKWebView could send one, but Android's WebView proxy override cannot
///   without a 407 round trip of its own, and the Tailscale login check already lets in only your
///   own devices.
/// - The dev servers' certificates come from local CAs (puma-dev, mkcert, vite-plugin-mkcert,
///   Caddy) that the phone does not trust. `roots` collects their PUBLIC root certificates, here
///   and on each machine over ssh (only the CERTIFICATE blocks of those files: never a key), and
///   the phone link sends them in its "dev" part (`phoneInfo`). The phone trusts them only for
///   dev hosts.
final class SBDevProxy: @unchecked Sendable {
    static let shared = SBDevProxy()

    private static let env = ProcessInfo.processInfo.environment
    static let port = UInt16(env["SWITCHBOARD_DEVPROXY_PORT"] ?? "") ?? 4482
    /// A test copy of the phone link (SWITCHBOARD_REMOTE_LOOPBACK) listens on 127.0.0.1 only.
    static let loopbackOnly = env["SWITCHBOARD_REMOTE_LOOPBACK"] != nil
    /// The dev TLDs the proxy goes to. Nothing else, whatever machines.json says.
    static let tlds = ["test", "om01", "m4"]
    static let rootsFile = SBPaths.data + "/devproxy-roots.json"

    private let queue = DispatchQueue(label: "switchboard.devproxy")
    private let lock = NSLock()
    // Guarded by `lock` (read from the main actor for the phone link).
    private var boundHost: String?
    private var rootsBySource: [String: [String]] = [:]
    private var info: [String: Any]?
    // On `queue`.
    private var listener: NWListener?
    private var started = false
    private var open = 0
    /// Each request's outcome, for checks (nil in the app).
    var log: ((String) -> Void)?

    // MARK: Start

    /// Start once: listen on the Tailscale address (and again when it changes), collect the roots.
    func start() {
        queue.async { [self] in
            guard !started else { return }
            started = true
            loadRoots()
            ensureListening()
            collectRoots()
            // Timers need a run loop: the main one. The address can change (Tailscale off and on).
            DispatchQueue.main.async {
                Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
                    SBDevProxy.shared.queue.async { SBDevProxy.shared.ensureListening() }
                }.tolerance = 10
                Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in SBDevProxy.shared.collectRoots() }
            }
        }
    }

    /// This Mac's Tailscale IPv4 address (a utun interface that is up, in 100.64.0.0/10), or
    /// 127.0.0.1 for a test copy of the phone link (SWITCHBOARD_REMOTE_LOOPBACK).
    static func tailscaleAddress() -> String? {
        if Self.loopbackOnly { return "127.0.0.1" }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        for ifa in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(truncatingIfNeeded: ifa.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, let sa = ifa.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET), String(cString: ifa.pointee.ifa_name).hasPrefix("utun") else { continue }
            let b = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
            if isTailnet(b) { return b.map(String.init).joined(separator: ".") }
        }
        return nil
    }

    static func isTailnet(_ b: [UInt8]) -> Bool { b.count == 4 && b[0] == 100 && b[1] & 0xC0 == 64 }

    private func ensureListening() {
        let ip = Self.tailscaleAddress()
        if ip == current(\.boundHost), listener != nil { return }
        listener?.cancel()
        listener = nil
        setBound(nil)
        // Only a Tailscale address (or loopback for a test copy): never every interface.
        guard let ip, ip == "127.0.0.1" ? Self.loopbackOnly : Self.isTailnet(ip.split(separator: ".").compactMap { UInt8($0) }) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: Self.port)!)
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self else { return }
            switch state {
            case .ready: self.setBound(ip)
            case .failed, .cancelled:
                // The port is held (the app before an update is still quitting), or the address went: next minute again.
                if self.listener === l { self.listener = nil; self.setBound(nil) }
            default: break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    private func current<T>(_ k: KeyPath<SBDevProxy, T>) -> T {
        lock.lock(); defer { lock.unlock() }
        return self[keyPath: k]
    }

    private func setBound(_ ip: String?) {
        lock.lock()
        let changed = boundHost != ip
        boundHost = ip
        if changed { rebuildInfo() }
        lock.unlock()
        if changed { tellPhones() }
    }

    /// What the phone link sends as "dev": where the proxy is, the TLDs, and the roots (base64 DER).
    /// nil while the proxy does not listen.
    var phoneInfo: [String: Any]? { current(\.info) }

    /// Under `lock`.
    private func rebuildInfo() {
        guard let host = boundHost else { info = nil; return }
        var seen = Set<String>()
        let roots = rootsBySource.keys.sorted().flatMap { rootsBySource[$0] ?? [] }.filter { seen.insert($0).inserted }
        // "hosts": names the browser also sends here (and trusts the roots for): this Mac's Vite servers.
        info = ["host": host, "port": Int(Self.port), "tlds": Self.tlds, "hosts": ["localhost"], "roots": roots]
    }

    private func tellPhones() {
        DispatchQueue.main.async { SBRemote.shared.sessionsChanged() }
    }

    // MARK: Which hosts

    /// A name on a dev TLD: letters, digits, dots and dashes, ending in .test, .om01 or .m4.
    static func isDevHost(_ host: String) -> Bool {
        let h = host.lowercased()
        guard !h.isEmpty, h.count < 254, h.range(of: #"^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$"#, options: .regularExpression) != nil else { return false }
        return tlds.contains { h.hasSuffix("." + $0) }
    }

    /// The Mac's own Vite dev servers: a .test page loads its scripts from https://localhost:<port>
    /// (3036 for ~/Simplero, 3040+N or 3800+N for a slot). The phone's localhost is the phone, so the
    /// browser sends those here too: localhost, and only on ports 3000-3999.
    static let localPorts: ClosedRange<UInt16> = 3000...3999

    /// May the proxy go to host:port? A dev host on any port, or localhost on a Vite port.
    static func allowed(_ host: String, _ port: UInt16) -> Bool {
        isDevHost(host) || (host.lowercased() == "localhost" && localPorts.contains(port))
    }

    static func notAllowed(_ host: String) -> String {
        host.lowercased() == "localhost"
            ? "This proxy goes to localhost only on ports 3000-3999 (Vite)."
            : "\(host) is not a dev host. This proxy goes only to .test, .om01 and .m4."
    }

    /// Where a dev host lives, in words: "om01", "m4", "This Mac".
    static func place(_ host: String) -> String {
        let tld = host.lowercased().split(separator: ".").last.map(String.init) ?? ""
        if tld == "test" || tld == "localhost" { return "This Mac" }
        return SBDevHosts.machine(ofHost: host) ?? tld
    }

    // MARK: Connections

    private func accept(_ conn: NWConnection) {
        let peer = SBRemote.peer(conn.endpoint)
        let ip: String?
        switch peer {
        case .tailscale(let a): ip = a
        case .loopback where Self.loopbackOnly: ip = nil
        default: conn.cancel(); return
        }
        guard open < 256 else { conn.cancel(); return }
        open += 1
        conn.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { self?.open -= 1 }
            if case .failed = state { conn.cancel() }
        }
        conn.start(queue: queue)
        // Your own Tailscale devices only (whois, cached for 10 minutes): off the queue, it runs the CLI.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = ip.map { SBRemote.sameTailscaleOwner($0) } ?? true
            self?.queue.async {
                guard let self else { return }
                if ok { self.readHead(conn, Data()) } else { conn.cancel() }
            }
        }
    }

    /// Read until the end of the request's head (at most 32 KB).
    private func readHead(_ conn: NWConnection, _ got: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 32 << 10) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var all = got
            if let data { all.append(data) }
            if let end = all.range(of: Data("\r\n\r\n".utf8)) {
                self.route(conn, head: all[..<end.lowerBound], rest: all[end.upperBound...])
            } else if error != nil || isComplete {
                conn.cancel()
            } else if all.count > 32 << 10 {
                self.refuse(conn, 431, "Request Header Fields Too Large", "The request's head is too long.")
            } else {
                self.readHead(conn, all)
            }
        }
    }

    struct Request: Equatable {
        var connect: Bool
        var host: String
        var port: UInt16
        /// Plain http: the head to send on (origin-form request line, Connection: close unless it upgrades).
        var head: Data?
    }

    enum Parsed: Equatable {
        case ok(Request)
        case refused(Int, String, String)
    }

    /// The request line and headers, checked: a CONNECT to a dev host, or an absolute-form http request to one.
    static func parse(head: Data) -> Parsed {
        guard let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else {
            return .refused(400, "Bad Request", "The request is not readable.")
        }
        var lines = text.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ", omittingEmptySubsequences: true).map(String.init) ?? []
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return .refused(400, "Bad Request", "The request line is not HTTP/1.") }
        let method = parts[0].uppercased(), target = parts[1]
        if method == "CONNECT" {
            guard let colon = target.lastIndex(of: ":"), let port = UInt16(target[target.index(after: colon)...]), port > 0 else {
                return .refused(400, "Bad Request", "CONNECT needs host:port.")
            }
            let host = String(target[..<colon]).lowercased()
            guard allowed(host, port) else { return .refused(403, "Forbidden", notAllowed(host)) }
            return .ok(Request(connect: true, host: host, port: port, head: nil))
        }
        guard let url = URLComponents(string: target), url.scheme?.lowercased() == "http", let host = url.host?.lowercased(), !host.isEmpty else {
            return .refused(400, "Bad Request", "Only CONNECT and absolute http:// requests go through this proxy.")
        }
        let port = UInt16(clamping: url.port ?? 80)
        guard port > 0, allowed(host, port) else { return .refused(403, "Forbidden", notAllowed(host)) }
        var path = url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath
        if let q = url.percentEncodedQuery { path += "?" + q }
        lines[0] = "\(method) \(path) \(parts[2])"
        let upgrades = lines.contains { $0.lowercased().hasPrefix("upgrade:") }
        lines = lines.filter { l in
            let n = l.lowercased()
            return !n.hasPrefix("proxy-connection:") && !n.hasPrefix("proxy-authorization:") && (upgrades || !n.hasPrefix("connection:"))
        }
        // One request per connection: a later one on it could be for another host.
        if !upgrades { lines.append("Connection: close") }
        return .ok(Request(connect: false, host: host, port: port, head: Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)))
    }

    private func route(_ conn: NWConnection, head: Data, rest: Data) {
        switch Self.parse(head: head) {
        case .refused(let code, let status, let why):
            log?("refused \(code): \(why)")
            refuse(conn, code, status, why)
        case .ok(let r):
            dial(r.host, r.port) { [weak self] result in
                guard let self else { return }
                switch result {
                case .failure(let why):
                    self.log?("\(r.connect ? "CONNECT" : "HTTP") \(r.host):\(r.port) failed: \(why)")
                    self.refuse(conn, 502, "Bad Gateway", why)
                case .success(let up):
                    self.log?("\(r.connect ? "CONNECT" : "HTTP") \(r.host):\(r.port) open")
                    let start = { self.tunnel(conn, up) }
                    if r.connect {
                        conn.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .contentProcessed { _ in
                            if rest.isEmpty { start() } else { up.send(content: rest, completion: .contentProcessed { _ in start() }) }
                        })
                    } else {
                        up.send(content: (r.head ?? Data()) + rest, completion: .contentProcessed { _ in start() })
                    }
                }
            }
        }
    }

    private func refuse(_ conn: NWConnection, _ code: Int, _ status: String, _ why: String) {
        let body = Data((why + "\n").utf8)
        let head = "HTTP/1.1 \(code) \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.count)\r\n"
            + "X-Switchboard-Error: \(why.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " "))\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
    }

    enum Dialed {
        case success(NWConnection)
        case failure(String)
    }

    /// Connect to host:port with this Mac's resolver; a .om01/.m4 name it cannot find goes to that
    /// machine's own name (its ssh host in machines.json). Calls back on `queue`.
    func dial(_ host: String, _ port: UInt16, fallback: Bool = true, done: @escaping (Dialed) -> Void) {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        tcp.noDelay = true
        let up = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: nil, tcp: tcp))
        var finished = false
        let finish: (Dialed) -> Void = { r in
            guard !finished else { return }
            finished = true
            done(r)
        }
        let fail: (NWError?) -> Void = { [weak self] err in
            up.stateUpdateHandler = nil
            up.cancel()
            if case .dns = err, fallback, let m = SBDevHosts.machine(ofHost: host), let target = SBMachines.named(m)?.host, target != host {
                self?.dial(target, port, fallback: false) { r in
                    if case .failure = r { finish(.failure("The Mac cannot find \(host).")) } else { finish(r) }
                }
                return
            }
            finish(.failure(Self.describe(err, host: host, port: port)))
        }
        up.stateUpdateHandler = { state in
            switch state {
            case .ready:
                up.stateUpdateHandler = nil
                finish(.success(up))
            case .waiting(let e): fail(e)
            case .failed(let e): fail(e)
            default: break
            }
        }
        up.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 12) { if !finished { fail(.posix(.ETIMEDOUT)) } }
    }

    static func describe(_ err: NWError?, host: String, port: UInt16) -> String {
        let place = place(host)
        switch err {
        case .dns?: return "The Mac cannot find \(host)."
        case .posix(.ETIMEDOUT)?: return "\(place) did not answer on port \(port) within 10 seconds."
        case .posix(.ECONNREFUSED)?, .posix(.ECONNRESET)?: return "\(place) does not answer on port \(port)."
        case .posix(.EHOSTUNREACH)?, .posix(.ENETUNREACH)?, .posix(.EHOSTDOWN)?: return "The Mac cannot reach \(place)."
        default: return "\(place) does not answer on port \(port)."
        }
    }

    /// The phone's question when a page does not load: does the Mac reach this URL's host and port?
    /// nil: it does. Otherwise the reason, in words.
    func check(_ urlText: String) async -> String? {
        guard let url = URLComponents(string: urlText), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else { return "That is not a web address." }
        let port = UInt16(clamping: url.port ?? (scheme == "https" ? 443 : 80))
        guard Self.allowed(host, port) else { return Self.notAllowed(host) }
        return await withCheckedContinuation { cont in
            queue.async {
                self.dial(host, port) { r in
                    switch r {
                    case .success(let c): c.cancel(); cont.resume(returning: nil)
                    case .failure(let why): cont.resume(returning: why)
                    }
                }
            }
        }
    }

    // MARK: Relaying

    private final class Tunnel {
        let a: NWConnection, b: NWConnection
        var ended = 0
        var closed = false
        init(_ a: NWConnection, _ b: NWConnection) { self.a = a; self.b = b }
        func close() {
            guard !closed else { return }
            closed = true
            a.cancel()
            b.cancel()
        }
        /// One direction has ended: when both have, close.
        func ended1() {
            ended += 1
            if ended >= 2 { close() }
        }
    }

    private func tunnel(_ phone: NWConnection, _ up: NWConnection) {
        let t = Tunnel(phone, up)
        let end: (NWConnection.State) -> Void = { state in
            switch state {
            case .failed, .cancelled: t.close()
            default: break
            }
        }
        let openCount: (NWConnection.State) -> Void = { [weak self] state in
            if case .cancelled = state { self?.open -= 1 }
        }
        phone.stateUpdateHandler = { state in openCount(state); end(state) }
        up.stateUpdateHandler = end
        relay(phone, up, t)
        relay(up, phone, t)
    }

    /// Copy from `a` to `b` until `a` ends; the next read waits for the write (backpressure).
    private func relay(_ a: NWConnection, _ b: NWConnection, _ t: Tunnel) {
        a.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] data, _, isComplete, error in
            guard let self, !t.closed else { return }
            let next = {
                if error != nil { t.close(); return }
                if isComplete {
                    b.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in t.ended1() })
                    return
                }
                self.relay(a, b, t)
            }
            if let data, !data.isEmpty {
                b.send(content: data, completion: .contentProcessed { err in
                    if err != nil { t.close() } else { next() }
                })
            } else {
                next()
            }
        }
    }

    // MARK: Root certificates

    /// The files that may hold a local CA's root certificate, from a home folder ("$HOME" in a script).
    static func rootFiles(home: String) -> [String] {
        [
            home + "/Library/Application Support/io.puma.dev/cert.pem",
            home + "/Library/Application Support/mkcert/rootCA.pem",
            home + "/.local/share/mkcert/rootCA.pem",
            home + "/.vite-plugin-mkcert/rootCA.pem",
            home + "/Library/Application Support/Caddy/pki/authorities/local/root.crt",
            home + "/.local/share/caddy/pki/authorities/local/root.crt",
        ]
    }

    /// The CERTIFICATE blocks of a PEM text, as DER (base64), each one a certificate the system can read.
    /// Anything else in the text (a key, if a file had one) is never kept.
    static func certificates(inPEM text: String) -> [String] {
        let pattern = #"-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            let b64 = ns.substring(with: m.range(at: 1)).components(separatedBy: .whitespacesAndNewlines).joined()
            guard let der = Data(base64Encoded: b64), SecCertificateCreateWithData(nil, der as CFData) != nil else { return nil }
            return der.base64EncodedString()
        }
    }

    private func loadRoots() {
        guard let d = FileManager.default.contents(atPath: Self.rootsFile),
              let m = try? JSONSerialization.jsonObject(with: d) as? [String: [String]] else { return }
        lock.lock()
        rootsBySource = m
        rebuildInfo()
        lock.unlock()
    }

    private func setRoots(_ source: String, _ roots: [String]) {
        lock.lock()
        let changed = rootsBySource[source] != roots
        rootsBySource[source] = roots
        if changed { rebuildInfo() }
        let all = rootsBySource
        lock.unlock()
        guard changed else { return }
        if let d = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]) {
            _ = SBFiles.writeAtomic(d, Self.rootsFile)
        }
        tellPhones()
    }

    /// This Mac's roots now; each machine's over ssh. A machine that does not answer keeps the ones it had.
    func collectRoots() {
        DispatchQueue.global(qos: .utility).async {
            var here: [String] = []
            for f in Self.rootFiles(home: SBPaths.home) + [Self.env["CAROOT"].map { $0 + "/rootCA.pem" }].compactMap({ $0 }) {
                if let text = try? String(contentsOfFile: f, encoding: .utf8) { here += Self.certificates(inPEM: text) }
            }
            self.queue.async { self.setRoots("mac", here) }
        }
        let files = Self.rootFiles(home: "$HOME").map { "\"\($0)\"" }.joined(separator: " ")
        // sed prints only the CERTIFICATE blocks: a key never leaves the machine.
        let script = "for f in \"$(mkcert -CAROOT 2>/dev/null)/rootCA.pem\" \(files); do [ -f \"$f\" ] && "
            + "sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' \"$f\"; done; echo SB-ROOTS-OK"
        for m in SBMachines.all where !m.isLocal {
            Task.detached(priority: .utility) {
                let r = await SBMachines.run(m, script, timeout: 20)
                guard r.status == 0, r.out.contains("SB-ROOTS-OK") else { return }
                let roots = Self.certificates(inPEM: r.out)
                self.queue.async { self.setRoots("machine:" + m.name, roots) }
            }
        }
    }
}
