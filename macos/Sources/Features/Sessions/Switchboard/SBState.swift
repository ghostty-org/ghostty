import Foundation

/// Normalized per-session state (`state.json`) with RFC 7396 merge-patch semantics,
/// long-poll waiters, and a non-destructive mid-turn inbox (`taken` / `left`).
///
/// Inspired by slavingia/mote's single-object state model:
/// - `state`: "running" | "idle"
/// - `since`, `at`: Float epoch seconds
/// - `session`, `name`, `agent`, `machine`, `cwd`, `branch`
/// - `tool_calls`: { "<id>": { "kind", "title", "status", "at", "ended" } }
/// - `plan`: short text plan
/// - `display`: arbitrary JSON object rendered in the Display side pane (`html`, `image`, or structured cards)
/// - `client`: client/pane-owned state written silently without starting a model turn
@MainActor
final class SBState {
    static let shared = SBState()

    private var cache: [String: [String: Any]] = [:]
    private var inboxes: [String: [[String: Any]]] = [:]
    private var waiters: [String: [(id: UUID, sinceAt: Double, cont: CheckedContinuation<[String: Any], Never>)]] = [:]

    private static var statesDir: String {
        let dir = SBPaths.data + "/states"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func safeKey(_ key: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = key.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let s = String(cleaned)
        return s.isEmpty ? "default" : s
    }

    private static func statePath(_ key: String) -> String {
        statesDir + "/" + safeKey(key) + ".state.json"
    }

    private static func inboxPath(_ key: String) -> String {
        statesDir + "/" + safeKey(key) + ".inbox.json"
    }

    // MARK: RFC 7396 JSON Merge Patch

    nonisolated static func mergePatch(_ target: [String: Any], _ patch: [String: Any]) -> [String: Any] {
        var result = target
        for (k, v) in patch {
            if v is NSNull {
                result.removeValue(forKey: k)
            } else if let patchDict = v as? [String: Any] {
                let baseDict = (result[k] as? [String: Any]) ?? [:]
                result[k] = mergePatch(baseDict, patchDict)
            } else {
                result[k] = v
            }
        }
        return result
    }

    // MARK: State Read / Patch / Long-Poll

    /// Always-whole state object for `key`, enriched with live Switchboard session metadata.
    func read(_ key: String) -> [String: Any] {
        var st = loadStored(key)
        if let entry = Switchboard.shared.entry(key) {
            let working = entry.screen == "working"
            if st["state"] == nil {
                st["state"] = working ? "running" : "idle"
            }
            st["session"] = entry.key
            if let name = entry.name, !name.isEmpty { st["name"] = name }
            if let agent = entry.agent, !agent.isEmpty { st["agent"] = agent }
            if let m = entry.machine, !m.isEmpty { st["machine"] = m }
            if let cwd = entry.cwd, !cwd.isEmpty { st["cwd"] = cwd }
            if let branch = entry.branch, !branch.isEmpty { st["branch"] = branch }
        } else {
            st["session"] = key
            if st["state"] == nil { st["state"] = "idle" }
        }
        if st["at"] == nil { st["at"] = 0.0 }
        return st
    }

    /// Applies an RFC 7396 merge patch to `key`, persists atomically, wakes long-poll waiters,
    /// and notifies the Display side pane if open for this key.
    @discardableResult
    func patch(_ key: String, _ patch: [String: Any]) -> [String: Any] {
        let now = (Date().timeIntervalSince1970 * 1000.0).rounded() / 1000.0
        var stored = loadStored(key)
        stored = Self.mergePatch(stored, patch)
        stored["session"] = key
        stored["at"] = now
        cache[key] = stored
        persist(stored, to: Self.statePath(key))

        let full = read(key)
        wakeWaiters(for: key, state: full, at: now)

        if patch["display"] != nil || patch["client"] != nil || patch["plan"] != nil || patch["state"] != nil {
            if let page = SessionsDocPanes.madeToolPage(.display), page.displayKey == key {
                page.sendDisplay(state: full, patch: patch)
            }
        }
        return full
    }

    /// Suspends until `state["at"] > sinceAt` or `timeout` seconds pass (capped at 30s).
    func waitForChange(_ key: String, sinceAt: Double, timeout: Double) async -> [String: Any] {
        let current = read(key)
        let currentAt = (current["at"] as? Double) ?? 0
        if currentAt > sinceAt { return current }

        let secs = min(max(timeout, 0.1), 30.0)
        let id = UUID()
        return await withCheckedContinuation { cont in
            waiters[key, default: []].append((id: id, sinceAt: sinceAt, cont: cont))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
                guard let self else { return }
                if let idx = self.waiters[key]?.firstIndex(where: { $0.id == id }) {
                    let w = self.waiters[key]!.remove(at: idx)
                    w.cont.resume(returning: self.read(key))
                }
            }
        }
    }

