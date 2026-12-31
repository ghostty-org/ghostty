import AppKit
import Foundation
import GhosttyKit

/// The session tracker, inside the app (it replaces the Python session helper).
///
/// - Finds every coding agent (Claude, Codex, OpenCode, Grok) in the app's terminals
///   every 1.5 s, and keeps a registry of sessions on disk, open or closed.
/// - Says what each session needs from you (screen state, and Haiku's reading of
///   the end of the terminal), its login, folder, branch and plan usage.
/// - Runs the sidebar's actions: open, new, new shell, done, close, park, switch
///   login, resume by id, rename, labels, classes, reply, restart for an update.
/// - Feeds the sidebar and the panel (two web pages shipped in the app).
///
/// Everything here runs on the main thread, so the registry has one writer and the
/// scan and the actions cannot race. Slow reads run in the background (SBBackground).
@MainActor
final class Switchboard {
    static let shared = Switchboard()

    private(set) var reg = SBRegistry()
    private var summaries: [String: SBSummary] = [:]
    private var summaryOrder: [String] = []
    private var pendingSummaries = Set<String>()
    /// Screens Haiku did not answer for, and when: tried again after a minute, not every scan.
    private var failedSummaries: [String: Double] = [:]
    /// Each terminal's width, when it last changed, and its session's conversation file time
    /// before that change (see carrySummary).
    private var widths: [String: (cols: Int, at: Double, mtime: Double?)] = [:]
    private var lastMtime: [String: Double] = [:]
    /// Carried summaries not yet on disk (saved with the next minute's work, not at each scan).
    private var summariesDirty = false
    private var usage: [String: Any] = [:]
    private var usageAt: Double = 0
    private var artifacts: [String: [String]] = [:]
    /// Terminals opened for an agent, and when: an agent starts in a plain shell, so
    /// these are not taken for shell sessions during their first 20 s.
    private var recentNew: [String: Double] = [:]
    private var scanning = false
    private var started = false
    private var timer: Timer?
    private var slowTimer: Timer?
    private var lastPushed: Data?
    /// The other machines' rows as last sent (SBPeers): they change apart from this Mac's.
    private var lastPeers: Data?
    private var saveScheduled = false
    /// When the registry was last handed to the files queue to be written, and its sessions then.
    private var savedAt: Double = 0
    private var savedSessions: [String: SBEntry] = [:]
    private(set) var loaded = false
    /// False when another program holds the session list: then nothing is saved.
    private var writable = false
    /// Sessions in the middle of a login switch (no second switch or open meanwhile).
    private var switching = Set<String>()
    private var switchOpening = false
    /// Sessions moving to another folder now (also in `switching`, so nothing opens them meanwhile).
    private var moving = Set<String>()
    /// A session waiting to move: since when it looked free (it moves when it still is 3 s later).
    private var moveFreeSince: [String: Double] = [:]
    /// A session that was just asked to put its work in a slot: no move before this time.
    private var moveHoldUntil: [String: Double] = [:]
    /// The model of each open Claude session's last answer and the folder it last worked in, by key.
    private var details: [String: (model: String?, cwd: String?)] = [:]
    /// The work tree of each folder sessions work in ("machine|folder"), looked at once a minute,
    /// and which one each open session works in.
    private var worktrees: [String: (at: Double, info: SBWorktree.Info?)] = [:] { didSet { worktreesGen &+= 1 } }
    private var worktreeOf: [String: String] = [:] { didSet { if worktreeOf != oldValue { worktreesGen &+= 1 } } }
    private var worktreeAt: Double = 0
    private var worktreeLooking = false
    /// Files each Claude conversation changed with its Edit and Write tools (absolute paths), for
    /// sessions in a shared checkout.
    private var edits: [String: Set<String>] = [:] { didSet { worktreesGen &+= 1 } }
    /// Goes up when what the work trees show may have changed (a row's work tree and its uncommitted files).
    private var worktreesGen = 0
    private var editsLooking = false
    /// The conversations that run on each other machine (in tmux there), by machine name, so
    /// one with no terminal here shows as running there. Looked at every 30 s.
    private var remoteRunning: [String: Set<String>] = [:]
    private var remoteAt: Double = 0
    private var remoteLooking = false
    /// Was the text in a terminal's prompt typed (true) or Claude's suggestion (false), by terminal.
    private var draftMemo: [String: (text: String, draft: Bool)] = [:]
    private var elsewhereAt: Double = 0
    private var claudeAppAt: Double = 0
    /// Claude app sessions removed from the list here: not listed again while the app keeps them.
    private var removedFromApp = Set(UserDefaults.standard.stringArray(forKey: "sessions.claudeApp.removed") ?? [])
    /// Sessions that ran in another terminal at the last look (shown as "elsewhere", not as closed).
    private var elsewhereKeys = Set<String>()
    /// Pages each open session gave you (docs, artifacts, dev pages), by conversation id.
    private var links: [String: [SBLink]] = [:]
    private var linksAt: Double = 0
    private var linksRunning = false
    /// What each session works on and what is still open in it, by conversation id.
    private var briefs: [String: SBBrief] = [:]
    /// The states Calvin gave topics in the panel (right-click, drag): session key → topic id →
    /// "working", "you", "later", "done" or "hidden". A new reading never changes them.
    private var topicStates: [String: [String: String]] = [:]
    private var pendingBriefs = Set<String>()
    private var failedBriefs: [String: Double] = [:]
    private var transcriptSizes: [String: Int] = [:]
    /// Names given in the new-session form, by terminal: the session takes the name when the
    /// scan first sees its agent.
    private var pendingNames: [String: (name: String, at: Double)] = [:]
    /// Terminals that showed a session in tmux during this run of Switchboard. When one of them
    /// goes away (you closed its tab), its agent ends too, as for a session in its terminal.
    private var tmuxShown = Set<String>()
    /// Since when each open session needs you (by key): the sidebar lists the longest-waiting first.
    private var needsSince: [String: Double] = [:]
    static let needsStates: Set<String> = ["permission", "question", "review", "heads_up"]
    /// Since when each open session has had a new answer for you (by key): its turn ended in Done
    /// or Answered. The sidebar puts it in Needs you until you look at it.
    private var answeredAt: [String: Double] = [:]
    /// Sessions on this Mac whose agent's turn is over but whose background shells, monitors or
    /// agents still run (the last scan). With the working ones they keep the Mac awake (SBKeepAwake).
    private var backgroundBusy = Set<String>()
    static let answeredStates: Set<String> = ["done", "info"]

    static let scanEvery = 1.5
    /// How often to look for sessions in other terminals (cmux, Terminal…).
    static let elsewhereEvery = 5.0
    /// How often to read the Claude app's session list.
    static let claudeAppEvery = 30.0
    static let defaultFolder = "~/Simplero"
    private let summariesOn = ProcessInfo.processInfo.environment["SWITCHBOARD_NO_SUMMARIES"] == nil

    private var now: Double { Date().timeIntervalSince1970 }

    // MARK: Start

