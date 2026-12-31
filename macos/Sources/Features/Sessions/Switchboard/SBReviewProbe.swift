import AppKit
import Foundation

/// Are the review links' servers up? (Calvin, 2026-12-30: "the moment I click into a session and I'm
/// there for more than like three seconds ... check any review links or at least the first three and
/// make sure they load and the servers up ... let me know in the card as well whether the server is
/// ready ... I never ever ever want to wait for a server loading".)
///
/// When a session has been in front for 3 seconds (Switchboard active), its first 3 open review
/// items with a link on a dev server (*.test, *.om01, *.m4…) are loaded in the background: plain
/// HTTP with curl (-k: dev certificates), no browser and no tab, redirects followed. Loading the page is what boots a slot's Puma
/// (puma-dev) and Vite, so the link is warm when you click it. Again every 60 seconds while the
/// session stays in front, and each time you come back to it.
///
/// Each card shows the result: starting (no answer yet: Puma or Vite boots), ready, or broken with
/// why (the Rails error, e.g. ViteRuby::MissingEntrypointError, a status, connection refused, or
/// Vite not answering for the page's scripts). A broken link starts the slot's server by itself
/// (`simplero-slot serve N; simplero-slot warm N` on the machine the link is on: Puma, then Vite),
/// at most once each 10 minutes per link, and checks again; when it is still broken, the item's
/// session gets one message to fix it. A click on the mark does the same at once. (Calvin,
/// 2026-12-31: "As soon as I click into the session, like, bring the server back up, I shouldn't
/// have to ask for that.")
@MainActor
final class SBReviewProbe {
    static let shared = SBReviewProbe()

    struct State {
        /// checking | starting | ready | broken
        var s: String
        var why: String?
        var at: Double
    }

    /// By link.
    private(set) var states: [String: State] = [:]
    private var inflight = Set<String>()
    private var frontKey: String?
    private var frontSince = 0.0
    /// When each session's links were last checked.
    private var checkedAt: [String: Double] = [:]
    /// The last message about a broken link, by item (at most one each 10 minutes).
    private var toldAt: [String: Double] = [:]
    /// When a broken link last started its server by itself (at most once each 10 minutes).
    private var autoAt: [String: Double] = [:]
    private var timer: Timer?
    /// For checks (a test copy runs no command): what a click on the mark ran or would run.
    private(set) var log: [String] = []