    private func wakeWaiters(for key: String, state: [String: Any], at: Double) {
        guard var list = waiters[key], !list.isEmpty else { return }
        var remaining: [(id: UUID, sinceAt: Double, cont: CheckedContinuation<[String: Any], Never>)] = []
        for w in list {
            if at > w.sinceAt {
                w.cont.resume(returning: state)
            } else {
                remaining.append(w)
            }
        }
        waiters[key] = remaining.isEmpty ? nil : remaining
    }

    // MARK: Mid-turn Inbox (`taken` / `left`)

    func isRunning(_ key: String) -> Bool {
        if let entry = Switchboard.shared.entry(key), entry.screen == "working" { return true }
        return (loadStored(key)["state"] as? String) == "running"
    }

    /// Enqueues a mid-turn message when `key` is running; returns `left` immediately when idle.
    func enqueueInbox(_ key: String, text: String, sender: String = "user", id: String? = nil) -> [String: Any] {
        let msgID = (id?.isEmpty == false) ? id! : "msg_" + String(UUID().uuidString.prefix(8)).lowercased()
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return ["status": "left", "id": msgID, "reason": "blank"] }
        guard isRunning(key) else { return ["status": "left", "id": msgID, "reason": "idle"] }

        var list = loadInbox(key)
        let entry: [String: Any] = [
            "id": msgID,
            "text": clean,
            "sender": sender,
            "status": "pending",
            "at": (Date().timeIntervalSince1970 * 1000.0).rounded() / 1000.0,
        ]
        list.append(entry)
        if list.count > 200 { list = Array(list.suffix(200)) }
        inboxes[key] = list
        persistArray(list, to: Self.inboxPath(key))
        return ["status": "queued", "id": msgID]
    }

    /// Atomically drains all pending messages as `taken`.
    func drainInbox(_ key: String) -> [[String: Any]] {
        var list = loadInbox(key)
        let now = (Date().timeIntervalSince1970 * 1000.0).rounded() / 1000.0
        var taken: [[String: Any]] = []
        for i in list.indices {
            if (list[i]["status"] as? String) == "pending" {
                list[i]["status"] = "taken"
                list[i]["taken_at"] = now
                taken.append(list[i])
            }
        }
        if !taken.isEmpty {
            inboxes[key] = list
            persistArray(list, to: Self.inboxPath(key))
        }
        return taken
    }

    /// Marks any still-pending messages `left` (e.g. when a turn goes idle).
    func flushInbox(_ key: String) -> [[String: Any]] {
        var list = loadInbox(key)
        let now = (Date().timeIntervalSince1970 * 1000.0).rounded() / 1000.0
        var left: [[String: Any]] = []
        for i in list.indices {
            if (list[i]["status"] as? String) == "pending" {
                list[i]["status"] = "left"
                list[i]["left_at"] = now
                left.append(list[i])
            }
        }
        if !left.isEmpty {
            inboxes[key] = list
            persistArray(list, to: Self.inboxPath(key))
        }
        return left
    }

    // MARK: Persistence

    private func loadStored(_ key: String) -> [String: Any] {
        if let cached = cache[key] { return cached }
        let path = Self.statePath(key)
        if let data = FileManager.default.contents(atPath: path),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            cache[key] = obj
            return obj
        }
        return [:]
    }

    private func loadInbox(_ key: String) -> [[String: Any]] {
        if let cached = inboxes[key] { return cached }
        let path = Self.inboxPath(key)
        if let data = FileManager.default.contents(atPath: path),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            inboxes[key] = arr
            return arr
        }
        return []
    }

    private func persist(_ dict: [String: Any], to path: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else { return }
        SBFiles.queue.async { _ = SBFiles.writeAtomic(data, path) }
    }

    private func persistArray(_ arr: [[String: Any]], to path: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: arr) else { return }
        SBFiles.queue.async { _ = SBFiles.writeAtomic(data, path) }
    }
}