    func start() {
        guard !started else { return }
        started = true
        let real = !SBPaths.overridden
        // Changes from the last second must not be lost when the app quits.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            // Sessions in tmux keep running: their terminals going away now does not end them.
            SBLocalTmux.quitting = true
            MainActor.assumeIsolated { _ = Switchboard.shared.saveNow(wait: true) }
        }
        Task.detached(priority: .userInitiated) {
            // The old Python helper must not write the registry any more (a test copy has its
            // own data folder and leaves the real one alone). Then hold the helper's lock, so
            // a helper started again later (cmux restores it) exits at once.
            if real { SBBackground.stopOldHelper() }
            let locked = SBFiles.takeLock()
            let reg = SBRegistry.load()
            let summaries = Switchboard.readSummaries()
            SessionsAttachments.prune()
            await MainActor.run { Switchboard.shared.finishStart(reg, summaries: summaries, writable: locked) }
        }
        // Search inside every conversation on this Mac: the index builds in the background.
        SBHistory.shared.start()
        // A sidebar that stays black after a start: WebKit's GPU process hung. Fix it alone.
        SBWebWatch.start()
        // Does this WebKit zoom what is inside a frame? The page pane needs the answer.
        SBFrameZoom.check()
    }

    private func finishStart(_ loadedReg: SBRegistry, summaries cache: [String: SBSummary], writable: Bool) {
        reg = loadedReg
        summaries = cache
        summaryOrder = Array(cache.keys)
        self.writable = writable
        // Once: sessions closed more than 14 days ago were no longer listed (Closed recently
        // dropped them). Not running now keeps a closed session until you archive it, so those
        // go to the Archive instead of coming back into the list.
        if writable, !UserDefaults.standard.bool(forKey: "sessions.oldClosedArchived") {
            for (k, e) in reg.sessions where !e.isOpen && e.agent != "shell" && e.pinned == nil && e.archived != true
                && e.parked != true && now - (e.closed_at ?? e.last_activity ?? now) >= 14 * 86400 {
                var x = e
                x.archived = true
                x.archived_at = e.closed_at ?? e.last_activity
                reg.sessions[k] = x
            }
            UserDefaults.standard.set(true, forKey: "sessions.oldClosedArchived")
            save()
        }
        // Sessions that ran in cmux are not shown as running here: they show as
        // closed and reopen here (cmux is no longer read).
        for (k, e) in reg.sessions where e.isOpen && e.backend != "ghostty" {
            var x = e
            x.open = false
            x.closed_at = e.last_seen ?? now
            x.closed_reason = "cmux"
            x.screen = nil
            x.state = stateOf(x)
            reg.sessions[k] = x
        }
        // After a restart for an update: the saved list is the signal (the flag alone could be
        // used up by a launch that died before it restored anything).
        let flagged = UserDefaults.standard.bool(forKey: "sessions.restoreAfterRestart")
        let saved = (SBFiles.readJSON(SBPaths.restart) as? [String: Any]).map { now - (($0["at"] as? NSNumber)?.doubleValue ?? 0) <= 600 } ?? false
        let restoring = flagged || saved
        if restoring { markStaleClosed(reason: "restart") }
        // The first look at other terminals waits 20 s: after an update the old app's terminals
        // are still being handed over, and their sessions must not count as running elsewhere.
        elsewhereAt = now + 15
        briefs = SBLinks.loadBriefs()
        topicStates = SBLinks.loadTopicStates()
        loaded = true
        seedPins()
        save()
        timer = Timer.scheduledTimer(withTimeInterval: Self.scanEvery, repeats: true) { _ in
            Task { @MainActor in await Switchboard.shared.scan() }
        }
        slowTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in Switchboard.shared.slowWork() }
        }
        slowWork()
        // Codex, Grok and Antigravity usage for their cards next to the Claude logins.
        SBAgentUsage.shared.start(writable: writable)
        // The Deploy button: starts a GitHub workflow and follows its run (SBDeploy).
        SBDeploy.shared.start()
        // Work trees with work no open session has (SBOrphans). Only the Switchboard that keeps the list.
        if writable { SBOrphans.shared.start(); SBMoves.shared.start() }
        if !writable {
            SessionsStore.shared.showFailure("Another program keeps the session list (\(SBPaths.registry)): another Switchboard, or the old session helper. This window shows your sessions but does not save changes to the list.")
        }
        Task { @MainActor in
            // Back and forward do not count the tabs that come and go while the sessions come back.
            SessionHistory.shared.beginRestore()
            defer { SessionHistory.shared.endRestore() }
            // The app opens one plain shell at launch. After a restart the sessions come
            // back as tabs of the one window, so that untouched one closes.
            let initial = NSApp.windows.filter { $0.windowController is BaseTerminalController }
            // Terminals the app before an update handed over: their programs still run.
            var handedOver = Set<String>()
            if let got = await Task.detached(priority: .userInitiated, operation: { SBHandoff.receive() }).value {
                handedOver = SBHandoff.adopt(got)
                SBHandoff.finish(got)
            }
            await scan()
            if restoring || !handedOver.isEmpty {
                let (ok, msg) = await restoreAfterRestart(skipping: handedOver)
                UserDefaults.standard.set(false, forKey: "sessions.restoreAfterRestart")
                if !ok { SessionsStore.shared.showFailure(msg) }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                SessionsStore.closeUntouched(initial)
            }
            // Sessions that kept running in tmux while Switchboard did not run: a terminal again.
            if await reattachTmux() > 0, !(restoring || !handedOver.isEmpty) {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                SessionsStore.closeUntouched(initial)
            }
        }
    }

    // MARK: Persistence

    private func save() {
        guard loaded, !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.saveScheduled = false
                self.saveNow()
            }
        }
    }

    /// Save the registry. With `wait`, on return it is on disk (or the result says it is not).
    /// It is encoded on the files queue (593 KB took 8% of the main thread at every scan); the
    /// queue is serial, so saves land in the order they were asked for.
    @discardableResult
    func saveNow(wait: Bool = false) -> Bool {
        guard loaded, writable else { return false }
        savedAt = now
        savedSessions = reg.sessions
        let snap = SBRegistrySnapshot(reg: reg)
        let write: @Sendable () -> Bool = {
            guard let data = snap.reg.encoded() else { return false }
            return SBFiles.writeAtomic(data, SBPaths.registry)
        }
        if wait { return SBFiles.queue.sync(execute: write) }
        SBFiles.queue.async { _ = write() }
        return true
    }

    /// Save after a scan only when a session changed since the last save (by the scan or by
    /// anything else, such as a summary that came back). What every scan rewrites (last seen,
    /// screen, working line, conversation time) is saved with the next real change, at most a
    /// minute later, or at quit. Before, the registry was written at every scan (2026-12-30).
    private func saveIfChanged() {
        guard loaded, writable, !saveScheduled else { return }
        var scanOnly = false
        if savedSessions.count != reg.sessions.count { save(); return }
        for (k, e) in reg.sessions {
            guard let b = savedSessions[k] else { save(); return }
            if b == e { continue }
            guard e.sameApartFromScan(b) else { save(); return }
            scanOnly = true
        }
        if scanOnly, now - savedAt >= 60 { save() }
    }

    nonisolated static func readSummaries() -> [String: SBSummary] {
        guard let d = FileManager.default.contents(atPath: SBPaths.summaries),
              let top = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        let decoder = JSONDecoder()
        var out: [String: SBSummary] = [:]
        for (k, v) in top {
            if let vd = try? JSONSerialization.data(withJSONObject: v), let s = try? decoder.decode(SBSummary.self, from: vd) { out[k] = s }
        }
        return out
    }

    private func saveSummaries() {
        guard writable else { return }
        let encoder = JSONEncoder()
        var top: [String: Any] = [:]
        for (k, s) in summaries {
            if let d = try? encoder.encode(s), let o = try? JSONSerialization.jsonObject(with: d) { top[k] = o }
        }
        SBFiles.queue.async { SBFiles.writeJSON(top, SBPaths.summaries) }
    }

    // MARK: Scan

    /// How many open sessions on this Mac work now: their agent's turn runs, or background
    /// shells, monitors or agents of theirs still run. Sessions on other machines do not count.
    func workingHere() -> Int {
        reg.sessions.values.filter { e in
            e.isOpen && e.machine == nil && e.agent != "shell" && (e.screen == "working" || backgroundBusy.contains(e.key))
        }.count
    }

    func stateOf(_ e: SBEntry) -> String {
        if !e.isOpen { return e.parked == true ? "parked" : e.archived == true ? "archived" : "closed" }
        if e.agent == "shell" { return "shell" }
        if e.screen == "working" { return "working" }
        if e.screen == "permission" { return "permission" }
        guard let s = e.summary else { return "reading" }
        let kind = s.kind ?? "info"
        if ["question", "review", "heads_up"].contains(kind), let ack = e.ack_key, ack == e.summary_key {
            return "handled"     // you marked this message as handled; a new agent message brings it back
        }
        return kind
    }

    private func defaultClass(_ cwd: String?) -> String {
        SBPaths.expand(cwd ?? "").hasPrefix(SBPaths.home + "/Brain") ? "Brain" : "Work"
    }

    private func basename(_ p: String?) -> String {
        var s = p ?? ""
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return (s as NSString).lastPathComponent
    }

    /// A new /rename in the Claude or Antigravity conversation: it names the session, also when
    /// the session has a name given in Switchboard. The same /rename name again changes nothing,
    /// so a name you give in Switchboard later stays.
    private func followRename(_ e: inout SBEntry, _ title: String?) {
        guard e.agent == "claude" || e.agent == "agy" || e.agent == "pi", let t = title, !t.isEmpty, t != e.rename_seen else { return }
        // Antigravity's names were not read before: the first one seen does not undo a name
        // you gave here. Only a /rename after that renames it.
        if e.agent == "agy", e.rename_seen == nil, e.custom_name == true { e.rename_seen = t; return }
        // Claude's own name for a copy of the conversation ("… (Branch)", after a login switch)
        // is not a /rename: the session keeps its name.
        if e.agent == "claude", SBBackground.isAutoBranchTitle(t), !(e.name ?? "").isEmpty { e.rename_seen = t; return }
        if e.custom_name == true, e.name != t {
            SessionSwitchLog.did("“\(e.name ?? "")” is now “\(t)”: it was renamed in \(e.agent == "agy" ? "Antigravity" : e.agent == "pi" ? "Pi" : "Claude")")
            e.name = t
        }
        e.rename_seen = t
    }

    /// Claude's copies of conversations that get the session's name in Claude (/rename), once
    /// they are free: key → since when.
    private var copyRenames: [String: Double] = [:]
    private var copyRenameFreeSince: [String: Double] = [:]

    /// A session whose Claude went on in a copy of its conversation (a new id, named
    /// "<first message> (Branch)" by Claude Code, which does so when a conversation resumes under
    /// another login): it keeps the name it had. When its old conversation had a /rename name,
    /// Claude's copy gets the session's name too, with /rename once it is free.
    private func keepNameOfCopy(_ e: inout SBEntry, oldKey: String, oldSid: String?, copyTitle: String?) {
        guard let name = e.name, !name.isEmpty else { return }
        e.custom_name = true
        if let t = copyTitle { e.rename_seen = t }
        SessionSwitchLog.did("“\(name)” keeps its name: Claude went on in a copy of its conversation (\(String(e.session_id?.suffix(4) ?? "")))")
        // (A copy of a copy that still waited for its name: it waits on.)
        let waited = copyRenames.removeValue(forKey: oldKey) != nil
        copyRenameFreeSince[oldKey] = nil
        let had = oldSid.flatMap { SBBackground.transcript($0).title }
        if waited || (had.map { !$0.isEmpty && !SBBackground.isAutoBranchTitle($0) } ?? false), copyTitle != Self.sessionLabel(name) {
            copyRenames[e.key] = now
        }
    }

    /// Each scan: a copy that waits for its name in Claude gets `/rename <name>` once its prompt
    /// is empty and nothing runs (on two looks 3 s apart, 15 s for the one in front). Not when the
    /// copy has a name of its own by then (a /rename you typed); it gives up after 30 minutes.
    private func renameCopiesWhenFree() {
        for (k, since0) in copyRenames {
            let title = reg.sessions[k].flatMap { agentTitle($0) }
            guard let e = reg.sessions[k], e.agent == "claude", e.isOpen, let sf = e.surface_id,
                  let name = Self.sessionLabel(e.name), now - since0 < 1800,
                  title == nil || SBBackground.isAutoBranchTitle(title) else {
                copyRenames[k] = nil; copyRenameFreeSince[k] = nil; continue
            }
            if switching.contains(k) { continue }
            guard moveBlocker(k, asked: true) == nil else { copyRenameFreeSince[k] = nil; continue }
            let front = sf == SessionsStore.shared.focusedSurfaceID
            guard let since = copyRenameFreeSince[k] else { copyRenameFreeSince[k] = now; continue }
            guard now - since >= (front ? 15 : 3) else { continue }
            copyRenames[k] = nil; copyRenameFreeSince[k] = nil
            if SessionsAPI.sendInput(sf, text: "/rename " + name, enter: true) {
                SessionSwitchLog.did("“\(name)”: /rename in Claude, so its copy of the conversation has the name too")
            }
        }
    }

    /// The agent's own name for the conversation now (Claude's or Antigravity's /rename).
    private func agentTitle(_ e: SBEntry) -> String? {
        switch e.agent {
        case "claude": return SBBackground.transcript(e.session_id).title
        case "agy":
            if let m = e.machine { return SBMachines.all.first(where: { $0.name == m }).flatMap { SBMachines.title(host: $0.host, e.session_id) } }
            return SBBackground.agyTitle(e.session_id)
        case "pi": return e.machine == nil ? SBBackground.piSession(e.session_id)?.title : nil
        default: return nil
        }
    }

    /// Like Claude Code: the name you gave it (/rename), else Claude's own terminal
    /// title, else the summary's title, else the folder name. Claude's name for a copy of
    /// the conversation ("… (Branch)") does not replace the name the session has.
    private func sessionName(_ e: SBEntry, transcriptTitle: String?, terminalTitle: String) -> String {
        if e.agent == "claude", SBBackground.isAutoBranchTitle(transcriptTitle), let n = e.name, !n.isEmpty { return n }
        if e.agent == "claude" || e.agent == "agy" || e.agent == "pi", let t = transcriptTitle, !t.isEmpty { return t }
        // Pi's title is "π - <name> - <folder>", or "π - <folder>" with no name: only a name counts.
        if e.agent == "pi", terminalTitle.hasPrefix("π - ") {
            let parts = terminalTitle.dropFirst(4).components(separatedBy: " - ")
            if parts.count >= 2, let t = SBScreen.cleanTerminalTitle(parts.dropLast().joined(separator: " - ")) { return t }
        } else if let t = SBScreen.cleanTerminalTitle(terminalTitle) { return t }
        if let t = e.summary?.title.map(SBScreen.strip), !t.isEmpty { return t }
        let b = basename(e.cwd)
        return b.isEmpty ? "untitled" : b
    }

    func scan() async {
        guard loaded, !scanning else { return }
        scanning = true
        defer { scanning = false }
        let t0 = now   // entries created or reopened after this are not in this scan's snapshot
        let ttys = SessionsAPI.terminalList().map(\.tty).filter { !$0.isEmpty }
        // The spares' Claude runs here too: not "elsewhere", though not a session yet.
        let ours = ttys + SBSpares.shared.ttys
        let agents = await Task.detached(priority: .utility) { SBBackground.agents(onTTYs: ttys) }.value
        var app: SBClaudeApp.Index?
        if t0 - claudeAppAt >= Self.claudeAppEvery {
            claudeAppAt = t0
            app = await Task.detached(priority: .utility) { SBClaudeApp.index() }.value
        }
        var outside: [SBBackground.Agent]?
        if t0 - elsewhereAt >= Self.elsewhereEvery {
            elsewhereAt = t0
            outside = await Task.detached(priority: .utility) {
                SBBackground.agentsElsewhere(notOn: ours) + SBClaudeApp.agents()
            }.value
        }
        merge(t0: t0, agents: agents)
        closeAwaySessions()
        moveWhenFree()
        switchOffFullLogins()
        continueAfterReset()
        moveBackWhenRoom()
        moveLoginsWhenFree()
        renameCopiesWhenFree()
        writeSlotOwners()
        if t0 - remoteAt >= 30, !remoteLooking, !SBMachines.all.isEmpty { remoteAt = t0; lookAtMachines() }
        if t0 - worktreeAt >= 10, !worktreeLooking { worktreeAt = t0; lookAtWorktrees() }
        if let outside { mergeElsewhere(outside) }
        if let app { mergeClaudeApp(app) }
        SBSpares.shared.tick()
        publish()
        SBKeepAwake.shared.update(working: workingHere())
        SBAlerts.shared.tick()
        if t0 - linksAt >= Self.linksEvery { linksAt = t0; refreshLinks() }
    }

    /// Each other machine: does it answer (for the new-session form), and which sessions run there.
    private func lookAtMachines() {
        remoteLooking = true
        let machines = SBMachines.all
        Task { @MainActor in
            for m in machines {
                let st = await SBMachines.prepare(m)
                remoteRunning[m.name] = st.ok ? await SBMachines.running(m) : nil
                guard st.ok, let home = st.home else { continue }
                await SBServe.sync(m, home: home)
                await adoptStarted(m, home: home)
                lookAtNodeOps(m.name)
            }
            remoteLooking = false
            publish()
        }
    }

    /// Sessions the phone started on a machine while this Mac was away (the server there,
    /// SBServe): they come into the sidebar, not running here (a click shows them).
    private func adoptStarted(_ m: SBMachines.Machine, home: String) async {
        guard let running = remoteRunning[m.name] else { return }
        let known = Set(reg.sessions.values.compactMap(\.session_id))
        let unknown = running.subtracting(known)
        guard !unknown.isEmpty else { return }
        let started = await SBServe.startedThere(m, home: home)
        for sid in unknown {
            // A new Codex, Grok or Antigravity session runs with the agent's own id, and started.json
            // knows it by the id it started on (switchboard-remote's alias).
            guard let info = started[sid] ?? started.first(where: { SBMachines.alias(host: m.host, $0.key) == sid })?.value else { continue }
            // The node starts Codex, Grok and Antigravity too (started.json says which).
            let agent = (info["agent"] as? String).flatMap { SBConversation.kinds.contains($0) ? $0 : nil } ?? "claude"
            let k = agent + ":" + sid
            guard reg.sessions[k] == nil else { continue }
            var e = SBEntry(key: k, agent: agent)
            e.session_id = sid
            e.machine = m.name
            let folder = info["cwd"] as? String ?? "~"
            e.cwd = folder
            // The name you gave on the phone, else its folder's.
            let given = (info["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            e.name = given ?? ((folder as NSString).lastPathComponent.isEmpty ? "Session" : (folder as NSString).lastPathComponent)
            e.custom_name = given != nil
            e.login_dir = info["login"] as? String ?? "~/.claude"
            e.cls = defaultClass(folder)
            e.labels = []
            e.first_seen = now
            e.last_activity = info["at"] as? Double ?? now
            e.open = false
            e.backend = "ghostty"
            e.state = "closed"
            reg.sessions[k] = e
            SessionSwitchLog.did("“\(e.name ?? sid)” was started on \(m.name) from the phone: it is in the sidebar now")
        }
        save()
        publish()
    }

    /// The work tree each agent session works in: the folder its conversation last worked in,
    /// else the slot its Claude claimed (it started in ~/Simplero and works there by path), else
    /// its folder. A session that does not run keeps the last one (wt_folder). Each work tree is
    /// looked at again after a minute while a session in it runs, else after 10 minutes (git,
    /// off the main thread). Closed sessions count for 30 days; archived ones for 7.
    private func lookAtWorktrees() {
        let slots = SBWorktree.slotsByOwner()
        var of: [String: String] = [:]
        var every: [String: Double] = [:]
        var changed = false
        let main = SBPaths.expand("~/Simplero")
        for e in reg.sessions.values where e.agent != nil && e.agent != "shell" && e.pinned == nil {
            var folder: String?
            if e.isOpen {
                let talked = details[e.key]?.cwd
                folder = talked ?? e.cwd
                if e.machine == nil, let pid = e.pid, let slot = slots[pid],
                   talked == nil || SBPaths.expand(talked!) == main { folder = slot }
                if let folder, !folder.isEmpty, folder != e.wt_folder { reg.sessions[e.key]?.wt_folder = folder; changed = true }
            } else {
                let recent = (e.last_activity ?? e.last_seen ?? e.closed_at ?? 0) > now - 30 * 86400
                let kept = e.archived != true || (e.archived_at ?? 0) > now - 7 * 86400
                guard recent, kept else { continue }
                folder = e.wt_folder ?? e.cwd
            }
            guard let folder, !folder.isEmpty else { continue }
            let key = (e.machine ?? "") + "|" + folder
            of[e.key] = key
            every[key] = min(every[key] ?? 600, e.isOpen ? 60 : 600)
        }
        if changed { save() }
        writeSlotOwners()
        worktreeOf = of
        let usedTrees = Set(of.values)
        if worktrees.keys.contains(where: { !usedTrees.contains($0) }) { worktrees = worktrees.filter { k, _ in usedTrees.contains(k) } }
        let stale = Set(every.filter { k, t in now - (worktrees[k]?.at ?? 0) >= t }.keys)
        // Sessions in a shared checkout: the files each one changed (its transcript), for its own count.
        let sharedSids: [String] = reg.sessions.values.compactMap { e in
            guard e.agent == "claude", let k = of[e.key], worktrees[k]?.info?.shared == true else { return nil }
            return e.session_id
        }
        if !sharedSids.isEmpty, !editsLooking {
            editsLooking = true
            Task.detached(priority: .utility) {
                var found: [String: Set<String>] = [:]
                for sid in sharedSids { if let f = SBEdits.files(sid) { found[sid] = f } }
                await MainActor.run {
                    let sb = Switchboard.shared
                    for (k, v) in found { sb.edits[k] = v }
                    sb.editsLooking = false
                    sb.publish()
                }
            }
        }
        guard !stale.isEmpty else { return }
        worktreeLooking = true
        let machines = SBMachines.all
        Task.detached(priority: .utility) {
            var found: [String: SBWorktree.Info?] = [:]
            let local = stale.filter { $0.hasPrefix("|") }
            if !local.isEmpty {
                let commands = SBWorktree.commands()
                for k in local { found[k] = SBWorktree.local(String(k.dropFirst()), commands: commands) }
            }
            for m in machines {
                let mine = stale.filter { $0.hasPrefix(m.name + "|") }
                guard !mine.isEmpty else { continue }
                let folders = mine.map { String($0.dropFirst(m.name.count + 1)) }
                let r = await SBMachines.worktrees(m, folders: folders)
                for f in folders { found[m.name + "|" + f] = r[f] }
            }
            await MainActor.run {
                let sb = Switchboard.shared
                let t = sb.now
                for (k, v) in found { sb.worktrees[k] = (t, v) }
                sb.worktreeLooking = false
                sb.publish()
            }
        }
    }

    /// The work tree of an open session, for the panel: also how far its branch is from the
    /// default branch, its uncommitted files, and the other sessions that work in it.
    private func worktreeObject(_ e: SBEntry) -> Any {
        guard e.isOpen, let key = worktreeOf[e.key], let w = worktrees[key]?.info else { return NSNull() }
        var top = SBPaths.tilde(w.top)
        if let m = e.machine, let home = SBMachines.status[m]?.home, top.hasPrefix(home) { top = "~" + top.dropFirst(home.count) }
        let sv: Any = w.server.map { ["l": $0.label, "u": $0.url, "up": $0.up] as [String: Any] } ?? NSNull()
        // The others in it: running ones first. The shared checkout is everyone's, so none there.
        let others: [[String: Any]] = w.shared ? [] : worktreeOf.filter { $0.key != e.key && $0.value == key }
            .compactMap { reg.sessions[$0.key] }
            .sorted { ($0.isOpen ? 0 : 1, -($0.last_activity ?? 0)) < ($1.isOpen ? 0 : 1, -($1.last_activity ?? 0)) }
            .prefix(6).map { o in ["k": o.key, "n": o.name ?? "Session", "o": o.isOpen, "ar": o.archived == true] }
        return ["top": top, "br": w.branch, "f": w.files, "a": w.add, "d": w.del, "sh": w.shared, "sv": sv,
                "ah": w.ahead, "bh": w.behind, "def": w.def, "ag": e.agent ?? "", "uc": uncommitted(e).map { $0 as Any } ?? NSNull(), "also": others] as [String: Any]
    }

    /// How many files with uncommitted changes the session has in its work tree: all of them in a
    /// work tree of its own; in a shared checkout only the ones it changed with Edit or Write.
    /// Nil: not known (no look yet, or a shared checkout and no transcript here).
    private func uncommitted(_ e: SBEntry) -> Int? {
        guard let key = worktreeOf[e.key], let w = worktrees[key]?.info else { return nil }
        guard w.shared else { return w.dirty.count }
        guard let sid = e.session_id, let mine = edits[sid] else { return nil }
        let top = w.top.hasSuffix("/") ? w.top : w.top + "/"
        return w.dirty.filter { mine.contains(top + $0) }.count
    }

    /// The files the session counts as its uncommitted ones (relative to its work tree), for Changes.
    func editedFiles(_ e: SBEntry) -> [String]? {
        guard let key = worktreeOf[e.key], let w = worktrees[key]?.info, w.shared,
              let sid = e.session_id, let mine = edits[sid] else { return nil }
        let top = w.top.hasSuffix("/") ? w.top : w.top + "/"
        return mine.filter { $0.hasPrefix(top) }.map { String($0.dropFirst(top.count)) }.sorted()
    }

    /// Changes (the diff browser) of a session, read now: what its branch changed against where it
    /// left the default branch, with uncommitted and new files. In a shared checkout: only the
    /// uncommitted changes of the files it changed itself.
    func changes(_ k: String) async -> [String: Any] {
        guard let e = reg.sessions[k] else { return ["error": "Switchboard does not know this session."] }
        var head: [String: Any] = ["k": k, "name": e.name ?? "Session", "machine": e.machine ?? "", "at": Int(now), "agent": e.agent ?? "",
                                   "editor": UserDefaults.standard.string(forKey: "sessions.editorApp") ?? "Zed"]
        guard let wt = worktreeFor(k) else {
            head["error"] = "Switchboard has not looked at the work tree of this session yet. It looks every minute."
            return head
        }
        var args = [wt.folder]
        if wt.shared {
            let place = SBPaths.tilde(wt.folder)
            guard let files = editedFiles(e) else {
                head["error"] = "This session works in the shared checkout \(place), where every session's changes are. Switchboard cannot tell which ones are its own: it has no transcript of this session on this Mac."
                return head
            }
            guard !files.isEmpty else {
                head["error"] = "This session works in the shared checkout \(place). It has not changed any file there with its Edit or Write tools."
                return head
            }
            args += ["files"] + files
        } else {
            args.append("branch")
        }
        let out: String?
        if let name = wt.machine, let m = SBMachines.named(name) {
            out = await SBMachines.diff(m, args)
        } else {
            let a = args
            out = await Task.detached(priority: .userInitiated) { SBWorktree.localDiff(a) }.value
        }
        guard let out else {
            head["error"] = wt.machine.map { "Switchboard could not reach \($0)." } ?? "git did not answer."
            return head
        }
        return SBWorktree.parseDiff(out).merging(head) { a, _ in a }.merging(["scope": wt.shared ? "session" : "branch"]) { a, _ in a }
    }

    /// The work tree of a session (folder, machine), for Changes.
    func worktreeFor(_ k: String) -> (folder: String, machine: String?, shared: Bool)? {
        guard let e = reg.sessions[k], let key = worktreeOf[k], let w = worktrees[key]?.info else { return nil }
        return (w.top, e.machine, w.shared)
    }

    private func runsOnMachine(_ e: SBEntry) -> Bool {
        guard let m = e.machine, let sid = e.session_id else { return false }
        return remoteRunning[m]?.contains(sid) == true
    }

    // MARK: Links and briefs

    /// How often to look for new links in the open sessions' transcripts.
    static let linksEvery = 10.0

    private func refreshLinks() {
        guard !linksRunning else { return }
        let open = reg.sessions.values.filter { $0.isOpen && $0.agent == "claude" }
            .compactMap { e in e.session_id.map { (sid: $0, loginDir: e.login_dir) } }
        guard !open.isEmpty else { return }
        linksRunning = true
        Task.detached(priority: .utility) {
            let found = SBLinks.index(open)
            var sizes: [String: Int] = [:]
            for s in open { sizes[s.sid] = SBLinks.transcriptSize(s.sid) }
            await MainActor.run {
                let sb = Switchboard.shared
                sb.linksRunning = false
                sb.links.merge(found) { _, new in new }
                sb.transcriptSizes = sizes
                sb.scheduleBriefs()
                sb.publish()
            }
        }
    }

    /// Read a session's conversation again when it grew and its agent stopped: the
    /// session in front after 90 s, the others after 15 minutes. Two at a time.
    private func scheduleBriefs() {
        guard summariesOn else { return }
        let focusedSF = SessionsStore.shared.focusedSurfaceID
        let candidates = reg.sessions.values.filter { $0.isOpen && $0.agent == "claude" && $0.session_id != nil }
            .sorted { a, b in
                let fa = a.surface_id != nil && a.surface_id == focusedSF, fb = b.surface_id != nil && b.surface_id == focusedSF
                return fa != fb ? fa : (a.last_activity ?? 0) > (b.last_activity ?? 0)
            }
        for e in candidates {
            guard pendingBriefs.count < 2, let sid = e.session_id, !pendingBriefs.contains(sid),
                  let size = transcriptSizes[sid], size > 0 else { continue }
            if e.state == "working" || e.screen == "working" { continue }
            if now - (failedBriefs[sid] ?? 0) < 300 { continue }
            // One read with an older prompt, or with the log cut another way: read it again.
            if let b = briefs[sid], b.v == 3, (b.lv ?? 1) == SBTopics.logVersion {
                let focused = e.surface_id != nil && e.surface_id == focusedSF
                if size - b.size < 2000 || now - b.at < (focused ? 90 : 900) { continue }
            }
            requestBrief(sid)
        }
    }

    private func requestBrief(_ sid: String) {
        pendingBriefs.insert(sid)
        publish()
        let prev = briefs[sid]
        let key = reg.sessions.values.first(where: { $0.session_id == sid })?.key
        let fixed = key.flatMap { topicStates[$0] } ?? [:]
        // The names of the sessions (the model may say one of them took a topic over).
        let names = Array(Set(reg.sessions.values.compactMap { $0.name }.filter { !$0.isEmpty && $0 != "untitled" }))
        Task.detached(priority: .utility) {
            let b = SBLinks.brief(sid, prev: prev, fixed: fixed, names: names)
            await MainActor.run {
                let sb = Switchboard.shared
                sb.pendingBriefs.remove(sid)
                if let b {
                    sb.briefs[sid] = b
                    let all = sb.briefs
                    SBFiles.queue.async { SBLinks.saveBriefs(all) }
                } else {
                    sb.failedBriefs[sid] = sb.now
                }
                sb.publish()
            }
        }
    }

    /// Conversations that run in another terminal (cmux, Terminal, an editor). They show as
    /// closed here ("· cmux"), so the sidebar and search list them; opening one asks, ends it
    /// there and resumes it here. Before this, only sessions known from the cmux days showed:
    /// one started in cmux later never appeared.
    private func mergeElsewhere(_ agents: [SBBackground.Agent]) {
        let now = self.now
        var seenElsewhere = Set<String>()
        defer { elsewhereKeys = seenElsewhere }
        for a in agents {
            guard let sid = a.sid else { continue }
            let key = "\(a.kind):\(sid)"
            let known = reg.sessions[key]
            // Running here, opening here, or in a login switch: this app owns it.
            if let x = known, x.isOpen || now - (x.opening_at ?? 0) < 25 || switching.contains(key) { continue }
            var e = known ?? {
                var n = SBEntry(key: key, agent: a.kind)
                n.session_id = sid
                n.cls = defaultClass(a.cwd)
                n.labels = []
                n.first_seen = now
                n.custom_name = false
                n.open = false
                // Sorted with the other closed sessions by when it last did something.
                n.closed_at = a.transcriptMtime ?? now
                n.app_only = a.inClaudeApp ? true : nil
                return n
            }()
            e.backend = a.inClaudeApp ? "claude-app" : "cmux"
            e.closed_reason = e.backend
            e.pid = a.pid
            e.login_dir = a.loginDir
            if let mt = a.transcriptMtime { e.last_activity = mt }
            followRename(&e, a.transcriptTitle)
            if e.custom_name != true {
                e.cwd = a.cwd ?? e.cwd
                if let t = a.transcriptTitle, !t.isEmpty {
                    e.name = t
                } else if e.name == nil || e.name!.isEmpty {
                    let ask = a.kind == "claude" ? SBBackground.lookupConversation(sid)?.firstAsk : nil
                    e.name = ask ?? sessionName(e, transcriptTitle: nil, terminalTitle: "")
                }
            }
            e.state = stateOf(e)
            reg.sessions[key] = e
            seenElsewhere.insert(key)
        }
        if !agents.isEmpty { saveIfChanged() }
    }

    /// The Claude app's Code sessions that do not run there now: listed as closed ("Claude
    /// app"), so the sidebar and search show them, with the app's names. Opening one resumes
    /// it here. One archived in the app (or gone from it) goes here too, unless it was opened
    /// here since: then it is a Switchboard session like any other.
    private func mergeClaudeApp(_ app: SBClaudeApp.Index) {
        let now = self.now
        var listed = Set<String>()
        var changed = false
        // Conversations a session went on from in a copy (Claude Code copies a conversation to a new
        // id when it resumes under another login): that session is this one, not a second row.
        let copied = Set(reg.sessions.values.compactMap { $0.was })
        for s in app.sessions {
            let key = "claude:\(s.sid)"
            listed.insert(key)
            let known = reg.sessions[key]
            if known == nil && (removedFromApp.contains(s.sid) || copied.contains(key)) { continue }
            // Running here, opening here, in a login switch, running in the app (mergeElsewhere
            // has it), or a Switchboard session that has not been in the app since.
            if let x = known, x.isOpen || now - (x.opening_at ?? 0) < 25 || switching.contains(key)
                || elsewhereKeys.contains(key) || x.backend != "claude-app" { continue }
            var e = known ?? {
                var n = SBEntry(key: key, agent: "claude")
                n.session_id = s.sid
                n.cls = defaultClass(s.cwd)
                n.labels = []
                n.first_seen = now
                n.custom_name = false
                n.open = false
                n.app_only = true
                n.backend = "claude-app"
                n.closed_reason = "claude-app"
                return n
            }()
            let before = [e.name, e.cwd, e.login_dir, e.last_message, e.closed_at.map { "\($0)" }]
            if e.custom_name != true, !s.title.isEmpty { e.name = s.title }
            if e.name == nil || e.name!.isEmpty {
                e.name = SBBackground.lookupConversation(s.sid)?.firstAsk ?? sessionName(e, transcriptTitle: nil, terminalTitle: "")
            }
            e.cwd = s.cwd ?? e.cwd
            if let l = s.loginDir { e.login_dir = l }
            e.last_message = s.wrapUp ?? e.last_message
            e.closed_at = max(e.closed_at ?? 0, s.lastActivity)
            e.last_activity = max(e.last_activity ?? 0, s.lastActivity)
            e.state = stateOf(e)
            if known == nil || before != [e.name, e.cwd, e.login_dir, e.last_message, e.closed_at.map { "\($0)" }] {
                reg.sessions[key] = e
                changed = true
            }
        }
        // A row the Claude app's list made for a conversation a session went on from in a copy goes.
        let ghosts = reg.sessions.filter { k, e in
            copied.contains(k) && e.app_only == true && e.backend == "claude-app" && !e.isOpen && e.pinned == nil
                && !elsewhereKeys.contains(k) && now - (e.opening_at ?? 0) >= 25 && !switching.contains(k)
        }.keys
        for k in ghosts { reg.sessions.removeValue(forKey: k) }
        if !ghosts.isEmpty { changed = true }
        if app.complete {
            let gone = reg.sessions.filter { k, e in
                e.app_only == true && e.backend == "claude-app" && !e.isOpen && e.pinned == nil && !listed.contains(k)
                    && !elsewhereKeys.contains(k) && now - (e.opening_at ?? 0) >= 25 && !switching.contains(k)
            }.keys
            for k in gone { reg.sessions.removeValue(forKey: k) }
            if !gone.isEmpty { changed = true }
            let inApp = Set(app.sessions.map(\.sid))
            if !removedFromApp.isSubset(of: inApp) {
                removedFromApp.formIntersection(inApp)
                UserDefaults.standard.set(Array(removedFromApp), forKey: "sessions.claudeApp.removed")
            }
        }
        if changed { save() }
    }

    /// Where a session that runs outside Switchboard runs, for messages.
    private func elsewhereName(_ e: SBEntry?) -> String {
        e?.backend == "claude-app" ? "the Claude app" : "cmux or another terminal"
    }

    private func merge(t0: Double, agents: [SBBackground.Agent]) {
        let now = self.now
        let terms = SessionsAPI.terminalList()   // fresh: tabs may have opened or closed meanwhile
        let byTTY = Dictionary(terms.map { ($0.tty, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        var perTab: [String: Int] = [:]
        var busyNow = Set<String>()
        defer { backgroundBusy = busyNow }
        let found = agents.compactMap { a in byTTY[a.tty].map { (a, $0) } }
        for (_, t) in found { perTab["g:" + t.tab, default: 0] += 1 }
        // How many tabs each session has (its tabs share a "ws" id), by the tab a row knows
        // ("g:" + tab, its workspace_id): the cards' tab badge.
        var tabsOf: [String: Set<String>] = [:]
        for t in terms where !t.ws.isEmpty { tabsOf[t.ws, default: []].insert(t.tab) }
        tabCounts = Dictionary(terms.map { ("g:" + $0.tab, tabsOf[$0.ws]?.count ?? 1) }, uniquingKeysWith: { a, _ in a })

        for (a, t) in found {
            let wid = "g:" + t.tab, sf = t.id
            let title = !t.programTitle.isEmpty ? t.programTitle : (!t.title.isEmpty ? t.title : t.tabTitle)
            let screen = screenOf(sf)
            var key = a.sid.map { "\(a.kind):\($0)" } ?? "surface:\(sf)"
            if a.sid == nil, let known = reg.sessions.first(where: { $0.value.surface_id == sf
                && ($0.value.isOpen || now - ($0.value.opening_at ?? 0) < 25)
                && !$0.key.hasPrefix("surface:") && !$0.key.hasPrefix("shell:") })?.key {
                // No id on the command line or in a session file (yet): this terminal belongs to
                // the session it already showed, or the one we just opened it for.
                key = known
            }
            let cwd = a.cwd ?? (t.cwd.isEmpty ? nil : t.cwd)
            // The same terminal now runs another conversation (after /clear, a fork, a resume):
            // carry the name, class and labels over.
            if reg.sessions[key] == nil,
               let old = reg.sessions.first(where: { $0.value.surface_id == sf && $0.value.isOpen && $0.key != key })?.key,
               var moved = reg.sessions.removeValue(forKey: old) {
                let oldSid = moved.session_id, oldAgent = moved.agent
                moved.key = key
                moved.session_id = a.sid
                moved.agent = a.kind
                moved.was = old
                if a.kind == "claude", oldAgent == "claude", let sid = a.sid, !(moved.name ?? "").isEmpty,
                   SBBackground.isAutoBranchTitle(a.transcriptTitle) || (oldSid != nil && SBBackground.forkedFrom(sid) == oldSid) {
                    // Claude Code went on in a copy of the same conversation (it does so when it resumes
                    // under another login): the session keeps its name, and Claude gets it back too.
                    keepNameOfCopy(&moved, oldKey: old, oldSid: oldSid, copyTitle: a.transcriptTitle)
                }
                reg.sessions[key] = moved
                SBBoard.shared.follow(old, to: key)
            } else if reg.sessions[key] != nil, !key.hasPrefix("surface:"),
                      let old = reg.sessions.first(where: { $0.value.surface_id == sf && $0.key.hasPrefix("surface:") && $0.key != key })?.key,
                      let gone = reg.sessions.removeValue(forKey: old) {
                // A Codex, Grok or Antigravity session whose id was learned late, and that already
                // has a row (an earlier run of the same conversation): one row, with the name you gave.
                if gone.custom_name == true, let n = gone.name, !n.isEmpty {
                    reg.sessions[key]?.name = n
                    reg.sessions[key]?.custom_name = true
                    if let t = a.transcriptTitle { reg.sessions[key]?.rename_seen = t }
                }
                // Back and forward knew it by the terminal's key: they follow it to this row.
                reg.sessions[key]?.was = old
                SBBoard.shared.follow(old, to: key)
            }
            var e = reg.sessions[key] ?? {
                var n = SBEntry(key: key, agent: a.kind)
                n.session_id = a.sid
                n.name = title
                n.cls = defaultClass(cwd)
                n.labels = []
                n.login_dir = a.loginDir
                n.first_seen = now
                n.custom_name = false
                return n
            }()
            let shownBefore = e.isOpen && e.surface_id == sf
            if let o = pendingOwners.removeValue(forKey: sf), e.owner == nil { e.owner = o }
            if e.owner == nil { e.owner = UUID().uuidString.lowercased() }
            if let given = pendingNames.removeValue(forKey: sf) {
                e.name = given.name
                e.custom_name = true
                e.rename_seen = a.transcriptTitle   // an older /rename does not undo the name you just gave
            }
            if let id = a.tmux {
                // Runs in tmux on this Mac: the id of its tmux session (the agent's own id, once known).
                e.tmux = id
                tmuxShown.insert(sf)
            }
            followRename(&e, a.transcriptTitle)
            if e.custom_name != true {
                e.cwd = e.cwd ?? cwd
                if e.backend == "claude-app", a.transcriptTitle == nil, let n = e.name, !n.isEmpty {
                    // Moved here from the Claude app: it keeps the app's name (most of the app's
                    // conversation files do not have it), not the terminal's title.
                    e.custom_name = true
                } else {
                    e.name = sessionName(e, transcriptTitle: a.transcriptTitle, terminalTitle: title)
                }
            }
            e.shared_ws = (perTab[wid] ?? 0) > 1
            e.tab_title = nil
            e.open = true
            e.closed_at = nil
            e.closed_reason = nil
            e.opening_at = nil
            e.workspace_id = wid
            e.surface_id = sf
            e.pid = a.pid
            e.machine = a.machine
            details[key] = (a.model, a.lastCwd)
            e.cwd = cwd ?? e.cwd
            e.branch = a.branch
            e.last_seen = now
            e.backend = "ghostty"
            e.app_only = nil
            // You switch logins on purpose (quota), so the running login is the truth.
            // Reopen always uses the login a session last ran with.
            e.login_dir = a.loginDir
            let chk = checks(sf, screen)
            if a.kind == "claude", a.machine == nil { noteLoginError(key, e, screen, failed: chk.loginFailed, new: !shownBefore) }
            if a.kind == "claude" { answerOwnerDialog(sf, chk.ownerStep, name: e.name ?? "This session") }
            let st = chk.state
            e.screen = st
            if a.machine == nil, chk.backgroundBusy { busyNow.insert(key) }
            e.working_line = chk.workingLine
            e.tail = chk.tail
            e.last_message = nil
            e.last_message_at = nil
            if let mt = a.transcriptMtime { e.last_activity = mt }
            if let sid = a.sid { e.artifacts = Array((artifacts[sid] ?? []).suffix(10)) }
            let skey = chk.summaryKey
            let carried = st != "working" && carrySummary(&e, to: skey, sf: sf, cols: t.cols, mtime: a.transcriptMtime)
            if let mt = a.transcriptMtime { lastMtime[sf] = mt } else { lastMtime.removeValue(forKey: sf) }
            if st != "working", let tail = e.tail, !tail.isEmpty {
                if let s = summaries[skey] {
                    e.summary = s
                } else if !carried {
                    // A new agent message: show "Reading" until Haiku answers, never the old text.
                    if e.summary_key != skey { e.summary = nil }
                    requestSummary(skey, tail, session: key)
                }
            }
            if st == "working" { e.summary = nil }
            // Codex, Grok or Antigravity on another machine: no conversation file here to date it,
            // so its screen does (a new answer, or when it started).
            if a.transcriptMtime == nil, a.machine != nil, e.last_activity == nil || (e.summary_key != skey && st != "working" && !carried) {
                e.last_activity = now
            }
            e.summary_key = skey
            e.split = t.surfacesInTab > 1
            let wasState = e.state
            e.state = stateOf(e)
            if Self.answeredStates.contains(e.state ?? "") {
                // When the turn ended: the conversation file's time (not when the summary came back).
                if answeredAt[key] == nil || !Self.answeredStates.contains(wasState ?? "") {
                    answeredAt[key] = min(e.last_activity ?? now, now)
                }
            } else if e.state != "reading" {
                answeredAt[key] = nil
            }
            if Self.needsStates.contains(e.state ?? "") {
                // From when the agent stopped (a summary that is still being read does not count).
                if needsSince[key] == nil { needsSince[key] = min(e.last_activity ?? now, now) }
            } else {
                needsSince[key] = nil
            }
            reg.sessions[key] = e
            seen.insert(key)
        }

        // One window holds every session; the tabs of a session share a "ws" id. A session
        // with no agent in any of its tabs is a shell session, so every session shows in the sidebar.
        let agentSurfaces = Set(found.map { $0.1.id })
        var byWS: [String: [SessionsAPI.Terminal]] = [:]
        for t in terms where !t.ws.isEmpty { byWS[t.ws, default: []].append(t) }
        let agentWSs = Set(byWS.filter { $0.value.contains { agentSurfaces.contains($0.id) } }.keys)
        recentNew = recentNew.filter { now - $0.value < 120 }
        pendingNames = pendingNames.filter { now - $0.value.at < 300 }
        needsSince = needsSince.filter { seen.contains($0.key) }
        answeredAt = answeredAt.filter { seen.contains($0.key) }
        loginErrorSeen = loginErrorSeen.filter { seen.contains($0.key) }
        loginErrorQuiet = loginErrorQuiet.filter { seen.contains($0.key) && now < $0.value }
        let liveIDs = Set(terms.map(\.id))
        screenMemo = screenMemo.filter { liveIDs.contains($0.key) }
        checkMemo = checkMemo.filter { liveIDs.contains($0.key) }
        widths = widths.filter { liveIDs.contains($0.key) }
        lastMtime = lastMtime.filter { liveIDs.contains($0.key) }
        for (ws, ts) in byWS where !agentWSs.contains(ws) {
            let k = "shell:" + ws
            var e: SBEntry
            if let x = reg.sessions[k] {
                e = x
            } else {
                // A Claude session starts in a shell: give it a moment before calling it a shell.
                if ts.contains(where: { now - (recentNew[$0.id] ?? 0) < 20 }) { continue }
                let cwd0 = ts[0].cwd.isEmpty ? SBPaths.home : ts[0].cwd
                e = SBEntry(key: k, agent: "shell")
                e.labels = []
                e.cls = defaultClass(cwd0)
                e.first_seen = now
                e.custom_name = false
                e.backend = "ghostty"
                e.last_activity = now
            }
            let t = ts.first(where: { $0.id == e.surface_id }) ?? ts[0]
            e.open = true
            e.closed_at = nil
            e.closed_reason = nil
            e.surface_id = t.id
            e.workspace_id = "g:" + t.tab
            reg.sessions[k] = e
            seen.insert(k)
        }

        // Shell sessions: open while their terminal exists. Name = folder; line = what runs in it.
        let bySurface = Dictionary(terms.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (k, var e) in reg.sessions where e.agent == "shell" && e.isOpen {
            if k.hasPrefix("shell:") && agentWSs.contains(String(k.dropFirst(6))) { continue }   // an agent took over: this row closes
            guard let t = bySurface[e.surface_id ?? ""] else { continue }
            let oldCwd = e.cwd
            if !t.cwd.isEmpty { e.cwd = t.cwd }
            e.workspace_id = "g:" + t.tab
            if e.custom_name != true {
                let b = basename(e.cwd)
                e.name = b.isEmpty ? "~" : b
            }
            // A title that is a path (~/Simplero) is the shell at its prompt: nothing runs.
            let raw = SBScreen.strip(!t.programTitle.isEmpty ? t.programTitle : t.title)
            let line = raw.hasPrefix("/") || raw.hasPrefix("~") ? "" : SBScreen.cleanTerminalTitle(raw) ?? ""
            if line != (e.working_line ?? "") || e.cwd != oldCwd { e.last_activity = now }
            e.working_line = line
            e.last_seen = now
            e.state = stateOf(e)
            reg.sessions[k] = e
            seen.insert(k)
        }

        // Sessions not running any more.
        var closedNow: [String] = []
        var endedOnMachines = Set<String>()
        for (k, var e) in reg.sessions where e.isOpen && !seen.contains(k) {
            if (e.first_seen ?? 0) > t0 || (e.opening_at ?? 0) > t0 { continue }   // created or reopened while this scan ran
            // On another machine, between two tries to connect again: it still runs there.
            if e.machine != nil, e.closing == nil, let sf = e.surface_id,
               let last = SessionsAPI.activeText(sf)?.split(separator: "\n").last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
               last.contains("Connecting again in 5 s") { continue }
            // In tmux on this Mac, and you closed its tab: its agent ends too (not when Switchboard quits).
            if e.tmux != nil, e.machine == nil, e.closing == nil, !SBLocalTmux.quitting, !SessionsVersion.quittingForUpdate,
               let sf = e.surface_id, tmuxShown.contains(sf), SessionsAPI.surface(id: sf) == nil {
                stopRemote(e)
            }
            if let sf = e.surface_id { tmuxShown.remove(sf) }
            // Ended on its machine, not by this Mac: maybe the phone's Close or Done there (ops.json).
            if let m = e.machine, e.closing == nil { endedOnMachines.insert(m) }
            e.open = false
            e.closed_at = now
            e.closed_reason = e.closing ?? "vanished"
            e.closing = nil
            e.screen = nil
            if e.pinned != nil { e.working_line = "" }
            e.state = stateOf(e)
            reg.sessions[k] = e
            closedNow.append(k)
        }
        // A shell is gone with its terminal; a pinned one stays (opening it starts it again).
        for k in closedNow where reg.sessions[k]?.agent == "shell" && reg.sessions[k]?.pinned == nil { reg.sessions.removeValue(forKey: k) }
        saveIfChanged()
        for m in endedOnMachines { lookAtNodeOps(m) }
    }

    /// The last 120 lines of a terminal. Copying them means copying the whole scrollback,
    /// which is slow for long sessions, so it happens only when the screen changed and the
    /// agent is not working; otherwise the last copy (or the active area) does.
    private var screenMemo: [String: (active: String, screen: String)] = [:]

    private func screenOf(_ sf: String) -> String {
        guard let active = SessionsAPI.activeText(sf) else { return "" }
        if let m = screenMemo[sf], m.active == active { return m.screen }
        if SBScreen.state(active) == "working" { return active }
        let screen = SessionsAPI.screenText(sf) ?? active
        screenMemo[sf] = (active, screen)
        return screen
    }

    /// What the scan reads from a screen. Each depends only on the screen's text.
    private struct ScreenChecks {
        let state: String
        /// Background shells, monitors or agents still run after the turn (not while it works).
        let backgroundBusy: Bool
        let workingLine: String
        let tail: String
        let summaryKey: String
        let loginFailed: Bool
        let ownerStep: SBOwnerDialog.Step?
    }

    /// The last checks of each terminal, with the screen they were read from. Most sessions wait
    /// for you, so their screen is the same as at the last scan: the checks (line splits and
    /// regular expressions) ran again for nothing, 28% of the main thread (2026-12-30).
    private var checkMemo: [String: (screen: String, checks: ScreenChecks)] = [:]

    private func checks(_ sf: String, _ screen: String) -> ScreenChecks {
        if let m = checkMemo[sf], m.screen == screen { return m.checks }
        let st = SBScreen.state(screen)
        let c = ScreenChecks(state: st,
                             backgroundBusy: st != "working" && SBScreen.backgroundBusy(screen),
                             workingLine: st == "working" ? SBScreen.workingLine(screen) : "",
                             tail: SBScreen.cleanTail(screen),
                             summaryKey: SBScreen.summaryKey(screen),
                             loginFailed: SBScreen.loginFailed(screen),
                             ownerStep: SBOwnerDialog.step(screen))
        checkMemo[sf] = (screen, c)
        return c
    }

    /// A new width rewraps the screen (the sidebar went from one column to two, the window
    /// got wider), so its summary key changes, but the conversation did not. Within 20 s of a
    /// width change, and with no new line in the conversation file, the session keeps its
    /// summary under the new key: no "Reading", and no new Haiku call (2026-12-11).
    private func carrySummary(_ e: inout SBEntry, to skey: String, sf: String, cols: Int, mtime: Double?) -> Bool {
        if cols > 0 {
            if let w = widths[sf], w.cols != cols {
                widths[sf] = (cols, now, lastMtime[sf])
            } else if widths[sf] == nil {
                widths[sf] = (cols, 0, nil)
            }
        }
        guard let w = widths[sf], now - w.at < 20, let old = e.summary_key, old != skey,
              let s = e.summary, summaries[skey] == nil, e.screen != "working",
              mtime == nil || mtime == w.mtime else { return false }
        summaries[skey] = s
        summaryOrder.append(skey)
        if e.ack_key == old { e.ack_key = skey }
        summariesDirty = true
        return true
    }

    private func requestSummary(_ key: String, _ tail: String, session: String) {
        SBBackground.SummaryWants.shared.set(session, key)
        guard summariesOn, !pendingSummaries.contains(key), now - (failedSummaries[key] ?? 0) > 60 else { return }
        pendingSummaries.insert(key)
        SBBackground.summaryQueue.addOperation {
            // The screen changed while this waited in the queue: its summary is not wanted any
            // more. Without this, a screen that changes at every scan fills the queue, and the
            // other sessions wait for hours.
            guard SBBackground.SummaryWants.shared.wanted(key) else {
                Task { @MainActor in Switchboard.shared.pendingSummaries.remove(key) }
                return
            }
            let s = SBBackground.summarize(tail)
            Task { @MainActor in Switchboard.shared.summaryDone(key, s) }
        }
    }

    private func summaryDone(_ key: String, _ s: SBSummary?) {
        pendingSummaries.remove(key)
        failedSummaries = failedSummaries.filter { now - $0.value < 600 }
        guard let s else { failedSummaries[key] = now; return }
        summaries[key] = s
        summaryOrder.removeAll { $0 == key }
        summaryOrder.append(key)
        if summaries.count > 2000 {
            let inUse = Set(reg.sessions.values.compactMap(\.summary_key))
            var dropped = 0
            summaryOrder.removeAll { k in
                guard dropped < 500, !inUse.contains(k) else { return false }
                summaries.removeValue(forKey: k)
                dropped += 1
                return true
            }
        }
        saveSummaries()
        // Show it now, not at the next scan.
        for (k, var e) in reg.sessions where e.isOpen && e.summary_key == key && e.screen != "working" {
            e.summary = s
            if e.custom_name != true && e.agent != "shell" && (e.name ?? "").isEmpty { e.name = s.title }
            e.state = stateOf(e)
            reg.sessions[k] = e
        }
        publish()
    }

    /// Every 60 s: plan usage and sign-ins (every 3 minutes; every minute for 10 minutes after
    /// Sign in again), artifact links.
    private func slowWork() {
        if summariesDirty { summariesDirty = false; saveSummaries() }
        let sessions = reg.sessions.values.compactMap { e in e.session_id.map { ($0, e.login_dir) } }
        let fetchUsage = now - usageAt >= (now < signInWatchUntil ? 60 : 180)
        if fetchUsage { usageAt = now }
        Task.detached(priority: .utility) {
            var fresh: [String: [String: Any]] = [:]
            var reads: [String: SBBackground.UsageRead] = [:]
            if fetchUsage {
                for d in SBLogins.dirs {
                    guard let r = SBBackground.fetchUsage(d) else { continue }
                    reads[d] = r
                    if let u = r.usage { fresh[d] = u }
                }
            }
            SBBackground.indexArtifacts(sessions.map { (sid: $0.0, loginDir: $0.1) })
            let arts = SBBackground.artifactsBySession()
            await MainActor.run {
                let sb = Switchboard.shared
                sb.artifacts = arts
                if fetchUsage { sb.updateSignIns(reads); sb.updateUsage(fresh) }
            }
        }
    }

    /// Usage per login, with a history of the weekly % (one point per 20 minutes, 7 days)
    /// for the graph in the panel.
    private func updateUsage(_ fresh: [String: [String: Any]]) {
        var hist = (SBFiles.readJSON(SBPaths.usageHistory) as? [String: [[Any]]]) ?? [:]
        let now = self.now
        var out: [String: Any] = [:]
        // A login that no session uses keeps an old token, so the API does not answer for it (Claude
        // renews the token only while it runs). Its last read still holds: it stays, also over a restart
        // (usage-last.json), with when it was read ("at"), until the reset time of each window passes.
        var last = usage.isEmpty ? ((SBFiles.readJSON(SBPaths.usageLast) as? [String: Any]) ?? [:]) : usage
        for (d, u) in fresh { var u = u; u["at"] = Int(now); last[d] = u }
        for d in SBLogins.dirs {
            var u = (last[d] as? [String: Any]) ?? [:]
            u.removeValue(forKey: "hist")
            if fresh[d] == nil {
                // A window whose reset time passed since the read: its number is not known now.
                for w in ["h5", "wk"] {
                    if let r = (u[w] as? [String: Any])?["r"] as? String, let t = Self.isoDate(r), t.timeIntervalSince1970 < now {
                        u[w] = NSNull()
                    }
                }
            }
            var h = (hist[d] ?? []).filter { now - (($0.first as? NSNumber)?.doubleValue ?? 0) < 7 * 86400 }
            if let wk = u["wk"] as? [String: Any], let p = wk["p"] {
                let last = (h.last?.first as? NSNumber)?.doubleValue ?? 0
                if h.isEmpty || now - last > 1200 {
                    h.append([Int(now), p, (u["h5"] as? [String: Any])?["p"] ?? NSNull()])
                }
            }
            hist[d] = h
            u["hist"] = h
            out[d] = u
        }
        let keep = out.mapValues { v -> Any in var u = (v as? [String: Any]) ?? [:]; u.removeValue(forKey: "hist"); return u }
        if writable { SBFiles.queue.async { SBFiles.writeJSON(hist, SBPaths.usageHistory); SBFiles.writeJSON(keep, SBPaths.usageLast) } }
        usage = out
        SBBackground.setOwnUsage(out)
        publish()
    }

    /// For checks (/sb/limits): plan usage per login until the next fetch.
    func setUsageForCheck(_ u: [String: Any]) {
        for (d, x) in u { usage[d] = x }
        usageAt = now
        publish()
    }

    // MARK: Topics (In this session)

    /// The session's topics for the pages, in the order they came up: "s" is the state shown
    /// (Calvin's own first, then "moved" for work sent to another session unless the model says
    /// it is done, then the model's),
    /// "mv" the sessions it went to ([name, key or ""]), "o" Calvin's state, "fa"/"la" when it
    /// came up and its latest turn.
    private func topicsJSON(_ e: SBEntry, _ br: SBBrief?) -> [[String: Any]] {
        guard let br else { return [] }
        guard br.v == 3, let items = br.items else {
            return (br.topics ?? []).map { t in ["t": t.title, "s": t.state, "x": t.status ?? "", "l": t.links] as [String: Any] }
        }
        let mine = topicStates[e.key] ?? [:]
        let moves = br.moves ?? []
        return items.map { t in
            var names: [String] = []
            for m in moves where m.topic == t.id && !names.contains(m.name) { names.append(m.name) }
            for n in t.to ?? [] where !names.contains(n) { names.append(n) }
            let mv: [[String]] = names.map { [$0, sessionKey(named: $0) ?? ""] }
            // Done is done, also when some of its work went to another session.
            let st = mine[t.id] ?? (names.isEmpty || t.state == "done" ? t.state : "moved")
            var o: [String: Any] = ["i": t.id, "t": t.title, "s": st, "ms": t.state, "x": t.status ?? "", "l": t.links,
                                    "mv": mv, "fa": Int(t.first?.at ?? 0), "la": Int(t.last?.at ?? 0)]
            if let m = mine[t.id] { o["o"] = m }
            if t.first != nil { o["f"] = true }
            return o
        }
    }

    /// The session a name in a transcript means (as `switchboard send` finds it): its name, else
    /// a key or the start of one. The open one first, then the newest.
    func sessionKey(named n: String) -> String? {
        if let memo = namesMemo {
            if let hit = memo[n] { return hit }
            let k = findSessionKey(named: n)
            namesMemo?[n] = .some(k)
            return k
        }
        return findSessionKey(named: n)
    }

    /// While the pages' data is built: the sessions by their name in lower case, and the names
    /// already looked up. Each topic of each row asks for the session its work went to; a walk
    /// through every session for each was 4% of the main thread. Nil outside a build.
    private var namesMemo: [String: String?]?
    private var namesIndex: [String: [SBEntry]]?

    private func findSessionKey(named n: String) -> String? {
        let low = n.lowercased()
        let all = reg.sessions.values
        let hits: [SBEntry]
        if namesMemo != nil {
            if namesIndex == nil { namesIndex = Dictionary(grouping: all) { ($0.name ?? "").lowercased() } }
            hits = namesIndex?[low] ?? []
        } else {
            hits = all.filter { ($0.name ?? "").lowercased() == low }
        }
        let pick = hits.isEmpty ? all.filter { n.count >= 6 && ($0.key.hasPrefix(n) || $0.key.split(separator: ":").last.map { $0.hasPrefix(n) } == true) } : hits
        return pick.sorted { a, b in a.isOpen != b.isOpen ? a.isOpen : (a.last_activity ?? 0) > (b.last_activity ?? 0) }.first?.key
    }

    /// Calvin's state for a topic (nil: Switchboard's reading again).
    func setTopicState(_ k: String, _ id: String, _ state: String?) {
        guard ["working", "you", "later", "done", "hidden", nil].contains(state) else { return }
        var m = topicStates[k] ?? [:]
        m[id] = state
        topicStates[k] = m.isEmpty ? nil : m
        let all = topicStates
        SBFiles.queue.async { SBLinks.saveTopicStates(all) }
        publish()
    }

    /// The turns of a topic (where it came up, and its latest), read from the transcript, for the panel.
    func topicTurns(_ k: String, _ id: String) async -> [String: Any] {
        guard let e = reg.sessions[k], let sid = e.session_id, let t = briefs[sid]?.items?.first(where: { $0.id == id }) else {
            return ["k": k, "i": id, "turns": []]
        }
        return await Task.detached(priority: .userInitiated) { Self.turns(sid: sid, k: k, t) }.value
    }

    nonisolated static func turns(sid: String, k: String, _ t: SBTopic) -> [String: Any] {
        guard let path = SBBackground.transcriptPath(sid) else { return ["k": k, "i": t.id, "turns": [], "none": true] }
        var turns: [[String: Any]] = []
        var seen = Set<String>()
        for (n, r) in [t.first, t.last].compactMap({ $0 }).enumerated() where seen.insert(r.u).inserted {
            if var d = SBTopics.turn(path, r, title: t.title, status: t.status ?? "") {
                d["w"] = n == 0 ? "first" : "last"
                turns.append(d)
            }
        }
        return ["k": k, "i": t.id, "turns": turns]
    }

    /// For checks: a session's topics as the pages get them (open or not); with `brief`, that
    /// brief first (a JSON SBBrief); with `turns`, a topic's turns.
    func topicCheck(_ k: String, brief: Any?, turns id: String?) -> [String: Any] {
        guard let e = reg.sessions[k], let sid = e.session_id else { return ["error": "no session"] }
        if let brief, let d = try? JSONSerialization.data(withJSONObject: brief), let b = try? JSONDecoder().decode(SBBrief.self, from: d) {
            briefs[sid] = b
            publish()
        }
        var out: [String: Any] = ["k": k, "bt": topicsJSON(e, briefs[sid]), "v": briefs[sid]?.v ?? 0, "states": topicStates[k] ?? [:]]
        if let id, let t = briefs[sid]?.items?.first(where: { $0.id == id }) { out["turns"] = Self.turns(sid: sid, k: k, t) }
        return out
    }

    // MARK: Feeding the pages

    /// What a row of a session that does not run shows, apart from its entry: made again only
    /// when one of these changed.
    private struct RowInputs: Equatable {
        let e: SBEntry
        let note: String?
        let seen: Double
        let elsewhere: Bool
        let loginMove: String?
        let worktrees: Int
        let board: Int
        let logins: Int
    }

    /// The rows of sessions that do not run (closed, pinned, archived: most of the list), with
    /// what they were made from. Each scan made all of them again, also with nothing changed
    /// (the QA copy used 27.5% CPU with no session open, 2026-12-30). A running session's row
    /// is always made again: its screen, links, brief and pull requests change on their own.
    /// `json`: the row as JSON (sorted keys), made at the first publish that needs it.
    private var stillRows: [String: (inputs: RowInputs, row: [String: Any], json: Data?)] = [:]
    private var stillRowsUsed: [String: (inputs: RowInputs, row: [String: Any], json: Data?)] = [:]

    private func row(_ e: SBEntry) -> [String: Any] {
        guard !e.isOpen else { return compact(e) }
        let inputs = RowInputs(e: e, note: restartNote(e), seen: macSeen[e.key] ?? 0,
                               elsewhere: elsewhereKeys.contains(e.key) || runsOnMachine(e),
                               loginMove: loginMoves[e.key], worktrees: worktreesGen,
                               board: SBBoard.shared.version, logins: SBLogins.version)
        if let c = stillRows[e.key], c.inputs == inputs {
            stillRowsUsed[e.key] = c
            return c.row
        }
        let r = compact(e)
        stillRowsUsed[e.key] = (inputs, r, nil)
        return r
    }

    /// The note a row shows during and after a Restart (under its old key too, `was`), while it lasts.
    private func restartNote(_ e: SBEntry) -> String? {
        (restartNotes[e.key] ?? e.was.flatMap { restartNotes[$0] }).flatMap { now < $0.until ? $0.text : nil }
    }

    private func compact(_ e: SBEntry) -> [String: Any] {
        let s = e.summary
        let st = e.state ?? stateOf(e)
        // Reply buttons only for a real choice the agent offered (a question or a prompt).
        let offered = (st == "question" || st == "permission") ? (s?.replies ?? []) : []
        let reps: [[String]] = offered.prefix(3).compactMap { r in
            guard let send = r.send, !send.isEmpty else { return nil }
            return [r.label ?? send, send]
        }
        var ns: String
        switch st {
        case "working", "shell": ns = e.working_line ?? ""
        case "permission": ns = "Answer the permission dialog in the terminal."
        default: ns = (s?.next_step).flatMap { $0.isEmpty ? nil : $0 } ?? s?.said ?? ""
        }
        // During and after a Restart, the row says how it went.
        // (A row that got its conversation id since has the note under its old key, `was`.)
        let note = restartNote(e)
        if let note { ns = note }
        var name = e.name ?? "untitled"
        if name.isEmpty { name = "untitled" }
        if e.shared_ws == true && e.isOpen {
            let extra = (s?.title).flatMap { $0.isEmpty ? nil : $0 } ?? SBLogins.short(e.login_dir)
            name = "\(name) · \(extra)"
        }
        func n(_ x: Any?) -> Any { x ?? NSNull() }
        // The panel's links and brief: open sessions only.
        let sid = e.isOpen ? e.session_id : nil
        let lk: [[String]] = (sid.flatMap { links[$0] } ?? []).prefix(30).map { l in
            [l.kind, l.url, SBLinks.label(l), l.kind == "artifact" ? (l.login.map { SBLogins.short($0) } ?? "") : ""]
        }
        let br = sid.flatMap { briefs[$0] }
        // Its pull requests: the one of its branch, then the ones its brief links to.
        var prs: [[String: Any]] = []
        if e.isOpen {
            var seen = Set<String>()
            func add(_ key: String) {
                prKeys.insert(key)
                if let p = SBPRs.cached(key), seen.insert(p.url).inserted { prs.append(p.json) }
            }
            if e.machine == nil, let wk = worktreeOf[e.key], let w = worktrees[wk]?.info, !w.shared, !w.branch.isEmpty,
               let slug = SBPRs.repo(of: w.top) {
                add(SBPRs.branchKey(slug, w.branch))
            }
            let urls = (br?.topics ?? []).flatMap(\.links) + [br?.checkURL].compactMap { $0 }
            for u in urls { if let p = SBPRs.parsePR(u) { add(SBPRs.prKey(p.slug, p.number)) } }
        }
        return [
            "k": e.key, "n": name, "c": e.cls ?? "Work", "lb": e.labels ?? [],
            "lk": lk, "gl": br?.goal ?? "", "op": (br?.open ?? []).map { [$0.who ?? "", $0.text] },
            "bp": sid.map { pendingBriefs.contains($0) } ?? false,
            // In this session (⌘I) and the panel: where it stands, what to check, its topics.
            "bn": br?.now ?? "", "bc": br?.check.map { [$0, br?.checkURL ?? ""] as Any } ?? NSNull(),
            "bt": topicsJSON(e, br),
            "bl": br?.v == 3 ? [] : br?.later ?? [], "bd": br?.drift == true, "ba": Int(br?.at ?? 0), "pr": prs,
            // A Claude login belongs to Claude sessions only: Codex, Grok and Antigravity show their own
            // name there, and a login card's filter does not list them.
            "lg": e.agent == "shell" ? NSNull() as Any : (e.agent == "claude" || e.agent == nil ? SBLogins.short(e.login_dir)
                : e.agent == "pi" ? "Pi · " + SBLogins.short(e.login_dir) : Self.otherAgents[e.agent!]?.name ?? e.agent!) as Any,
            "ld": e.agent == "claude" || e.agent == nil ? n(e.login_dir) : NSNull(), "a": n(e.agent),
            "st": st, "u": s?.urgent == true, "ns": String(ns.prefix(160)), "t": note != nil ? "" : String((s?.title ?? "").prefix(60)),
            "sd": String((s?.said ?? "").prefix(300)), "lm": String((e.last_message ?? "").prefix(300)),
            "lma": Int(e.last_message_at ?? 0), "wl": String((e.working_line ?? "").prefix(160)),
            "ws": e.isOpen ? n(e.workspace_id) : NSNull() as Any, "sf": e.isOpen ? n(e.surface_id) : NSNull() as Any,
            // Its tabs (2 or more: a badge on its card and pin, so you know where you have them).
            "nt": e.isOpen ? (e.workspace_id.flatMap { tabCounts[$0] } ?? 0) : 0,
            "o": e.isOpen, "pk": e.parked == true,
            "la": Int(e.last_activity ?? e.last_seen ?? 0), "ca": Int(e.closed_at ?? 0),
            "cr": n(e.closed_reason), "cwd": SBPaths.tilde(e.cwd ?? ""), "br": n(e.branch),
            "rm": NSNull(), "rp": reps, "art": Array((e.artifacts ?? []).suffix(3)),
            "be": e.backend ?? "cmux",
            "el": !e.isOpen && (elsewhereKeys.contains(e.key) || runsOnMachine(e)),
            "ar": e.archived == true && !e.isOpen, "aa": Int(e.archived_at ?? 0),
            "was": n(e.was),
            "nsn": Int(e.isOpen ? (needsSince[e.key] ?? 0) : 0),
            "fa": Int(e.isOpen ? (answeredAt[e.key] ?? 0) : 0),
            "vs": Int(macSeen[e.key] ?? 0),
            "pn": n(e.pinned), "pc": n(e.pin_cmd),
            "pri": SBBoard.shared.isPriority(e.key, onBoard: e.isOpen && e.agent != "shell"),
            // Its Board column (the sidebar says it on the row). Pins are in Pinned; the Archive is not on the Board.
            "bk": (e.pinned != nil || (e.archived == true && !e.isOpen)) ? NSNull() as Any
                : SBBoard.shared.columnInfo(of: e.key, onBoard: e.isOpen && e.agent != "shell").map { $0 as Any } ?? NSNull(),
            "mv": e.move_to.map { ($0 == "#slot" ? "a slot" : $0.hasPrefix("@") ? (e.move_stage == "slotting" ? (e.machine == nil ? "a slot, then " : "a work tree, then ") : "") + ($0 == "@" ? "this Mac" : String($0.dropFirst())) : SBPaths.tilde($0)) as Any } ?? NSNull(),
            "mvm": e.move_to?.hasPrefix("@") == true,
            "ml": loginMoves[e.key].map { SBLogins.short($0) as Any } ?? NSNull(),
            "mvr": e.move_to.map { $0 as Any } ?? NSNull(),
            "m": e.machine.map { $0 as Any } ?? NSNull(),
            // Its SWITCHBOARD_SESSION: the `switchboard` command knows by it which session runs it.
            "ow": n(e.owner),
            // Runs in tmux on this Mac: it keeps running when Switchboard quits.
            "tx": e.machine == nil && e.tmux != nil,
            "md": (e.isOpen ? SBBackground.modelName(details[e.key]?.model) : nil).map { $0 as Any } ?? NSNull(),
            "wt": worktreeObject(e),
            // Files with uncommitted changes it left in its work tree (nil: not known).
            "uc": uncommitted(e).map { $0 as Any } ?? NSNull(),
        ]
    }

    /// When you last looked at each session here (the sidebar says so), for the phone: an answer
    /// you read on the Mac is not new there. Kept in seen.json.
    private lazy var macSeen: [String: Double] = {
        (FileManager.default.contents(atPath: SBPaths.data + "/seen.json")).flatMap { try? JSONDecoder().decode([String: Double].self, from: $0) } ?? [:]
    }()
    private var macSeenSaveAt: Double = 0

    func noteSeen(_ k: String, at t: Double) {
        guard t > (macSeen[k] ?? 0) else { return }
        macSeen[k] = t
        if now - macSeenSaveAt > 10 {
            macSeenSaveAt = now
            let keep = macSeen.filter { reg.sessions[$0.key] != nil }
            macSeen = keep
            if let d = try? JSONEncoder().encode(keep) { SBFiles.queue.async { _ = SBFiles.writeAtomic(d, SBPaths.data + "/seen.json") } }
        }
        // One publish for a burst: the sidebar marks many sessions seen at once when it loads, and a
        // publish for each one held the main thread (the QA copy, 3,889 sessions: minutes; the Mac beach-balled).
        guard !seenPublishQueued else { return }
        seenPublishQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                self?.seenPublishQueued = false
                self?.publish()
            }
        }
    }
    private var seenPublishQueued = false

    /// The pull requests the last payload asked about (SBPRs looks at them again when due).
    private var prKeys = Set<String>()

    /// Tabs per session, by each of its tabs ("g:" + tab → how many tabs its session has), from the last scan.
    private var tabCounts: [String: Int] = [:]

    func payloadObject() -> [String: Any] {
        prKeys = []
        namesMemo = [:]
        stillRowsUsed = [:]
        defer {
            namesMemo = nil
            namesIndex = nil
            // Rows no longer listed are let go.
            stillRows = stillRowsUsed
            stillRowsUsed = [:]
            SBPRs.refresh(Array(prKeys))
        }
        // A session that never did anything (closed right away) counts from when it closed or began,
        // so it is not the first to drop off a long list.
        let when = { (e: SBEntry) in e.last_activity ?? e.closed_at ?? e.first_seen ?? 0 }
        let sess = reg.sessions.values.sorted { when($0) > when($1) }
        let live = sess.filter(\.isOpen)
        // Pins are always there, running or not.
        let pins = sess.filter { !$0.isOpen && $0.pinned != nil }
        // Not running: every closed session you did not archive, for as long as it takes.
        let recent = sess.filter { !$0.isOpen && $0.pinned == nil && $0.archived != true }
        let archived = sess.filter { $0.archived == true && !$0.isOpen && $0.pinned == nil }
            .sorted { ($0.archived_at ?? 0) > ($1.archived_at ?? 0) }.prefix(80)
        let rows = live + pins + recent.prefix(max(0, 400 - live.count)) + archived
        var payload: [String: Any] = [
            "v": 1, "at": Int(now), "hub": NSNull(),
            "classes": reg.classes, "labels": reg.labels,
            // The Board's columns, for the sidebar's Board column filter.
            "boardCols": SBBoard.shared.columns.compactMap { c in c["id"].map { ["i": $0, "n": c["name"] ?? "Column"] } },
            "spares": SBSpares.shared.info(),
            // The logins in order (SBLogins), with the name each shows.
            "logins": SBLogins.dirs.map { ["d": $0, "lg": SBLogins.short($0)] },
            "folders": usualFolders(8),
            // tmux is on this Mac: the new-session form offers "Keep running when Switchboard quits".
            "tmux": SBLocalTmux.available,
            "machines": SBMachines.all.map { m -> [String: Any] in
                let st = SBMachines.status[m.name]
                return ["n": m.name, "ok": st.map { $0.ok as Any } ?? NSNull(), "msg": st?.message ?? ""]
            },
            "s": rows.map(row), "ot": [], "grp": [], "use": usageWithSignIns,
            "lfull": fullLogins, "lroom": loginWithRoom ?? NSNull(),
            // The logins whose sign-in stopped working (use[d].out says since when).
            "lout": signedOutLogins,
            // Move all to: per login, how many of its sessions wait to move to another login.
            "lmw": Dictionary(uniqueKeysWithValues: SBLogins.dirs.map { ($0, loginMovesWaiting(from: $0)) }),
            // Codex, Grok and Antigravity accounts: their own list, not logins (SBAgentUsage).
            "ause": SBAgentUsage.shared.cards,
            // The Deploy button(s): a GitHub workflow each, with its newest runs (SBDeploy).
            "dep": SBDeploy.shared.cards,
            // Work trees with uncommitted or unpushed work (SBOrphans): the ones without an open session first.
            "orph": SBOrphans.shared.cards,
        ]
        let vanished = sess.filter { !$0.isOpen && $0.parked != true && $0.closed_reason == "vanished" }
        if let newest = vanished.compactMap(\.closed_at).max() {
            let batch = vanished.filter { ($0.closed_at ?? 0) > newest - 120 }
            if batch.count >= 3 { payload["restore"] = ["n": batch.count, "at": Int(newest)] }
        }
        return payload
    }

    /// The data of the last publish: the payload (this Mac's rows, for the phones) and the pages'
    /// JSON (with the other machines' rows). Every page and the phones get this one build; before,
    /// each built it again, 2 to 4 times for one change (2026-12-30). A change shows on the pages
    /// only through publish, so they all see the same.
    private var lastPayload: [String: Any]?
    private var lastJSON: String?

    /// Send the sidebar and the panel the current data, if it changed.
    func publish() {
        guard loaded else { return }
        var p = payloadObject()
        p["at"] = 0
        guard let same = changeJSON(&p) else { return }
        // The other machines' sessions (SBPeers): for the pages here only, never for the phone.
        let peers = peersPart(p)
        let peersData = try? JSONSerialization.data(withJSONObject: peers, options: [.sortedKeys])
        p["at"] = Int(now)
        lastPayload = p
        if same == lastPushed && peersData == lastPeers { return }
        // The pages' JSON is the compared JSON with the time and the other machines' rows put in:
        // not a second encoding of the whole list.
        var full = p
        for (k, v) in peers { full[k] = v }
        guard let data = Self.pagesJSON(same, peers: peersData, at: Int(now))
                ?? (try? JSONSerialization.data(withJSONObject: full)) else { return }
        lastJSON = String(decoding: data, as: UTF8.self)
        if same != lastPushed { SBRemote.shared.sessionsChanged() }
        lastPushed = same
        lastPeers = peersData
        if let decoded = try? JSONDecoder().decode(SidebarPayload.self, from: data) {
            SessionsStore.shared.payload = decoded
        }
        let json = lastJSON!
        SessionsWeb.shared.setData(json)
        SessionsWeb.banner.setData(json)
        SessionsWeb.conv.setData(json)
        SessionsDocPanes.shared.pushTools()
    }

    /// The JSON that publish compares (sorted keys). The rows of sessions that do not run keep
    /// their JSON from the last time (stillRows), so only the running sessions' rows and the
    /// rest of the payload are encoded: encoding every row with sorted keys at each scan was
    /// most of what the main thread still did (2026-12-31, the QA copy at 30 sessions).
    private func changeJSON(_ p: inout [String: Any]) -> Data? {
        let rows = p["s"] as? [[String: Any]] ?? []
        p["s"] = Self.rowsMark
        let shell = try? JSONSerialization.data(withJSONObject: p, options: [.sortedKeys])
        p["s"] = rows
        guard let shell, let at = shell.range(of: Self.rowsMarkJSON) else {
            return try? JSONSerialization.data(withJSONObject: p, options: [.sortedKeys])
        }
        var list = Data("[".utf8)
        for (i, r) in rows.enumerated() {
            if i > 0 { list.append(UInt8(ascii: ",")) }
            let k = r["k"] as? String ?? ""
            if let c = stillRows[k], let j = c.json {
                list.append(j)
                continue
            }
            // A running session's row, the same as at the last scan: comparing is much cheaper
            // than encoding (sorting the keys is most of that).
            if stillRows[k] == nil, let o = openJSON[k], o.row.isEqual(to: r) {
                list.append(o.json)
                continue
            }
            guard let j = try? JSONSerialization.data(withJSONObject: r, options: [.sortedKeys]) else {
                return try? JSONSerialization.data(withJSONObject: p, options: [.sortedKeys])
            }
            if var c = stillRows[k] { c.json = j; stillRows[k] = c } else { openJSON[k] = (r as NSDictionary, j) }
            list.append(j)
        }
        list.append(UInt8(ascii: "]"))
        if openJSON.count > rows.count { openJSON = openJSON.filter { e in rows.contains { $0["k"] as? String == e.key } } }
        var out = shell
        out.replaceSubrange(at, with: list)
        return out
    }

    /// The rows of running sessions as JSON, with the row they were made from.
    private var openJSON: [String: (row: NSDictionary, json: Data)] = [:]

    /// Stands in for the rows while the rest of the payload is encoded.
    private static let rowsMark = "\u{1}rows\u{1}"
    private static let rowsMarkJSON: Data = {
        let d = (try? JSONSerialization.data(withJSONObject: [rowsMark])) ?? Data()
        return d.count > 2 ? d.dropFirst().dropLast() : Data(#""\u0001rows\u0001""#.utf8)
    }()

    /// `{"at":0,…}` (sorted keys, so "at" is first) with the time, and the peers' keys added at
    /// the end. Nil when the JSON is not in that form (then it is encoded again).
    nonisolated static func pagesJSON(_ base: Data, peers: Data?, at: Int) -> Data? {
        let head = Data(#"{"at":0,"#.utf8)
        guard base.starts(with: head), base.last == UInt8(ascii: "}") else { return nil }
        var out = Data(#"{"at":\#(at),"#.utf8)
        out.append(base.dropFirst(head.count).dropLast())
        if let peers, peers.count > 2, peers.first == UInt8(ascii: "{"), peers.last == UInt8(ascii: "}") {
            out.append(UInt8(ascii: ","))
            out.append(peers.dropFirst().dropLast())
        }
        out.append(UInt8(ascii: "}"))
        return out
    }

    /// The current data as JSON, for a page that just loaded: the last publish's.
    func currentJSON() -> String? {
        guard loaded else { return nil }
        if lastJSON == nil { publish() }
        return lastJSON
    }

    /// The payload of the last publish (built now when there was none yet), for the phones.
    func sharedPayload() -> [String: Any] {
        if lastPayload == nil { publish() }
        return lastPayload ?? payloadObject()
    }

    /// The sidebar's rows of the other machines ("peers": one group per machine) and the one
    /// open in place of the terminal ("peerOpen"). A session this Mac shows itself (running here,
    /// or elsewhere and listed here) is left out, so nothing shows twice.
    private func peersPart(_ p: [String: Any]) -> [String: Any] {
        let local = Set(((p["s"] as? [[String: Any]]) ?? []).compactMap { r -> String? in
            guard r["o"] as? Bool == true || r["el"] as? Bool == true else { return nil }
            return r["k"] as? String
        })
        var out = SBPeers.shared.sidebarPart(localKeys: local)
        // Not signed in with Simplero: no other machine's sessions can show. The sidebar says so,
        // with the sign-in button (Calvin, 2026-12-15, on the MacBook Air: "right now I'm only
        // seeing six sessions ... I don't know why that is").
        out["peerSignIn"] = !SBAccount.shared.signedIn
        return out
    }

    // MARK: Search

    func search(_ q: String, limit: Int = 80) -> [[String: Any]] {
        let words = q.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        var hits: [(Int, Int, Double, SBEntry)] = []
        for e in reg.sessions.values {
            // Titles only: the session's name, its summary title and what its brief says it works on
            // (the lines its sidebar row and its Board card show). The words inside the conversation
            // are the next step: "Search inside all conversations" (⌘↩).
            let goal = e.session_id.flatMap { briefs[$0]?.goal }
            let hay = [e.name, e.summary?.title, goal]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " \n ").lowercased()
            guard words.allSatisfy({ hay.contains($0) }) else { continue }
            let nameHit = words.allSatisfy { (e.name ?? "").lowercased().contains($0) }
            hits.append((e.isOpen ? 0 : 1, nameHit ? 0 : 1, -(e.last_activity ?? e.closed_at ?? 0), e))
        }
        hits.sort { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }
        return hits.prefix(limit).map { compact($0.3) }
    }

    /// The search box: the other machines' sessions that match (SBPeers.search).
    func searchPeers(_ q: String) -> [[String: Any]] {
        let words = q.lowercased().split(separator: " ").map(String.init)
        let open = Set(reg.sessions.values.filter { $0.isOpen || elsewhereKeys.contains($0.key) }.map(\.key))
        return SBPeers.shared.search(words, localOpen: open, localAll: Set(reg.sessions.keys))
    }

    /// "Search inside conversations", only when you ask for it (a row under the name results):
    /// every conversation on this Mac that says all the words (the index, SBHistory), apart
    /// from the sessions the name search already shows. Sessions in the list come first; each
    /// hit has the words around the match.
    func searchConversations(_ q: String) async -> [String: Any] {
        let shown = Set(search(q).compactMap { $0["k"] as? String })
        let listed = Set(reg.sessions.keys)
        SBHistory.shared.kick()
        let r = await Task.detached(priority: .userInitiated) { SBHistory.shared.search(q, listed: listed) }.value
        var inList: [[String: Any]] = []
        for h in r.inList where !shown.contains(h.doc.key) {
            guard let e = reg.sessions[h.doc.key] else { continue }
            var c = compact(e)
            c["sn"] = h.snippet
            inList.append(c)
        }
        func n(_ x: Any?) -> Any { x ?? NSNull() }
        let other: [[String: Any]] = r.other.map { h in
            let d = h.doc
            return ["k": "conv:" + d.key, "a": d.agent, "id": d.sid, "n": d.title, "cwd": n(d.cwd.map(SBPaths.tilde)),
                    "br": n(d.branch), "la": d.mtime, "m": n(d.thisMac == false ? d.machine : nil), "sn": h.snippet]
        }
        let st = SBHistory.shared.status
        return ["conv": inList + other, "cn": inList.count + r.otherTotal,
                "ix": ["busy": st.busy, "done": st.done, "todo": st.todo, "ready": st.lastPassAt > 0]]
    }

    /// Resume a conversation found in the index, here, in its own folder. One that another Mac
    /// changed in the last minutes may still run there: without `force`, say so instead.
    func resumeConversation(_ key: String, force: Bool) async -> (Bool, String) {
        guard let d = await Task.detached(priority: .userInitiated, operation: { SBHistory.shared.doc(key) }).value else {
            return (false, "That conversation is not on this Mac any more.")
        }
        if !force, let w = SBHistory.shared.otherMacWarning(d) { return (false, w) }
        if reg.sessions[key]?.isOpen == true { let o = openEntry(key); return (o.ok, o.message) }
        // It last ran on one of your other machines (om01), in a folder this Mac does not have:
        // resume it there, as a session of that machine.
        if let m = SBHistory.resumesThere(d) {
            return await resumeRemote(d, on: m)
        }
        if d.agent == "claude" { return await resumeID(d.sid, login: nil, path: d.path) }
        var isDir: ObjCBool = false
        guard let cwd = d.cwd, FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            return (false, "The folder of that conversation (\(d.cwd ?? "unknown")) does not exist any more.")
        }
        if reg.sessions[key] == nil {
            var e = SBEntry(key: key, agent: d.agent)
            e.session_id = d.sid
            e.name = d.title
            e.custom_name = true
            e.cls = "Work"
            e.labels = []
            e.first_seen = now
            reg.sessions[key] = e
        }
        update(key) { x in
            x.cwd = cwd
            if let b = d.branch { x.branch = b }
        }
        let o = openEntry(key)
        return (o.ok, o.message)
    }

    /// Resume a conversation on the machine it ran on (its folder is there, not here). The
    /// conversation files are synced, so that machine has it too. Claude there uses ~/.claude.
    private func resumeRemote(_ d: SBHistory.Doc, on m: SBMachines.Machine) async -> (Bool, String) {
        guard d.agent == "claude" || Self.otherAgents[d.agent] != nil else {
            return (false, "Switchboard cannot resume “\(d.agent)” on \(m.name).")
        }
        let st = await SBMachines.prepare(m)
        guard st.ok else { return (false, st.message.isEmpty ? "\(m.name) does not answer." : st.message) }
        let command = SBMachines.attachCommand(m, sid: d.sid, login: d.agent == "claude" ? "~/.claude" : "-",
                                               folder: d.cwd ?? "~", mode: "resume", agent: d.agent)
        guard let sf = openAgentTerminal(cwd: "~", command: command, loginDir: nil, focus: true) else {
            return (false, "Switchboard could not open a terminal.")
        }
        SessionsAPI.focusTerminal(sf)
        if d.agent != "claude" { learnAlias(m, d.sid) }
        return (true, "Resumed on \(m.name).")
    }

    /// A pasted conversation id: where it is on this Mac, to offer resuming it.
    func lookupSessionID(_ sid: String, path: String? = nil) async -> [String: Any]? {
        let found = await Task.detached(priority: .userInitiated) { () -> (SBBackground.Conversation, String?)? in
            guard let info = SBBackground.lookupConversation(sid, path: path) else { return nil }
            return (info, info.account.flatMap { SBLogins.byAccount()[$0] })
        }.value
        guard let (info, owner) = found else { return nil }
        let e = reg.sessions["claude:" + sid]
        let login = e?.login_dir ?? owner
        func n(_ x: Any?) -> Any { x ?? NSNull() }
        return ["id": sid, "cwd": n(e?.cwd ?? info.cwd), "title": n(e?.name ?? info.title ?? info.firstAsk), "login": n(login),
                "lg": login.map { SBLogins.short($0) as Any } ?? NSNull(), "known": e != nil, "open": e?.isOpen == true,
                "k": "claude:" + sid]
    }

    // MARK: Opening terminals

    /// How sessions start Claude: like the cc / ccl / ccm aliases (sync MCP sign-ins,
    /// drop API-key and token variables, then claude). SWITCHBOARD_CLAUDE replaces
    /// the claude command (a test copy runs a stand-in).
    /// The default login (~/.claude) runs without CLAUDE_CONFIG_DIR, even when the app
    /// itself was started with one.
    static func claudeLaunch(_ loginDir: String?) -> String {
        let unsetLogin = (loginDir ?? "~/.claude") == "~/.claude" ? "-u CLAUDE_CONFIG_DIR " : ""
        if let fake = ProcessInfo.processInfo.environment["SWITCHBOARD_CLAUDE"], !fake.isEmpty { return "env \(unsetLogin)\(fake)" }
        let sync = SBPaths.home + "/.local/bin/sync-claude-mcp"
        let pre = FileManager.default.fileExists(atPath: sync) ? shellQuote(sync) + " >/dev/null 2>&1; " : ""
        return pre + "env \(unsetLogin)-u ANTHROPIC_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN -u CLAUDECODE -u CLAUDE_CODE_CHILD_SESSION -u CLAUDE_CODE_ENTRYPOINT claude"
    }

    /// Pi (pi.dev) with its Claude Code extension (pi-claude-code), on conversation `sid` (new or
    /// to resume, in the folder it runs in). Claude's login for it: PI_CLAUDE_CODE_CONFIG_DIR, which
    /// the extension gives Claude Code as CLAUDE_CONFIG_DIR; ~/.claude is Claude's default (no
    /// variable). SWITCHBOARD_PI_SESSION says the id again: Pi blanks its command line on a Mac.
    static func piLaunch(_ loginDir: String?, sid: String) -> String {
        let d = SBLogins.norm(loginDir)
        let login = d == "~/.claude" ? "-u PI_CLAUDE_CODE_CONFIG_DIR " : "PI_CLAUDE_CODE_CONFIG_DIR=\(shellQuote(SBPaths.expand(d))) "
        // A test copy runs stand-ins for the other agents (SWITCHBOARD_AGENT_BIN).
        let bin = ProcessInfo.processInfo.environment["SWITCHBOARD_AGENT_BIN"].map { $0 + "/" } ?? ""
        return "env -u CLAUDE_CONFIG_DIR -u ANTHROPIC_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN -u CLAUDECODE -u CLAUDE_CODE_CHILD_SESSION "
            + "-u CLAUDE_CODE_ENTRYPOINT \(login)SWITCHBOARD_PI_SESSION=\(sid) \(bin)pi --session-id \(sid)"
    }

    static func shellQuote(_ s: String) -> String {
        if s.range(of: #"^[A-Za-z0-9@%+=:,./_-]+$"#, options: .regularExpression) != nil { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private func resumeCommand(_ e: SBEntry) -> String? {
        if let name = e.machine {
            // On another machine: attach to it there (it may still run), else resume it there.
            guard let sid = e.session_id, let m = SBMachines.named(name) else { return nil }
            if e.agent == "pi" {
                return SBMachines.attachCommand(m, sid: sid, login: e.login_dir ?? "~/.claude", folder: e.cwd ?? "~", mode: "resume", agent: "pi")
            }
            if e.agent != "claude" {
                guard Self.otherAgents[e.agent ?? ""] != nil else { return nil }
                return SBMachines.attachCommand(m, sid: sid, login: "-", folder: e.cwd ?? "~", mode: "resume", agent: e.agent ?? "")
            }
            return SBMachines.attachCommand(m, sid: sid, login: e.login_dir ?? "~/.claude", folder: e.cwd ?? "~", mode: "resume")
        }
        if let start = e.tmux, SBLocalTmux.available {
            // In tmux on this Mac: attach to its tmux session when it runs (nothing starts again),
            // else resume the conversation in a new one.
            let id = SBLocalTmux.running(e, fresh: true) ?? e.session_id ?? start
            if e.agent == "claude" || e.agent == "pi" {
                return SBMachines.attachCommand(SBLocalTmux.machine, sid: id, login: e.login_dir ?? "~/.claude", folder: e.cwd ?? "~", mode: "resume",
                                                agent: e.agent ?? "claude")
            }
            guard Self.otherAgents[e.agent ?? ""] != nil else { return nil }
            return SBMachines.attachCommand(SBLocalTmux.machine, sid: id, login: "-", folder: e.cwd ?? "~", mode: "resume", agent: e.agent ?? "")
        }
        if let sid = e.session_id, !sid.isEmpty {
            // A test copy runs stand-ins for the other agents (SWITCHBOARD_AGENT_BIN).
            let bin = ProcessInfo.processInfo.environment["SWITCHBOARD_AGENT_BIN"].map { $0 + "/" } ?? ""
            switch e.agent {
            case "claude": return "\(Self.claudeLaunch(e.login_dir)) --resume \(sid) --dangerously-skip-permissions"
            // The same flags as your shell aliases (cdx, gg): no approval prompts.
            case "codex": return "\(bin)codex --dangerously-bypass-approvals-and-sandbox resume \(sid)"
            case "grok": return "\(bin)grok --yolo --resume \(sid)"
            case "agy": return "\(bin)agy --dangerously-skip-permissions --conversation \(sid)"
            case "opencode": return "\(bin)opencode --session \(sid)"
            case "pi": return Self.piLaunch(e.login_dir, sid: sid)
            default: break
            }
        }
        return e.resume_cmd
    }

    /// A terminal for an agent: a new session, or a tab of the session `tabOf` is in.
    /// `owner`: the session's id for simplero-slot (SWITCHBOARD_SESSION); a new one for a new session.
    private func openAgentTerminal(cwd: String?, command: String, loginDir: String?, focus: Bool,
                                   split: Bool = false, tabOf: String? = nil, owner: String? = nil) -> String? {
        var env: [String: String] = [:]
        if let d = loginDir, d != "~/.claude" { env["CLAUDE_CONFIG_DIR"] = SBPaths.expand(d) }
        let owner = owner ?? UUID().uuidString.lowercased()
        env["SWITCHBOARD_SESSION"] = owner
        let folder = SBPaths.expand(cwd ?? Self.defaultFolder)
        // No fixed title: it would hide the one Claude sets (its own name, or the /rename name).
        guard let made = SessionsAPI.openTab(cwd: folder, input: command + "\n", env: env, focus: focus, split: split, tabOf: tabOf) else { return nil }
        recentNew[made.id] = now
        pendingOwners[made.id] = owner
        return made.id
    }

    /// The SWITCHBOARD_SESSION a terminal was opened with, until its session has a row.
    private var pendingOwners: [String: String] = [:]

    /// Which conversation works where, for simplero-slot (~/.cache/simplero-slot/switchboard.json):
    /// every session here that is not archived, by the id simplero-slot sees (Claude's own
    /// conversation id, else SWITCHBOARD_SESSION), with its process and the work tree it works in.
    /// simplero-slot gives no slot away while its conversation is listed here.
    private var slotOwnersWritten = ""
    private var slotOwnersAt: Double = 0
    private func writeSlotOwners() {
        var convs: [String: [String: Any]] = [:]
        let me = Int(ProcessInfo.processInfo.processIdentifier)
        for e in reg.sessions.values where e.machine == nil && e.agent != nil && e.agent != "shell" && e.archived != true {
            // Between its old agent and its new one (Switch login, a login that runs out, Restart, a
            // move): it runs on. Switchboard's own process stands in for it, so simplero-slot does not
            // take it for ended and stop its slot's server.
            let between = switching.contains(e.key) || (!e.isOpen && now - (e.opening_at ?? 0) < 60)
            var v: [String: Any] = ["open": e.isOpen || between, "name": e.name ?? ""]
            if between { v["pid"] = me } else if e.isOpen, let pid = e.pid { v["pid"] = pid }
            if let w = e.wt_folder { v["wt"] = SBPaths.expand(w) }
            if e.agent == "claude", let sid = e.session_id { convs["claude:" + sid] = v }
            // Claude went on in a copy of its conversation (a new id, after a login switch): the slot
            // that the old id claimed is still this session's.
            if e.agent == "claude", let was = e.was, was.hasPrefix("claude:"), reg.sessions[was] == nil, convs[was] == nil { convs[was] = v }
            if let o = e.owner { convs["sb:" + o] = v }
        }
        guard let body = try? JSONSerialization.data(withJSONObject: convs, options: [.sortedKeys]) else { return }
        let text = String(decoding: body, as: UTF8.self)
        // Again when it changed, and once a minute so simplero-slot sees Switchboard runs.
        guard text != slotOwnersWritten || now - slotOwnersAt >= 60 else { return }
        slotOwnersWritten = text
        slotOwnersAt = now
        let out = "{\"at\":\(Int(now)),\"convs\":\(text)}"
        // A test copy writes its list in its own data folder: the real slots on that Mac are not its.
        let dir = SBPaths.overridden ? SBPaths.data + "/simplero-slot" : SBPaths.home + "/.cache/simplero-slot"
        SBFiles.queue.async {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            _ = SBFiles.writeAtomic(Data(out.utf8), dir + "/switchboard.json")
        }
    }

    // MARK: Actions

    /// A new session, as the sidebar's new-session form starts it ("new"): a first message, files
    /// and a name, all optional. Also for the `switchboard` command (/sb/new), which needs its terminal.
    func newSession(_ msg: [String: Any]) async -> (ok: Bool, message: String, surface: String?) {
        // "tmux": on this Mac, in tmux, so it keeps running when Switchboard quits.
        if msg["tmux"] as? Bool == true, (msg["machine"] as? String ?? "").isEmpty {
            return await newLocalTmux(msg["agent"] as? String ?? "claude", login: msg["login"] as? String ?? "~/.claude",
                                      focus: msg["select"] as? Bool ?? true, cwd: msg["cwd"] as? String, prompt: msg["prompt"] as? String,
                                      name: msg["name"] as? String, files: msg["files"] as? [String] ?? [])
        }
        // Claude in Pi: Pi runs, its Claude model goes through Claude Code with the login you chose.
        if msg["agent"] as? String == "pi" {
            let login = msg["login"] as? String ?? "~/.claude"
            if let m = msg["machine"] as? String, !m.isEmpty {
                return await newRemoteClaude(m, login: login, focus: msg["select"] as? Bool ?? true, cwd: msg["cwd"] as? String,
                                             prompt: msg["prompt"] as? String, name: msg["name"] as? String,
                                             files: msg["files"] as? [String] ?? [], agent: "pi")
            }
            return newPi(login, focus: msg["select"] as? Bool ?? true, cwd: msg["cwd"] as? String,
                         prompt: msg["prompt"] as? String, name: msg["name"] as? String, files: msg["files"] as? [String] ?? [])
        }
        if let kind = msg["agent"] as? String, kind != "claude" {
            if let m = msg["machine"] as? String, !m.isEmpty {
                return await newRemoteAgent(kind, on: m, focus: msg["select"] as? Bool ?? true, cwd: msg["cwd"] as? String,
                                            prompt: msg["prompt"] as? String, name: msg["name"] as? String,
                                            files: msg["files"] as? [String] ?? [])
            }
            return newOtherAgent(kind, focus: msg["select"] as? Bool ?? true, cwd: msg["cwd"] as? String,
                                 prompt: msg["prompt"] as? String, name: msg["name"] as? String, files: msg["files"] as? [String] ?? [])
        }
        if let m = msg["machine"] as? String, !m.isEmpty {
            return await newRemoteClaude(m, login: msg["login"] as? String ?? "~/.claude", focus: msg["select"] as? Bool ?? true,
                                         cwd: msg["cwd"] as? String, prompt: msg["prompt"] as? String, name: msg["name"] as? String,
                                         files: msg["files"] as? [String] ?? [])
        }
        return newClaude(msg["login"] as? String ?? "~/.claude", focus: msg["select"] as? Bool ?? true, cwd: msg["cwd"] as? String,
                         prompt: msg["prompt"] as? String, name: msg["name"] as? String, files: msg["files"] as? [String] ?? [])
    }

    /// Run an action from the sidebar, the panel or a menu. Returns whether it worked and
    /// a message for the person.
    func dispatch(_ msg: [String: Any]) async -> (Bool, String) {
        guard loaded else { return (false, "Switchboard is still starting.") }
        let op = msg["op"] as? String ?? ""
        let k = msg["k"] as? String ?? ""
        let focus = msg["focus"] as? Bool ?? true
        if focus { SessionSwitchLog.becauseIfNone("Switchboard op “\(op)” (the phone, a check, or a script)") }
        defer { publish() }
        switch op {
        case "open", "unpark":
            if msg["end_elsewhere"] as? Bool == true, !(await endElsewhere(k)) {
                return (false, "It still runs outside Switchboard (\(elsewhereName(reg.sessions[k]))) and did not stop. Close it there, then reopen it here.")
            }
            let r = openEntry(k, focus: focus)
            return (r.ok, r.message)
        case "park": return await park(k)
        case "close": return close(k, park: false)
        case "done": return done(k)
        case "unarchive": return unarchive(k)
        case "wake":
            // The phone: you started a message to a session that does not run. It starts now, out of sight.
            let r = wakeForPhone(k)
            return (r.ok, r.message)
        case "switch":
            // You chose its login: it no longer goes back by itself after a reset.
            let to = msg["login"] as? String ?? ""
            youChoseLogin(k)
            let name = reg.sessions[k]?.name ?? "This session", from = SBLogins.short(reg.sessions[k]?.login_dir)
            let r = await switchLogin(k, to, focus: focus)
            loginLog("“\(name)” \(from) → \(SBLogins.short(to)) (Switch login)" + (r.0 ? "" : ": " + r.1))
            return r
        case "restart": return await restart(k, focus: focus)
        case "move": return await moveSession(k, to: msg["cwd"] as? String ?? "", now: msg["now"] as? Bool == true)
        case "move_cancel": return cancelMove(k)
        case "reopen_in":
            return await reopenIn(k, machine: msg["machine"] as? String ?? "", agent: msg["agent"] as? String ?? "",
                                  login: msg["login"] as? String, focus: focus)
        case "continue_in":
            // Continue in: a new session of another agent takes the work over (SBContinue).
            let r = await SBContinue.run(k, to: msg["agent"] as? String ?? "", login: msg["login"] as? String, focus: focus)
            return (r.ok, r.message)
        case "new_shell":
            let r = newShell(msg["cwd"] as? String, focus: focus)
            if focus, let sf = r.surface { SessionsAPI.focusTerminal(sf) }
            return (r.ok, r.message)
        case "new":
            let r = await newSession(msg)
            return (r.ok, r.message)
        case "signin": return signInAgain(msg["login"] as? String ?? "")
        case "resume_id": return await resumeID(msg["id"] as? String ?? "", login: msg["login"] as? String)
        case "resume_conv": return await resumeConversation(msg["key"] as? String ?? "", force: msg["force"] as? Bool == true)
        case "restore": return await restore(msg["keys"] as? [String])
        case "cls": return edit(k, cls: msg["cls"] as? String)
        case "label": return edit(k, label: msg["label"] as? String ?? "")
        case "rename": return edit(k, name: msg["name"] as? String ?? "")
        case "ack": return ack(k)
        case "forget": return forget(k)
        case "close_when_away":
            return closeWhenAway(k, pid: msg["pid"] as? Int, park: msg["park"] as? Bool == true, branch: msg["branch"] as? String)
        case "send": return send(k, msg["text"] as? String ?? "")
        case "draft": return draft(k, msg["text"] as? String ?? "")
        case "remember_open": return rememberOpen()
        case "pin": return pin(k)
        case "unpin": return unpin(k)
        case "pin_off": return pinOff(k)
        case "turn_off": return turnOff(k)
        case "pin_order": return pinOrder(msg["keys"] as? [String] ?? [])
        case "deploy": return await SBDeploy.shared.deploy(msg["id"] as? String ?? "")
        case "orphan_open":
            return await SBOrphans.shared.bringBack(k: msg["k"] as? String, machine: msg["m"] as? String, path: msg["p"] as? String ?? "")
        case "orphans_check": SBOrphans.shared.setForCheck(msg["rows"] as? [[String: Any]] ?? []); return (true, "Set.")
        case "orphans_look": await SBOrphans.shared.readAll(); return (true, "Looked.")
        case "pin_command":
            let r = pinCommand(msg["cmd"] as? String ?? "", cwd: msg["cwd"] as? String, name: msg["name"] as? String)
            return (r.ok, r.message)
        default: return (false, "Unknown action “\(op)”.")
        }
    }

    func entry(_ k: String) -> SBEntry? { reg.sessions[k] }

    /// The open agent session (not a shell) on one of these terminals.
    func agentKey(onSurfaces ids: [String]) -> String? {
        guard !ids.isEmpty else { return nil }
        let set = Set(ids)
        return reg.sessions.values.first { $0.isOpen && $0.agent != "shell" && $0.surface_id.map(set.contains) == true }?.key
    }

    private func update(_ k: String, _ body: (inout SBEntry) -> Void) {
        guard var e = reg.sessions[k] else { return }
        body(&e)
        reg.sessions[k] = e
        save()
    }

    /// Show a session, or resume it in a new terminal. Returns the new terminal's id.
    @discardableResult
    func openEntry(_ k: String, focus: Bool = true, split: Bool = false, tabOf: String? = nil) -> (ok: Bool, message: String, surface: String?) {
        guard var e = reg.sessions[k] else { return (false, "Unknown session.", nil) }
        if e.isOpen, let sf = e.surface_id, let view = SessionsAPI.surface(id: sf) {
            if focus { SessionsAPI.focus(view) }
            startPinCommandIfIdle(k)
            return (true, "Opened.", nil)
        }
        // A pinned shell (lazygit) whose terminal is gone: a new one, running its command again.
        if e.agent == "shell", e.pinned != nil {
            let r = openShellPin(k, focus: focus)
            if focus, let sf = r.surface { SessionsAPI.focusTerminal(sf) }
            return r
        }
        // A second click before the scan sees the first one running: do not start it twice,
        // but show the terminal it is starting in.
        if !e.isOpen, now - (e.opening_at ?? 0) < 25, let sf = e.surface_id, let view = SessionsAPI.surface(id: sf) {
            if focus { SessionsAPI.focus(view) }
            return (true, "Opening…", nil)
        }
        // (Its terminal is gone, closed before the scan saw it: start it again below.)
        if switching.contains(k) && !switchOpening { return (true, moving.contains(k) ? "Moving to another folder…" : "Switching login…", nil) }
        // The same conversation must never run in two places.
        if runningElsewhere(k) != nil {
            return (false, "“\(e.name ?? "This session")” still runs outside Switchboard (\(elsewhereName(e))). Click its row in the sidebar to move it here.", nil)
        }
        // simplero-slot moved its work tree into ~/Simplero/.slots: it resumes there (SBMoves).
        if followMove(k), let moved = reg.sessions[k] { e = moved }
        // Its login is almost out or signed out: it starts with the login that has room (see switchOffFullLogins).
        if e.agent == "claude", e.backend != "claude-app", !switching.contains(k), SBLocalTmux.running(e) == nil,
           leaves(SBLogins.norm(e.login_dir), remote: e.machine != nil), let to = loginWithRoom {
            let from = SBLogins.norm(e.login_dir)
            SessionSwitchLog.line("“\(e.name ?? k)” starts on \(SBLogins.short(to)): \(leaveReason(from))")
            update(k) { $0.login_dir = to; $0.login_home = Self.loginHome(after: $0.login_home ?? from, to: to) }
            e.login_dir = to
        }
        // A Codex row that never learned its conversation id (before Switchboard read Codex's own list):
        // find it there now, so the row resumes instead of "No way to resume this session".
        if e.agent == "codex", e.machine == nil, (e.session_id ?? "").isEmpty, e.resume_cmd == nil,
           let cwd = e.cwd, let sid = SBBackground.codexThread(cwd: SBPaths.expand(cwd), from: e.first_seen ?? 0, to: e.closed_at ?? now) {
            // The same conversation must never run in two places: show the row that runs it.
            if let other = reg.sessions.values.first(where: { $0.key != k && $0.isOpen && $0.session_id == sid }) {
                return openEntry(other.key, focus: focus, split: split, tabOf: tabOf)
            }
            update(k) { $0.session_id = sid }
            e.session_id = sid
        }
        guard let cmd = resumeCommand(e) else {
            if let m = e.machine, SBMachines.named(m) == nil { return (false, "“\(e.name ?? "This session")” ran on \(m), which is no longer in \(SBPaths.tilde(SBMachines.path)).", nil) }
            return (false, "No way to resume this session.", nil)
        }
        // Ran in tmux, and this Mac has no tmux now: it resumes in its terminal.
        if e.tmux != nil, !SBLocalTmux.available { update(k) { $0.tmux = nil } }
        // A session on another machine: the terminal here only runs ssh (its folder is there).
        let here = e.machine == nil ? e.cwd : "~"
        // The same SWITCHBOARD_SESSION as before: simplero-slot gives it its own slot back.
        let owner = e.owner ?? UUID().uuidString.lowercased()
        if e.owner == nil { update(k) { $0.owner = owner } }
        guard let sf = openAgentTerminal(cwd: here, command: cmd, loginDir: e.machine == nil ? e.login_dir : nil, focus: focus, split: split, tabOf: tabOf, owner: owner) else {
            return (false, "Switchboard could not open a terminal.", nil)
        }
        update(k) { x in
            x.opening_at = now
            x.open = false
            x.parked = false
            x.archived = false
            x.park_branch = nil
            x.surface_id = sf      // the scan ties the agent in this terminal to this session
        }
        // What you type there before the agent's prompt shows waits for it (SBTypeAhead).
        SBTypeAhead.shared.begin(sf, agent: e.agent ?? "claude", ignore: cmd)
        if focus { SessionsAPI.focusTerminal(sf) }
        // Parked after it saved its work: its work tree was freed, so tell it where the work is.
        if let b = e.park_branch, e.agent == "claude" {
            typeWhenReady(sf, "You were parked. Your work is on the branch \(b) (a draft PR). Get it back with simplero-slot --branch \(b), work in that slot from now on, and continue where you left off.", since: now, seenAt: nil, quiet: true)
        }
        return (true, "Reopened.", sf)
    }

    /// A closed session whose folder simplero-slot moved (an old ~/Simplero-N or ~/wt/NAME, now in
    /// ~/Simplero/.slots): its folder becomes the new one. On this Mac, Claude's conversation moves to
    /// the new folder's project folder (relocate) and Grok's to its folder there, so the resume finds
    /// it; on another machine, and in tmux here, the helper moves it (follow_move). true: it moved.
    private func followMove(_ k: String) -> Bool {
        guard let e = reg.sessions[k], !e.isOpen, let old = e.cwd, !old.isEmpty,
              var new = SBMoves.shared.newFolder(of: old, machine: e.machine) else { return false }
        let fm = FileManager.default
        if e.machine == nil {
            guard !fm.fileExists(atPath: SBPaths.expand(old)) else { return false }
            // Its moved tree is gone too (simplero-slot gc deletes a tree with nothing to lose): it
            // resumes in the checkout the slots belong to (~/Simplero), and simplero-slot gives it a slot.
            if !fm.fileExists(atPath: SBPaths.expand(new)), let r = new.range(of: "/.slots/") {
                new = String(new[..<r.lowerBound])
            }
            guard fm.fileExists(atPath: SBPaths.expand(new)) else { return false }
        }
        let name = e.name ?? "A session"
        if e.machine == nil, e.tmux == nil, e.agent == "claude", e.session_id != nil {
            update(k) { $0.move_to = SBPaths.expand(new) }
            let r = relocate(k)
            if !r.ok {
                update(k) { $0.move_to = nil }
                SessionSwitchLog.line("“\(name)”: its folder moved to \(SBPaths.tilde(new)); its conversation did not: \(r.message)")
            }
        } else if e.machine == nil, e.tmux == nil, e.agent == "grok", let sid = e.session_id {
            let root = SBPaths.home + "/.grok/sessions"
            let to = root + "/" + (Self.realPath(new).addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? "")
            for d in (try? fm.contentsOfDirectory(atPath: root)) ?? [] where root + "/" + d != to && fm.fileExists(atPath: root + "/" + d + "/" + sid) {
                try? fm.createDirectory(atPath: to, withIntermediateDirectories: true)
                try? fm.moveItem(atPath: root + "/" + d + "/" + sid, toPath: to + "/" + sid)
                break
            }
        }
        update(k) { x in
            if x.cls == nil || x.cls == defaultClass(old) { x.cls = defaultClass(new) }
            x.cwd = new
        }
        SessionSwitchLog.line("“\(name)” resumes in \(SBPaths.tilde(new)): simplero-slot moved \(SBPaths.tilde(old)) there")
        return true
    }

    /// The process id of a session that still runs outside this app (in cmux), if any.
    /// The process of a closed session's conversation that runs outside this app's
    /// terminals (cmux, another terminal app), if any.
    func runningElsewhere(_ k: String) -> Int? {
        guard let e = reg.sessions[k], !e.isOpen, let sid = e.session_id, let kind = e.agent, kind != "shell" else { return nil }
        let ours = Set(SessionsAPI.terminalList().compactMap { SBProcesses.deviceOf(ttyPath: $0.tty) })
        return SBBackground.findAgent(kind: kind, sid: sid, notOn: ours, hint: e.pid)
    }

    /// End a session's process outside this app (its cmux tab stays, at a shell prompt).
    /// True once it is gone.
    private func endElsewhere(_ k: String) async -> Bool {
        guard let pid = runningElsewhere(k) else { return true }
        for (signal, tries) in [(SIGHUP, 20), (SIGTERM, 12)] {
            kill(pid_t(pid), signal)
            for _ in 0..<tries {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if !SBProcesses.isAlive(pid) { return true }
            }
        }
        return false
    }

    /// Close a session: every tab of it (whole), or only the agent's terminal (to replace it).
    /// `endedAt`: the agent ended elsewhere at that time (the phone's Close on a machine's node),
    /// so the terminal it ran in is still here at a shell prompt: it closes too.
    func close(_ k: String, park: Bool, off: Bool = false, whole: Bool = true, keepRemote: Bool = false, endedAt: Double? = nil) -> (Bool, String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        if park && e.pinned != nil { return (false, "“\(e.name ?? "This session")” is pinned, so it is never parked. Right-click it and choose Unpin first.") }
        let park = e.agent == "shell" ? false : park     // a shell has nothing to resume later
        let leftover = endedAt.flatMap { leftoverTerminal(k, endedAt: $0) }
        update(k) { x in
            x.parked = park
            x.closing = park ? "parked" : off ? "off" : "closed"
            if !x.isOpen && x.closed_reason == "vanished" { x.closed_reason = x.closing }
        }
        if let sf = e.isOpen ? e.surface_id : leftover {
            let closed = whole ? SessionsAPI.closeSession(sf) : SessionsAPI.closeTerminal(sf)
            if !closed && !SessionsAPI.closeTerminal(sf) && SessionsAPI.surface(id: sf) != nil {
                return (false, "Switchboard could not close it.")
            }
        }
        if !keepRemote { stopRemote(e) }
        if !e.isOpen { update(k) { $0.state = stateOf($0) } }
        return (true, park ? "Parked." : "Closed.")
    }

    /// Turn a pinned session off: it stops (Claude or its command ends, its memory is free) and
    /// stays pinned, under its key. A click on the pin starts it again (Claude resumes it).
    func pinOff(_ k: String) -> (Bool, String) {
        guard let e = reg.sessions[k], e.pinned != nil else { return (false, "It is not pinned.") }
        guard e.isOpen else { return (true, "It is off already.") }
        let r = close(k, park: false, off: true)
        return (r.0, r.0 ? "“\(e.name ?? "It")” is off. Click its pin to start it again." : r.1)
    }

    /// Turn a session off that is not pinned: it stops (its memory is free) and its card stays where
    /// it is in its column, with a moon and "Off" (closed_reason "off"). A click starts it again; its
    /// slot stays held, as for any session that is not archived (Calvin, 2026-12-10: "I can turn it off
    /// from consuming memory and other resources, but I can still have the card up where I can see it").
    func turnOff(_ k: String) -> (Bool, String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        if e.pinned != nil { return pinOff(k) }
        guard e.isOpen else { return (true, "It is off already.") }
        if e.agent == "shell" { return (false, "A shell has nothing to start again. Close it instead.") }
        let r = close(k, park: false, off: true)
        return (r.0, r.0 ? "“\(e.name ?? "It")” is off. Click it to start it again." : r.1)
    }

    /// I'm done with it: close it with every tab and move it to the Archive. Reopening it
    /// from the Archive resumes the conversation and takes it out of the Archive.
    /// `endedAt`: as for `close`, its agent ended elsewhere then (the phone's Done on a machine's node).
    func done(_ k: String, endedAt: Double? = nil) -> (Bool, String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        if e.pinned != nil { return (false, "“\(e.name ?? "This session")” is pinned, so it never goes to the Archive. Right-click it and choose Unpin first.") }
        let leftover = endedAt.flatMap { leftoverTerminal(k, endedAt: $0) }
        update(k) { x in
            if x.agent != "shell" {
                x.archived = true
                x.archived_at = now
                // Not a session to restore with the ones that vanished with it.
                if !x.isOpen && x.closed_reason == "vanished" { x.closed_reason = "done" }
            }
            x.parked = false
            if !x.isOpen { x.state = stateOf(x) }
        }
        stopRemote(e)
        guard let sf = e.isOpen ? e.surface_id : leftover else { return (true, "Moved to the Archive.") }
        if e.isOpen { update(k) { $0.closing = "done" } }
        if !SessionsAPI.closeSession(sf) && !SessionsAPI.closeTerminal(sf) && SessionsAPI.surface(id: sf) != nil {
            return (false, "Switchboard could not close it.")
        }
        return (true, e.agent == "shell" ? "Closed." : "Closed and moved to the Archive.")
    }

    /// The terminal a closed session ran in, still here at a shell prompt because its agent
    /// ended elsewhere (at `endedAt`): an agent on another machine that the phone ended through
    /// that machine's node. Not a terminal that closed before that, or that runs another agent now.
    private func leftoverTerminal(_ k: String, endedAt: Double) -> String? {
        guard let e = reg.sessions[k], !e.isOpen, (e.closed_at ?? 0) >= endedAt - 30,
              let sf = e.surface_id, SessionsAPI.surface(id: sf) != nil else { return nil }
        if reg.sessions.values.contains(where: { $0.key != k && $0.isOpen && $0.agent != "shell" && $0.surface_id == sf }) { return nil }
        return sf
    }

    // MARK: The phone's Close, Done and Park through a machine's node

    /// Machines whose ops.json this Mac reads now, and the ones to read again after that.
    private var nodeOpsLooking = Set<String>()
    private var nodeOpsAgain = Set<String>()

    /// The phone talks to a machine's node (SBServe) for that machine's sessions. Its Close, Done
    /// and Park end the agent there and write ops.json; this Mac then does the same here, as the
    /// sidebar does (every tab of the session closes; Done moves it to the Archive), and answers
    /// in ops-ack.json, which the node passes on to the phone. Read when a session of that machine
    /// ends without this Mac closing it, and at each look at the machines (every 30 s).
    func lookAtNodeOps(_ name: String) {
        guard let m = SBMachines.named(name), m.serve != false, let home = SBMachines.status[name]?.home else { return }
        if nodeOpsLooking.contains(name) { nodeOpsAgain.insert(name); return }
        nodeOpsLooking.insert(name)
        Task { @MainActor in
            repeat {
                nodeOpsAgain.remove(name)
                await applyNodeOps(m, home: home)
            } while nodeOpsAgain.contains(name)
            nodeOpsLooking.remove(name)
        }
    }

    private static let opsSeparator = "--switchboard-ops-ack--"

    private func applyNodeOps(_ m: SBMachines.Machine, home: String) async {
        let dir = SBServe.stateDir(m, home: home)
        let q = SBMachines.shq
        let r = await SBMachines.run(m, "cat \(q(dir + "/ops.json")) 2>/dev/null; echo; echo \(Self.opsSeparator); cat \(q(dir + "/ops-ack.json")) 2>/dev/null; true", timeout: 15)
        guard r.status == 0 else { return }
        let parts = r.out.components(separatedBy: "\n" + Self.opsSeparator + "\n")
        func object(_ s: String?) -> [String: [String: Any]] {
            guard let d = s?.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8), !d.isEmpty else { return [:] }
            return (try? JSONSerialization.jsonObject(with: d)) as? [String: [String: Any]] ?? [:]
        }
        let ops = object(parts.first)
        guard !ops.isEmpty else { return }
        var acks = object(parts.count > 1 ? parts[1] : nil)
        var answered = false
        for (k, o) in ops.sorted(by: { ($0.value["at"] as? Double ?? 0) < ($1.value["at"] as? Double ?? 0) }) {
            guard let id = o["id"] as? String, let op = o["op"] as? String, acks[k]?["id"] as? String != id else { continue }
            // Not a session of this Mac (another Mac's Switchboard may show it): no answer from here.
            guard let r = applyNodeOp(k, sid: o["sid"] as? String, machine: m.name, op: op, at: o["at"] as? Double ?? now) else { continue }
            SessionSwitchLog.line("the phone’s \(op) for “\(reg.sessions[k]?.name ?? k)” on \(m.name): \(r.1)")
            acks[k] = ["id": id, "ok": r.0, "msg": r.1]
            answered = true
        }
        guard answered else { return }
        acks = acks.filter { ops[$0.key] != nil }
        guard let data = try? JSONSerialization.data(withJSONObject: acks) else { return }
        let path = dir + "/ops-ack.json"
        _ = await SBMachines.run(m, "cat > \(q(path + ".tmp")) && mv \(q(path + ".tmp")) \(q(path))", input: data, timeout: 15)
    }

    /// One op from the phone, here: what the sidebar does for it.
    private func applyNodeOp(_ k: String, sid: String?, machine: String, op: String, at: Double) -> (Bool, String)? {
        let key = reg.sessions[k] != nil ? k
            : reg.sessions.values.first(where: { $0.machine == machine && sid != nil && $0.session_id == sid })?.key
        guard let key, let e = reg.sessions[key] else { return nil }
        // Opened again here after the phone's op: that came later, so it wins.
        if (e.opening_at ?? 0) > at || (e.isOpen && (e.first_seen ?? 0) > at) { return (true, "It was opened again on the Mac.") }
        switch op {
        case "done": return done(key, endedAt: at)
        case "close", "park": return close(key, park: op == "park", endedAt: at)
        default: return (false, "Unknown action “\(op)”.")
        }
    }

    /// A session on another machine keeps running there without a terminal here (tmux):
    /// closing, parking or archiving it also ends its Claude there.
    private func stopRemote(_ e: SBEntry) {
        if e.machine == nil, let start = e.tmux {
            // In tmux on this Mac: end it there (its tmux session, under either id).
            let ids = Set([start, e.session_id].compactMap { $0 })
            Task.detached { for id in ids { await SBMachines.stop(SBLocalTmux.machine, sid: id) } }
            return
        }
        guard let name = e.machine, let m = SBMachines.named(name), let sid = e.session_id else { return }
        remoteRunning[name]?.remove(sid)
        Task.detached { await SBMachines.stop(m, sid: sid) }
    }

    /// Out of the Archive, without resuming it: it is under Not running again.
    func unarchive(_ k: String) -> (Bool, String) {
        guard reg.sessions[k] != nil else { return (false, "Unknown session.") }
        update(k) { x in
            x.archived = false
            x.archived_at = nil
            if !x.isOpen { x.state = stateOf(x) }
        }
        return (true, "It is under Not running again.")
    }

    /// Another terminal of the same session (a shell tab), so a replaced agent comes back
    /// as a tab of that session instead of as a new session.
    private func sessionTabMate(_ e: SBEntry) -> String? {
        let terms = SessionsAPI.terminalList()
        guard let me = terms.first(where: { $0.id == e.surface_id }), !me.ws.isEmpty else { return nil }
        return terms.first(where: { $0.ws == me.ws && $0.tab != me.tab })?.id
    }

    /// Close Claude and resume the same conversation with another login.
    /// `typeAfter`: a message to send once Claude is back (for one cut off by its limit: continue).
    func switchLogin(_ k: String, _ loginDir: String, focus: Bool = true, typeAfter: String? = nil) async -> (Bool, String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        guard e.agent == "claude", e.session_id != nil else { return (false, "Only Claude sessions with a session id can switch login.") }
        guard SBLogins.dirs.contains(loginDir) else { return (false, "Unknown login \(loginDir).") }
        if e.isOpen && e.screen == "working" { return (false, "It is working right now. Stop it (Ctrl+C) or wait, then switch.") }
        guard !switching.contains(k) else { return (false, "It is switching login already.") }
        if !e.isOpen, runningElsewhere(k) != nil {
            return (false, "“\(e.name ?? "This session")” still runs outside Switchboard (\(elsewhereName(e))). Click its row in the sidebar to move it here first.")
        }
        let r = await relaunch(k, login: loginDir, focus: focus, typeAfter: typeAfter)
        return (r.ok, r.ok ? "Now on \(SBLogins.short(loginDir))." : r.message)
    }

    // MARK: Restart

    /// What Restart tells the agent once its prompt shows again.
    static let restartMessage = "Switchboard restarted this session. If you were in the middle of a task, continue it."

    /// What a row says during and after a Restart (the sidebar's line), until a time.
    private var restartNotes: [String: (text: String, until: Double)] = [:]

    private func restartNote(_ k: String, _ text: String?, for seconds: Double = 600) {
        restartNotes[k] = text.map { ($0, now + seconds) }
        publish()
    }

    /// Restart (the row's right-click menu): stop the session's agent and start it again on the same
    /// conversation, with the same login, folder and name, in the same terminal and row. Also while
    /// it works (a stuck agent is the usual case), with no question. Once its prompt shows, it gets
    /// `restartMessage`. For Claude, Codex, Grok and Antigravity; here, in tmux and on another machine.
    func restart(_ k: String, focus: Bool = true) async -> (Bool, String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        let name = e.name ?? "This session"
        if e.agent == "shell" { return (false, "“\(name)” is a shell. It has no agent to restart.") }
        guard e.isOpen else { return (false, "“\(name)” does not run. Click its row to start it again.") }
        guard !switching.contains(k) else { return (false, "“\(name)” is restarting or switching login already.") }
        if let m = e.machine, SBMachines.named(m) == nil {
            return (false, "“\(name)” runs on \(m), which is no longer in \(SBPaths.tilde(SBMachines.path)).")
        }
        SessionSwitchLog.did("“\(name)” restarts")
        // When it needs a new terminal, that terminal comes to the front only if this one was there.
        let front = focus && e.surface_id != nil && e.surface_id == SessionsStore.shared.focusedSurfaceID
        let r = await relaunch(k, login: nil, focus: front, typeAfter: Self.restartMessage)
        return (r.ok, r.message)
    }

    /// Stop a session's agent and start it again on the same conversation. Switch login (`login`: the
    /// new login): its terminal closes and a new one opens in the same session. Restart (`login` nil):
    /// the same login, in its own terminal while it has one. `typeAfter` goes in once its prompt shows.
    private func relaunch(_ k: String, login: String?, focus: Bool, typeAfter: String?) async -> (ok: Bool, message: String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        switching.insert(k)
        defer { switching.remove(k) }
        // Before its old agent ends: simplero-slot sees it runs on, so its slot's server stays.
        writeSlotOwners()
        let mate = e.isOpen ? sessionTabMate(e) : nil
        if login == nil && e.isOpen {
            restartNote(k, "Restarting…", for: 60)
            if let r = await restartInPlace(k, e, typeAfter: typeAfter) { return r }
            // Its terminal is gone: it starts in a new terminal of its session, as for Switch login.
        } else if e.isOpen {
            // On another machine the helper there ends the old Claude when the login differs.
            let (ok, msg) = close(k, park: false, whole: false, keepRemote: e.machine != nil)
            if !ok { return (ok, msg) }
            // The old Claude must be gone before the new one opens the same conversation.
            if let pid = e.pid {
                for _ in 0..<30 where SBProcesses.isAlive(pid) { try? await Task.sleep(nanoseconds: 150_000_000) }
                if SBProcesses.isAlive(pid) { return (false, "The old Claude did not stop. Try again in a moment.") }
            }
        }
        update(k) { x in
            if let login { x.login_dir = login }
            x.open = false
            x.closing = nil
            x.opening_at = nil
        }
        switchOpening = true
        let r = openEntry(k, focus: focus, tabOf: mate)
        switchOpening = false
        if r.ok, let t = typeAfter, let sf = r.surface {
            typeWhenReady(sf, t, since: now, seenAt: nil, quiet: true, agent: e.agent ?? "claude", timeout: login == nil ? 90 : 45)
        }
        if login == nil { restartNote(k, r.ok ? nil : "Restart did not start it again: \(r.message)") }
        return (r.ok, r.ok ? "Restarted." : r.message)
    }

    /// Restart in the session's own terminal: stop its agent (in the terminal, in tmux on this Mac or on
    /// its machine), wait until the terminal's shell has the prompt, clear the terminal, then start the
    /// agent there again. Nil: its terminal is gone (the agent is stopped).
    private func restartInPlace(_ k: String, _ e: SBEntry, typeAfter: String?) async -> (ok: Bool, message: String)? {
        let name = e.name ?? "This session"
        let kind = e.agent ?? "claude"
        let attach = e.machine == nil ? nil : e.pid.flatMap { SBProcesses.argsAndEnv(pid_t($0)) }.flatMap { SBMachines.parseAttach($0.args) }
        guard let sf = e.surface_id, SessionsAPI.surface(id: sf) != nil else {
            _ = await stopAgent(e, surface: nil, attach: attach)
            return nil
        }
        let oldPid = e.pid
        // Opening: no scan closes its row or makes its terminal a shell session meanwhile.
        recentNew[sf] = now
        update(k) { x in x.open = false; x.closing = nil; x.opening_at = now }
        let stopped = await stopAgent(e, surface: sf, attach: attach)
        guard SessionsAPI.surface(id: sf) != nil else { return nil }
        guard stopped else {
            update(k) { $0.opening_at = nil }
            restartNote(k, nil)
            return (false, "The agent of “\(name)” did not stop, so it did not restart. Its terminal still runs it.")
        }
        guard let made = restartCommand(e, attach: attach) else {
            restartNote(k, "Restart stopped it, but Switchboard does not know how to start it again.")
            return (false, "Switchboard stopped “\(name)”, but does not know how to start it again.")
        }
        var key = k
        if let sid = made.sid, var x = reg.sessions.removeValue(forKey: k) {
            // A Claude with no conversation id starts on a new one: the row takes that id (back and
            // forward follow it there).
            key = "claude:" + sid
            x.key = key
            x.session_id = sid
            x.was = k
            reg.sessions[key] = x
            restartNotes[k] = nil
            SBBoard.shared.follow(k, to: key)
        }
        // The old agent's screen goes, and the modes a stopped program can leave on: the prompt check
        // then sees only the new agent. The resumed conversation shows its history again.
        if let s = SessionsAPI.surface(id: sf)?.surface {
            let action = "reset"
            _ = ghostty_surface_binding_action(s, action, UInt(action.utf8.count))
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        recentNew[sf] = now
        update(key) { x in
            x.open = false
            x.closing = nil
            x.opening_at = now
            x.parked = false
            x.archived = false
            x.surface_id = sf
        }
        guard SessionsAPI.sendInput(sf, text: made.cmd, enter: true) else {
            restartNotes[key] = nil
            return (false, "The terminal of “\(name)” closed during the restart. Click its row to start it again.")
        }
        // It runs again once the scan sees a new agent process in this terminal.
        let row = { self.reg.sessions.values.first { $0.isOpen && $0.surface_id == sf && $0.agent != "shell" } }
        var up = false
        for _ in 0..<120 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if let x = row(), x.pid != oldPid { up = true; break }
        }
        let rowKey = row()?.key ?? key
        if rowKey != key { restartNotes[key] = nil }
        guard up else {
            restartNote(rowKey, "Restart did not bring its agent back. Look at its terminal.")
            return (false, "“\(name)” did not start again within 30 seconds. Look at its terminal.")
        }
        let fresh = made.fresh ? "Restarted as a new conversation: it had no conversation id to resume." : nil
        restartNote(rowKey, fresh)
        if let t = typeAfter {
            typeWhenReady(sf, t, since: now, seenAt: nil, quiet: true, agent: kind, timeout: 90, ignore: made.cmd, failed: { [weak self] in
                guard let self else { return }
                let k2 = self.reg.sessions.values.first { $0.surface_id == sf && $0.agent != "shell" }?.key ?? rowKey
                self.restartNote(k2, "Restarted. Its prompt did not show, so Switchboard did not tell it about the restart.")
            })
        }
        SessionSwitchLog.did("“\(name)” restarted" + (made.fresh ? " as a new conversation" : ""))
        return (true, fresh ?? "Restarted.")
    }

    /// Stop a session's agent for Restart: in tmux (on this Mac or its machine) through the helper; in
    /// its own terminal with TERM, then KILL, to its process group (Ctrl+C does not end a stuck agent).
    /// True once the terminal's shell has the prompt again (or there is no terminal).
    private func stopAgent(_ e: SBEntry, surface sf: String?, attach: SBMachines.Attached?) async -> Bool {
        var helper = false
        if let name = e.machine, let m = SBMachines.named(name) {
            let ids = Set([e.session_id, attach?.sid].compactMap { $0 })
            for id in ids {
                remoteRunning[name]?.remove(id)
                await SBMachines.stop(m, sid: id)
            }
            helper = true
        } else if e.tmux != nil {
            for id in Set([e.tmux, e.session_id].compactMap { $0 }) { await SBMachines.stop(SBLocalTmux.machine, sid: id) }
            helper = true
        }
        guard let sf, let tty = SessionsAPI.terminalList().first(where: { $0.id == sf })?.tty,
              let dev = SBProcesses.deviceOf(ttyPath: tty) else { return true }
        let shell = SBProcesses.loginShell(onTTY: dev)
        func atPrompt() -> Bool {
            guard let fg = SessionsAPI.surface(id: sf)?.surfaceModel?.foregroundPID, fg > 0 else { return SessionsAPI.surface(id: sf) == nil }
            if let shell { return fg == Int(shell) }
            return SBProcesses.isShell(fg) && SBProcesses.parent(pid_t(fg)).flatMap { SBProcesses.name(Int($0)) } == "login"
        }
        func settle(_ seconds: Double) async -> Bool {
            for _ in 0..<Int(seconds * 5) {
                if atPrompt() { return true }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            return atPrompt()
        }
        // Through the helper: its attach ends with the agent.
        if helper, await settle(8) { return true }
        for sig in [SIGTERM, SIGKILL] {
            if atPrompt() { return true }
            if let fg = SessionsAPI.surface(id: sf)?.surfaceModel?.foregroundPID, fg > 1, pid_t(fg) != getpgrp(), fg != shell.map(Int.init) {
                killpg(pid_t(fg), sig)
            }
            if await settle(sig == SIGTERM ? 4 : 2) { return true }
        }
        return false
    }

    /// What Restart types into the session's own terminal: resume its conversation, or (no conversation
    /// id yet: `fresh`) start its agent anew with the same login, folder and name. `sid`: the id a fresh
    /// Claude starts on. Nil: Switchboard cannot start it.
    private func restartCommand(_ e: SBEntry, attach: SBMachines.Attached?) -> (cmd: String, fresh: Bool, sid: String?)? {
        let kind = e.agent ?? "claude"
        if let name = e.machine {
            guard let m = SBMachines.named(name) else { return nil }
            if e.session_id != nil, let c = resumeCommand(e) { return (c, false, nil) }
            // No id of its own yet: the id it started on (the helper there resumes it when it learned its id).
            guard let a = attach else { return nil }
            return (SBMachines.attachCommand(m, sid: a.sid, login: a.login, folder: a.folder, mode: "new", agent: kind), true, nil)
        }
        if let start = e.tmux, SBLocalTmux.available {
            if e.session_id != nil, let c = resumeCommand(e) { return (c, false, nil) }
            return (SBMachines.attachCommand(SBLocalTmux.machine, sid: start, login: kind == "claude" || kind == "pi" ? (e.login_dir ?? "~/.claude") : "-",
                                             folder: e.cwd ?? "~", mode: "new", agent: kind), true, nil)
        }
        // In the terminal itself. Its shell has the login it started with; say the login again, so it
        // is the session's login for sure.
        let login = e.login_dir ?? "~/.claude"
        let pre = kind == "claude" && login != "~/.claude" ? "export CLAUDE_CONFIG_DIR=\(Self.shellQuote(SBPaths.expand(login))); " : ""
        if e.session_id != nil, let c = resumeCommand(e) { return (pre + c, false, nil) }
        if kind == "claude" {
            let sid = UUID().uuidString.lowercased()
            var c = Self.claudeLaunch(login) + " --session-id \(sid) --dangerously-skip-permissions"
            if e.custom_name == true, let label = Self.sessionLabel(e.name) { c += " --name " + Self.shellQuote(label) }
            return (pre + c, true, sid)
        }
        if kind == "pi" {
            let sid = UUID().uuidString.lowercased()
            var c = Self.piLaunch(login, sid: sid)
            if e.custom_name == true, let label = Self.sessionLabel(e.name) { c += " --name " + Self.shellQuote(label) }
            return (c, true, sid)
        }
        guard let agent = Self.otherAgents[kind] else { return nil }
        let bin = ProcessInfo.processInfo.environment["SWITCHBOARD_AGENT_BIN"].map { $0 + "/" } ?? ""
        return (bin + agent.command, true, nil)
    }

    // MARK: Files for a session on another machine

    /// The session on another machine that this terminal shows, if any.
    func remoteSession(surface sf: String) -> (machine: SBMachines.Machine, sid: String)? {
        guard let e = reg.sessions.values.first(where: { $0.isOpen && $0.surface_id == sf && $0.machine != nil }),
              let name = e.machine, let m = SBMachines.named(name), let sid = e.session_id else { return nil }
        return (m, sid)
    }

    /// Files you drop or paste into a session that runs on another machine: Claude there cannot
    /// read this Mac's files (or its clipboard), so they are copied there first, and their paths
    /// there are pasted instead. A picture on the clipboard (no file) becomes a PNG file.
    /// Returns false when the terminal is not such a session (the paste goes on as usual).
    func handOver(surface sf: String, files: [URL], image: Data? = nil) -> Bool {
        guard let (m, sid) = remoteSession(surface: sf), !files.isEmpty || image != nil else { return false }
        SessionSwitchLog.did("files to \(m.name): \(files.count + (image == nil ? 0 : 1))")
        // At once, on the terminal: what goes where and how far it is (a video takes a while).
        let size = files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) } + Int64(image?.count ?? 0)
        let what = files.count + (image == nil ? 0 : 1) == 1 ? (files.first?.lastPathComponent ?? "the picture") : "\(files.count + (image == nil ? 0 : 1)) files"
        let badge = SBTransferBadge.show(on: SessionsAPI.surface(id: sf), what: what, machine: m.name, total: size)
        Task { @MainActor in
            defer { badge?.finish() }
            let st = await SBMachines.prepare(m)
            guard st.ok, let home = st.home else { SessionsStore.shared.showFailure(st.message); return }
            var paths: [String] = []
            var done: Int64 = 0
            for file in files {
                guard let p = await SBMachines.upload(m, file: file, name: "files/\(sid)/\(file.lastPathComponent)", home: home,
                                                      progress: { [done] n in badge?.update(sent: done + n) }) else {
                    SessionsStore.shared.showFailure("Switchboard could not copy \(file.lastPathComponent) to \(m.name).")
                    return
                }
                done += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                paths.append(Ghostty.Shell.escape(p))
            }
            if let image {
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
                let name = "Pasted image \(f.string(from: Date())).png"
                guard let p = await SBMachines.upload(m, image, name: "files/\(sid)/\(name)", home: home) else {
                    SessionsStore.shared.showFailure("Switchboard could not copy \(name) to \(m.name).")
                    return
                }
                paths.append(Ghostty.Shell.escape(p))
            }
            SessionsAPI.surface(id: sf)?.surfaceModel?.pasteText(paths.joined(separator: " "))
        }
        return true
    }

    /// Files for a session, as paths it can read: on this Mac as they are; for a session on
    /// another machine, copied there first (its paths there). Nil and why when a copy failed.
    func filesFor(surface sf: String, _ files: [String]) async -> (paths: [String]?, problem: String) {
        guard !files.isEmpty, let (m, sid) = remoteSession(surface: sf) else { return (files, "") }
        let st = await SBMachines.prepare(m)
        guard st.ok, let home = st.home else { return (nil, st.message.isEmpty ? "\(m.name) does not answer." : st.message) }
        var out: [String] = []
        for f in files {
            let name = (f as NSString).lastPathComponent
            guard let data = FileManager.default.contents(atPath: f) else { return (nil, "Switchboard could not read \(name).") }
            guard let p = await SBMachines.upload(m, data, name: "files/\(sid)/\(name)", home: home) else {
                return (nil, "Switchboard could not copy \(name) to \(m.name).")
            }
            out.append(p)
        }
        return (out, "")
    }

    /// For ⌘V and ⌃V: hand the clipboard's files or picture over to a session on another machine.
    /// Plain text (also a path you copied as text) pastes as usual.
    /// `picture`: ⌃V, Claude's picture paste: a picture goes over even when the clipboard
    /// also has text (⌘V pastes the text then).
    func handOverClipboard(surface sf: String, picture: Bool = false) -> Bool {
        guard remoteSession(surface: sf) != nil else { return false }
        let pb = NSPasteboard.general
        let files = (pb.pasteboardItems ?? []).compactMap { item -> URL? in
            guard let plist = item.propertyList(forType: .fileURL),
                  let url = NSURL(pasteboardPropertyList: plist, ofType: .fileURL) as URL?, url.isFileURL else { return nil }
            return url
        }
        if !files.isEmpty { return handOver(surface: sf, files: files) }
        guard picture || pb.string(forType: .string) == nil, let img = NSImage(pasteboard: pb),
              let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return false }
        return handOver(surface: sf, files: [], image: png)
    }

    // MARK: Move to another folder

    /// Where sessions usually run: ~/Simplero, then the folders of recent Claude sessions, the
    /// most recent first.
    func usualFolders(_ limit: Int = 12) -> [String] {
        var out = [Self.defaultFolder]
        let recent = reg.sessions.values.filter { $0.agent == "claude" && $0.machine == nil }
            .sorted { ($0.last_activity ?? 0) > ($1.last_activity ?? 0) }
        for e in recent {
            guard let cwd = e.cwd, !cwd.isEmpty, let f = Self.startFolder(cwd) else { continue }
            if !out.contains(f) { out.append(f) }
            if out.count >= limit { break }
        }
        return out
    }

    private static var startFolders: [String: String?] = [:]

    /// Where a session in this folder would start: the repository itself, not one of its work
    /// trees (~/Simplero-9 is a work tree of ~/Simplero; the session finds its own work tree).
    /// A folder that is not in a repository stays as it is. Nil when it is not on this Mac.
    static func startFolder(_ cwd: String) -> String? {
        if let hit = startFolders[cwd] { return hit }
        let full = SBPaths.expand(cwd)
        var isDir: ObjCBool = false
        var found: String? = nil
        // Not app folders (the Claude app's scratch folders), hidden ones or temporary ones.
        let odd = full.hasPrefix(SBPaths.home + "/Library/") || full.contains("/.") || full.hasPrefix("/tmp") || full.hasPrefix("/private/")
        if !odd, FileManager.default.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue {
            found = SBPaths.tilde(full)
            var dir = full
            while dir.count > 1 && dir != SBPaths.home {
                let git = dir + "/.git"
                if FileManager.default.fileExists(atPath: git, isDirectory: &isDir) {
                    if isDir.boolValue {
                        found = SBPaths.tilde(dir)
                    } else if let text = try? String(contentsOfFile: git, encoding: .utf8),
                              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) {
                        // gitdir: /Users/me/Simplero/.git/worktrees/Simplero-9
                        let gitdir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                        if let r = gitdir.range(of: "/.git/worktrees/") { found = SBPaths.tilde(String(gitdir[..<r.lowerBound])) }
                        else { found = SBPaths.tilde(dir) }
                    }
                    break
                }
                dir = (dir as NSString).deletingLastPathComponent
            }
        }
        startFolders[cwd] = found
        return found
    }

    /// A path with its symlinks resolved, the way Claude Code sees its folder.
    static func realPath(_ p: String) -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        return realpath(SBPaths.expand(p), &buf) != nil ? String(cString: buf) : SBPaths.expand(p)
    }

    /// The name of a folder's project folder in Claude Code (~/.claude/projects/-Users-me-Simplero).
    static func claudeProjectName(_ folder: String) -> String {
        String(realPath(folder).unicodeScalars.map { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) ? Character($0) : "-" })
    }

    /// Move a Claude session to another folder: its conversation moves to that folder's project
    /// folder in Claude Code and Claude resumes it there, with the same name, login and tab.
    /// A running session moves when its turn is over and you are not looking at it, so nothing
    /// it does stops and nothing you type gets lost (`now`: right away, whatever it does).
    /// `reopen`: a closed session that moves to another machine runs there at once (Reopen in), with `focus`.
    func moveSession(_ k: String, to raw: String, now force: Bool = false, reopen: Bool = false, focus: Bool = true) async -> (Bool, String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        // Antigravity sessions move to another machine (not to another folder).
        if e.agent == "agy", raw.hasPrefix("@") {
            guard e.session_id != nil else { return (false, "“\(e.name ?? "This session")” has no Antigravity conversation id yet, so it cannot move.") }
        } else {
            guard e.agent == "claude", e.session_id != nil else {
                return (false, raw.hasPrefix("@") ? "Only Claude and Antigravity sessions can move to another machine." : "Only Claude sessions can move to another folder.")
            }
        }
        let name = e.name ?? "This session"
        if raw == "#slot" {
            // Only put its work in a slot (in its own work tree, out of the shared checkout).
            guard e.isOpen, e.machine == nil else { return (false, "“\(name)” is not running on this Mac.") }
            if moving.contains(k) { return (false, "“\(name)” is moving already.") }
            update(k) { $0.move_to = raw }
            moveFreeSince[k] = nil
            if force || moveBlocker(k, asked: true) == nil { return await performMove(k) }
            return (true, "“\(name)” puts its work in a slot when its turn is over.")
        }
        if raw.hasPrefix("@") {
            // To another machine, or back to this Mac ("@"): its work tree goes there too (see carry).
            let mname = String(raw.dropFirst())
            let to = mname.isEmpty ? "this Mac" : mname
            guard mname.isEmpty || SBMachines.named(mname) != nil else { return (false, "Switchboard does not know the machine \(mname).") }
            if (e.machine ?? "") == mname { return (false, "“\(name)” runs on \(to) already.") }
            if let m = e.machine, SBMachines.named(m) == nil { return (false, "“\(name)” ran on \(m), which is no longer in \(SBPaths.tilde(SBMachines.path)).") }
            if moving.contains(k) { return (false, "“\(name)” is moving already.") }
            if switching.contains(k) { return (false, "“\(name)” is switching login. Try again in a moment.") }
            if !e.isOpen && runningElsewhere(k) != nil {
                return (false, "“\(name)” still runs outside Switchboard (\(elsewhereName(e))). Click its row in the sidebar to move it here first.")
            }
            if !e.isOpen && runsOnMachine(e) {
                return (false, "“\(name)” still runs on \(e.machine ?? "its machine"). Click its row to show it here, then move it.")
            }
            if e.agent == "agy" {
                // Before anything stops: agy is there and signed in, and the folder it will work in is there.
                if let why = await agyMoveCheck(k, to: SBMachines.named(mname)) { return (false, why) }
                if moving.contains(k) { return (false, "“\(name)” is moving already.") }
            }
            update(k) { $0.move_to = raw }
            moveFreeSince[k] = nil
            if !e.isOpen || force || moveBlocker(k, asked: true) == nil { return await performMove(k, reopen: reopen, focus: focus) }
            return (true, "“\(name)” moves to \(to) when its turn is over and you are not looking at it.")
        }
        if let m = e.machine { return (false, "“\(name)” runs on \(m). Moving it to another folder works only for sessions on this Mac for now.") }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = SBPaths.expand(trimmed)
        var isDir: ObjCBool = false
        guard !trimmed.isEmpty, FileManager.default.fileExists(atPath: target, isDirectory: &isDir), isDir.boolValue else {
            return (false, "There is no folder \(trimmed.isEmpty ? "with that name" : SBPaths.tilde(target)).")
        }
        let there = SBPaths.tilde(target)
        if let cwd = e.cwd, Self.realPath(cwd) == Self.realPath(target) {
            if e.move_to != nil { update(k) { $0.move_to = nil } }
            return (true, "“\(name)” is in \(there) already.")
        }
        guard Self.claudeProjectName(target).count <= 200 else { return (false, "The path of \(there) is too long for Claude Code’s project folders.") }
        if moving.contains(k) { return (false, "“\(name)” is moving already.") }
        if switching.contains(k) { return (false, "“\(name)” is switching login. Try again in a moment.") }
        if !e.isOpen {
            if runningElsewhere(k) != nil {
                return (false, "“\(name)” still runs outside Switchboard (\(elsewhereName(e))). Click its row in the sidebar to move it here first.")
            }
            if e.backend == "claude-app" {
                return (false, "“\(name)” is a session of the Claude app, which keeps its folder. Reopen it here first, then move it.")
            }
            update(k) { $0.move_to = target }
            let r = relocate(k)
            if !r.ok { update(k) { $0.move_to = nil } }
            return (r.ok, r.ok ? "“\(name)” moved to \(there). It resumes there when you reopen it." : r.message)
        }
        update(k) { $0.move_to = target }
        moveFreeSince[k] = nil
        // You just asked: when it is free now, it moves now (also when you look at it).
        if force || moveBlocker(k, asked: true) == nil { return await performMove(k) }
        return (true, "“\(name)” moves to \(there) when its turn is over and you are not looking at it.")
    }

    func cancelMove(_ k: String) -> (Bool, String) {
        guard reg.sessions[k]?.move_to != nil else { return (true, "It was not moving.") }
        guard !moving.contains(k) else { return (false, "It is moving right now.") }
        update(k) { $0.move_to = nil; $0.move_stage = nil }
        moveFreeSince[k] = nil
        return (true, "It stays where it is.")
    }

    /// Why a session that waits to move cannot move yet, or nil when it can: its turn goes on,
    /// it waits for a permission, background shells or agents of it still run, you look at it
    /// (unless you just asked), or its prompt has text you typed and did not send.
    private func moveBlocker(_ k: String, asked: Bool) -> String? {
        guard let e = reg.sessions[k], e.isOpen, let sf = e.surface_id, let view = SessionsAPI.surface(id: sf) else { return "not open" }
        if e.screen == "working" { return "working" }
        if e.screen == "permission" { return "permission" }
        if !asked && sf == SessionsStore.shared.focusedSurfaceID { return "in front" }
        guard let text = SessionsAPI.activeText(of: view) else { return "no screen" }
        if SBScreen.state(text) != "idle" { return "working" }
        if e.agent == "agy" {
            // Antigravity: its prompt shows, with nothing you typed in it. Its grey hint in an
            // empty prompt is not yours: the cursor stays at the start of the line.
            guard SBScreen.agentPrompt(text), let typed = SBScreen.agentPromptBox(text) else { return "no prompt" }
            if typed.isEmpty { return nil }
            if let c = SessionsAPI.cursor(of: view), c.col <= 2, let row = SessionsAPI.rowText(of: view, c.row),
               SBScreen.matches(SBScreen.agentPromptLine, row) { return nil }
            return "draft"
        }
        if SBScreen.backgroundBusy(text) { return "background work" }
        guard let prompt = SBScreen.promptText(text) else { return "no prompt" }   // a menu or a dialog shows
        if prompt.isEmpty { return nil }
        if let m = draftMemo[sf], m.text == prompt { return m.draft ? "draft" : nil }
        // Claude's grey suggestion of your next message is not yours: the cursor stays at its start.
        var draft = true
        if let c = SessionsAPI.cursor(of: view), c.col <= 2, let row = SessionsAPI.rowText(of: view, c.row),
           row.hasPrefix("❯") { draft = false }
        draftMemo[sf] = (prompt, draft)
        return draft ? "draft" : nil
    }

    /// For checks: why the session cannot move yet if it waited to move, or "free".
    func moveCheck(_ k: String) -> String { moveBlocker(k, asked: false) ?? "free" }

    // MARK: Move all to: every session of a login goes to another login

    /// Running sessions you asked to move to another login (right-click a login card › Move all
    /// to): key → login. Each moves when its turn is over, as for a login that is almost out.
    private(set) var loginMoves: [String: String] = [:]
    private var loginMoveFreeSince: [String: Double] = [:]
    /// The waiting moves that take a session back to the login it left when that login ran out.
    private var loginMoveBack = Set<String>()

    /// A login change in the switch log (switches.log), so a move can be traced afterwards.
    private func loginLog(_ text: String) {
        SessionSwitchLog.did(text)
        SessionSwitchLog.line(text)
    }

    /// You chose a session's login (Switch login, Move all to, the phone): it stays where you put
    /// it, and no longer goes back by itself to the login it left when that login ran out.
    private func youChoseLogin(_ k: String) {
        if loginMoveBack.remove(k) != nil { loginMoves[k] = nil; loginMoveFreeSince[k] = nil }
        if reg.sessions[k]?.login_home != nil { update(k) { $0.login_home = nil } }
    }

    /// Each scan: a session that Switchboard moved off a login because it ran out goes back to it
    /// once that login has room again (you used a reset, or its week or 5 hours reset). Each goes
    /// when its turn is over, as with Move all to, and shows as a waiting move meanwhile. Not one
    /// you moved yourself since then (`youChoseLogin`). If that login runs out again first, it stays.
    private func moveBackWhenRoom() {
        for (k, e) in reg.sessions {
            guard let home = e.login_home else { continue }
            guard SBLogins.norm(e.login_dir) != home, SBLogins.dirs.contains(home), e.agent == "claude", e.session_id != nil,
                  e.backend != "claude-app" else {
                if loginMoveBack.remove(k) != nil, loginMoves[k] == home { loginMoves[k] = nil; loginMoveFreeSince[k] = nil }
                update(k) { $0.login_home = nil }
                continue
            }
            let room = hasRoom(home, remote: e.machine != nil)
            if loginMoveBack.contains(k) {
                guard !room else { continue }
                loginMoveBack.remove(k)
                if loginMoves[k] == home { loginMoves[k] = nil; loginMoveFreeSince[k] = nil }
                loginLog("“\(e.name ?? k)” stays on \(SBLogins.short(e.login_dir)): \(SBLogins.short(home)) is almost out again")
                continue
            }
            guard room, loginMoves[k] == nil, !switching.contains(k), !moving.contains(k), e.move_to == nil else { continue }
            loginMoves[k] = home
            loginMoveFreeSince[k] = nil
            loginMoveBack.insert(k)
            loginLog("“\(e.name ?? k)” goes back to \(SBLogins.short(home)) \(e.isOpen ? "when its turn is over" : "now"): it has room again")
        }
    }

    /// The Claude sessions of a login that can change login (they have a conversation id).
    func loginSessions(_ d: String) -> [(k: String, e: SBEntry)] {
        reg.sessions.filter { $0.value.agent == "claude" && $0.value.backend != "claude-app" && $0.value.session_id != nil
            && SBLogins.norm($0.value.login_dir) == d }.map { ($0.key, $0.value) }
    }

    /// How many sessions of a login wait to move.
    func loginMovesWaiting(from d: String) -> Int {
        loginMoves.keys.filter { k in reg.sessions[k].map { SBLogins.norm($0.login_dir) == d } ?? false }.count
    }

    /// Every Claude session of a login goes to another login. One that does not run changes now
    /// (it resumes with the new login); a running one moves when its turn is over.
    func moveAllSessions(from: String, to: String) {
        guard from != to, SBLogins.dirs.contains(to) else { return }
        var now0 = 0, later = 0
        for (k, e) in loginSessions(from) where !switching.contains(k) && runningElsewhere(k) == nil {
            youChoseLogin(k)
            if e.isOpen {
                loginMoves[k] = to; later += 1
            } else if now - (e.opening_at ?? 0) >= 25 {
                update(k) { $0.login_dir = to }; now0 += 1
            }
        }
        loginLog("Move all to: \(SBLogins.short(from)) → \(SBLogins.short(to)): \(now0) now, \(later) when their turn is over")
        publish()
    }

    /// One session changes login when its turn is over (the phone's Switch login while it works),
    /// as Move all to does for each of a login's sessions. `to` its own login: it stays (no wait).
    func queueLoginMove(_ k: String, to: String) -> (Bool, String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        guard e.agent == "claude", e.session_id != nil else { return (false, "Only Claude sessions with a session id can switch login.") }
        guard SBLogins.dirs.contains(to) else { return (false, "Unknown login \(to).") }
        defer { publish() }
        youChoseLogin(k)
        loginMoveFreeSince[k] = nil
        if SBLogins.norm(e.login_dir) == to {
            loginMoves[k] = nil
            return (true, "It stays on \(SBLogins.short(to)).")
        }
        loginMoves[k] = to
        loginLog("“\(e.name ?? "This session")” moves to \(SBLogins.short(to)) when its turn is over (the phone)")
        return (true, "It switches to \(SBLogins.short(to)) when this turn ends.")
    }

    /// Stop the waiting moves of a login's sessions.
    func cancelLoginMoves(from d: String) {
        for k in loginMoves.keys where reg.sessions[k].map({ SBLogins.norm($0.login_dir) == d }) ?? true {
            loginMoves[k] = nil; loginMoveFreeSince[k] = nil
            // A way back you stopped: it stays where it is.
            if loginMoveBack.remove(k) != nil { update(k) { $0.login_home = nil } }
        }
        publish()
    }

    /// Each scan: the sessions that wait to change login and are free now (on two looks 3 s apart,
    /// 15 s for the one in front) close and resume with the new login.
    private func moveLoginsWhenFree() {
        for (k, to) in loginMoves {
            guard let e = reg.sessions[k], SBLogins.norm(e.login_dir) != to else {
                loginMoves[k] = nil; loginMoveFreeSince[k] = nil; loginMoveBack.remove(k); continue
            }
            if switching.contains(k) || moving.contains(k) || e.move_to != nil { continue }
            let back = loginMoveBack.contains(k)
            let why = back ? "back: \(SBLogins.short(to)) has room again" : "Move all to"
            if !e.isOpen {
                // Closed meanwhile: nothing runs, so it changes now.
                if now - (e.opening_at ?? 0) >= 25, runningElsewhere(k) == nil {
                    update(k) { $0.login_dir = to; if back { $0.login_home = nil } }
                    loginMoves[k] = nil; loginMoveFreeSince[k] = nil; loginMoveBack.remove(k)
                    loginLog("“\(e.name ?? k)” \(SBLogins.short(e.login_dir)) → \(SBLogins.short(to)) (\(why)): it resumes there")
                }
                continue
            }
            let front = e.surface_id != nil && e.surface_id == SessionsStore.shared.focusedSurfaceID
            guard moveBlocker(k, asked: true) == nil else { loginMoveFreeSince[k] = nil; continue }
            guard let since = loginMoveFreeSince[k] else { loginMoveFreeSince[k] = now; continue }
            guard now - since >= (front ? 15 : 3) else { continue }
            loginMoves[k] = nil; loginMoveFreeSince[k] = nil; loginMoveBack.remove(k)
            let name = e.name ?? "This session", from = SBLogins.short(e.login_dir)
            Task { @MainActor in
                let (ok, message) = await self.switchLogin(k, to, focus: front)
                self.loginLog("“\(name)” \(from) → \(SBLogins.short(to)) (\(why))\(ok ? "" : ": " + message)")
                // Back home or not: it does not try again by itself (one failure, one message).
                if back { self.update(k) { $0.login_home = nil } }
                if !ok { SessionsStore.shared.showFailure("“\(name)” did not move to \(SBLogins.short(to)): \(message)") }
                self.publish()
            }
        }
    }

    // MARK: Plan limits: sessions leave a login that is almost out

    /// Weekly or 5-hour use (%) at which a login is almost out.
    static let loginFullAt = 98
    private var limitFreeSince: [String: Double] = [:]
    private var limitNoRoomNoted = false

    func usePct(_ d: String, _ window: String) -> Int? {
        ((usage[d] as? [String: Any])?[window] as? [String: Any])?["p"] as? Int
    }

    private func weekResets(_ d: String) -> Date? { resetsAt(d, "wk") }

    /// How a login stands, for its line in a login menu: "42% left · resets Tue 4 PM · ↻ 1 free
    /// reset". Nil when nothing is known about it (not signed in yet).
    func loginStanding(_ d: String) -> String? {
        if signedOutSince(d) != nil { return "signed out" }
        var parts: [String] = []
        if let p = usePct(d, "wk") { parts.append("\(max(0, 100 - p))% of the week left") }
        if let r = resetsAt(d, "wk"), r.timeIntervalSinceNow > 0 {
            let f = DateFormatter()
            f.dateFormat = r.timeIntervalSinceNow < 6 * 86400 ? "EEE h a" : "MMM d, h a"
            parts.append("resets \(f.string(from: r))")
        }
        let free = (((usage[d] as? [String: Any])?["rs"] as? [[Any]]) ?? []).filter { ($0.count > 3 ? $0[3] as? String : "week") == "week" }.count
        if free > 0 { parts.append("↻ \(free) free reset\(free == 1 ? "" : "s")") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// When a login's week ("wk") or 5 hours ("h5") resets, from the last usage read.
    func resetsAt(_ d: String, _ window: String) -> Date? {
        guard let r = ((usage[d] as? [String: Any])?[window] as? [String: Any])?["r"] as? String else { return nil }
        return Self.isoDate(r)
    }

    /// A time from the usage API ("2026-12-02T18:00:00.123+00:00").
    static func isoDate(_ s: String) -> Date? {
        ISO8601DateFormatter().date(from: s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression))
    }

    /// The logins at 98% or more of their week or of their 5 hours.
    var fullLogins: [String] {
        SBLogins.dirs.filter { (usePct($0, "wk") ?? 0) >= Self.loginFullAt || (usePct($0, "h5") ?? 0) >= Self.loginFullAt }
    }

    /// Where sessions go from a login that is almost out or signed out: of the logins with room
    /// (under 95% of the week, under 90% of the 5 hours, signed in), the one whose week resets
    /// first. What it has left is lost at that reset, so it is used first.
    var loginWithRoom: String? {
        SBLogins.dirs
            .filter { hasRoom($0, remote: false) }
            .min { a, b in (weekResets(a) ?? .distantFuture, usePct(a, "wk") ?? 100) < (weekResets(b) ?? .distantFuture, usePct(b, "wk") ?? 100) }
    }

    /// A login has room: under 95% of its week and under 90% of its 5 hours, and signed in (a
    /// session on another machine uses that machine's sign-in, so only the plan use counts for it).
    /// Usage not known: not signed in, no room.
    func hasRoom(_ d: String, remote: Bool) -> Bool {
        guard let wk = usePct(d, "wk") else { return false }
        return wk < 95 && (usePct(d, "h5") ?? 0) < 90 && (remote || signedOutSince(d) == nil)
    }

    /// The login a session goes back to, after it moved to `to` by itself: nil when that is it.
    static func loginHome(after home: String, to: String) -> String? { home == SBLogins.norm(to) ? nil : home }

    /// The logins whose sessions leave: almost out, or signed out.
    var leavingLogins: [String] { SBLogins.dirs.filter { leaves($0, remote: false) } }

    /// Sessions of this login leave it. A session on another machine uses that machine's sign-in,
    /// so only the plan limit counts for it.
    func leaves(_ d: String, remote: Bool) -> Bool {
        (fullLogins.contains(d) && !held(d)) || (!remote && signedOutSince(d) != nil)
    }

    /// Logins you asked to keep their sessions (login-hold.json, {"~/.claude-ccm": until, epoch
    /// seconds}): until then a session that runs out there waits for the reset and does not move
    /// to another login. Once the login has room again, a session its limit stopped gets "continue".
    private var holdRead: (at: Double, until: [String: Double]) = (0, [:])
    func held(_ d: String) -> Bool {
        if now - holdRead.at >= 30 {
            let raw = (try? Data(contentsOf: URL(fileURLWithPath: SBPaths.data + "/login-hold.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            var until: [String: Double] = [:]
            for (k, v) in raw { if let t = (v as? NSNumber)?.doubleValue { until[SBLogins.norm(k)] = t } }
            holdRead = (now, until)
        }
        return (holdRead.until[d] ?? 0) > now
    }

    /// When each session on a held login got "continue" after its reset: once, not again for 10 minutes.
    private var continuedAt: [String: Double] = [:]
    private func continueAfterReset() {
        for (k, e) in reg.sessions where e.isOpen && e.agent == "claude" && e.backend != "claude-app" && held(SBLogins.norm(e.login_dir)) {
            guard now - (continuedAt[k] ?? 0) >= 600, hasRoom(SBLogins.norm(e.login_dir), remote: e.machine != nil),
                  let sf = e.surface_id, let screen = SessionsAPI.activeText(sf), SBScreen.hitLimit(screen) else { continue }
            continuedAt[k] = now
            let ok = SessionsAPI.sendInput(sf, text: "continue", enter: true)
            SessionSwitchLog.line("“\(e.name ?? k)” \(SBLogins.short(e.login_dir)) reset: continue\(ok ? "" : " (could not type it)")")
        }
    }

    /// Why sessions leave a login, for the switch log.
    private func leaveReason(_ d: String) -> String {
        "\(SBLogins.short(d)) \(signedOutSince(d) != nil ? "signed out" : "almost out")"
    }

    /// Each scan: every running Claude session on a login that is almost out or signed out
    /// switches to the login with room once its turn is over (not working, no permission
    /// question, nothing typed in its prompt; the session in front after 15 s of that, the others
    /// after 3 s). One that its limit or the sign-in error stopped mid-turn gets "continue".
    /// Sessions that do not run switch when they open.
    private func switchOffFullLogins() {
        let leaving = Set(leavingLogins)
        guard !leaving.isEmpty else { limitFreeSince = [:]; limitNoRoomNoted = false; return }
        guard let to = loginWithRoom else {
            if !limitNoRoomNoted { limitNoRoomNoted = true; SessionSwitchLog.line("logins almost out or signed out (\(leaving.map { leaveReason($0) }.sorted().joined(separator: ", "))), and no login has room") }
            return
        }
        limitNoRoomNoted = false
        for (k, e) in reg.sessions where e.isOpen && e.agent == "claude" && e.backend != "claude-app" && e.session_id != nil
            && leaves(SBLogins.norm(e.login_dir), remote: e.machine != nil) && e.move_to == nil && !switching.contains(k) && !moving.contains(k)
            && !(e.surface_id.map { signInSurfaces[$0] != nil } ?? false)
            && !(loginMoves[k].map { hasRoom($0, remote: e.machine != nil) } ?? false) {   // it waits to go to a login with room
            let front = e.surface_id != nil && e.surface_id == SessionsStore.shared.focusedSurfaceID
            guard moveBlocker(k, asked: true) == nil else { limitFreeSince[k] = nil; continue }
            guard let since = limitFreeSince[k] else { limitFreeSince[k] = now; continue }
            guard now - since >= (front ? 15 : 3) else { continue }
            limitFreeSince[k] = nil
            let screen = e.surface_id.flatMap { SessionsAPI.surface(id: $0) }.flatMap { SessionsAPI.activeText(of: $0) }
            let stopped = screen.map { SBScreen.hitLimit($0) || SBScreen.loginFailed($0) } ?? false
            let name = e.name ?? "This session", from = SBLogins.short(e.login_dir), why = leaveReason(SBLogins.norm(e.login_dir))
            let fromDir = SBLogins.norm(e.login_dir)
            Task { @MainActor in
                let (ok, message) = await self.switchLogin(k, to, focus: front, typeAfter: stopped ? "continue" : nil)
                SessionSwitchLog.line("“\(name)” \(from) → \(SBLogins.short(to)) (\(why))\(ok ? "" : ": " + message)")
                // It goes back to the login it left once that login has room again (moveBackWhenRoom).
                if ok { self.update(k) { $0.login_home = Self.loginHome(after: $0.login_home ?? fromDir, to: to) } }
                self.publish()
            }
        }
    }

    // MARK: Sign-ins: a login whose sign-in ends or stopped working

    /// When each login's sign-in ends (the keychain's refreshTokenExpiresAt, epoch seconds).
    private(set) var signInEnds: [String: Double] = [:]
    /// Since when a login is signed out: a session showed Claude's sign-in error, or the usage
    /// API refused a token that is not out of date.
    private var signedOutAt: [String: Double] = [:]
    /// Per session: the last lines of the sign-in error on its screen that counted already, or
    /// that were there before the login worked again. The same error counts once.
    private var loginErrorSeen: [String: String] = [:]

    /// Since when a login is signed out, or nil when it works. A sign-in whose end has passed is
    /// signed out from that time.
    func signedOutSince(_ d: String) -> Double? {
        if let t = signedOutAt[d] { return t }
        if let end = signInEnds[d], end <= now { return end }
        return nil
    }

    /// The logins whose sign-in stopped working.
    var signedOutLogins: [String] { SBLogins.dirs.filter { signedOutSince($0) != nil } }

    /// The usage of each login for the pages, with when its sign-in ends ("se") and since when
    /// it is signed out ("out"), both epoch seconds.
    private var usageWithSignIns: [String: Any] {
        var out = usage
        for d in SBLogins.dirs {
            var u = (usage[d] as? [String: Any]) ?? [:]
            u["se"] = signInEnds[d].map { Int($0) } ?? NSNull()
            u["out"] = signedOutSince(d).map { Int($0) } ?? NSNull()
            out[d] = u
        }
        return out
    }

    /// The first 20 s a terminal shows a session: a resumed conversation shows its old messages,
    /// and an old sign-in error among them does not count.
    private var loginErrorQuiet: [String: Double] = [:]

    /// Each scan, for an open Claude session on this Mac: its screen shows Claude's sign-in error.
    /// `new`: this terminal shows the session for the first time.
    private func noteLoginError(_ k: String, _ e: SBEntry, _ screen: String, failed: Bool, new: Bool) {
        if new { loginErrorQuiet[k] = now + 20 }
        guard failed else { loginErrorSeen[k] = nil; return }
        let tail = SBScreen.lastLines(screen).joined(separator: "\n")
        guard loginErrorSeen[k] != tail else { return }
        loginErrorSeen[k] = tail
        if now < (loginErrorQuiet[k] ?? 0) { return }
        markSignedOut(SBLogins.norm(e.login_dir), because: "“\(e.name ?? k)” shows the sign-in error")
    }

    private func markSignedOut(_ d: String, because why: String) {
        guard signedOutAt[d] == nil else { return }
        signedOutAt[d] = now
        SessionSwitchLog.did("\(SBLogins.short(d)) signed out: \(why)")
    }

    /// The login works again. The sign-in errors on its sessions' screens are old now: they do
    /// not count again (a new error does).
    private func markSignedIn(_ d: String, because why: String) {
        for (k, e) in reg.sessions where e.isOpen && e.agent == "claude" && e.machine == nil && SBLogins.norm(e.login_dir) == d {
            guard let sf = e.surface_id else { continue }
            let screen = screenOf(sf)
            if SBScreen.loginFailed(screen) { loginErrorSeen[k] = SBScreen.lastLines(screen).joined(separator: "\n") }
        }
        guard signedOutAt.removeValue(forKey: d) != nil else { return }
        SessionSwitchLog.did("\(SBLogins.short(d)) signed in again: \(why)")
    }

    /// Every 3 minutes, from the usage reads: when each sign-in ends, and which logins stopped
    /// working. A new sign-in in the keychain or an answer from the usage API means it works.
    func updateSignIns(_ reads: [String: SBBackground.UsageRead]) {
        for (d, r) in reads {
            if let end = r.signInEnds {
                if let old = signInEnds[d], old != end { markSignedIn(d, because: "a new sign-in") }
                signInEnds[d] = end
            }
            if r.usage != nil { markSignedIn(d, because: "the usage API answers") }
            else if r.refused { markSignedOut(d, because: "the usage API refused its token") }
        }
    }

    /// For checks (/sb/limits): when a login's sign-in ends ("se", epoch seconds, or null), and
    /// whether it is signed out ("out"), until the next usage read (3 minutes).
    func setSignInForCheck(_ x: [String: Any]) {
        for (d, v) in x {
            guard SBLogins.dirs.contains(d), let v = v as? [String: Any] else { continue }
            if v.keys.contains("se") { signInEnds[d] = (v["se"] as? NSNumber)?.doubleValue }
            if let out = v["out"] as? Bool {
                if out { markSignedOut(d, because: "a check") } else { markSignedIn(d, because: "a check") }
            }
        }
        usageAt = now
        publish()
    }

    /// The terminals that Sign in again opened (terminal id → when). They stay on their login.
    private var signInSurfaces: [String: Double] = [:]
    /// Until then the usage reads come every minute, not every 3 minutes: a new sign-in shows soon.
    private(set) var signInWatchUntil: Double = 0

    /// Sign in again: a new Claude session of the login, in front, whose first message is /login.
    /// You finish the sign-in in the browser. The next usage read sees the new sign-in.
    func signInAgain(_ d: String) -> (Bool, String) {
        guard SBLogins.dirs.contains(d) else { return (false, "Unknown login \(d).") }
        SessionSwitchLog.did("Sign in again: \(SBLogins.short(d))")
        let r = newClaude(d, focus: true, prompt: "/login")
        guard r.ok else { return (false, r.message) }
        signInSurfaces = signInSurfaces.filter { now - $0.value < 1800 }
        if let sf = r.surface { signInSurfaces[sf] = now }
        signInWatchUntil = now + 600
        return (true, "Finish the sign-in to \(SBLogins.short(d)) in the browser.")
    }

    /// Each scan: the sessions that wait to move and are free now (on two looks 3 s apart) move.
    private func moveWhenFree() {
        draftMemo = draftMemo.filter { sf in reg.sessions.values.contains { $0.isOpen && $0.surface_id == sf.key && $0.move_to != nil } }
        for (k, e) in reg.sessions where e.move_to != nil && !moving.contains(k) && !switching.contains(k) {
            if !e.isOpen {
                // Closed meanwhile (and not just now by its own move): nothing runs, so it moves now.
                moveFreeSince[k] = nil
                if now - (e.opening_at ?? 0) >= 25, runningElsewhere(k) == nil {
                    if e.move_to?.hasPrefix("@") == true {
                        moving.insert(k)   // performMove takes it from here
                        Task { @MainActor in
                            self.moving.remove(k)
                            let (ok, message) = await self.performMove(k)
                            if !ok { SessionsStore.shared.showFailure(message) }
                            self.publish()
                        }
                        continue
                    }
                    let r = relocate(k)
                    if !r.ok { update(k) { $0.move_to = nil }; SessionSwitchLog.did("“\(e.name ?? k)” did not move: \(r.message)") }
                }
                continue
            }
            if now < (moveHoldUntil[k] ?? 0) { continue }
            guard moveBlocker(k, asked: false) == nil else { moveFreeSince[k] = nil; continue }
            guard let since = moveFreeSince[k] else { moveFreeSince[k] = now; continue }
            guard now - since >= 3 else { continue }
            moveFreeSince[k] = nil
            Task { @MainActor in
                let (ok, message) = await self.performMove(k)
                if !ok { SessionsStore.shared.showFailure(message) }
                self.publish()
            }
        }
    }

    /// Close Claude, move the conversation, resume it in the new folder in the same session
    /// (as Switch login does). The session in front stays in front.
    /// `reopen`: a closed session runs again after it moved (Reopen in), with `focus`.
    private func performMove(_ k: String, reopen: Bool = false, focus: Bool = true) async -> (Bool, String) {
        guard let e = reg.sessions[k], let target = e.move_to else { return (false, "Unknown session.") }
        let name = e.name ?? "This session"
        moving.insert(k)
        switching.insert(k)
        defer { moving.remove(k); switching.remove(k) }
        writeSlotOwners()
        let toName = target.hasPrefix("@") ? (target == "@" ? "this Mac" : String(target.dropFirst())) : SBPaths.tilde(target)
        // In the shared checkout (~/Simplero on master) its changes are mixed with other sessions'
        // changes, and only its Claude knows which are its own: it puts them in a slot first
        // (on another machine: in a work tree of its own).
        let srcMachine = SBMachines.named(e.machine)
        // (Antigravity does not say where it works, so it moves without this step: see carryAgy.)
        if e.agent == "claude", (target.hasPrefix("@") || target == "#slot"), e.isOpen, e.machine == nil || srcMachine != nil {
            var folder = workFolder(e).map(SBPaths.expand) ?? ""
            let shared: Bool
            if let m = srcMachine, let sid = e.session_id {
                // Where its Claude works now, from its conversation there (the synced copy may lag).
                let home = await SBMachines.prepare(m).home ?? "/nonexistent"
                if let t = await SBMachines.transcript(m, sid: sid), let cwd = Self.lastCwd(t.data, under: home) { folder = cwd }
                else { folder = e.cwd ?? "~" }
                shared = await SBMachines.worktrees(m, folders: [folder])[folder]?.shared ?? false
            } else {
                let f = folder
                shared = await Task.detached(priority: .userInitiated) { SBWorktree.local(f, commands: "")?.shared ?? false }.value
            }
            if shared {
                if target.hasPrefix("@"), e.move_stage == "slotting" {
                    update(k) { $0.move_to = nil; $0.move_stage = nil }
                    return (false, "“\(name)” did not put its work in \(srcMachine == nil ? "a slot" : "a work tree of its own"), so it did not move to \(toName). Its last answer says why.")
                }
                guard let sf = e.surface_id else { return (false, "“\(name)” has no terminal.") }
                typeWhenReady(sf, srcMachine == nil ? Self.slotMessage : Self.worktreeMessage(folder: folder), since: now, seenAt: nil, quiet: true)
                moveHoldUntil[k] = now + 20
                moveFreeSince[k] = nil
                if target == "#slot" {
                    update(k) { $0.move_to = nil }
                    return (true, "“\(name)” puts its work in a slot now.")
                }
                update(k) { $0.move_stage = "slotting" }
                return (true, "“\(name)” puts its work in \(srcMachine == nil ? "a slot" : "a work tree of its own") first. When it is done, it moves to \(toName).")
            }
            if target == "#slot" {
                update(k) { $0.move_to = nil }
                return (true, "“\(name)” works in \(srcMachine == nil ? SBPaths.tilde(folder) : folder) already, not in the shared checkout.")
            }
            if e.move_stage != nil { update(k) { $0.move_stage = nil } }
        }
        let front = e.isOpen && e.surface_id != nil && e.surface_id == SessionsStore.shared.focusedSurfaceID
        let mate = e.isOpen ? sessionTabMate(e) : nil
        if e.isOpen {
            let (ok, msg) = close(k, park: false, whole: false)
            if !ok { update(k) { $0.move_to = nil }; return (false, msg) }
            // The old Claude must be gone before its conversation file moves.
            if let pid = e.pid {
                for _ in 0..<30 where SBProcesses.isAlive(pid) { try? await Task.sleep(nanoseconds: 150_000_000) }
                if SBProcesses.isAlive(pid) {
                    update(k) { $0.move_to = nil }
                    return (false, "The old Claude of “\(name)” did not stop, so it did not move. Reopen it from the sidebar.")
                }
            }
        }
        let toMachine = target.hasPrefix("@")
        var tell: String?
        var r: (ok: Bool, message: String)
        if toMachine {
            let to = SBMachines.named(String(target.dropFirst()))
            let c = e.agent == "agy" ? await carryAgy(k, to: to) : await carry(k, to: to)
            r = (c.ok, c.message)
            tell = c.tell
        } else {
            r = relocate(k)
        }
        if !r.ok { update(k) { $0.move_to = nil } }
        guard e.isOpen || (reopen && r.ok) else {
            guard toMachine && r.ok else { return r }
            return (true, (r.message == "Moved." ? "“\(name)” moved to \(toName)." : r.message) + " It resumes there when you reopen it.")
        }
        // Moved or not: it runs again (in the old folder when the move failed).
        update(k) { x in
            x.open = false
            x.closing = nil
            x.opening_at = nil
        }
        switchOpening = true
        let o = openEntry(k, focus: e.isOpen ? front : focus, tabOf: mate)
        switchOpening = false
        if !o.ok { return (false, o.message) }
        if !r.ok { return r }
        // On the other machine: tell Claude (or agy, which takes longer to load) where its work is now.
        if let tell, let sf = o.surface {
            if e.agent == "agy" { typeWhenReady(sf, tell, since: now, seenAt: nil, quiet: true, agent: "agy", timeout: 120) }
            else { typeWhenReady(sf, tell, since: now, seenAt: nil, quiet: true) }
        }
        SessionSwitchLog.did("“\(name)” moved to \(toName)")
        return (true, r.message == "Moved." ? "“\(name)” moved to \(toName)." : r.message)
    }

    /// Reopen in: a closed session runs again where you pick, in one step (Calvin, 2026-12-15: "reopen
    /// on a different computer of my choice, using a different harness of my choice, using a different
    /// subscription of my choice ... So I don't have to start it in the wrong one first and then switch it").
    /// `machine`: "" for this Mac. 1. Another machine: it moves there with its work tree (Claude and
    /// Antigravity, as Move to machine). 2. Another agent: a new session of that agent continues its
    /// work there (Continue in, with `login` for Claude). 3. Else another Claude login: it resumes on
    /// that login (Switch login). 4. Else it reopens as it was.
    func reopenIn(_ k: String, machine: String, agent: String, login: String?, focus: Bool) async -> (Bool, String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        let name = e.name ?? "This session"
        guard !e.isOpen else { return (false, "“\(name)” runs already. Right-click it for Move to machine, Continue in or Switch login.") }
        guard e.agent != "shell", e.pinned == nil else { return (false, "“\(name)” is a shell or a pin: click it to start it.") }
        let from = e.agent ?? "claude"
        let to = agent.isEmpty ? from : agent
        let here = e.machine ?? ""
        if !machine.isEmpty, SBMachines.named(machine) == nil { return (false, "Switchboard does not know the machine \(machine).") }
        if let d = login, !d.isEmpty, !SBLogins.dirs.contains(d) { return (false, "Unknown login \(d).") }
        // It runs again: out of the Archive. (Another agent: the old one goes to the Archive anyway.)
        if e.archived == true && to == from { _ = unarchive(k) }
        // 1. Another machine.
        if machine != here {
            guard from == "claude" || from == "agy" else {
                return (false, "Only Claude and Antigravity sessions move to another machine. Reopen “\(name)” in Claude here first.")
            }
            // Its agent stays: it runs there at once. Another agent: that one continues there (step 2).
            let reopenNow = to == from
            if reopenNow, from == "claude", let d = login, !d.isEmpty, d != e.login_dir {
                // You chose its login: it no longer goes back by itself after a reset.
                youChoseLogin(k)
                update(k) { $0.login_dir = d }
            }
            let r = await moveSession(k, to: "@" + machine, reopen: reopenNow, focus: focus)
            guard r.0 else { return r }
            if reopenNow { return r }
        }
        // 2. Another agent: a new session continues the work.
        if to != from {
            let r = await SBContinue.run(k, to: to, login: to == "claude" ? login : nil, focus: focus)
            return (r.ok, r.message)
        }
        // 3. Another Claude login.
        if from == "claude", let d = login, !d.isEmpty, d != e.login_dir {
            youChoseLogin(k)
            return await switchLogin(k, d, focus: focus)
        }
        // 4. As it was.
        let o = openEntry(k, focus: focus)
        return (o.ok, o.message)
    }

    /// What Switchboard types into a session that works in the shared checkout, to put its work
    /// in a slot (one line: Enter sends it).
    static let slotMessage = "Move your work to your own slot (from Switchboard): run simplero-slot to get a slot; "
        + "put there only the changes this session made in ~/Simplero, never other sessions' files or hunks; "
        + "take exactly those changes out of ~/Simplero; from now on work only in the slot (EnterWorktree). "
        + "Do not commit or push. Do not ask me anything; when you are done, say in one line which slot and branch, then stop."

    /// The same for a session on another machine, which has no simplero-slot: a work tree of
    /// its own from origin's default branch.
    static func worktreeMessage(folder: String) -> String {
        "Move your work to a work tree of your own (from Switchboard): make a new branch with a short name for this work "
            + "and a work tree for it from origin's default branch (git fetch origin; git worktree add -b NAME ~/wt/NAME origin/master, or origin's default branch if that is not master); "
            + "put there only the changes this session made in \(folder), never other sessions' files or hunks (none, if it changed nothing); "
            + "take exactly those changes out of \(folder); from now on work only in the work tree (EnterWorktree, or cd there). "
            + "Do not commit or push. Do not ask me anything; when you are done, say in one line which work tree and branch, then stop."
    }

    /// The folder a session works in: the slot its Claude claimed, else where its conversation
    /// last worked, else its folder.
    private func workFolder(_ e: SBEntry) -> String? {
        if e.machine == nil, let pid = e.pid, let slot = SBWorktree.slotsByOwner()[pid] { return slot }
        return details[e.key]?.cwd ?? e.cwd
    }

    /// Move a closed session (its Claude has ended) to another machine, or from one back to
    /// this Mac (`dest` nil): its work tree (branch, commits no remote has, uncommitted changes
    /// and new files) goes to a new work tree there (~/wt/<branch>, of the same repository), its
    /// conversation goes to that folder's project folder there, and it becomes a session of that
    /// machine. The work tree where it was stays as it was. `tell`: what to type to Claude once
    /// it runs there.
    private func carry(_ k: String, to dest: SBMachines.Machine?) async -> (ok: Bool, message: String, tell: String?) {
        guard let e = reg.sessions[k], let sid = e.session_id else { return (false, "Unknown session.", nil) }
        let name = e.name ?? "This session"
        let src = SBMachines.named(e.machine)
        if let m = e.machine, src == nil { return (false, "Switchboard does not know the machine \(m).", nil) }
        let srcName = src?.name ?? "the Mac", destName = dest?.name ?? "the Mac"
        var srcHome = SBPaths.home, destHome = SBPaths.home
        for (m, isSrc) in [(src, true), (dest, false)] {
            guard let m else { continue }
            let st = await SBMachines.prepare(m)
            guard st.ok, let home = st.home else { return (false, st.message, nil) }
            if isSrc { srcHome = home } else { destHome = home }
        }
        // Its conversation. On a machine its Claude must be gone first (the file must not grow
        // after the copy), and the file says where Claude worked last.
        let convo: Data, convoPath: String
        if let src {
            await SBMachines.stop(src, sid: sid)
            guard let t = await SBMachines.transcript(src, sid: sid) else {
                return (false, "“\(name)” did not move: Switchboard did not find its conversation file on \(src.name).", nil)
            }
            (convoPath, convo) = t
        } else {
            guard let p = SBBackground.transcriptPath(sid), let d = FileManager.default.contents(atPath: p) else {
                return (false, "“\(name)” did not move: Switchboard did not find its conversation file.", nil)
            }
            (convoPath, convo) = (p, d)
        }
        let folder: String
        if src != nil {
            guard let f = Self.lastCwd(convo, under: srcHome) ?? e.cwd else { return (false, "Switchboard does not know the folder of “\(name)”.", nil) }
            folder = f
        } else {
            guard let f = workFolder(e).map(SBPaths.expand) else { return (false, "Switchboard does not know the folder of “\(name)”.", nil) }
            folder = f
        }
        // 1 and 2: its work tree, packed where it is and made again where it goes.
        let t = await carryTree(name: name, sid: sid, folder: folder, src: src, dest: dest, srcHome: srcHome)
        guard t.ok else { return (false, t.message, nil) }
        let (top, branch, wt, newBranch) = (t.top, t.branch, t.wt, t.newBranch)
        func fromHome(_ p: String, _ home: String) -> String { Self.fromHome(p, home) }
        // 3. Its conversation, in the project folder of the new work tree there.
        let project = String(wt.unicodeScalars.map { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) ? Character($0) : "-" })
        if let dest {
            guard await SBMachines.put(dest, convo, to: "\(dest.projects ?? ".claude/projects")/\(project)/\(sid).jsonl") else {
                return (false, "“\(name)” did not move: Switchboard could not copy its conversation to \(dest.name).", nil)
            }
        } else {
            guard let root = SBBackground.projectRoots.first else { return (false, "“\(name)” did not move: Switchboard has no projects folder here.", nil) }
            let dir = root + "/" + Self.claudeProjectName(wt)
            let file = dir + "/" + sid + ".jsonl"
            do {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                try convo.write(to: URL(fileURLWithPath: file))
            } catch {
                return (false, "“\(name)” did not move: Switchboard could not write its conversation here (\(error.localizedDescription)).", nil)
            }
            // Other copies here (the synced copy from the machine) go, so Claude resumes this one.
            for r in SBBackground.projectRoots {
                for d in (try? FileManager.default.contentsOfDirectory(atPath: r)) ?? [] where r + "/" + d != dir {
                    try? FileManager.default.removeItem(atPath: r + "/" + d + "/" + sid + ".jsonl")
                }
            }
        }
        // The copy where it was goes (the synced folder brings the new one back), so the
        // conversation never continues in two places.
        if let src {
            _ = await SBMachines.run(src, "rm -f " + SBMachines.shq(convoPath))
        } else {
            try? FileManager.default.removeItem(atPath: convoPath)
        }
        let wtTilde = fromHome(wt, destHome)
        update(k) { x in
            x.machine = dest?.name
            x.cwd = wtTilde
            x.branch = newBranch
            x.move_to = nil
            x.move_stage = nil
        }
        details[k] = nil
        moveFreeSince[k] = nil
        let renamed = newBranch == branch ? "" : " (the branch \(branch) was there already, so it is \(newBranch) here)"
        let tell = "Switchboard moved this session from \(srcName) to \(destName). Your work is now in \(wtTilde) on \(destName): "
            + "branch \(newBranch)\(renamed), with the same commits and the same uncommitted changes and new files. "
            + "Work only there from now on. The old copy on \(srcName) (\(fromHome(top, srcHome))) stays as it was; do not use it. "
            + (srcHome == destHome ? "" : "Paths under \(srcHome) on \(srcName) are under \(destHome) here. ")
            + "Say in one line that you are ready, then wait for me."
        return (true, "Moved.", tell)
    }

    /// Steps 1 and 2 of a move to another machine (or back to this Mac: `dest` nil), for Claude
    /// and Antigravity: its work tree in `folder` where it is (`src` nil: this Mac), with its branch,
    /// its commits that no remote has, its uncommitted changes and new files, made again in a new
    /// work tree ~/wt/<branch> of the same repository where it goes. The work tree where it was
    /// stays as it was. `message`: why not, when it did not work.
    private func carryTree(name: String, sid: String, folder: String, src: SBMachines.Machine?, dest: SBMachines.Machine?,
                           srcHome: String) async -> (ok: Bool, message: String, top: String, branch: String, wt: String, newBranch: String) {
        func fail(_ m: String) -> (ok: Bool, message: String, top: String, branch: String, wt: String, newBranch: String) { (false, m, "", "", "", "") }
        // 1. Where it is: pack the work (into `out` here).
        let out = SBPaths.data + "/moving/" + sid
        try? FileManager.default.removeItem(atPath: out)
        defer { try? FileManager.default.removeItem(atPath: out) }
        var kv: [String: String]
        if let src {
            let there = ".cache/switchboard/outgoing-" + sid
            let r = await SBMachines.helperRun(src, ["pack", folder, "~/" + there], timeout: 300)
            kv = Self.keyValues(r.out)
            if kv["ERR"] == nil, kv["top"] != nil {
                try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
                for (f, flag) in [("commits.bundle", "bundle"), ("changes.patch", "patch"), ("new.tgz", "new")] where kv[flag] == "1" {
                    guard let d = await SBMachines.fetch(src, there + "/" + f) else { kv["ERR"] = "Switchboard could not copy its work from \(src.name)."; break }
                    FileManager.default.createFile(atPath: out + "/" + f, contents: d)
                }
            } else if kv["ERR"] == nil {
                kv["ERR"] = "\(src.name) did not answer (\(r.out.suffix(200)))."
            }
            _ = await SBMachines.run(src, "rm -rf " + SBMachines.shq(there))
        } else {
            kv = Self.keyValues(await Self.bash(SBMachines.movePrep, [folder, out]))
        }
        if let err = kv["ERR"] { return fail("“\(name)” did not move: \(err)") }
        guard let top = kv["top"], let branch = kv["branch"], let head = kv["head"], let url = kv["url"], let main = kv["main"] else {
            return fail("“\(name)” did not move: Switchboard could not read its work tree.")
        }
        // The main checkout, as a path from the home folder (the same one on every machine).
        func fromHome(_ p: String, _ home: String) -> String { Self.fromHome(p, home) }
        let mainThere = fromHome(main, srcHome)
        // 2. Where it goes: the files, then the new work tree.
        var got: [String: String]
        if let dest {
            let incoming = ".cache/switchboard/incoming-" + sid
            for f in ["commits.bundle", "changes.patch", "new.tgz"] {
                guard let data = FileManager.default.contents(atPath: out + "/" + f) else { continue }
                guard await SBMachines.put(dest, data, to: incoming + "/" + f) else { return fail("“\(name)” did not move: Switchboard could not copy its work to \(dest.name).") }
            }
            let r = await SBMachines.helperRun(dest, ["receive", mainThere, branch, head, url, "~/" + incoming], timeout: 300)
            got = Self.keyValues(r.out)
            if got["ERR"] == nil, got["WT"] == nil { got["ERR"] = "\(dest.name) did not answer (\(r.out.suffix(200)))." }
        } else {
            // receive removes the folder it reads: a copy of `out`.
            let incoming = out + "-in"
            try? FileManager.default.removeItem(atPath: incoming)
            try? FileManager.default.copyItem(atPath: out, toPath: incoming)
            try? FileManager.default.createDirectory(atPath: incoming, withIntermediateDirectories: true)
            got = Self.keyValues(await Self.bash(SBMachines.moveReceive, [mainThere, branch, head, url, incoming]))
            try? FileManager.default.removeItem(atPath: incoming)
            if got["ERR"] == nil, got["WT"] == nil { got["ERR"] = "Switchboard could not make its work tree here." }
        }
        if let err = got["ERR"] { return fail("“\(name)” did not move: \(err)") }
        guard let wt = got["WT"], let newBranch = got["BRANCH"] else { return fail("“\(name)” did not move.") }
        return (true, "", top, branch, wt, newBranch)
    }

    // MARK: Moving an Antigravity session

    /// A step of SBMachines.agyMove where the conversation is: on a machine (its helper), or on
    /// this Mac (`m` nil). `args`: the step, the conversation id, the folder for the files, then
    /// (unpack) its old=new folders.
    private func agyRun(_ m: SBMachines.Machine?, _ args: [String], timeout: Double = 120) async -> [String: String] {
        if let m { return Self.keyValues(await SBMachines.helperRun(m, ["agy"] + args, timeout: timeout).out) }
        let bin = ProcessInfo.processInfo.environment["SWITCHBOARD_AGENT_BIN"].flatMap { $0.isEmpty ? nil : $0 + "/" } ?? ""
        let a = args + ["", "", ""]
        return Self.keyValues(await Self.bash(SBMachines.agyMove, [a[0], SBBackground.agentHome + "/.gemini/antigravity-cli", a[1], SBPaths.expand(a[2]), bin]
            + args.dropFirst(3)))
    }

    /// Where an Antigravity session works (`src` nil: this Mac), and whether that is a work tree
    /// of its own that moves with it (as for Claude). Not in one (the shared checkout on its
    /// default branch, or a folder outside git): only the conversation moves, to the same folder
    /// there. `dirty`: the uncommitted files of the shared checkout (they stay where they are).
    /// `error`: the machine did not answer.
    private func agyPlan(_ e: SBEntry, src: SBMachines.Machine?) async -> (folder: String?, tree: Bool, dirty: Int, error: String?) {
        if let src {
            guard let folder = details[e.key]?.cwd ?? e.cwd else { return (nil, false, 0, nil) }
            let r = await SBMachines.helperRun(src, ["gitinfo", folder], timeout: 30)
            guard r.status == 0 else { return (folder, false, 0, "\(src.name) did not answer (\(r.out.suffix(160))).") }
            guard let info = SBWorktree.parse(r.out) else { return (folder, false, 0, nil) }
            return (folder, !info.shared, info.shared ? info.dirty.count : 0, nil)
        }
        guard let folder = workFolder(e).map(SBPaths.expand) else { return (nil, false, 0, nil) }
        guard let info = await Task.detached(priority: .userInitiated, operation: { SBWorktree.local(folder, commands: "") }).value else {
            return (folder, false, 0, nil)
        }
        return (folder, !info.shared, info.shared ? info.dirty.count : 0, nil)
    }

    /// Before an Antigravity session moves to `dest` (nil: this Mac), with nothing stopped yet:
    /// why it cannot move, or nil. agy must be there and signed in, and when only its
    /// conversation moves, the folder it works in must be there too.
    private func agyMoveCheck(_ k: String, to dest: SBMachines.Machine?) async -> String? {
        guard let e = reg.sessions[k] else { return "Unknown session." }
        let name = e.name ?? "This session"
        let src = SBMachines.named(e.machine)
        let destName = dest?.name ?? "this Mac", srcName = src?.name ?? "this Mac"
        var srcHome = SBPaths.home
        for (m, isSrc) in [(src, true), (dest, false)] {
            guard let m else { continue }
            let st = await SBMachines.prepare(m)
            guard st.ok, let home = st.home else { return st.message }
            if isSrc { srcHome = home }
        }
        let c = await agyRun(dest, ["check"])
        if c["OK"] != "1" {
            switch c["ERR"] {
            case "noagy": return "There is no agy on \(destName), so “\(name)” did not move. Install Antigravity on \(destName) first."
            case "signin": return "agy on \(destName) is not signed in, so “\(name)” did not move. Sign in to agy on \(destName) first (run agy in a terminal \(dest == nil ? "here" : "there")), then move it again."
            case "failed": return "agy on \(destName) did not answer (\(c["WHY"] ?? "no answer")), so “\(name)” did not move."
            default: return "\(destName) did not answer, so “\(name)” did not move."
            }
        }
        let plan = await agyPlan(e, src: src)
        if let err = plan.error { return "“\(name)” did not move: \(err)" }
        guard let folder = plan.folder else { return "Switchboard does not know the folder of “\(name)”." }
        if plan.tree { return nil }
        // Only its conversation moves: it works in the same folder there.
        let rel = Self.fromHome(folder, srcHome)
        let there: Bool
        if let dest {
            let test = rel == "~" ? "true" : rel.hasPrefix("~/") ? "test -d \"$HOME\"/" + SBMachines.shq(String(rel.dropFirst(2))) : "test -d " + SBMachines.shq(rel)
            there = await SBMachines.run(dest, test, timeout: 15).status == 0
        } else {
            var isDir: ObjCBool = false
            there = FileManager.default.fileExists(atPath: SBPaths.expand(rel), isDirectory: &isDir) && isDir.boolValue
        }
        return there ? nil : "There is no folder \(rel) on \(destName), so “\(name)” did not move. It works in \(rel) on \(srcName), not in a work tree of its own, so it needs that folder there."
    }

    /// Move a closed Antigravity session (agy has ended) to another machine, or back to this Mac
    /// (`dest` nil): its conversation's files go to agy's folder there (SBMachines.agyMove) and
    /// it resumes there with `agy --conversation <id>`. In a work tree of its own, that work tree
    /// goes too, as for Claude (carryTree). In the shared checkout, or a folder outside git, only
    /// the conversation goes and it works in the same folder there (~/Simplero): the uncommitted
    /// changes of the shared checkout are every session's, and agy does not say which are its
    /// own, so they stay. Where it was, its files go aside for 14 days, so it never runs in two places.
    private func carryAgy(_ k: String, to dest: SBMachines.Machine?) async -> (ok: Bool, message: String, tell: String?) {
        guard let e = reg.sessions[k], let sid = e.session_id else { return (false, "Unknown session.", nil) }
        let name = e.name ?? "This session"
        let src = SBMachines.named(e.machine)
        if let m = e.machine, src == nil { return (false, "Switchboard does not know the machine \(m).", nil) }
        let srcName = src?.name ?? "the Mac", destName = dest?.name ?? "the Mac"
        var srcHome = SBPaths.home, destHome = SBPaths.home
        for (m, isSrc) in [(src, true), (dest, false)] {
            guard let m else { continue }
            let st = await SBMachines.prepare(m)
            guard st.ok, let home = st.home else { return (false, st.message, nil) }
            if isSrc { srcHome = home } else { destHome = home }
        }
        let plan = await agyPlan(e, src: src)
        if let err = plan.error { return (false, "“\(name)” did not move: \(err)", nil) }
        guard let folder = plan.folder else { return (false, "Switchboard does not know the folder of “\(name)”.", nil) }
        // 1. Where it is: agy has ended (its lock is free), its conversation packed.
        if let src { await SBMachines.stop(src, sid: sid) }
        let fm = FileManager.default
        let outThere = src == nil ? SBPaths.data + "/moving/agy-out-" + sid : "~/.cache/switchboard/agy-out-" + sid
        let packed = await agyRun(src, ["pack", sid, outThere], timeout: 300)
        guard packed["OK"] == "1" else { return (false, "“\(name)” did not move: \(packed["ERR"] ?? "\(srcName) did not answer.")", nil) }
        let size = Double(packed["size"] ?? "") ?? 0
        let data: Data?
        if let src {
            data = await SBMachines.fetch(src, ".cache/switchboard/agy-out-\(sid)/agy.tgz", timeout: max(300, size / 200_000))
            _ = await SBMachines.run(src, "rm -rf " + SBMachines.shq(".cache/switchboard/agy-out-" + sid))
        } else {
            data = fm.contents(atPath: outThere + "/agy.tgz")
            try? fm.removeItem(atPath: outThere)
        }
        guard let data else { return (false, "“\(name)” did not move: Switchboard could not copy its conversation from \(srcName).", nil) }
        // 2. Its work tree, when it has one of its own.
        let newFolder: String, newBranch: String?
        var note = ""
        // The folders in its conversation that are other folders there (old=new): agy runs its
        // shell in the folder it keeps there, not in the one it starts in.
        var repath: [String] = []
        if plan.tree {
            let t = await carryTree(name: name, sid: sid, folder: folder, src: src, dest: dest, srcHome: srcHome)
            guard t.ok else { return (false, t.message, nil) }
            newFolder = Self.fromHome(t.wt, destHome)
            if t.top != t.wt { repath.append(t.top + "=" + t.wt) }
            newBranch = t.newBranch
            let renamed = t.newBranch == t.branch ? "" : " (the branch \(t.branch) was there already, so it is \(t.newBranch) here)"
            note = "Your work is now in \(newFolder) on \(destName): branch \(t.newBranch)\(renamed), with the same commits and the same "
                + "uncommitted changes and new files. Work only there from now on. The old copy on \(srcName) (\(Self.fromHome(t.top, srcHome))) stays as it was; do not use it. "
        } else {
            newFolder = Self.fromHome(folder, srcHome)
            newBranch = nil
            note = "You work in \(newFolder) on \(destName) now. "
                + (plan.dirty > 0 ? "The uncommitted changes in \(newFolder) on \(srcName) stayed there (Switchboard does not know which are yours). " : "")
        }
        if srcHome != destHome { repath.append(srcHome + "=" + destHome) }
        // 3. Its conversation, into agy's folder there.
        let unpacked: [String: String]
        if let dest {
            let incoming = ".cache/switchboard/agy-in-" + sid
            guard await SBMachines.put(dest, data, to: incoming + "/agy.tgz", timeout: max(120, Double(data.count) / 200_000)) else {
                return (false, "“\(name)” did not move: Switchboard could not copy its conversation to \(dest.name).", nil)
            }
            unpacked = await agyRun(dest, ["unpack", sid, "~/" + incoming] + repath, timeout: 300)
        } else {
            let incoming = SBPaths.data + "/moving/agy-in-" + sid
            try? fm.removeItem(atPath: incoming)
            try? fm.createDirectory(atPath: incoming, withIntermediateDirectories: true)
            guard fm.createFile(atPath: incoming + "/agy.tgz", contents: data) else {
                return (false, "“\(name)” did not move: Switchboard could not write its conversation here.", nil)
            }
            unpacked = await agyRun(nil, ["unpack", sid, incoming] + repath, timeout: 300)
            try? fm.removeItem(atPath: incoming)
        }
        guard unpacked["OK"] == "1" else { return (false, "“\(name)” did not move: \(unpacked["ERR"] ?? "\(destName) did not answer.")", nil) }
        // 4. Where it was: its files go aside, so the conversation never continues in two places.
        _ = await agyRun(src, ["retire", sid])
        update(k) { x in
            x.machine = dest?.name
            x.cwd = newFolder
            x.branch = newBranch
            x.move_to = nil
            x.move_stage = nil
        }
        details[k] = nil
        moveFreeSince[k] = nil
        let tell = "Switchboard moved this session from \(srcName) to \(destName). " + note
            + (srcHome == destHome ? "" : "Paths under \(srcHome) on \(srcName) are under \(destHome) here. ")
            + "Say in one line that you are ready, then wait for me."
        let stayed = !plan.tree && plan.dirty > 0
            ? "“\(name)” moved to \(dest?.name ?? "this Mac") and works in \(newFolder) there. The uncommitted changes in \(newFolder) on \(src?.name ?? "this Mac") stay there."
            : "Moved."
        return (true, stayed, tell)
    }

    /// The key=value lines of a script's output.
    static func keyValues(_ out: String) -> [String: String] {
        var kv: [String: String] = [:]
        for l in out.split(separator: "\n") { if let i = l.firstIndex(of: "=") { kv[String(l[..<i])] = String(l[l.index(after: i)...]) } }
        return kv
    }

    /// A path as a path from the home folder (~/…), when it is in `home`.
    static func fromHome(_ p: String, _ home: String) -> String { p == home ? "~" : p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p }

    /// The folder Claude worked in last, from its conversation file: only one under `home` (the
    /// machine's home), since a conversation that just moved there still ends with the old paths.
    static func lastCwd(_ convo: Data, under home: String) -> String? {
        let tail = convo.count > 1_000_000 ? convo.suffix(1_000_000) : convo
        let text = String(decoding: tail, as: UTF8.self)
        guard let r = text.range(of: "\"cwd\":\"", options: .backwards) else { return nil }
        guard let end = text[r.upperBound...].firstIndex(of: "\"") else { return nil }
        let cwd = String(text[r.upperBound..<end])
        return cwd == home || cwd.hasPrefix(home + "/") ? cwd : nil
    }

    /// Run a bash script here with these arguments; what it prints.
    static func bash(_ script: String, _ args: [String]) async -> String {
        await Task.detached(priority: .userInitiated) { () -> String in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", script, "sb-move"] + args
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:" + (env["PATH"] ?? "")
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return "ERR=bash did not start." }
            let d = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: d, as: UTF8.self)
        }.value
    }

    /// Move a closed session's conversation file (and its folder of subagents and tool results)
    /// to the project folder of `move_to`, and make that its folder.
    private func relocate(_ k: String) -> (ok: Bool, message: String) {
        guard let e = reg.sessions[k], let sid = e.session_id, let target = e.move_to else { return (false, "Unknown session.") }
        guard let src = SBBackground.transcriptPath(sid) else {
            return (false, "Switchboard did not find the conversation file of “\(e.name ?? sid)”, so it did not move.")
        }
        let fm = FileManager.default
        let srcDir = (src as NSString).deletingLastPathComponent
        let root = (srcDir as NSString).deletingLastPathComponent
        let destDir = root + "/" + Self.claudeProjectName(target)
        if Self.realPath(srcDir) != Self.realPath(destDir) {
            let side = srcDir + "/" + sid, destFile = destDir + "/" + sid + ".jsonl", destSide = destDir + "/" + sid
            if fm.fileExists(atPath: destFile) || fm.fileExists(atPath: destSide) {
                return (false, "\(SBPaths.tilde(destDir)) already has a conversation \(sid), so “\(e.name ?? sid)” did not move.")
            }
            do {
                try fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)
                try fm.moveItem(atPath: src, toPath: destFile)
                if fm.fileExists(atPath: side) {
                    do { try fm.moveItem(atPath: side, toPath: destSide) } catch {
                        try? fm.moveItem(atPath: destFile, toPath: src)   // all or nothing
                        throw error
                    }
                }
            } catch {
                return (false, "Switchboard could not move the conversation file of “\(e.name ?? sid)”: \(error.localizedDescription)")
            }
        }
        let old = e.cwd
        update(k) { x in
            // The class that came from the old folder (Brain) follows the folder; one you picked stays.
            if x.cls == nil || x.cls == defaultClass(old) { x.cls = defaultClass(target) }
            x.cwd = target
            x.branch = nil
            x.move_to = nil
        }
        moveFreeSince[k] = nil
        return (true, "Moved.")
    }

    /// ⌘N: a new session with a plain shell, no agent. You run what you want in it.
    func newShell(_ cwd: String?, focus: Bool = true) -> (ok: Bool, message: String, surface: String?) {
        var folder = SBPaths.expand(cwd ?? "~")
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: folder, isDirectory: &isDir) || !isDir.boolValue { folder = SBPaths.home }
        guard let made = SessionsAPI.openTab(cwd: folder, input: nil, env: [:], focus: focus) else {
            return (false, "Switchboard could not open a terminal.", nil)
        }
        let k = "shell:" + made.ws
        var e = SBEntry(key: k, agent: "shell")
        let b = basename(folder)
        e.name = b.isEmpty ? "~" : b
        e.cls = defaultClass(folder)
        e.labels = []
        e.first_seen = now
        e.custom_name = false
        e.open = true
        e.backend = "ghostty"
        e.surface_id = made.id
        e.workspace_id = "g:" + made.tab
        e.cwd = folder
        e.last_activity = now
        e.last_seen = now
        e.state = stateOf(e)
        reg.sessions[k] = e
        save()
        return (true, "Started.", made.id)
    }

    /// A new Claude session with a login, in a folder. With `prompt` (and `files`, whose paths
    /// go below it), Claude starts on that first message. With `focus`, the login's spare
    /// (SBSpares) is used when it is ready: Claude is there at once, and the keyboard is in it.
    func newClaude(_ loginDir: String, focus: Bool = true, cwd: String? = nil, prompt: String? = nil,
                   name: String? = nil, files: [String] = []) -> (ok: Bool, message: String, surface: String?) {
        let folder = SBPaths.expand(cwd ?? Self.defaultFolder)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue else {
            return (false, "The folder \(cwd ?? folder) does not exist.", nil)
        }
        let prompt = Self.firstMessage(prompt, files: files)
        let label = Self.sessionLabel(name)
        if focus, let spare = SBSpares.shared.take(loginDir, folder: folder) {
            if let made = SessionsAPI.adoptSpare(spare.controller) {
                recentNew[made.id] = now   // not a shell session while the scan catches up
                if let label { pendingNames[made.id] = (label, now) }
                SessionsAPI.focusTerminal(made.id)
                // The spare's Claude already runs: /rename gives the conversation the name
                // (Claude's own prompt box, /resume and the transcript), then the first message.
                let first = { if !prompt.isEmpty { self.typeWhenReady(made.id, prompt, since: self.now, seenAt: nil) } }
                if let label {
                    // `then:` by name: as a bare trailing closure, Swift 5 gives it to the last
                    // closure parameter (`failed:`), and the first message was sent only when
                    // /rename failed (named sessions lost their first message since 11-30).
                    typeWhenReady(made.id, "/rename " + label, since: now, seenAt: nil, then: {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { MainActor.assumeIsolated { first() } }
                    })
                } else { first() }
                return (true, "Started.", made.id)
            }
            SBSpares.close(spare.controller)
        }
        var command = Self.claudeLaunch(loginDir) + " --dangerously-skip-permissions"
        // The name you gave is Claude's name for the conversation too.
        if let label { command += " --name " + Self.shellQuote(label) }
        if !prompt.isEmpty {
            guard let arg = Self.promptArgument(prompt) else { return (false, "Could not save the first message.", nil) }
            command += " " + arg
        }
        // One pane: just Claude. A shell is a tab away (+ in the panel, or ⌘T).
        guard let sf = openAgentTerminal(cwd: folder, command: command, loginDir: loginDir, focus: focus) else {
            return (false, "Switchboard could not open a terminal.", nil)
        }
        if let label { pendingNames[sf] = (label, now) }
        if focus { SessionsAPI.focusTerminal(sf) }
        return (true, "Started.", sf)
    }

    /// The first message as one shell word: through a file, not typed into the shell, so any
    /// length, any characters and line breaks work.
    static func promptArgument(_ prompt: String) -> String? {
        let dir = SBPaths.data + "/prompts"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = dir + "/\(UUID().uuidString).txt"
        let text = prompt.hasPrefix("-") ? " " + prompt : prompt     // never read as an option
        guard SBFiles.writeAtomic(Data(text.utf8), file) else { return nil }
        return "\"$(cat \(shellQuote(file)); rm -f \(shellQuote(file)))\""
    }

    /// The agents other than Claude that the new-session form starts, with the flags of your
    /// shell aliases (cdx, gg): no approval prompts. agy is Google's Antigravity CLI.
    static let otherAgents: [String: (name: String, command: String, promptFlag: String)] = [
        "codex": ("Codex", "codex --dangerously-bypass-approvals-and-sandbox", ""),
        "grok": ("Grok", "grok --yolo", ""),
        "agy": ("Antigravity", "agy --dangerously-skip-permissions", "-i "),
    ]

    /// A new Codex, Grok or Antigravity session in a folder on this Mac. With `prompt` (and
    /// `files`), it starts on that first message. The name you give is Switchboard's name for it.
    func newOtherAgent(_ kind: String, focus: Bool = true, cwd: String? = nil, prompt: String? = nil,
                       name: String? = nil, files: [String] = []) -> (ok: Bool, message: String, surface: String?) {
        guard let agent = Self.otherAgents[kind] else { return (false, "Switchboard cannot start “\(kind)”.", nil) }
        let folder = SBPaths.expand(cwd ?? Self.defaultFolder)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue else {
            return (false, "The folder \(cwd ?? folder) does not exist.", nil)
        }
        // A test copy runs stand-ins for the other agents (SWITCHBOARD_AGENT_BIN).
        let bin = ProcessInfo.processInfo.environment["SWITCHBOARD_AGENT_BIN"].map { $0 + "/" } ?? ""
        var command = bin + agent.command
        let prompt = Self.firstMessage(prompt, files: files)
        if !prompt.isEmpty {
            guard let arg = Self.promptArgument(prompt) else { return (false, "Could not save the first message.", nil) }
            command += " " + agent.promptFlag + arg
        }
        guard let sf = openAgentTerminal(cwd: folder, command: command, loginDir: nil, focus: focus) else {
            return (false, "Switchboard could not open a terminal.", nil)
        }
        if let label = Self.sessionLabel(name) { pendingNames[sf] = (label, now) }
        if focus { SessionsAPI.focusTerminal(sf) }
        return (true, "Started \(agent.name).", sf)
    }

    /// A new Claude session on another machine (a Linux box): Claude runs there in a tmux session, this
    /// Mac shows it in a terminal over ssh. The first message and the files you added go there first.
    /// `agent` "pi": Pi runs there instead, with that Claude login.
    func newRemoteClaude(_ machine: String, login loginDir: String, focus: Bool = true, cwd: String? = nil, prompt: String? = nil,
                         name: String? = nil, files: [String] = [], agent: String = "claude") async -> (ok: Bool, message: String, surface: String?) {
        await newRemote(agent == "pi" ? "pi" : "claude", on: machine, login: loginDir, focus: focus, cwd: cwd, prompt: prompt, name: name, files: files)
    }

    /// A new Pi session on this Mac (see piLaunch), with a Claude login. It starts on an id made
    /// here, so its row has its id at once; the name you gave is Pi's name for it too (--name).
    func newPi(_ loginDir: String, focus: Bool = true, cwd: String? = nil, prompt: String? = nil,
               name: String? = nil, files: [String] = []) -> (ok: Bool, message: String, surface: String?) {
        let folder = SBPaths.expand(cwd ?? Self.defaultFolder)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue else {
            return (false, "The folder \(cwd ?? folder) does not exist.", nil)
        }
        let sid = UUID().uuidString.lowercased()
        var command = Self.piLaunch(loginDir, sid: sid)
        let label = Self.sessionLabel(name)
        if let label { command += " --name " + Self.shellQuote(label) }
        let text = Self.firstMessage(prompt, files: files)
        if !text.isEmpty {
            guard let arg = Self.promptArgument(text) else { return (false, "Could not save the first message.", nil) }
            command += " " + arg
        }
        guard let sf = openAgentTerminal(cwd: folder, command: command, loginDir: nil, focus: focus) else {
            return (false, "Switchboard could not open a terminal.", nil)
        }
        if let label { pendingNames[sf] = (label, now) }
        if focus { SessionsAPI.focusTerminal(sf) }
        return (true, "Started Pi.", sf)
    }

    /// A new Codex, Grok or Antigravity session on another machine, the same way as Claude. They
    /// cannot start on an id we give them: the helper there renames it (/rename) to the name you
    /// gave, finds its own id, then sends the first message.
    func newRemoteAgent(_ kind: String, on machine: String, focus: Bool = true, cwd: String? = nil, prompt: String? = nil,
                        name: String? = nil, files: [String] = []) async -> (ok: Bool, message: String, surface: String?) {
        guard Self.otherAgents[kind] != nil else { return (false, "Switchboard cannot start “\(kind)”.", nil) }
        return await newRemote(kind, on: machine, login: "-", focus: focus, cwd: cwd, prompt: prompt, name: name, files: files)
    }

    /// The name a new Codex, Grok or Antigravity session gets there (its /rename): the name you
    /// gave, else its folder. Codex and Grok find a conversation by its name, so it must be its
    /// own: with no name, or a name another session has, the start of its id goes after it.
    func remoteAgentName(_ label: String?, folder: String, sid: String) -> String {
        let base = label ?? ((folder as NSString).lastPathComponent.isEmpty || folder == "~" ? "session" : (folder as NSString).lastPathComponent)
        let taken = reg.sessions.values.contains { ($0.name ?? "").caseInsensitiveCompare(base) == .orderedSame }
        return label == nil || taken ? "\(base) · \(sid.prefix(4))" : base
    }

    private func newRemote(_ kind: String, on machine: String, login loginDir: String, focus: Bool, cwd: String?, prompt: String?,
                           name: String?, files: [String]) async -> (ok: Bool, message: String, surface: String?) {
        guard let m = SBMachines.named(machine) else { return (false, "Switchboard does not know the machine \(machine).", nil) }
        let st = await SBMachines.prepare(m)
        guard st.ok, let home = st.home else { return (false, st.message.isEmpty ? "\(m.name) does not answer." : st.message, nil) }
        let sid = UUID().uuidString.lowercased()
        // The files you added are on this Mac: copy them there and give Claude their paths there.
        var there: [String] = []
        for f in files where !f.isEmpty {
            guard let data = FileManager.default.contents(atPath: f) else { return (false, "Could not read \(SBPaths.tilde(f)).", nil) }
            guard let p = await SBMachines.upload(m, data, name: "files/\(sid)/\((f as NSString).lastPathComponent)", home: home) else {
                return (false, "Could not copy \((f as NSString).lastPathComponent) to \(m.name).", nil)
            }
            there.append(p)
        }
        let text = Self.firstMessage(prompt, files: there)
        var first: String?
        if !text.isEmpty {
            let body = text.hasPrefix("-") ? " " + text : text     // never read as an option
            guard let p = await SBMachines.upload(m, Data(body.utf8), name: "first-\(sid).txt", home: home) else {
                return (false, "Could not send the first message to \(m.name).", nil)
            }
            first = p
        }
        var folder = (cwd ?? Self.defaultFolder).trimmingCharacters(in: .whitespacesAndNewlines)
        if folder.isEmpty { folder = Self.defaultFolder }
        let label = Self.sessionLabel(name)
        let renameTo = kind == "claude" || kind == "pi" ? label : remoteAgentName(label, folder: folder, sid: sid)
        let command = SBMachines.attachCommand(m, sid: sid, login: loginDir, folder: folder, mode: "new", first: first, name: renameTo, agent: kind)
        guard let sf = openAgentTerminal(cwd: "~", command: command, loginDir: nil, focus: focus) else {
            return (false, "Switchboard could not open a terminal.", nil)
        }
        if let label { pendingNames[sf] = (label, now) }
        if focus { SessionsAPI.focusTerminal(sf) }
        if kind != "claude" && kind != "pi" { learnAlias(m, sid) }
        let what = kind == "claude" ? "" : kind == "pi" ? "Pi " : (Self.otherAgents[kind]?.name ?? kind) + " "
        return (true, "Started \(what)on \(m.name).", sf)
    }

    /// A new Codex, Grok or Antigravity session there: ask a few times for its own id (the
    /// helper there finds it once the agent runs), so its row has it soon, not at the next look.
    private func learnAlias(_ m: SBMachines.Machine, _ sid: String) {
        Task { @MainActor in
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                let running = await SBMachines.running(m)
                if let running { remoteRunning[m.name] = running }
                if SBMachines.alias(host: m.host, sid) != nil { publish(); return }
            }
        }
    }

    /// A new session on this Mac that runs in tmux (SBLocalTmux), so it keeps running when
    /// Switchboard quits. Claude (with its login), Codex, Grok or Antigravity, started by the same
    /// helper as on another machine; this Mac's terminal attaches to it with no ssh.
    func newLocalTmux(_ kind: String, login loginDir: String, focus: Bool = true, cwd: String? = nil, prompt: String? = nil,
                      name: String? = nil, files: [String] = []) async -> (ok: Bool, message: String, surface: String?) {
        guard kind == "claude" || kind == "pi" || Self.otherAgents[kind] != nil else { return (false, "Switchboard cannot start “\(kind)”.", nil) }
        guard SBLocalTmux.available else { return (false, "This Mac has no tmux. Install it with Homebrew (brew install tmux).", nil) }
        let folder = SBPaths.expand(cwd ?? Self.defaultFolder)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue else {
            return (false, "The folder \(cwd ?? folder) does not exist.", nil)
        }
        let st = await SBMachines.prepare(SBLocalTmux.machine)
        guard st.ok else { return (false, st.message, nil) }
        let sid = UUID().uuidString.lowercased()
        // The first message goes to the helper in a file (it deletes it once the agent has it).
        let text = Self.firstMessage(prompt, files: files)
        var first: String?
        if !text.isEmpty {
            let path = SBPaths.home + "/.cache/switchboard/first-\(sid).txt"
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            guard SBFiles.writeAtomic(Data((text.hasPrefix("-") ? " " + text : text).utf8), path) else {
                return (false, "Could not save the first message.", nil)
            }
            first = path
        }
        let label = Self.sessionLabel(name)
        let renameTo = kind == "claude" || kind == "pi" ? label : remoteAgentName(label, folder: folder, sid: sid)
        let command = SBMachines.attachCommand(SBLocalTmux.machine, sid: sid, login: kind == "claude" || kind == "pi" ? loginDir : "-", folder: folder,
                                               mode: "new", first: first, name: renameTo, agent: kind)
        guard let sf = openAgentTerminal(cwd: folder, command: command, loginDir: nil, focus: focus) else {
            return (false, "Switchboard could not open a terminal.", nil)
        }
        if let label { pendingNames[sf] = (label, now) }
        if focus { SessionsAPI.focusTerminal(sf) }
        return (true, "Started \(kind == "claude" ? "Claude" : kind == "pi" ? "Pi" : Self.otherAgents[kind]?.name ?? kind) in tmux.", sf)
    }

    /// After a start: the sessions on this Mac that kept running in tmux while Switchboard did not
    /// run get a terminal again, attached to the same agent (nothing starts again). How many.
    @discardableResult
    func reattachTmux() async -> Int {
        guard SBLocalTmux.available, reg.sessions.values.contains(where: { $0.tmux != nil && $0.machine == nil }) else { return 0 }
        _ = await SBMachines.prepare(SBLocalTmux.machine)
        var n = 0
        let waiting = reg.sessions.values.filter { !$0.isOpen && $0.agent != "shell" && SBLocalTmux.running($0, fresh: true) != nil }
        for e in waiting.sorted(by: { ($0.last_activity ?? 0) > ($1.last_activity ?? 0) }) {
            guard let x = reg.sessions[e.key], !x.isOpen, now - (x.opening_at ?? 0) >= 25 else { continue }   // opening already
            if let sf = x.surface_id, let view = SessionsAPI.surface(id: sf), !view.needsConfirmQuit,
               !reg.sessions.values.contains(where: { $0.isOpen && $0.surface_id == sf && $0.agent != "shell" }),
               let cmd = resumeCommand(x), SessionsAPI.sendInput(sf, text: cmd, enter: true) {
                // After a crash the app restores its terminal (same id, a new shell): it attaches there, in its place.
                update(e.key) { $0.opening_at = now; $0.open = false; $0.parked = false; $0.archived = false }
                n += 1
            } else if openEntry(e.key, focus: false).ok {
                n += 1
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if n > 0 { SessionSwitchLog.did("\(n) session\(n == 1 ? "" : "s") that kept running in tmux got \(n == 1 ? "its terminal" : "their terminals") again") }
        return n
    }

    /// The name you typed for a new session: one line, at most 80 characters.
    static func sessionLabel(_ name: String?) -> String? {
        guard let name else { return nil }
        let one = SBScreen.strip(name).components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return one.isEmpty ? nil : String(one.prefix(80))
    }

    /// Type the first message into a spare once Claude shows its prompt (it may still be
    /// starting when you press Enter), then Enter. `then` runs after it is sent.
    /// `agent`: Codex, Grok or Antigravity wait for their own prompt (SBScreen.agentPrompt); `ignore`:
    /// the command typed into the shell, whose line is not the agent's prompt. `failed` runs when
    /// the prompt did not show within `timeout` seconds (or the terminal closed).
    private func typeWhenReady(_ sf: String, _ text: String, since: Double, seenAt: Double?, quiet: Bool = false,
                               agent: String = "claude", timeout: Double = 45, ignore: String? = nil,
                               then: (() -> Void)? = nil, failed: (() -> Void)? = nil) {
        guard let view = SessionsAPI.surface(id: sf) else { failed?(); return }   // closed meanwhile
        var seen = seenAt
        let ready = agent == "claude" ? SBSpares.atPrompt(view) : SBScreen.agentPrompt(SessionsAPI.activeText(of: view) ?? "", ignore: ignore)
        if ready {
            // A moment after the prompt first shows, so the agent reads the paste as input
            // (longer for the others: their prompt can show before they read input).
            if let s = seen, now - s >= (agent == "claude" ? 0.3 : 1.0) { _ = SessionsAPI.sendInput(sf, text: text, enter: true); then?(); return }
            if seen == nil { seen = now }
        } else {
            seen = nil
        }
        if now - since > timeout {
            failed?()
            if quiet { return }
            SessionsWeb.shared.webView.evaluateJavaScript("window.Sessions && Sessions.newFailed && Sessions.newFailed()")
            SessionsStore.shared.showFailure("Claude did not get to its prompt within 45 seconds, so your first message was not sent. It is back in the new-session form.")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            MainActor.assumeIsolated {
                self.typeWhenReady(sf, text, since: since, seenAt: seen, quiet: quiet, agent: agent, timeout: timeout,
                                   ignore: ignore, then: then, failed: failed)
            }
        }
    }

    /// Sessions the phone started (a message to one that did not run, or the phone's "wake" while you
    /// speak), by key: until a message from the phone went in, the next one waits for the agent's prompt.
    private(set) var phoneWokeAt: [String: Double] = [:]

    /// The phone wants to send to a session that does not run (Closed, Off, in the Archive): start it
    /// here without bringing it to the front. Its terminal; the message then waits for the prompt.
    func wakeForPhone(_ k: String) -> (ok: Bool, message: String, surface: String?) {
        guard reg.sessions[k] != nil else { return (false, "Unknown session.", nil) }
        let r = openEntry(k, focus: false)
        let sf = r.surface ?? reg.sessions[k]?.surface_id
        guard r.ok, let sf, SessionsAPI.surface(id: sf) != nil else {
            return (false, r.ok ? "It did not start. Reopen it on the Mac." : r.message, nil)
        }
        if r.surface != nil || phoneWokeAt[k] == nil { phoneWokeAt[k] = now }
        return (true, r.message, sf)
    }

    /// True while a message from the phone must wait for the agent's prompt (started for the phone
    /// in the last 3 minutes, and nothing from the phone went in since).
    func phoneMustWait(_ k: String) -> Bool { now - (phoneWokeAt[k] ?? 0) < 180 }

    /// Type the phone's message once the agent shows its prompt (up to 90 seconds).
    func typeForPhone(_ k: String, _ sf: String, _ text: String, agent: String,
                      sent: @escaping () -> Void, failed: @escaping () -> Void) {
        typeWhenReady(sf, text, since: now, seenAt: nil, quiet: true, agent: agent, timeout: 90,
                      then: { [weak self] in self?.phoneWokeAt[k] = nil; sent() }, failed: failed)
    }

    /// When Switchboard last pressed a key in a terminal's account question (SBOwnerDialog).
    private var ownerKeysAt: [String: Double] = [:]

    /// Claude asks before it goes on with a conversation that another account started: after a
    /// switch of login (Switch login, Move all, a reopen on another login), on this Mac and on
    /// another machine. Switchboard moved it on purpose, so it answers: Copy to <the new login>
    /// and continue, then Continue. One key per look (every 1.5 s), so each press sees the
    /// screen it changed. Claude then goes on in a copy with a new id, which the row follows.
    private func answerOwnerDialog(_ sf: String, _ step: SBOwnerDialog.Step?, name: String) {
        guard let step else { return }
        if let t = ownerKeysAt[sf], now - t < 1.2 { return }
        guard let view = SessionsAPI.surface(id: sf), let model = view.surfaceModel else { return }
        ownerKeysAt[sf] = now
        func press(_ key: Ghostty.Input.Key) {
            model.sendKeyEvent(Ghostty.Input.KeyEvent(synthesizing: key, action: .press, mods: [], translationMods: []))
            model.sendKeyEvent(Ghostty.Input.KeyEvent(synthesizing: key, action: .release, mods: [], translationMods: []))
        }
        switch step {
        case .move(let n):
            for _ in 0..<min(abs(n), 6) { press(n > 0 ? .arrowDown : .arrowUp) }
        case .enter:
            press(.enter)
            SessionSwitchLog.did("“\(name)”: answered Claude's question about the account that started it (copy and continue)")
        }
    }

    /// The first message: what you wrote, then the paths of the files you added, one per line.
    static func firstMessage(_ prompt: String?, files: [String]) -> String {
        var parts: [String] = []
        let text = (prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { parts.append(text) }
        let paths = files.filter { !$0.isEmpty }
        if !paths.isEmpty { parts.append(paths.joined(separator: "\n")) }
        return parts.joined(separator: "\n\n")
    }

    /// Resume a Claude conversation by its id, in its own folder, with the login you pick.
    func resumeID(_ raw: String, login: String?, path: String? = nil) async -> (Bool, String) {
        guard let r = raw.lowercased().range(of: #"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#, options: .regularExpression) else {
            return (false, "That is not a session id.")
        }
        let sid = String(raw.lowercased()[r])
        let k = "claude:" + sid
        if reg.sessions[k]?.isOpen == true { let o = openEntry(k); return (o.ok, o.message) }
        guard let info = await lookupSessionID(sid, path: path) else { return (false, "No conversation with id \(sid) on this Mac.") }
        let cwd = info["cwd"] as? String
        var isDir: ObjCBool = false
        guard let cwd, FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            return (false, "The folder of that conversation (\(cwd ?? "unknown")) does not exist any more.")
        }
        let loginDir = login.flatMap { SBLogins.dirs.contains($0) ? $0 : nil } ?? (info["login"] as? String) ?? "~/.claude"
        if reg.sessions[k] == nil {
            var e = SBEntry(key: k, agent: "claude")
            e.session_id = sid
            let title = info["title"] as? String
            e.name = title ?? (basename(cwd).isEmpty ? "resumed session" : basename(cwd))
            e.cls = "Work"
            e.labels = []
            e.first_seen = now
            e.custom_name = title != nil
            reg.sessions[k] = e
        }
        update(k) { x in
            x.login_dir = loginDir
            x.cwd = cwd
        }
        let o = openEntry(k)
        return (o.ok, o.message)
    }

    /// Reopen the sessions that vanished together (or the ones named).
    func restore(_ keys: [String]?) async -> (Bool, String) {
        var cands = reg.sessions.values.filter { !$0.isOpen && $0.parked != true
            && (keys == nil ? $0.closed_reason == "vanished" : keys!.contains($0.key)) }
        if keys == nil {
            // Only the last batch: sessions that vanished within 2 minutes of the newest one.
            guard let newest = cands.compactMap(\.closed_at).max() else { return (true, "Nothing to restore.") }
            cands = cands.filter { ($0.closed_at ?? 0) > newest - 120 }
        }
        var n = 0
        for e in cands {
            if openEntry(e.key, focus: false).ok { n += 1 }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        return (true, "Reopened \(n).")
    }

    func edit(_ k: String, cls: String? = nil, label: String? = nil, name: String? = nil) -> (Bool, String) {
        guard reg.sessions[k] != nil else { return (false, "Unknown session.") }
        update(k) { e in
            if let cls, !cls.isEmpty {
                e.cls = cls
                if !reg.classes.contains(cls) { reg.classes.append(cls) }
            }
            if let label {
                let lab = SBScreen.strip(label).lowercased()
                var labs = e.labels ?? []
                if let i = labs.firstIndex(of: lab) {
                    labs.remove(at: i)
                } else if !lab.isEmpty {
                    labs.append(lab)
                    if !reg.labels.contains(lab) { reg.labels.append(lab) }
                }
                e.labels = labs
            }
            if let name, !SBScreen.strip(name).isEmpty {
                e.name = SBScreen.strip(name)
                e.custom_name = true
                // The conversation's /rename name now is an old one: only a new /rename renames it again.
                // Antigravity's name could not be read just now: forget the old one, so the first one
                // read later is taken as seen (followRename) and does not undo the name you gave.
                if let t = agentTitle(e) { e.rename_seen = t } else if e.agent == "agy" { e.rename_seen = nil }
            }
        }
        return (true, "Saved.")
    }

    func ack(_ k: String) -> (Bool, String) {
        guard reg.sessions[k] != nil else { return (false, "Unknown session.") }
        var handled = false
        update(k) { e in
            e.ack_key = e.ack_key != nil && e.ack_key == e.summary_key ? nil : e.summary_key
            handled = e.ack_key != nil
            e.state = stateOf(e)
        }
        return (true, handled ? "Marked as handled." : "Back in Needs you.")
    }

    // MARK: Park

    /// Park: close the session to free the room and keep it under Parked. A Claude session in a
    /// Simplero checkout with work that is not on GitHub yet saves it first: Switchboard asks it
    /// to put its work on a parked/… branch with a draft PR, free its work tree, and park itself
    /// (`switchboard-close-when-away --park <branch>`). Other sessions park at once.
    func park(_ k: String) async -> (Bool, String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        guard e.pinned == nil, e.isOpen, e.agent == "claude", let sf = e.surface_id,
              let cwd = e.cwd.map(SBPaths.expand), Self.isSimpleroCheckout(cwd) else { return close(k, park: true) }
        let unsaved = await Task.detached(priority: .userInitiated) { SBProcesses.hasUnsavedWork(cwd) }.value
        guard unsaved, SessionsAPI.sendInput(sf, text: Self.parkMessage(e), enter: true) else { return close(k, park: true) }
        return (true, "“\(e.name ?? "This session")” saves its work first (a parked/… branch with a draft PR), then parks itself.")
    }

    /// ~/Simplero or a slot (~/Simplero-3), or a folder in one.
    static func isSimpleroCheckout(_ path: String) -> Bool {
        path.range(of: "^" + NSRegularExpression.escapedPattern(for: SBPaths.home) + "/Simplero(-[0-9]+)?(/|$)", options: .regularExpression) != nil
    }

    /// "Email builder spacing" → "email-builder-spacing".
    static func parkSlug(_ name: String) -> String {
        var out = ""
        for ch in name.lowercased().unicodeScalars {
            if ch.isASCII && CharacterSet.alphanumerics.contains(ch) { out.unicodeScalars.append(ch) }
            else if !out.isEmpty && !out.hasSuffix("-") { out += "-" }
        }
        let s = String(out.prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return s.isEmpty ? "session" : s
    }

    /// What Switchboard types into a session it parks (one line: Enter sends it).
    static func parkMessage(_ e: SBEntry) -> String {
        let name = (e.name ?? "this session").replacingOccurrences(of: "\"", with: "'")
        let branch = "parked/" + parkSlug(e.name ?? "")
        return "Park this session for later (from Switchboard). Save your work in progress so your work tree is free: "
            + "(1) put only the changes this session made, never other sessions' files, on a new branch \(branch) "
            + "(in ~/Simplero itself: the create-pr way, in a throwaway worktree, then take your hunks out of ~/Simplero); "
            + "(2) push it; (3) open a draft PR titled \"Parked: \(name)\" whose description says in two lines what is done and what is left, "
            + "and that it is parked work in progress, not ready for review or merge (no Linear issue, no labels, no changelog); "
            + "(4) in a slot, run simplero-slot release; (5) as your last step run: switchboard-close-when-away --park \(branch). "
            + "If nothing of yours needs saving, only run: switchboard-close-when-away --park. "
            + "Do not ask me anything; if something blocks you, say what and stop."
    }

    // MARK: Close when you leave it

    /// Sessions that asked to be closed once you leave them: when they asked, and when their
    /// conversation file last changed 20 s later (after their last answer).
    private var pendingClose: [String: (at: Double, mtime: Double?, park: Bool, branch: String?)] = [:]

    /// A session asks to go. Only Park uses it now (`switchboard-close-when-away --park`): the script
    /// no longer sends the plain close, so sessions do not archive themselves after merge-pr
    /// (Calvin, 2026-12-23). A plain close still moves it to the Archive (Done) once it is not the
    /// session in front, and not before 30 s, so you can read its last answer. The Claude session is
    /// found by its key, else by its process id (after /clear the key may be another one).
    func closeWhenAway(_ k: String, pid: Int?, park: Bool = false, branch: String? = nil) -> (Bool, String) {
        let key = reg.sessions[k]?.isOpen == true ? k
            : pid.flatMap { p in reg.sessions.first(where: { $0.value.isOpen && $0.value.pid == p })?.key }
        guard let key, let e = reg.sessions[key] else { return (false, "This session is not open in Switchboard.") }
        if e.pinned != nil { return (false, "“\(e.name ?? "This session")” is pinned, so it stays.") }
        let b = branch.flatMap { $0.isEmpty ? nil : $0 }
        pendingClose[key] = (now, nil, park, b)
        if park { return (true, "“\(e.name ?? "This session")” parks in a few seconds\(b.map { ": its work is on \($0)" } ?? "").") }
        return (true, "“\(e.name ?? "This session")” moves to the Archive once you leave it.")
    }

    private func closeAwaySessions() {
        guard !pendingClose.isEmpty else { return }
        let front = SessionsStore.shared.focusedSurfaceID
        for (k, p) in pendingClose {
            guard let e = reg.sessions[k], e.isOpen, let sf = e.surface_id else { pendingClose[k] = nil; continue }
            let waited = now - p.at
            let st = stateOf(e)
            // Still writing its last answer (the first 20 s): wait. Working or asking you
            // something after that, or a conversation that grew since: you went on with it, so
            // it stays.
            if e.screen == "working" || Self.needsStates.contains(st) {
                if waited > 20 { pendingClose[k] = nil }
                continue
            }
            if waited >= 20 {
                let mt = SBBackground.transcript(e.session_id).mtime
                if p.mtime == nil { pendingClose[k] = (p.at, mt ?? 0, p.park, p.branch) }
                else if let mt, let was = p.mtime, mt > was { pendingClose[k] = nil; continue }
            }
            // Park: you asked for it, so it goes while you look at it (after its last answer).
            guard p.park ? waited >= 10 : (waited >= 30 && sf != front) else { continue }
            // Another tab of the session runs something (a server, an editor): it stays.
            if let view = SessionsAPI.surface(id: sf),
               let c = BaseTerminalController.controller(owning: view) as? TerminalController {
                let busy = SessionsAPI.windows(ofWorkspace: c.sessionsWorkspace)
                    .compactMap { ($0.windowController as? BaseTerminalController)?.surfaceTree.root?.leaves() }
                    .flatMap { $0 }
                    .contains { $0.id.uuidString != sf && $0.needsConfirmQuit }
                if busy { pendingClose[k] = nil; continue }
            }
            pendingClose[k] = nil
            if p.park {
                update(k) { $0.park_branch = p.branch }
                SessionSwitchLog.did("“\(e.name ?? k)” parked itself after saving its work")
                _ = close(k, park: true)
                continue
            }
            SessionSwitchLog.did("“\(e.name ?? k)” asked to close when you left it")
            _ = done(k)
        }
    }

    func forget(_ k: String) -> (Bool, String) {
        if reg.sessions[k]?.isOpen == true { return (false, "Close it first.") }
        // From the Claude app: the app still has it, so do not list it again.
        if let e = reg.sessions[k], e.backend == "claude-app", let sid = e.session_id {
            removedFromApp.insert(sid)
            UserDefaults.standard.set(Array(removedFromApp), forKey: "sessions.claudeApp.removed")
        }
        reg.sessions.removeValue(forKey: k)
        save()
        return (true, "Removed from the list.")
    }

    func send(_ k: String, _ text: String) -> (Bool, String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        if e.isOpen, let sf = e.surface_id {
            let ok = SessionsAPI.sendInput(sf, text: text, enter: true)
            return (ok, ok ? "Sent." : "That terminal is gone.")
        }
        // Not running (Closed, Off, in the Archive): it starts now, out of sight, and the message goes
        // in once its agent shows the prompt, as from the phone (Calvin, 2026-12-17: "the moment I hit
        // submit, that session should start, and then once it's ready to receive input, then send the
        // input to it").
        guard e.agent != "shell" else { return (false, "That terminal is closed.") }
        let r = openEntry(k, focus: false)
        guard r.ok, let sf = r.surface ?? reg.sessions[k]?.surface_id, SessionsAPI.surface(id: sf) != nil else {
            return (false, r.ok ? "It did not start. Click its row to start it." : r.message)
        }
        if SBTypeAhead.shared.isStarting(sf) { SBTypeAhead.shared.queue(sf, text) }
        else { typeWhenReady(sf, text, since: now, seenAt: nil, quiet: true, agent: e.agent ?? "claude", timeout: 90) }
        return (true, "Starting it. Your message goes in once it is ready.")
    }

    /// Type text into the session's prompt without sending it, and give that terminal the
    /// keyboard: you finish the message yourself.
    func draft(_ k: String, _ text: String) -> (Bool, String) {
        guard let e = reg.sessions[k], e.isOpen, let sf = e.surface_id else { return (false, "That session is not running.") }
        SessionsAPI.focusTerminal(sf)
        let ok = SessionsAPI.sendInput(sf, text: text, enter: false)
        return (ok, ok ? "Typed." : "That terminal is gone.")
    }

    // MARK: Pins

    /// Sessions that stay (Chief of staff, lazygit): in the Pinned row at the top of the
    /// sidebar, not in the lists or the counts, never parked or archived. ⌃1…⌃9 open them.
    private var pinKeys: [String] {
        reg.sessions.values.filter { $0.pinned != nil }.sorted { ($0.pinned ?? 0, $0.key) < ($1.pinned ?? 0, $1.key) }.map(\.key)
    }

    /// Number the pins 0, 1, 2… in this order (the rest after them, as they were).
    private func numberPins(_ order: [String]) {
        let rest = pinKeys.filter { !order.contains($0) }
        for (i, k) in (order.filter { reg.sessions[$0]?.pinned != nil } + rest).enumerated() { reg.sessions[k]?.pinned = i }
        save()
    }

    func pin(_ k: String) -> (Bool, String) {
        guard let e = reg.sessions[k] else { return (false, "Unknown session.") }
        if e.pinned != nil { return (true, "Pinned already.") }
        if e.agent == "shell" && !e.isOpen { return (false, "That terminal is gone.") }
        update(k) { x in
            x.pinned = (reg.sessions.values.compactMap(\.pinned).max() ?? -1) + 1
            x.parked = false
            x.archived = false
            if x.agent == "shell", let cmd = x.working_line?.trimmingCharacters(in: .whitespaces), !cmd.isEmpty {
                // The program that runs in it (lazygit): its name, and what opening the pin starts again.
                x.pin_cmd = cmd
                if x.custom_name != true { x.name = cmd; x.custom_name = true }
            }
        }
        numberPins(pinKeys)
        return (true, "Pinned.")
    }

    func unpin(_ k: String) -> (Bool, String) {
        guard let e = reg.sessions[k], e.pinned != nil else { return (true, "Not pinned.") }
        if e.agent == "shell" && !e.isOpen {
            reg.sessions.removeValue(forKey: k)      // a shell that is not running is nothing without its pin
        } else {
            update(k) { x in x.pinned = nil; x.pin_cmd = nil }
        }
        numberPins(pinKeys)
        return (true, "Unpinned.")
    }

    func pinOrder(_ keys: [String]) -> (Bool, String) {
        numberPins(keys)
        return (true, "Saved.")
    }

    /// A pin that runs a command in a folder (lazygit in ~/Simplero). It starts when you open it.
    func pinCommand(_ cmd: String, cwd: String?, name: String?) -> (ok: Bool, message: String, key: String?) {
        let command = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return (false, "No command to pin.", nil) }
        let folder = SBPaths.expand(cwd ?? "~")
        let k = "shell:pin-" + UUID().uuidString
        var e = SBEntry(key: k, agent: "shell")
        e.name = name.flatMap { $0.isEmpty ? nil : $0 } ?? command
        e.custom_name = true
        e.pin_cmd = command
        e.pinned = (reg.sessions.values.compactMap(\.pinned).max() ?? -1) + 1
        e.cls = defaultClass(folder)
        e.labels = []
        e.first_seen = now
        e.backend = "ghostty"
        e.cwd = folder
        e.open = false
        e.closed_at = now
        e.closed_reason = "pin"
        e.state = stateOf(e)
        reg.sessions[k] = e
        save()
        return (true, "Pinned.", k)
    }

    /// A pinned shell's terminal: a new one in its folder, running its command. The pin keeps
    /// its row (its key follows the new terminal, like a session whose conversation id changes).
    private func openShellPin(_ k: String, focus: Bool) -> (ok: Bool, message: String, surface: String?) {
        guard var e = reg.sessions[k] else { return (false, "Unknown session.", nil) }
        var folder = SBPaths.expand(e.cwd ?? "~")
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: folder, isDirectory: &isDir) || !isDir.boolValue { folder = SBPaths.home }
        let input = (e.pin_cmd ?? "").isEmpty ? nil : e.pin_cmd! + "\n"
        guard let made = SessionsAPI.openTab(cwd: folder, input: input, env: [:], focus: focus) else {
            return (false, "Switchboard could not open a terminal.", nil)
        }
        let newKey = "shell:" + made.ws
        reg.sessions.removeValue(forKey: k)
        if newKey != k { e.was = k }
        e.key = newKey
        e.open = true
        e.closed_at = nil
        e.closed_reason = nil
        e.opening_at = nil
        e.backend = "ghostty"
        e.surface_id = made.id
        e.workspace_id = "g:" + made.tab
        e.cwd = folder
        e.working_line = e.pin_cmd ?? ""
        pinStarted[made.id] = now
        e.last_activity = now
        e.last_seen = now
        e.state = stateOf(e)
        reg.sessions[newKey] = e
        save()
        return (true, "Started.", made.id)
    }

    /// When a pin's command was last started (not again while it starts).
    private var pinStarted: [String: Double] = [:]

    /// A pinned shell at its prompt (you quit lazygit): opening the pin starts its command again.
    func startPinCommandIfIdle(_ k: String) {
        guard let e = reg.sessions[k], e.isOpen, e.agent == "shell", e.pinned != nil,
              let cmd = e.pin_cmd, !cmd.isEmpty, let sf = e.surface_id,
              let view = SessionsAPI.surface(id: sf),
              // Only at a prompt with nothing running (the shell is the program in front), and not while it starts.
              SBProcesses.isShell(view.surfaceModel?.foregroundPID ?? 0) || !view.needsConfirmQuit,
              now - (pinStarted[sf] ?? 0) > 5 else { return }
        pinStarted[sf] = now
        update(k) { $0.working_line = cmd }
        _ = SessionsAPI.sendInput(sf, text: cmd, enter: true)
    }

    /// The sessions (tab ids) of the pinned sessions that run: their bells do not count in the Dock.
    func pinnedWorkspaces() -> Set<String> {
        Set(reg.sessions.values.filter { $0.pinned != nil && $0.isOpen }.compactMap { e in
            e.surface_id.flatMap { SessionsAPI.surface(id: $0) }
                .flatMap { BaseTerminalController.controller(owning: $0) as? TerminalController }?.sessionsWorkspace
        })
    }

    /// The first pins, once: the Claude session called “Chief of staff”, and lazygit in the
    /// default folder (when lazygit is installed).
    private func seedPins() {
        let flag = "sessions.pins.seeded"
        guard writable, !UserDefaults.standard.bool(forKey: flag) else { return }
        UserDefaults.standard.set(true, forKey: flag)
        guard !reg.sessions.values.contains(where: { $0.pinned != nil }) else { return }
        let plain = { (s: String?) in (s ?? "").lowercased().replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces) }
        if let chief = reg.sessions.values.filter({ $0.agent == "claude" && plain($0.name) == "chief of staff" })
            .max(by: { ($0.last_activity ?? 0) < ($1.last_activity ?? 0) }) {
            update(chief.key) { $0.pinned = 0; $0.parked = false; $0.archived = false }
        }
        let folder = SBPaths.expand(Self.defaultFolder)
        if ["/opt/homebrew/bin/lazygit", "/usr/local/bin/lazygit"].contains(where: { FileManager.default.isExecutableFile(atPath: $0) }),
           FileManager.default.fileExists(atPath: folder) {
            _ = pinCommand("lazygit", cwd: folder, name: "lazygit")
        }
    }

    // MARK: Restart for an update

    /// Switchboard is about to restart: remember its sessions, with their other tabs.
    func rememberOpen() -> (Bool, String) {
        let terms = SessionsAPI.terminalList()
        let byID = Dictionary(terms.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var items: [[String: Any]] = []
        for (k, e) in reg.sessions where e.isOpen && e.backend == "ghostty" {
            let t = byID[e.surface_id ?? ""]
            // The session's other tabs (a shell, a server): one new shell each, same folder.
            var tabs: [String] = []
            var seenTabs: Set<String> = [t?.tab ?? ""]
            if let t, !t.ws.isEmpty {
                for o in terms where o.ws == t.ws && !seenTabs.contains(o.tab) {
                    seenTabs.insert(o.tab)
                    tabs.append(o.cwd.isEmpty ? (e.cwd ?? SBPaths.home) : o.cwd)
                }
            }
            items.append(["k": k, "shell": e.agent == "shell", "cwd": (t?.cwd).flatMap { $0.isEmpty ? nil : $0 } ?? e.cwd ?? SBPaths.home,
                          "split": e.split == true, "tabs": tabs])
        }
        // On disk now, not later: the app quits next. If it cannot be saved, it does not quit.
        guard let data = try? JSONSerialization.data(withJSONObject: ["items": items, "at": now]),
              SBFiles.writeAtomic(data, SBPaths.restart) else {
            return (false, "Could not save the list of open sessions in \(SBPaths.data), so Switchboard did not restart.")
        }
        guard saveNow(wait: true) else {
            return (false, "Could not save the session list (\(SBPaths.registry)), so Switchboard did not restart.")
        }
        return (true, "Remembered \(items.count).")
    }

    /// Sessions marked open whose terminal is gone (the app that quit took them along).
    private func markStaleClosed(reason: String) {
        let live = Set(SessionsAPI.terminalList().map(\.id))
        for (k, var e) in reg.sessions where e.isOpen && !live.contains(e.surface_id ?? "") {
            e.open = false
            e.closed_at = now
            e.closed_reason = reason
            e.opening_at = nil
            e.screen = nil
            e.state = stateOf(e)
            reg.sessions[k] = e
        }
    }

    /// After a restart: reopen every session that was open, with its tabs. A list of what
    /// could not be reopened is left next to the saved list.
    func restoreAfterRestart(skipping handedOver: Set<String> = []) async -> (Bool, String) {
        guard let j = SBFiles.readJSON(SBPaths.restart) as? [String: Any],
              now - ((j["at"] as? NSNumber)?.doubleValue ?? 0) <= 600 else { return (true, "Nothing to restore.") }
        // Sessions whose terminals were handed over still run: nothing to reopen.
        let items = ((j["items"] as? [[String: Any]]) ?? []).filter { !handedOver.contains($0["k"] as? String ?? "") }
        markStaleClosed(reason: "restart")
        var n = 0
        var failed: [String] = []
        var waiting = 0
        for it in items {
            let k = it["k"] as? String ?? ""
            let e = reg.sessions[k]
            var ok = false, msg = "", sf: String?
            if let e, e.agent == "shell", e.pinned != nil {
                // A pinned shell: its own row again, running its command (lazygit) again.
                (ok, msg, sf) = openShellPin(e.key, focus: false)
            } else if it["shell"] as? Bool == true || e?.agent == "shell" {
                (ok, msg, sf) = newShell(it["cwd"] as? String, focus: false)
                // The new shell has its own row: it takes the old row's name, class and labels.
                if ok, let e, let sf, reg.sessions[e.key]?.isOpen != true,
                   let newKey = reg.sessions.first(where: { $0.value.surface_id == sf })?.key, newKey != e.key {
                    update(newKey) { x in
                        if e.custom_name == true { x.name = e.name; x.custom_name = true }
                        x.cls = e.cls ?? x.cls
                        x.labels = e.labels ?? x.labels
                        x.was = e.key
                    }
                    reg.sessions.removeValue(forKey: e.key)
                }
            } else if let e, e.isOpen {
                (ok, msg) = (true, "Already open.")
            } else if let e {
                // The Claude of the app that just quit may still be exiting: give it a moment.
                for _ in 0..<20 where runningElsewhere(e.key) != nil { try? await Task.sleep(nanoseconds: 250_000_000) }
                (ok, msg, sf) = openEntry(e.key, focus: false, split: it["split"] as? Bool ?? false)
                if !ok, let pid = runningElsewhere(e.key) {
                    // Its old program still runs outside (a holder from before that the new copy
                    // did not reach): resume it once that program stops, instead of "not running".
                    resumeWhenStopped(e.key, pid: pid, split: it["split"] as? Bool ?? false, tabs: it["tabs"] as? [String] ?? [])
                    waiting += 1
                    publish()
                    continue
                }
                if !ok && msg == "No way to resume this session." {
                    // Nothing to resume yet (a new conversation, an agent without an id): start fresh there.
                    (ok, msg, sf) = e.agent == "claude" ? newClaude(e.login_dir ?? "~/.claude", focus: false, cwd: e.cwd)
                                                        : newShell(e.cwd, focus: false)
                }
            } else {
                msg = "It is no longer in the list."
            }
            if ok {
                n += 1
                for cwd in it["tabs"] as? [String] ?? [] {
                    if let sf { _ = SessionsAPI.openTab(cwd: SBPaths.expand(cwd), input: nil, env: [:], focus: false, tabOf: sf) }
                }
            } else {
                failed.append("\(e?.name ?? (k.isEmpty ? (it["cwd"] as? String ?? "?") : k)): \(msg)")
            }
            publish()
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        try? FileManager.default.removeItem(atPath: SBPaths.restart)
        save()
        let later = waiting == 0 ? "" : " \(waiting) more reopen when their old programs stop."
        if !failed.isEmpty {
            SBFiles.writeJSON(["failed": failed, "items": items, "at": now], SBPaths.restart + ".failed")
            return (false, "Reopened \(n).\(later) Could not reopen: " + failed.joined(separator: "; "))
        }
        return (true, "Reopened \(n).\(later)")
    }

    /// Sessions that wait for their old program to stop before they reopen (resumeWhenStopped).
    private(set) var waitingToResume: [String: Int] = [:]

    /// After a restart, a session was not reopened because its old program still runs outside
    /// Switchboard (in a holder the new copy did not reach). Watch that program; once it stops,
    /// resume the session once, with the same conversation, login and folder. Gives up after
    /// 15 minutes (the holder waits at most SBHandoff.holderWait).
    private func resumeWhenStopped(_ k: String, pid: Int, split: Bool, tabs: [String]) {
        guard waitingToResume[k] == nil else { return }
        waitingToResume[k] = pid
        let name = reg.sessions[k]?.name ?? k
        SessionSwitchLog.line("“\(name)” waits for its old program (pid \(pid)) to stop, then reopens.")
        restartNote(k, "Waits for its old program to stop, then reopens.", for: 15 * 60)
        Task { @MainActor in
            defer { self.waitingToResume.removeValue(forKey: k) }
            let until = self.now + 15 * 60
            while SBProcesses.isAlive(pid), self.now < until {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !SBProcesses.isAlive(pid) else {
                self.restartNote(k, "Did not reopen: its old program (pid \(pid)) still runs outside Switchboard.")
                return
            }
            // Opened, closed for good, parked or archived meanwhile: leave it as it is.
            guard let e = self.reg.sessions[k], !e.isOpen, e.parked != true, e.archived != true,
                  self.now - (e.opening_at ?? 0) >= 25 else { self.restartNote(k, nil); return }
            // Another program of the same conversation took over meanwhile: wait no longer.
            if let other = self.runningElsewhere(k) {
                self.restartNote(k, "Did not reopen: it runs outside Switchboard (pid \(other)).")
                return
            }
            let r = self.openEntry(k, focus: false, split: split)
            if r.ok, let sf = r.surface {
                for cwd in tabs { _ = SessionsAPI.openTab(cwd: SBPaths.expand(cwd), input: nil, env: [:], focus: false, tabOf: sf) }
            }
            SessionSwitchLog.line("“\(name)” \(r.ok ? "reopened after its old program stopped" : "did not reopen: \(r.message)")")
            self.restartNote(k, r.ok ? nil : "Did not reopen after its old program stopped: \(r.message)")
        }
    }
}