    static let firstN = 3
    static let settle = 3.0
    static let every = 60.0

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { SBReviewProbe.shared.tick() }
        }
    }

    // MARK: When to check

    private func tick() {
        // Away from Switchboard, nobody is "in" a session; coming back counts as coming back to it.
        // A test copy is never the active app: it checks anyway.
        guard NSApp.isActive || SBPaths.quiet else { frontKey = nil; return }
        let list = SBReviewList.shared
        let k = SBReviewList.frontKey().map { list.currentKey($0) }
        let now = Date().timeIntervalSince1970
        if k != frontKey { frontKey = k; frontSince = now; return }
        guard let k, now - frontSince >= Self.settle else { return }
        let last = checkedAt[k] ?? 0
        if last < frontSince || now - last >= Self.every { check(session: k) }
    }

    /// A session's first links (in the list's order: answers, then reviews, planned, in progress).
    func links(of k: String) -> [SBReviewItem] {
        let list = SBReviewList.shared
        let order = ["decision": 0, "review": 1, "planned": 2, "working": 3]
        let mine = list.items.filter { list.currentKey($0.k) == k && $0.status != "done" && Self.devURL($0.url) != nil }
        let sorted = mine.sorted {
            let fa = $0.status == "feedback", fb = $1.status == "feedback"
            if fa != fb { return !fa }
            let oa = order[$0.kind] ?? 9, ob = order[$1.kind] ?? 9
            if oa != ob { return oa < ob }
            return $0.updated > $1.updated
        }
        var seen = Set<String>(), out: [SBReviewItem] = []
        for it in sorted where seen.insert(it.url ?? "").inserted {
            out.append(it)
            if out.count == Self.firstN { break }
        }
        return out
    }

    func check(session k: String) {
        checkedAt[k] = Date().timeIntervalSince1970
        for it in links(of: k) { if let u = it.url { check(u) } }
    }

    /// Only pages on a dev server: production pages (Docs, live sites) are always up, and loading
    /// them would only add visits.
    static func devURL(_ s: String?) -> URL? {
        guard let s, let u = URL(string: s), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), let h = u.host else { return nil }
        return SBDevHosts.isDevHost(h) || ["localhost", "127.0.0.1"].contains(h.lowercased()) ? u : nil
    }

    // MARK: Loading a link

    private func set(_ u: String, _ s: String, _ why: String?) {
        let old = states[u]
        states[u] = State(s: s, why: why, at: Date().timeIntervalSince1970)
        if old?.s != s || old?.why != why { SBReviewList.shared.pushAll() }
    }

    /// Load the page (and its Vite client). `long`: wait up to 3 minutes (after a start).
    func check(_ u: String, long: Bool = false) {
        guard !inflight.contains(u), let url = Self.devURL(u) else { return }
        inflight.insert(u)
        if states[u] == nil { set(u, "checking", nil) }
        // No answer after 3 seconds: it boots.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            MainActor.assumeIsolated {
                let p = SBReviewProbe.shared
                if p.inflight.contains(u) && p.states[u]?.s != "starting" {
                    p.set(u, "starting", "No answer yet: the server is starting (Puma, Vite).")
                }
            }
        }
        let timeout = long ? 180.0 : 90.0
        Task.detached {
            let r = await Self.load(url, timeout: timeout)
            await MainActor.run {
                let p = SBReviewProbe.shared
                p.inflight.remove(u)
                p.set(u, r.ok ? "ready" : "broken", r.why)
                // Down: start its server now, without a click. Not after a start (long): that one
                // already tried, and its session hears about it.
                if !r.ok && !long { p.autoStart(u) }
            }
        }
    }

    /// One GET with curl: its status, final address and body, or why it failed.
    nonisolated static func curl(_ url: URL, timeout: Double) async -> (code: Int, final: URL?, body: String, error: String?) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                p.arguments = ["-sS", "-L", "-k", "--max-redirs", "8", "-m", String(Int(timeout)), "-A", "Switchboard link check",
                               "-H", "Accept: text/html,*/*", "-w", "\n__SB_CURL__%{http_code} %{url_effective}", url.absoluteString]
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch { cont.resume(returning: (0, nil, "", "curl did not start")); return }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                let edata = err.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let text = String(decoding: data.suffix(800_000), as: UTF8.self)
                var body = text, code = 0, final: URL?
                if let r = text.range(of: "\n__SB_CURL__", options: .backwards) {
                    body = String(text[..<r.lowerBound])
                    let tail = text[r.upperBound...].split(separator: " ", maxSplits: 1).map(String.init)
                    code = Int(tail.first ?? "") ?? 0
                    if tail.count > 1 { final = URL(string: tail[1]) }
                }
                let st = p.terminationStatus
                guard st == 0 else {
                    let why: String
                    switch st {
                    case 7: why = "Server not running: connection refused."
                    case 28: why = "No answer in time: the server hangs or is still booting."
                    case 6: why = "The host is not found (DNS)."
                    case 35, 51, 58, 60: why = "TLS failed."
                    case 52: why = "The server closed the connection without an answer."
                    default:
                        let e = String(decoding: edata, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        why = e.isEmpty ? "curl failed (\(st))." : String(e.prefix(160))
                    }
                    cont.resume(returning: (code, final, body, why))
                    return
                }
                cont.resume(returning: (code, final, body, nil))
            }
        }
    }

    nonisolated static func load(_ url: URL, timeout: Double) async -> (ok: Bool, why: String) {
        let r = await curl(url, timeout: timeout)
        if let e = r.error { return (false, e) }
        let c = classify(status: r.code, html: r.body)
        guard c.ok else { return (false, c.why) }
        // The page came, but are its scripts and styles there? In development they come from Vite.
        if let v = viteClient(r.body, base: r.final ?? url) {
            let vr = await curl(v, timeout: 20)
            if let e = vr.error { return (false, "Vite is not running: the page loads without its styles and scripts (\(e))") }
            if !(200..<400).contains(vr.code) { return (false, "Vite does not serve the page's scripts (\(vr.code)): the page loads without its styles and scripts.") }
        }
        return (true, c.why)
    }

    /// What a page's answer means. A Rails error page names the error in its first heading.
    nonisolated static func classify(status: Int, html: String) -> (ok: Bool, why: String) {
        if html.trimmingCharacters(in: .whitespacesAndNewlines) == "unknown app" {
            return (false, "The slot's server is stopped: puma-dev has no link for it (\(status)).")
        }
        if (200..<400).contains(status) {
            // A Rails error page with a 200 (rare), or puma-dev's own error page.
            if html.contains("Action Controller: Exception caught"), let h = heading(html) { return (false, h) }
            return (true, "Ready: the page loads (\(status)).")
        }
        let name = heading(html) ?? title(html)
        let base = HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        if let name, !name.isEmpty { return (false, "\(name) (\(status))") }
        return (false, "\(status) \(base)")
    }

    nonisolated static func text(_ s: Substring) -> String {
        var t = String(s).replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (a, b) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " ")] { t = t.replacingOccurrences(of: a, with: b) }
        t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return String(t.prefix(160))
    }

    nonisolated static func first(_ tag: String, _ html: String) -> String? {
        guard let r = html.range(of: "<\(tag)\\b[^>]*>([\\s\\S]*?)</\(tag)>", options: [.regularExpression, .caseInsensitive]) else { return nil }
        let inner = html[r].replacingOccurrences(of: "^<\(tag)\\b[^>]*>|</\(tag)>$", with: "", options: [.regularExpression, .caseInsensitive])
        let t = text(Substring(inner))
        return t.isEmpty ? nil : t
    }

    nonisolated static func heading(_ html: String) -> String? { first("h1", html) }
    nonisolated static func title(_ html: String) -> String? { first("title", html) }

    /// The page's Vite client script (development pages only), as a full URL.
    nonisolated static func viteClient(_ html: String, base: URL) -> URL? {
        guard let r = html.range(of: #"src="([^"]*/@vite/client)""#, options: .regularExpression) else { return nil }
        let src = html[r].dropFirst(5).dropLast()
        return URL(string: String(src).replacingOccurrences(of: "&amp;", with: "&"), relativeTo: base)?.absoluteURL
    }

    // MARK: A click on the mark: start the server

    /// The slot and machine of a dev link: us.simplero.12.test (this Mac, slot 12),
    /// us.simplero.12.m4 (m4), us.simplero.om01:3112 (om01: port 3100 + slot). nil: no slot
    /// (the main checkout) or not a Simplero dev host.
    nonisolated static func slot(of u: URL) -> (slot: Int, machine: String?)? {
        guard let host = u.host?.lowercased() else { return nil }
        let parts = host.split(separator: ".").map(String.init)
        guard parts.count >= 3, parts.contains(where: { $0 == "simplero" || $0 == "simplerosites" }) else { return nil }
        let tld = parts.last!
        let machine: String? = tld == "test" ? nil : SBDevHosts.machine(ofHost: host) ?? tld
        if let n = Int(parts[parts.count - 2]), n > 0, n < 1000 { return (n, machine) }
        // om01 style: the slot is in the port.
        if let p = u.port, p > 3100, p < 3400 { return (p - 3100, machine) }
        return nil
    }

    /// A broken link's server starts by itself, once each 10 minutes per link.
    private func autoStart(_ u: String) {
        let now = Date().timeIntervalSince1970
        if let t = autoAt[u], now - t < 600 { return }
        let list = SBReviewList.shared
        guard let it = list.items.first(where: { $0.url == u && $0.status != "done" }) else { return }
        autoAt[u] = now
        log.append("auto \(it.id)")
        warm(it.id, auto: true)
    }

    func warm(_ id: String, auto: Bool = false) {
        let list = SBReviewList.shared
        guard let it = list.items.first(where: { $0.id == id }), let u = it.url, let url = Self.devURL(u) else { return }
        guard !inflight.contains(u) else { return }
        guard let sm = Self.slot(of: url) else {
            // No slot (the main checkout): loading the page is the start.
            check(u, long: true)
            return
        }
        let n = sm.slot, machine = sm.machine
        let cmd = "PATH=\"$HOME/.rbenv/shims:$HOME/.local/bin:$PATH\"; simplero-slot serve \(n) >/dev/null 2>&1; simplero-slot warm \(n)"
        let m: SBMachines.Machine
        if let machine {
            guard let mm = SBMachines.named(machine) ?? SBMachines.all.first(where: { $0.host == machine }) else {
                set(u, "broken", "Switchboard does not know the machine \(machine), so it cannot start slot \(n) there.")
                tell(it, "Switchboard cannot reach \(machine) to start slot \(n).")
                return
            }
            m = mm
        } else {
            m = SBMachines.all.first(where: \.isLocal) ?? SBMachines.Machine(name: "mac", local: true)
        }
        inflight.insert(u)
        set(u, "starting", "Starting slot \(n) on \(m.isLocal ? "this Mac" : m.name): Puma, then Vite.")
        log.append("warm \(m.isLocal ? "local" : m.name) slot \(n)")
        log = Array(log.suffix(20))
        Task {
            if !SBPaths.quiet { _ = await SBMachines.run(m, cmd, timeout: 300) }
            let p = SBReviewProbe.shared
            p.inflight.remove(u)
            p.check(u, long: true)
            // Still broken once the check is done: the session fixes it.
            await p.waitFor(u)
            if let st = p.states[u], st.s == "broken" { p.tell(it, st.why ?? "it does not load", auto: auto) }
        }
    }

    private func waitFor(_ u: String) async {
        var n = 0
        while inflight.contains(u) && n < 400 { n += 1; try? await Task.sleep(nanoseconds: 500_000_000) }
    }

    /// One message to the item's session: its link does not load, and why.
    private func tell(_ it: SBReviewItem, _ why: String, auto: Bool = false) {
        let now = Date().timeIntervalSince1970
        if let t = toldAt[it.id], now - t < 600 { return }
        toldAt[it.id] = now
        let msg = "The link of review item \(it.id) “\(it.title)” does not load: \(why) (\(it.url ?? "")). \(auto ? "Switchboard started its slot's server by itself, and it still does not load." : "Calvin clicked its server mark in the review list.") Fix the server (Puma, Vite, migrations), open the link yourself until it loads, then `switchboard review update \(it.id)` so the list checks it again."
        let k = SBReviewList.shared.currentKey(it.k)
        log.append("told \(it.id)")
        Task {
            let ok: Bool
            if SBPeers.isPeer(k) { ok = await SBPeers.shared.send(k, msg, files: []).0 }
            else { ok = Switchboard.shared.send(k, msg).0 }
            let p = SBReviewProbe.shared
            guard let u = it.url, let st = p.states[u], st.s == "broken" else { return }
            p.set(u, "broken", (st.why ?? "") + (ok ? " The session got a message to fix it." : " The message to the session did not go."))
        }
    }

    /// A session added or changed an item (`switchboard review add|update`): its link is checked
    /// again now when it was checked before or its session is in front.
    func changed(_ it: SBReviewItem) {
        guard let u = it.url, Self.devURL(u) != nil, it.status != "done" else { return }
        let k = SBReviewList.shared.currentKey(it.k)
        if states[u] != nil || (frontKey == k && links(of: k).contains { $0.id == it.id }) { check(u) }
    }

    // MARK: For the page and checks

    func pageState(_ u: String?) -> [String: Any]? {
        guard let u, let st = states[u] else { return nil }
        var o: [String: Any] = ["s": st.s, "at": Int(st.at)]
        if let w = st.why { o["why"] = w }
        return o
    }

    var debugState: [String: Any] {
        ["front": frontKey ?? NSNull(), "since": Int(frontSince), "checked": checkedAt.mapValues { Int($0) },
         "states": states.mapValues { ["s": $0.s, "why": $0.why ?? ""] }, "inflight": Array(inflight), "log": log]
    }
}
