import AppKit
import Foundation

/// The conversation view (to try out): a session's conversation drawn like the Claude app, in
/// place of its terminal, the same for Claude, Codex, Grok and Antigravity. It reads the agent's
/// transcript (SBConversation), not its screen. What you type goes into the terminal.
///
/// It is per session, and the terminal is the default: a session shows it only after you flip
/// its switch (the panel's Conversation | Terminal, or ⌘J). The terminal keeps running under it.
@MainActor
final class SBConvView: ObservableObject {
    static let shared = SBConvView()
    private static let defaultsKey = "sessions.conv.on"

    /// The sessions (keys) that show the conversation.
    @Published private(set) var on: Set<String>
    /// A message to show when the view opens (In this session's "Show in conversation").
    private(set) var jump: [String: String] = [:]

    private init() {
        on = Set(UserDefaults.standard.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    func isOn(_ k: String?) -> Bool { k.map { on.contains($0) } ?? false }

    func set(_ k: String, _ value: Bool) {
        guard value != on.contains(k) else {
            if value { SessionsWeb.conv.show(k) }
            return
        }
        if value { on.insert(k) } else { on.remove(k) }
        UserDefaults.standard.set(Array(on).sorted(), forKey: Self.defaultsKey)
        SessionsWeb.banner.refreshContext()
        if !value, let sf = Switchboard.shared.entry(k)?.surface_id {
            // Back to the terminal: it gets the keyboard again.
            DispatchQueue.main.async { SessionsAPI.focusTerminal(sf) }
        }
    }

    func toggle(_ k: String) { set(k, !on.contains(k)) }

    /// Open the view of this session at a message (its id in the transcript).
    func show(_ k: String, at message: String?) {
        if let message, !message.isEmpty { jump[k] = message }
        set(k, true)
        SessionsWeb.conv.show(k)
    }

    /// The message to show first, once.
    func takeJump(_ k: String) -> String? { jump.removeValue(forKey: k) }

    /// The agent session (not a shell) among these terminals.
    static func key(surfaces ids: [String]) -> String? {
        Switchboard.shared.agentKey(onSurfaces: ids)
    }

    // MARK: Reading the conversation

    /// One reader per conversation, kept, so each look reads only what is new.
    nonisolated(unsafe) private static var readers: [String: SBConversation.Reader] = [:]
    private static let queue = DispatchQueue(label: "switchboard.conv")
    /// The conversations looked at last, newest at the end (on `queue`). A reader keeps up to
    /// 5,000 messages of up to 40 MB of transcript, and one stayed for every conversation you
    /// ever opened. Only the newest 6 stay now; a look at another one reads it again.
    nonisolated(unsafe) private static var used: [String] = []
    nonisolated private static func touch(_ id: String) {
        used.removeAll { $0 == id }
        used.append(id)
        while used.count > 6 { readers.removeValue(forKey: used.removeFirst()) }
    }

    /// The session's items for the page. `fresh`: all of them (the page has none yet); else only
    /// new ones and tool calls whose result came.
    func items(_ k: String, fresh: Bool) async -> [String: Any] {
        // Hidden (the terminal shows): nothing to read until it shows again.
        if !fresh && SessionsWeb.conv.webView.window == nil { return ["k": k, "items": []] }
        guard let e = Switchboard.shared.entry(k), let sid = e.session_id else {
            return ["k": k, "items": [], "none": "This session has no conversation yet."]
        }
        let kind = e.agent.flatMap { SBConversation.kinds.contains($0) ? $0 : nil } ?? "claude"
        let machine = SBMachines.named(e.machine)
        let out: [[String: Any]]? = await withCheckedContinuation { cont in
            Self.queue.async {
                let id = kind + ":" + sid
                if let r = Self.readers[id] {
                    Self.touch(id)
                    let changed = r.poll() ?? []
                    cont.resume(returning: (fresh ? r.items : changed).map(Self.json))
                    return
                }
                // Its file on its machine; a Claude conversation of another machine also here, when it was synced.
                var path: String?, on: SBMachines.Machine?
                if let m = machine, kind != "claude", let p = SBConversation.remoteFile(m, kind: kind, sid: sid) { path = p; on = m }
                if path == nil, machine == nil || kind == "claude" { path = SBConversation.localFile(kind: kind, sid: sid) }
                guard let path else { cont.resume(returning: nil); return }
                // Read far back, so a topic from hours ago (Show in conversation) is there.
                let r = SBConversation.Reader(path: path, kind: kind, machine: on, long: true)
                Self.readers[id] = r
                Self.touch(id)
                cont.resume(returning: r.start().map(Self.json))
            }
        }
        guard let out else { return ["k": k, "items": [], "none": "The conversation's file is not here yet."] }
        return ["k": k, "items": out, "fresh": fresh]
    }

    /// An item for the page: a tool's output only in short (the page shows a line of it).
    nonisolated private static func json(_ i: SBConversation.Item) -> [String: Any] {
        var o = i.json
        if let t = o["to"] as? String { o["to"] = t.count > 600 ? String(t.prefix(600)) + "…" : t }
        if let d = o["td"] as? String, d.count > 400 { o["td"] = String(d.prefix(400)) + "…" }
        return o
    }
}
