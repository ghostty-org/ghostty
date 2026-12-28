import Foundation

/// Other machines that run Claude sessions for you (a Linux box): an ssh host each,
/// listed in machines.json in Switchboard's data folder:
///
///     {"machines": [{"name": "devbox"}]}
///
/// Claude runs on that machine, next to its files, in a tmux session that outlives the
/// connection: it keeps working when the Mac sleeps, loses the network or restarts
/// Switchboard. One of Switchboard's terminals shows it over ssh, so reading its screen,
/// typing and the sidebar work as for a session here. Its conversation comes back to the
/// Mac when both sync their projects folder (Syncthing), so names, summaries,
/// links and search work too.
///
/// Switchboard installs a small helper there (~/.local/bin/switchboard-remote) that starts,
/// attaches to and stops those tmux sessions. Codex, Grok and Antigravity run there the same way.
/// Optional keys for checks: "ssh" (the host, if not the name), "claude" (a stand-in program),
/// "tmux" (the tmux server's name), "projects" (Claude's projects folder there, instead of
/// ~/.claude/projects), "agents" (a folder of stand-ins for codex, grok and agy) and
/// "agent_home" (the folder that has their .codex, .grok and .gemini, instead of the home folder).
enum SBMachines {
    struct Machine: Codable, Equatable {
        let name: String
        var ssh: String? = nil
        var claude: String? = nil
        var tmux: String? = nil
        /// Claude's projects folder there, from its home (checks use their own).
        var projects: String? = nil
        var agents: String? = nil
        var agent_home: String? = nil
        /// false: no server for the phone there (SBServe). Its port, when not 4480.
        var serve: Bool? = nil
        var serve_port: Int? = nil
        /// This Mac itself (SBLocalTmux): the helper runs here, with no ssh.
        var local: Bool? = nil
        var host: String { ssh ?? name }
        var isLocal: Bool { local == true }
    }

    static var path: String { SBPaths.data + "/machines.json" }

    private static var cache: (mtime: Double, list: [Machine]) = (-1, [])
    static var all: [Machine] {
        let m = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        if m != cache.mtime {
            struct File: Codable { let machines: [Machine] }
            let list = FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode(File.self, from: $0) }?.machines ?? []
            cache = (m, list.filter { !$0.name.isEmpty && $0.name.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil })
        }
        return cache.list
    }

    static func named(_ n: String?) -> Machine? { n.flatMap { n in all.first { $0.name == n } } }

    // MARK: Talking to a machine

    /// What the last look at each machine found (for the new-session form).
    struct Status { var ok: Bool; var message: String; var at: Double; var home: String? }
    @MainActor static var status: [String: Status] = [:]
    /// The helper is up to date there (this run of Switchboard put it there, or saw it).
    @MainActor private static var installed = Set<String>()

    /// Run a command there (no terminal), with `input` on its stdin.
    static func run(_ m: Machine, _ remote: String, input: Data? = nil, timeout: Double = 25) async -> (status: Int32, out: String) {
        await run(m, remote, feed: input.map { data in { h in try? h.write(contentsOf: data) } }, timeout: timeout)
    }

    /// `feed` writes what goes to the command's input (on a background queue); the input closes after it.
    static func run(_ m: Machine, _ remote: String, feed: (@Sendable (FileHandle) -> Void)?, timeout: Double = 25) async -> (status: Int32, out: String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                if m.isLocal {
                    // This Mac: the same command in bash, in the home folder (as ssh starts it there).
                    p.executableURL = URL(fileURLWithPath: "/bin/bash")
                    p.arguments = ["-c", remote]
                    p.currentDirectoryURL = URL(fileURLWithPath: SBPaths.home)
                    p.environment = SBLocalTmux.environment
                } else {
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                    p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-o", "ControlPath=none", m.host, "--", remote]
                }
                let out = Pipe(), inp = Pipe()
                p.standardOutput = out
                p.standardError = out
                p.standardInput = feed == nil ? FileHandle.nullDevice : inp
                do { try p.run() } catch { cont.resume(returning: (-1, "ssh did not start: \(error.localizedDescription)")); return }
                if let feed {
                    DispatchQueue.global().async {
                        feed(inp.fileHandleForWriting)
                        try? inp.fileHandleForWriting.close()
                    }
                }
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                killer.cancel()
                cont.resume(returning: (p.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }

    /// Make sure the machine answers and has the current helper. Remembers what it found.
    @MainActor
    static func prepare(_ m: Machine, force: Bool = false) async -> Status {
        if !force, installed.contains(m.name), let s = status[m.name], s.ok, Date().timeIntervalSince1970 - s.at < 120 { return s }
        let script = helper.replacingOccurrences(of: "__VERSION__", with: String(helperVersion))
            .replacingOccurrences(of: "__GITINFO__", with: SBWorktree.script)
            .replacingOccurrences(of: "__RECEIVE__", with: moveReceive)
            .replacingOccurrences(of: "__MOVEPREP__", with: movePrep)
            .replacingOccurrences(of: "__AGYMOVE__", with: agyMove)
        // Install only when the one there is older or missing: two Switchboards of different builds
        // must not replace each other's. Print the home folder either way.
        let remote = "v=$(.local/bin/switchboard-remote version 2>/dev/null); "
            + "if ! [ \"${v:-0}\" -ge \(helperVersion) ] 2>/dev/null; then mkdir -p .local/bin && cat > .local/bin/switchboard-remote.new "
            + "&& chmod +x .local/bin/switchboard-remote.new && mv .local/bin/switchboard-remote.new .local/bin/switchboard-remote; "
            + "else cat >/dev/null; fi; command -v tmux >/dev/null || echo NO-TMUX; echo \"HOME=$HOME\""
        let r = await run(m, remote, input: Data(script.utf8))
        let home = r.out.split(separator: "\n").last(where: { $0.hasPrefix("HOME=") }).map { String($0.dropFirst(5)) }
        var s: Status
        if r.status == 0, r.out.contains("NO-TMUX") {
            let how = m.isLocal ? "This Mac has no tmux. Install it with Homebrew (brew install tmux)." : "\(m.name) has no tmux. Install it there (sudo pacman -S tmux)."
            s = Status(ok: false, message: how, at: Date().timeIntervalSince1970, home: home)
        } else if r.status == 0, home != nil {
            s = Status(ok: true, message: "", at: Date().timeIntervalSince1970, home: home)
            installed.insert(m.name)
            Task { await installCommand(m) }
        } else {
            let why = r.out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map(String.init) ?? "no answer"
            s = Status(ok: false, message: m.isLocal ? "Switchboard could not put its tmux helper on this Mac (\(why))." : "\(m.name) does not answer over ssh (\(why)).",
                       at: Date().timeIntervalSince1970, home: nil)
        }
        status[m.name] = s
        return s
    }

    /// The `switchboard` command (scripts/switchboard) for the sessions there: it lists, reads, sends to
    /// and starts sessions through this Mac, over ssh back to it. ~/.config/switchboard/cli.json there
    /// names every Mac that set it up (their Tailscale names), this one first. Once per run, and only the real app: a test copy must not
    /// point that machine's sessions at itself.
    @MainActor private static var commandInstalled = Set<String>()
    @MainActor static func installCommand(_ m: Machine) async {
        guard !m.isLocal, !commandInstalled.contains(m.name), ProcessInfo.processInfo.environment["SWITCHBOARD_DATA"] == nil else { return }
        let path = Bundle.main.path(forResource: "switchboard-cli", ofType: nil) ?? SBPaths.home + "/.local/bin/switchboard"
        guard let script = FileManager.default.contents(atPath: path) else { return }
        commandInstalled.insert(m.name)
        guard let mac = await Task.detached(priority: .utility, operation: { thisMacOnTailscale() }).value else { commandInstalled.remove(m.name); return }
        // `_add-mac` puts this Mac first in cli.json and keeps the other Macs, so the command there
        // tries the next Mac when this one sleeps (Calvin, 2026-12-27: "O-2: Agree. do it.").
        let remote = "mkdir -p .local/bin .config/switchboard "
            + "&& cat > .local/bin/switchboard.new && chmod +x .local/bin/switchboard.new && mv .local/bin/switchboard.new .local/bin/switchboard "
            + "&& .local/bin/switchboard _add-mac \(shq(mac))"
        let r = await run(m, remote, input: script)
        if r.status != 0 { commandInstalled.remove(m.name) }
    }

    /// This Mac's name on Tailscale (calvins-mbp-16-m5): the name the other machines reach it by.
    nonisolated static func thisMacOnTailscale() -> String? {
        guard let r = SBRemote.runTailscale(["status", "--json", "--peers=false"]), r.code == 0,
              let j = try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [String: Any],
              let me = j["Self"] as? [String: Any] else { return nil }
        if let dns = (me["DNSName"] as? String)?.split(separator: ".").first, !dns.isEmpty { return String(dns) }
        return (me["HostName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Put a file there, in the helper's folder (~/.cache/switchboard/<name>). Returns its path there.
    static func upload(_ m: Machine, _ data: Data, name: String, home: String) async -> String? {
        let dir = ".cache/switchboard/" + (name as NSString).deletingLastPathComponent
        // A big file (a video from the phone) takes a while over ssh: about 2 s per MB at the slowest.
        let r = await run(m, "mkdir -p \(shq(dir)) && cat > \(shq(".cache/switchboard/" + name))", input: data,
                          timeout: max(60, Double(data.count) / 500_000))
        return r.status == 0 ? home + "/.cache/switchboard/" + name : nil
    }

    /// Put a file of this Mac there, read from disk a piece at a time (a video can be large).
    /// `progress` gets the bytes sent so far, on the main queue. Returns its path there.
    static func upload(_ m: Machine, file: URL, name: String, home: String, progress: @escaping @MainActor (Int64) -> Void) async -> String? {
        guard let reader = try? FileHandle(forReadingFrom: file) else { return nil }
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let dir = ".cache/switchboard/" + (name as NSString).deletingLastPathComponent
        // A failed read or write stops the copy, and then the size there is not the size here.
        let path = shq(".cache/switchboard/" + name)
        let remote = "mkdir -p \(shq(dir)) && cat > \(path) && [ \"$(wc -c < \(path) | tr -d ' ')\" = \(size) ]"
        let r = await run(m, remote, feed: { h in
            var sent: Int64 = 0
            while let chunk = try? reader.read(upToCount: 1 << 20), !chunk.isEmpty {
                guard (try? h.write(contentsOf: chunk)) != nil else { break }
                sent += Int64(chunk.count)
                let now = sent
                DispatchQueue.main.async { MainActor.assumeIsolated { progress(now) } }
            }
            try? reader.close()
        }, timeout: max(60, Double(size) / 500_000))
        return r.status == 0 ? home + "/.cache/switchboard/" + name : nil
    }

    /// End a session's Claude there (its conversation stays).
    static func stop(_ m: Machine, sid: String) async {
        _ = await run(m, envPrefix(m) + ".local/bin/switchboard-remote stop \(sid)")
    }

    /// The conversations that run there now (also with no terminal of Switchboard on them).
    /// It also learns the aliases there (see `alias`).
    static func running(_ m: Machine) async -> Set<String>? {
        let r = await run(m, envPrefix(m) + ".local/bin/switchboard-remote list", timeout: 12)
        guard r.status == 0 else { return nil }
        var found: [String: String] = [:]
        var named: [String: String] = [:]
        let ids = Set(r.out.split(separator: "\n").compactMap { l -> String? in
            let w = l.split(separator: " ").map(String.init)
            if w.count == 3, w[0] == "alias", SBBackground.isUUID(w[1]), SBBackground.isUUID(w[2]) { found[w[1]] = w[2]; return nil }
            if w.count >= 3, w[0] == "title", SBBackground.isUUID(w[1]) { named[w[1]] = w[2...].joined(separator: " "); return nil }
            let id = w.first ?? ""
            return SBBackground.isUUID(id) ? id : nil
        })
        aliasLock.lock()
        aliases[m.host] = found
        titles[m.host] = named
        aliasLock.unlock()
        return ids
    }

    /// Antigravity's own name for a conversation there (its /rename), by host and id.
    nonisolated(unsafe) private static var titles: [String: [String: String]] = [:]
    static func title(host: String, _ id: String?) -> String? {
        guard let id else { return nil }
        aliasLock.lock()
        defer { aliasLock.unlock() }
        return titles[host]?[id]
    }

    /// Codex, Grok and Antigravity cannot start on an id Switchboard gives them: their tmux
    /// session starts on one Switchboard makes, and the helper there finds the agent's own
    /// conversation id once it runs (after /rename). That id names the tmux session from then on.
    /// By host: Switchboard's id → the agent's. Read off the main thread (the process scan).
    nonisolated(unsafe) private static var aliases: [String: [String: String]] = [:]
    private static let aliasLock = NSLock()

    /// The agent's own conversation id for the id Switchboard started it with, once known.
    static func alias(host: String, _ id: String) -> String? {
        aliasLock.lock()
        defer { aliasLock.unlock() }
        return aliases[host]?[id]
    }

    /// The work trees of these folders there (see SBWorktree.script), by folder as given.
    static func worktrees(_ m: Machine, folders: [String]) async -> [String: SBWorktree.Info] {
        guard !folders.isEmpty else { return [:] }
        let r = await run(m, envPrefix(m) + ".local/bin/switchboard-remote gitinfo " + folders.map(shq).joined(separator: " "), timeout: 30)
        guard r.status == 0 else { return [:] }
        var out: [String: SBWorktree.Info] = [:]
        for chunk in r.out.components(separatedBy: "\n@").map({ $0.hasPrefix("@") ? String($0.dropFirst()) : $0 }) {
            guard let nl = chunk.firstIndex(of: "\n") else { continue }
            let folder = String(chunk[..<nl])
            if let info = SBWorktree.parse(String(chunk[chunk.index(after: nl)...])) { out[folder] = info }
        }
        return out
    }

    /// The changes in a work tree there, for Changes (SBWorktree.diffScript, sent with the command).
    static func diff(_ m: Machine, _ args: [String]) async -> String? {
        let r = await run(m, "bash -s -- " + args.map(shq).joined(separator: " "), input: Data(SBWorktree.diffScript.utf8), timeout: 60)
        return r.status == 0 ? r.out : nil
    }

    /// Write a file there (a path relative to its home, or absolute).
    static func put(_ m: Machine, _ data: Data, to path: String, timeout: Double = 120) async -> Bool {
        let dir = (path as NSString).deletingLastPathComponent
        let r = await run(m, "mkdir -p \(shq(dir)) && cat > \(shq(path))", input: data, timeout: timeout)
        return r.status == 0
    }

    /// A file there (a path relative to its home, or absolute), as it is: nil when it is not there.
    static func fetch(_ m: Machine, _ path: String, timeout: Double = 300) async -> Data? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-o", "ControlPath=none", m.host, "--", "cat " + shq(path)]
                let out = Pipe()
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch { cont.resume(returning: nil); return }
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                killer.cancel()
                cont.resume(returning: p.terminationStatus == 0 ? data : nil)
            }
        }
    }

    /// A conversation's file there (the newest, when two project folders have one): its path and
    /// what is in it.
    static func transcript(_ m: Machine, sid: String) async -> (path: String, data: Data)? {
        guard SBBackground.isUUID(sid) else { return nil }
        let dirs = m.projects.map { [shq($0)] } ?? [".claude*/projects"]
        let r = await run(m, "ls -t " + dirs.map { "\($0)/*/\(sid).jsonl" }.joined(separator: " ") + " 2>/dev/null | head -1", timeout: 15)
        let path = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard r.status == 0, !path.isEmpty, !path.contains("\n"), let data = await fetch(m, path) else { return nil }
        return (path, data)
    }

    /// Run the helper there with these arguments; its output.
    static func helperRun(_ m: Machine, _ args: [String], timeout: Double = 120) async -> (status: Int32, out: String) {
        await run(m, envPrefix(m) + ".local/bin/switchboard-remote " + args.map(shq).joined(separator: " "), timeout: timeout)
    }

    /// Here, before a session moves to another machine: what its work tree is, and in `out` its
    /// commits that no remote has (a git bundle), its uncommitted changes (a patch) and its new
    /// files (a tar). $1: its folder, $2: the folder for those files. Prints key=value lines,
    /// or ERR=why.
    static let movePrep = #"""
export GIT_OPTIONAL_LOCKS=0
cd "$1" 2>/dev/null || { echo "ERR=The folder $1 is gone."; exit 0; }
top=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "ERR=$1 is not in a git work tree, so there is no work tree to move."; exit 0; }
cd "$top" || exit 0
br=$(git rev-parse --abbrev-ref HEAD)
[ "$br" = HEAD ] && { echo "ERR=$top is not on a branch."; exit 0; }
url=$(git remote get-url origin 2>/dev/null) || { echo "ERR=$top has no origin, so the other machine cannot get its history."; exit 0; }
common=$(cd "$(git rev-parse --git-common-dir)" && pwd)
main=${common%/.git}
def=$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null); [ -n "$def" ] || def=origin/master
if [ "$top" = "$main" ] && [ "$br" = "${def#origin/}" ]; then
  echo "ERR=It works in the shared checkout $top on $br, where its changes are mixed with other sessions' changes. Put its work in a slot first (simplero-slot)."; exit 0
fi
mkdir -p "$2"
# Forget branches that are gone from origin (a merged PR's branch): their commits are not on
# origin any more, so they go in the bundle, and the bundle does not lean on them.
git fetch -q --prune origin 2>/dev/null
n=$(git rev-list --count HEAD --not --remotes 2>/dev/null || echo 0)
b=0
if [ "$n" -gt 0 ]; then git bundle create "$2/commits.bundle" "refs/heads/$br" --not --remotes >/dev/null 2>&1 && b=1 || { echo "ERR=Could not pack its $n commits."; exit 0; }; fi
git diff --binary HEAD > "$2/changes.patch" 2>/dev/null
p=0; [ -s "$2/changes.patch" ] && p=1
u=0
if [ -n "$(git ls-files --others --exclude-standard | head -1)" ]; then
  # No ._ files with the Mac's extended attributes (COPYFILE_DISABLE, --no-xattrs).
  git ls-files -z --others --exclude-standard | COPYFILE_DISABLE=1 tar --no-xattrs --null -T - -czf "$2/new.tgz" 2>/dev/null && u=1
fi
echo "top=$top"; echo "branch=$br"; echo "head=$(git rev-parse HEAD)"; echo "url=$url"; echo "main=$main"
echo "commits=$n"; echo "bundle=$b"; echo "patch=$p"; echo "new=$u"
"""#

    /// Where a session moves to (another machine, or this Mac): its branch with the commits from
    /// the bundle, then its uncommitted changes and new files, in a new work tree ~/wt/<branch>
    /// of the same repository, with the main checkout's dev files (.env, keys). $1: the main
    /// checkout (~/…), $2: the branch, $3: its last commit, $4: origin's address, $5: the folder
    /// with the files (removed after). Prints WT= and BRANCH=, or ERR=why. Bash 3 (the Mac's).
    static let moveReceive = #"""
sb_expand() { case "$1" in "~") echo "$HOME" ;; "~/"*) echo "$HOME/${1#\~/}" ;; *) echo "$1" ;; esac; }
main="$(sb_expand "$1")"; br="$2"; head="$3"; url="$4"; in="$(sb_expand "$5")"
fail() { echo "ERR=$1"; rm -rf "$in"; exit 0; }
# The same repository, whatever the address form: git@github.com:o/r.git = https://github.com/o/r
repo_id() { local u="${1%/}"; u="${u%.git}"; u="${u#*://}"; u="${u#*@}"; u="${u/://}"; printf '%s' "$u" | tr '[:upper:]' '[:lower:]'; }
[ -e "$main/.git" ] || fail "There is no git checkout $1 on $(hostname)."
cd "$main" || fail "Could not open $1 on $(hostname)."
there="$(git remote get-url origin 2>/dev/null)"
[ "$(repo_id "$there")" = "$(repo_id "$url")" ] || fail "$1 on $(hostname) is another repository ($there, not $url)."
git fetch -q origin 2>/dev/null
if [ -f "$in/commits.bundle" ]; then
  git fetch -q "$in/commits.bundle" "+refs/heads/$br:refs/switchboard/incoming" 2>/dev/null || fail "Could not read its commits."
fi
git cat-file -e "$head^{commit}" 2>/dev/null || fail "Its last commit is neither in the bundle nor on origin."
b="$br"
if git show-ref -q --verify "refs/heads/$b"; then
  # The branch is here already: take it forward when it is behind and not checked out, else a new name.
  if git merge-base --is-ancestor "refs/heads/$b" "$head" && ! git worktree list --porcelain | grep -qx "branch refs/heads/$b"; then
    git branch -q -f "$b" "$head"
  else
    b="$br-moved-$(date +%m%d-%H%M)"; git branch -q "$b" "$head"
  fi
else
  git branch -q "$b" "$head"
fi
mkdir -p "$HOME/wt"
wt="$HOME/wt/$b"; n=2; while [ -e "$wt" ]; do wt="$HOME/wt/$b-$n"; n=$((n+1)); done
git worktree add -q "$wt" "$b" 2>/dev/null || fail "Could not make the work tree $wt."
cd "$wt" || fail "Could not open $wt."
if [ -s "$in/changes.patch" ]; then git apply --whitespace=nowarn "$in/changes.patch" 2>/dev/null || fail "Its uncommitted changes did not apply in $wt."; fi
[ -f "$in/new.tgz" ] && tar -xzf "$in/new.tgz" -C "$wt"
for f in .env .env.local config/master.key; do [ -f "$main/$f" ] && [ ! -e "$wt/$f" ] && cp -p "$main/$f" "$wt/$f"; done
for f in "$main"/config/credentials/*.key; do [ -f "$f" ] || continue; r="${f#$main/}"; [ -e "$wt/$r" ] || { mkdir -p "$(dirname "$wt/$r")"; cp -p "$f" "$wt/$r"; }; done
git -C "$main" update-ref -d refs/switchboard/incoming 2>/dev/null
rm -rf "$in"
echo "WT=$wt"; echo "BRANCH=$b"
"""#

    /// An Antigravity conversation that moves between machines. Its files are in agy's folder
    /// (~/.gemini/antigravity-cli): conversations/<id>.db, brain/<id>/, annotations/<id>.pbtxt
    /// and its row in conversation_summaries.db (its /rename title). agy keeps the folder it
    /// worked in (its workspace) in the conversation, and its shell runs there, not in the folder
    /// agy starts in: so unpack changes that folder to this machine's (see repath).
    /// $1: the step, $2: agy's folder, $3: the conversation id, $4: the folder for the files,
    /// $5: the folder of a stand-in agy (checks), with its "/", $6…: (unpack) old=new folders.
    /// Prints key=value lines, or ERR=why. Bash 3 (the Mac's) and python3.
    ///   check            agy is there and signed in (OK=1, or ERR=noagy / ERR=signin / ERR=failed, WHY=)
    ///   pack             agy no longer runs it: its files in $4/agy.tgz
    ///   unpack           $4/agy.tgz into agy's folder (a copy that was there goes aside, not away),
    ///                    its folders changed from each old to its new one (REPATHED=how many places)
    ///   retire           where it was, after it moved: its files go aside for 14 days
    static let agyMove = #"""
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
op="$1"; A="$2"; id="${3:-}"; d="${4:-}"; bin="${5:-}"
if [ "$op" != check ]; then
  case "$id" in ""|*[!A-Za-z0-9-]*) echo "ERR=Bad conversation id."; exit 0 ;; esac
fi
# A process has agy's lock of the conversation open: agy runs it.
sb_held() {
  [ -e "$1" ] || return 1
  if [ -d /proc/self/fd ]; then
    for f in /proc/[0-9]*/fd/*; do [ "$(readlink "$f" 2>/dev/null)" = "$1" ] && return 0; done
    return 1
  fi
  lsof -t -- "$1" >/dev/null 2>&1
}
# Its files out of agy's folder, into $3 (kept, not deleted).
sb_aside() {
  for f in "conversations/$2.db" "conversations/$2.db-wal" "conversations/$2.db-shm" "brain/$2" "annotations/$2.pbtxt"; do
    [ -e "$1/$f" ] || continue
    mkdir -p "$3/$(dirname "$f")" && mv "$1/$f" "$3/$f"
  done
}
# Its row of conversation_summaries.db: to the file $3 (python's JSON), and out of the table when $4 is "drop".
sb_row() {
  python3 - "$1" "$2" "$3" "${4:-}" 2>/dev/null <<'ROW'
import base64, json, os, sqlite3, sys
a, cid, out, drop = sys.argv[1:5]
s = a + "/conversation_summaries.db"
row = None
if os.path.exists(s):
    c = sqlite3.connect(s, timeout=10)
    c.row_factory = sqlite3.Row
    r = c.execute("select * from conversation_summaries where conversation_id = ?", (cid,)).fetchone()
    if r:
        row = {k: (["b64", base64.b64encode(r[k]).decode()] if isinstance(r[k], bytes) else r[k]) for k in r.keys()}
        if drop == "drop":
            c.execute("delete from conversation_summaries where conversation_id = ?", (cid,))
            c.commit()
os.makedirs(os.path.dirname(out), exist_ok=True)
json.dump(row, open(out, "w"))
ROW
}
case "$op" in
check)
  command -v "${bin}agy" >/dev/null 2>&1 || { echo "ERR=noagy"; exit 0; }
  # /usage: no model turn, about a second. Signed out, it says so (or waits for a sign-in).
  cd "$HOME" && AGY_CLI_DISABLE_AUTO_UPDATE=true python3 - "${bin}agy" <<'CHECK'
import json, re, subprocess, sys
try:
    out = subprocess.run([sys.argv[1], "-p", "/usage", "--output-format", "json"], stdin=subprocess.DEVNULL,
                         capture_output=True, text=True, timeout=45).stdout
except subprocess.TimeoutExpired:
    print("ERR=signin"); sys.exit()
except Exception:
    print("ERR=noagy"); sys.exit()
for line in reversed(out.splitlines()):
    line = line.strip()
    if not line.startswith("{"):
        continue
    try:
        j = json.loads(line)
    except Exception:
        continue
    if "status" not in j:
        continue
    if j["status"] == "SUCCESS":
        print("OK=1")
    else:
        err = " ".join(str(j.get("error") or "").split())
        auth = re.search(r"UNAUTHENTICATED|authentication|invalid_grant|not signed in|sign in", err, re.I)
        print("ERR=" + ("signin" if auth else "failed")); print("WHY=" + err[:160])
    sys.exit()
print("ERR=failed"); print("WHY=no answer")
CHECK
  ;;
pack)
  [ -f "$A/conversations/$id.db" ] || { echo "ERR=Its conversation is not in $A."; exit 0; }
  # agy must have ended (Switchboard stopped it): it must not write while the files are copied.
  i=0
  while sb_held "$A/presence/$id.lock"; do
    i=$((i + 1)); [ "$i" -ge 60 ] && { echo "ERR=agy still runs it, so it did not move."; exit 0; }
    sleep 0.25
  done
  rm -rf "$d"; mkdir -p "$d/stage/conversations" || { echo "ERR=Could not make $d."; exit 0; }
  # One file with everything (agy keeps a write-ahead log next to it).
  python3 - "$A/conversations/$id.db" "$d/stage/conversations/$id.db" 2>/dev/null <<'COPY' || { echo "ERR=Could not read its conversation."; rm -rf "$d"; exit 0; }
import sqlite3, sys
s = sqlite3.connect(sys.argv[1], timeout=10)
t = sqlite3.connect(sys.argv[2])
s.backup(t)
t.close(); s.close()
COPY
  sb_row "$A" "$id" "$d/stage/summary.json"
  more=""
  [ -d "$A/brain/$id" ] && more="brain/$id"
  [ -f "$A/annotations/$id.pbtxt" ] && more="$more annotations/$id.pbtxt"
  # No ._ files with the Mac's extended attributes (COPYFILE_DISABLE, --no-xattrs).
  COPYFILE_DISABLE=1 tar --no-xattrs -czf "$d/agy.tgz" -C "$d/stage" conversations summary.json ${more:+-C "$A" $more} 2>/dev/null \
    || { echo "ERR=Could not pack its conversation."; rm -rf "$d"; exit 0; }
  rm -rf "$d/stage"
  echo "OK=1"; echo "size=$(wc -c < "$d/agy.tgz" | tr -d ' ')"
  ;;
unpack)
  [ -f "$d/agy.tgz" ] || { echo "ERR=Its conversation did not arrive."; exit 0; }
  sb_held "$A/presence/$id.lock" && { echo "ERR=agy runs this conversation here already."; rm -rf "$d"; exit 0; }
  mkdir -p "$d/x" && tar -xzf "$d/agy.tgz" -C "$d/x" 2>/dev/null && [ -f "$d/x/conversations/$id.db" ] \
    || { echo "ERR=Could not unpack its conversation."; rm -rf "$d"; exit 0; }
  # Its workspace (the folder its shell runs in) is the old machine's: this machine's folder instead.
  if [ $# -gt 5 ]; then
    shift 5
    python3 - "$d/x/conversations/$id.db" "$d/x/summary.json" "$@" 2>/dev/null <<'REPATH' || echo "REPATHED=failed"
# agy keeps its workspace (file:///home/calvin/Simplero) in protobuf blobs: change the whole strings that
# are an old folder, or a path or file:// URI in one, to the new folder. Only those bytes and the lengths
# around them change. $1: the conversation's .db, $2: its summaries row (JSON), $3…: old=new folders.
import base64, json, sqlite3, sys
db, sj = sys.argv[1], sys.argv[2]
maps = []
for a in sys.argv[3:]:
    o, _, n = a.partition("=")
    o, n = o.rstrip("/"), n.rstrip("/")
    if o.startswith("/") and n.startswith("/") and o != n:
        maps.append((o, n))

def path(s):
    for pre in ("file://", ""):
        if s.startswith(pre):
            rest = s[len(pre):]
            for o, n in maps:
                if rest == o or rest.startswith(o + "/"):
                    return pre + n + rest[len(o):]
    return None

def varint(b, i):
    r = sh = 0
    while True:
        x = b[i]; i += 1; r |= (x & 0x7f) << sh; sh += 7
        if x < 0x80: return r, i
        if sh > 63: raise ValueError

def enc(v):
    out = bytearray()
    while True:
        x = v & 0x7f; v >>= 7
        if not v: out.append(x); return bytes(out)
        out.append(x | 0x80)

def msg(b, depth=0):
    # b as a message with its paths changed; b itself when nothing changes; None: not a message.
    i, n, parts, changed = 0, len(b), [], False
    try:
        while i < n:
            s = i
            k, i = varint(b, i)
            tag = b[s:i]
            f, t = k >> 3, k & 7
            if f == 0: return None
            if t == 0: _, i = varint(b, i)
            elif t == 1: i += 8
            elif t == 5: i += 4
            elif t == 2:
                l, j = varint(b, i)
                if j + l > n: return None
                i = j + l
                new = field(b[j:i], depth)
                if new is not None:
                    parts += [tag, enc(len(new)), new]; changed = True
                    continue
            else: return None
            if i > n: return None
            parts.append(b[s:i])
    except (IndexError, ValueError):
        return None
    return b"".join(parts) if changed else b

def field(sub, depth):
    # A length-delimited field's new bytes, or None when it stays: a path string, or a message with one.
    try:
        p = path(sub.decode("utf-8"))
        if p is not None: return p.encode("utf-8")
    except UnicodeDecodeError:
        pass
    if sub and depth < 40:
        m = msg(sub, depth + 1)
        if m is not None and m is not sub: return m
    return None

def blob(b):
    m = msg(bytes(b)) if isinstance(b, (bytes, bytearray)) and b else None
    return m if m is not None and m != bytes(b) else None

n = 0
if maps:
    c = sqlite3.connect(db, timeout=10)
    for rid, data in list(c.execute("select rowid, data from trajectory_metadata_blob")):
        new = blob(data)
        if new is not None:
            c.execute("update trajectory_metadata_blob set data = ? where rowid = ?", (new, rid)); n += 1
    c.commit(); c.close()
    try:
        row = json.load(open(sj))
    except Exception:
        row = None
    if row:
        try:
            w = json.loads(row.get("workspace_uris") or "[]")
            w2 = [path(x) or x if isinstance(x, str) else x for x in w]
            if w2 != w: row["workspace_uris"] = json.dumps(w2, separators=(",", ":")); n += 1
        except Exception:
            pass
        r = row.get("raw_summary")
        if isinstance(r, list) and len(r) == 2 and r[0] == "b64":
            new = blob(base64.b64decode(r[1]))
            if new is not None: row["raw_summary"] = ["b64", base64.b64encode(new).decode()]; n += 1
        json.dump(row, open(sj, "w"))
print("REPATHED=%d" % n)
REPATH
  fi
  mkdir -p "$A/conversations" "$A/brain" "$A/annotations" || { echo "ERR=Could not write to $A."; rm -rf "$d"; exit 0; }
  # A copy from an earlier time it ran here: aside, not lost.
  sb_aside "$A" "$id" "$HOME/.cache/switchboard/agy-replaced/$id-$(date +%Y%m%d-%H%M%S)"
  mv "$d/x/conversations/$id.db" "$A/conversations/$id.db" && chmod 600 "$A/conversations/$id.db" \
    || { echo "ERR=Could not write its conversation to $A."; rm -rf "$d"; exit 0; }
  [ -d "$d/x/brain/$id" ] && mv "$d/x/brain/$id" "$A/brain/$id"
  [ -f "$d/x/annotations/$id.pbtxt" ] && mv "$d/x/annotations/$id.pbtxt" "$A/annotations/$id.pbtxt"
  # Its row with its title (agy makes the rest of it again when it resumes). No table yet: agy makes the row.
  [ -f "$A/conversation_summaries.db" ] && python3 - "$A/conversation_summaries.db" "$d/x/summary.json" 2>/dev/null <<'PUT'
import base64, json, sqlite3, sys
row = json.load(open(sys.argv[2]))
if row:
    c = sqlite3.connect(sys.argv[1], timeout=10)
    cols = [r[1] for r in c.execute("pragma table_info(conversation_summaries)")]
    keys = [k for k in row if k in cols]
    vals = [base64.b64decode(row[k][1]) if isinstance(row[k], list) and len(row[k]) == 2 and row[k][0] == "b64" else row[k] for k in keys]
    c.execute("insert or replace into conversation_summaries (%s) values (%s)" % (",".join('"%s"' % k for k in keys), ",".join("?" * len(keys))), vals)
    c.commit()
PUT
  rm -rf "$d"
  echo "OK=1"
  ;;
retire)
  to="$HOME/.cache/switchboard/agy-moved/$id-$(date +%Y%m%d-%H%M%S)"
  sb_row "$A" "$id" "$to/summary.json" drop
  sb_aside "$A" "$id" "$to"
  find "$HOME/.cache/switchboard/agy-moved" "$HOME/.cache/switchboard/agy-replaced" -mindepth 1 -maxdepth 1 -mtime +14 -exec rm -rf {} + 2>/dev/null
  echo "OK=1"
  ;;
*) echo "ERR=Unknown step $op." ;;
esac
"""#

    private static func envPrefix(_ m: Machine) -> String {
        var s = ""
        if let c = m.claude { s += "SWITCHBOARD_CLAUDE_BIN=\(shq(c)) " }
        if let t = m.tmux { s += "SWITCHBOARD_TMUX=\(shq(t)) " }
        if let a = m.agents { s += "SWITCHBOARD_AGENT_BIN=\(shq(a)) " }
        if let h = m.agent_home { s += "SWITCHBOARD_AGENT_HOME=\(shq(h)) " }
        return s
    }

    /// Quoted for a shell, always (so ~ stays ~ until the helper expands it there).
    static func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }

    /// What a terminal here runs to show the session: ssh to the machine, attach to the session
    /// (or start it: `new` with this id, `resume` an existing conversation). When the connection
    /// drops it connects again; when Claude ends, it ends.
    static func attachCommand(_ m: Machine, sid: String, login: String, folder: String, mode: String, first: String? = nil, name: String? = nil,
                              agent: String = "claude") -> String {
        // SB_NAME: the name you gave a new session, for Claude's --name there (/rename for the others).
        // SB_AGENT: Codex, Grok or Antigravity instead of Claude.
        let named = name.map { "SB_NAME=\(shq($0)) " } ?? ""
        let kind = agent == "claude" ? "" : "SB_AGENT=\(shq(agent)) "
        // This Mac: the helper runs in this terminal (no ssh), by its full path.
        let helperPath = m.isLocal ? "\"$HOME/.local/bin/switchboard-remote\"" : ".local/bin/switchboard-remote"
        var remote = envPrefix(m) + named + kind + helperPath + " attach \(sid) \(shq(login)) \(shq(folder)) \(mode)"
        if let first { remote += " " + shq(first) }
        if m.isLocal {
            // The session gets this terminal's SWITCHBOARD_SESSION, BROWSER and PATH (the tmux
            // server keeps the ones it started with). 75: detached while the agent runs (a new
            // config): attach again. The agent ended: the loop ends, the shell stays.
            // Homebrew's folders go on the PATH, in case the shell does not have them (tmux is there).
            return "while :; do PATH=\"$PATH:/opt/homebrew/bin:/usr/local/bin\" SB_PASSENV='SWITCHBOARD_SESSION BROWSER PATH' \(remote); r=$?; [ $r -eq 75 ] && continue; break; done"
        }
        // /usr/bin/ssh, not "ssh": Ghostty's shell integration wraps that name (terminfo setup),
        // which hid the session. The helper there picks a terminal type it knows.
        let ssh = "/usr/bin/ssh -tt -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o ControlPath=none \(shq(m.host)) -- \(shq(remote))"
        let again = "printf '\\n\\033[2mLost the connection to \(m.name). Connecting again in 5 s…\\033[0m\\n'"
        // 255: the connection dropped; 75: detached while Claude runs (a new config): attach again.
        return "while :; do \(ssh); r=$?; [ $r -eq 75 ] && continue; [ $r -eq 255 ] || break; \(again); sleep 5; done"
    }

    /// An ssh process that shows a session of a machine: its host and what it attaches to.
    /// `mode`: new or resume (resume: `sid` is the agent's own conversation id).
    struct Attached { let host: String; let sid: String; let login: String; let folder: String; var kind = "claude"; var mode = "" }

    static func parseAttach(_ args: [String]) -> Attached? {
        guard let first = args.first, (first as NSString).lastPathComponent == "ssh",
              let ri = args.lastIndex(where: { $0.contains("switchboard-remote attach ") }), ri >= 2, args[ri - 1] == "--" else { return nil }
        let words = shellWords(args[ri])
        guard let ai = words.firstIndex(of: "attach"), words.count >= ai + 5, SBBackground.isUUID(words[ai + 1]) else { return nil }
        let kind = words[..<ai].last(where: { $0.hasPrefix("SB_AGENT=") }).map { String($0.dropFirst(9)) } ?? "claude"
        return Attached(host: args[ri - 2], sid: words[ai + 1], login: words[ai + 2], folder: words[ai + 3], kind: kind, mode: words[ai + 4])
    }

    /// Split a command line the way a shell does ('…', "…", \x), without expanding anything.
    static func shellWords(_ s: String) -> [String] {
        var out: [String] = [], cur = "", inWord = false
        var quote: Character? = nil
        var it = s.makeIterator()
        while let c = it.next() {
            if let q = quote {
                if c == q { quote = nil } else if c == "\\" && q == "\"", let n = it.next() { cur.append(n) } else { cur.append(c) }
            } else if c == "'" || c == "\"" {
                quote = c; inWord = true
            } else if c == "\\" {
                if let n = it.next() { cur.append(n) }; inWord = true
            } else if c == " " || c == "\t" || c == "\n" {
                if inWord { out.append(cur); cur = ""; inWord = false }
            } else {
                cur.append(c); inWord = true
            }
        }
        if inWord { out.append(cur) }
        return out
    }

    // MARK: The helper on the machine

    static let helperVersion = 25

    static let helper = #"""
#!/usr/bin/env bash
# switchboard-remote: Switchboard on your Mac runs Claude sessions on this machine through
# this file. Switchboard installs it and calls it over ssh; you do not need to run it.
# Each session is a tmux session "sb-<conversation id>" on its own tmux server
# (tmux -L switchboard), so Claude keeps working when the Mac sleeps, loses the
# connection or restarts Switchboard. Switchboard's terminal attaches to it.
#   switchboard-remote attach <id> <login dir> <folder> new|resume [first-message file]
#   switchboard-remote stop <id>      end that Claude (its conversation stays)
#   switchboard-remote list           the sessions that run: <id> <last activity>
#                                     and "alias <id> <agent's id>" (see below)
# SB_AGENT=pi runs Pi (pi.dev) with Claude through Claude Code (pi-claude-code), on our id and
# with the login given (PI_CLAUDE_CODE_CONFIG_DIR), like Claude: no /rename, no id to learn.
# SB_AGENT=codex|grok|agy runs that agent instead of Claude. They cannot start on an id we
# give them, so a new one starts on an id Switchboard makes; once it shows its prompt, this
# helper types /rename <SB_NAME>, finds the agent's own conversation id, names the tmux
# session after it (alias-<our id> remembers which), then pastes the first message.
set -u
VERSION=__VERSION__
SOCK="${SWITCHBOARD_TMUX:-switchboard}"
STATE="$HOME/.cache/switchboard"
CONF="$STATE/tmux.conf"
CLAUDE_BIN="${SWITCHBOARD_CLAUDE_BIN:-claude}"
AGENT="${SB_AGENT:-claude}"
# Stand-ins for checks: a folder with codex, grok and agy, and the folder with their state.
AGENT_BIN="${SWITCHBOARD_AGENT_BIN:+$SWITCHBOARD_AGENT_BIN/}"
AHOME="${SWITCHBOARD_AGENT_HOME:-$HOME}"
mkdir -p "$STATE"
conf_new="$CONF.new"
cat > "$conf_new" <<'CONF'
# Written by switchboard-remote. tmux only keeps the session alive: no status line, no
# prefix key (Ctrl+B stays Claude's), the wheel scrolls back, a selection is copied to
# the Mac's clipboard, and Claude's title and focus reach Switchboard.
set -g prefix None
set -g prefix2 None
set -g status off
set -g mouse on
set -g history-limit 100000
# Not 0: an arrow key split over the network must never read as Escape (Claude stops on Escape).
set -s escape-time 25
set -g default-terminal "tmux-256color"
# hyperlinks: Claude's links (OSC 8) reach Ghostty, so Cmd-click opens them, also when wrapped.
# extkeys: Shift+Enter and the like reach Claude, also when Ghostty says it is xterm-256color.
set -as terminal-features ",xterm-ghostty:RGB:extkeys:clipboard:title:hyperlinks,xterm-256color:RGB:hyperlinks:extkeys"
set -s extended-keys on
set -s extended-keys-format csi-u
set -g allow-passthrough on
set -s set-clipboard on
set -g focus-events on
set -g set-titles on
set -g set-titles-string "#{pane_title}"
set -g allow-rename on
set -g detach-on-destroy on
set -g destroy-unattached off
set -g remain-on-exit off
CONF
# A shell run by ssh may have no locale: say UTF-8, or tmux draws ❯ and ⏺ as "_".
export LANG="${LANG:-C.UTF-8}"
t() { tmux -u -L "$SOCK" -f "$CONF" "$@"; }
# A changed config also reaches the tmux server that runs already (and its attached terminals).
if ! cmp -s "$conf_new" "$CONF" 2>/dev/null; then
  mv "$conf_new" "$CONF"
  t source-file "$CONF" >/dev/null 2>&1 || true
else
  rm -f "$conf_new"
fi
expand() { case "$1" in "~") echo "$HOME" ;; "~/"*) echo "$HOME/${1#\~/}" ;; *) echo "$1" ;; esac; }
# follow_move <folder>: where simplero-slot migrate moved it (~/.cache/simplero-slot/moves.json:
# {"<new>": ["<old>", …]}, a folder inside an old tree too); nothing when it did not move.
follow_move() {
  python3 - "$1" <<'MOVES' 2>/dev/null
import json, os, sys
f = sys.argv[1].rstrip('/')
try:
    m = json.load(open(os.path.expanduser('~/.cache/simplero-slot/moves.json')))
except Exception:
    m = {}
for new, olds in m.items():
    for o in olds:
        o = o.rstrip('/')
        if f == o or f.startswith(o + '/'):
            print(new.rstrip('/') + f[len(o):])
            sys.exit()
MOVES
}
# follow_convo <agent> <id> <login> <folder>: Claude and Grok keep a conversation per folder; one that
# is in another folder's place (its work tree moved) moves to this folder's, so the resume finds it.
follow_convo() {
  local real root want f d
  real="$(cd "$4" 2>/dev/null && pwd -P)" || return 0
  case "$1" in
    claude)
      root="$(expand "$3")/projects"
      want="$root/$(printf %s "$real" | sed 's/[^A-Za-z0-9]/-/g')"
      [ -f "$want/$2.jsonl" ] && return 0
      for f in "$root"/*/"$2.jsonl"; do
        [ -f "$f" ] || continue
        mkdir -p "$want" && mv "$f" "$want/" || return 0
        [ -d "${f%.jsonl}" ] && [ ! -e "$want/$2" ] && mv "${f%.jsonl}" "$want/"
        return 0
      done ;;
    grok)
      root="$AHOME/.grok/sessions"
      want="$root/$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe="-._~"))' "$real")"
      [ -d "$want/$2" ] && return 0
      for d in "$root"/*/"$2"; do
        [ -d "$d" ] || continue
        mkdir -p "$want" && mv "$d" "$want/"
        return 0
      done ;;
  esac
  return 0
}
# signed_in <login folder>: the folder has a claude.ai sign-in of its own (.credentials.json, as on
# Linux) that has not reached its time limit. Reads only the two fields it needs, prints nothing.
signed_in() {
  [ -s "$1/.credentials.json" ] && command -v python3 >/dev/null || return 1
  python3 - "$1/.credentials.json" <<'SIGNIN' 2>/dev/null
import json, sys, time
o = json.load(open(sys.argv[1])).get("claudeAiOauth") or {}
end = o.get("refreshTokenExpiresAt")
sys.exit(0 if o.get("refreshToken") and (not end or end / 1000 > time.time() + 300) else 1)
SIGNIN
}
# SB_PASSENV: names of variables a new session gets from this shell (on a Mac: the terminal's
# SWITCHBOARD_SESSION, BROWSER and PATH). Else it has the ones the tmux server started with.
pass=()
for v in ${SB_PASSENV:-}; do
  case "$v" in ""|*[!A-Za-z0-9_]*) continue ;; esac
  eval "val=\${$v-}"
  [ -n "$val" ] && pass+=(-e "$v=$val")
done
alive() { t has-session -t "=sb-$1" 2>/dev/null; }
gone() { for _ in $(seq 1 40); do pgrep -f -- "(--resume|--session-id|--conversation|resume) $1" >/dev/null || return 0; sleep 0.25; done; }
# The agent's own id for an id Switchboard made, once known; else the id itself.
rid() { if [ -f "$STATE/alias-$1" ]; then cat "$STATE/alias-$1"; else echo "$1"; fi; }
# The agent's conversation id, for the agent in the tmux pane whose process is $1:
# Grok lists its sessions by process, Antigravity keeps presence/<id>.lock open, and Codex
# names the conversation in session_index.jsonl after /rename ($2).
find_id() {
  SB_KIND="$AGENT" SB_PANE="$1" SB_NAMEQ="$2" SB_AHOME="$AHOME" python3 - 2>/dev/null <<'FINDID'
import json, os, re
kind = os.environ["SB_KIND"]; root = int(os.environ["SB_PANE"]); home = os.environ["SB_AHOME"]; name = os.environ["SB_NAMEQ"]
kids = {}
proc = os.path.isdir("/proc/self")
if proc:
    for p in os.listdir("/proc"):
        if p.isdigit():
            try:
                ppid = int(open("/proc/%s/stat" % p).read().rsplit(")", 1)[1].split()[1])
                kids.setdefault(ppid, []).append(int(p))
            except Exception:
                pass
else:
    # A Mac has no /proc: ps lists the processes.
    import subprocess
    for line in subprocess.run(["ps", "-A", "-o", "pid=", "-o", "ppid="], capture_output=True, text=True).stdout.splitlines():
        try:
            p, ppid = (int(x) for x in line.split())
            kids.setdefault(ppid, []).append(p)
        except Exception:
            pass
procs = [root]; i = 0
while i < len(procs):
    procs += kids.get(procs[i], []); i += 1
if kind == "grok":
    try:
        mine = set(procs)
        for s in json.load(open(home + "/.grok/active_sessions.json")):
            if s.get("pid") in mine:
                print(s["session_id"]); break
    except Exception:
        pass
elif kind == "codex":
    found = ""
    try:
        for line in open((os.environ.get("CODEX_HOME") or home + "/.codex") + "/session_index.jsonl"):
            try:
                j = json.loads(line)
            except Exception:
                continue
            if j.get("thread_name") == name:
                found = j.get("id", "")
    except Exception:
        pass
    if found:
        print(found)
elif kind == "agy" and not proc:
    # A Mac: lsof lists the files the processes have open.
    import subprocess
    out = subprocess.run(["lsof", "-n", "-P", "-Fn", "-p", ",".join(str(p) for p in procs)], capture_output=True, text=True).stdout
    for l in out.splitlines():
        m = re.search(r"/antigravity-cli/presence/([^/]+)\.lock$", l)
        if m:
            print(m.group(1)); break
elif kind == "agy":
    for p in procs:
        try:
            for fd in os.listdir("/proc/%d/fd" % p):
                m = re.search(r"/antigravity-cli/presence/([^/]+)\.lock$", os.readlink("/proc/%d/fd/%s" % (p, fd)))
                if m:
                    print(m.group(1)); raise SystemExit
        except SystemExit:
            raise
        except Exception:
            pass
FINDID
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
version) echo "$VERSION" ;;
list)
  # An Antigravity or Grok session whose id the start did not learn (you answered a question
  # first, or typed the first message yourself): learn it now, the same way.
  for s in $(t list-sessions -F '#{session_name}' 2>/dev/null | sed -n 's/^sb-//p'); do
    [ -f "$STATE/alias-$s" ] && continue
    # Its start still runs (it renames it and sends the first message): that one learns it.
    pgrep -f -- "switchboard-remote after $s" >/dev/null 2>&1 && continue
    kind=$(sed -n -E 's/^exec ([^ ]*\/)?(agy|grok) .*/\2/p' "$STATE/run-$s.sh" 2>/dev/null | head -1)
    [ -n "$kind" ] || continue
    grep -q -- '--conversation\|--resume' "$STATE/run-$s.sh" 2>/dev/null && continue
    pane="$(t display -p -t "=sb-$s:" '#{pane_pid}' 2>/dev/null)"
    [ -n "$pane" ] || continue
    real="$(AGENT=$kind find_id "$pane" "")"
    if [ -n "$real" ] && [ "$real" != "$s" ] && ! alive "$real"; then
      t rename-session -t "=sb-$s" "sb-$real" && echo "$real" > "$STATE/alias-$s"
    fi
  done
  t list-sessions -F '#{session_name} #{session_activity}' 2>/dev/null | sed -n 's/^sb-//p'
  find "$STATE" -maxdepth 1 -name 'alias-*' -mtime +60 -delete 2>/dev/null
  for f in "$STATE"/alias-*; do [ -f "$f" ] && echo "alias ${f##*/alias-} $(cat "$f")"; done
  # Antigravity's own names for its conversations here (its /rename), newest first.
  db="$AHOME/.gemini/antigravity-cli/conversation_summaries.db"
  [ -f "$db" ] && SB_DB="$db" python3 - 2>/dev/null <<'TITLES'
import os, sqlite3
c = sqlite3.connect("file:%s?mode=ro" % os.environ["SB_DB"], uri=True, timeout=2)
for cid, title in c.execute("select conversation_id, title from conversation_summaries where title != '' order by last_modified_time desc limit 300"):
    title = " ".join(title.split())
    if cid and title:
        print("title", cid, title)
TITLES
  # Its annotations file has a /rename at once (the database can keep the old title for days): last, so it wins.
  ann="$AHOME/.gemini/antigravity-cli/annotations"
  [ -d "$ann" ] && SB_ANN="$ann" python3 - 2>/dev/null <<'ANNOTATIONS'
import codecs, os, re
d = os.environ["SB_ANN"]
files = sorted((f for f in os.listdir(d) if f.endswith(".pbtxt")), key=lambda f: os.path.getmtime(os.path.join(d, f)))[-300:]
for f in files:
    try:
        m = re.search(rb'(?:^|[^A-Za-z0-9_])title\s*:\s*"((?:[^"\\]|\\.)*)"', open(os.path.join(d, f), "rb").read())
        title = " ".join(codecs.escape_decode(m.group(1))[0].decode("utf-8", "replace").split()) if m else ""
    except Exception:
        continue
    if title:
        print("title", f[:-6], title)
ANNOTATIONS
  ;;
after)
  # A new Codex, Grok or Antigravity session (see the top): once it is at its prompt, /rename
  # it, learn its id, then paste the first message. Runs on its own, not in a terminal.
  tmp="$1"; first="${2:-}"; name="${SB_NAME:-}"
  ready=""; prev=""; same=0
  for i in $(seq 1 1800); do
    if ! alive "$tmp"; then [ "$i" -gt 60 ] && exit 0; sleep 0.5; continue; fi
    s="$(t capture-pane -p -t "=sb-$tmp:" 2>/dev/null)"
    # At its prompt: a line that starts with ❯, › or > (not a numbered menu), the screen still
    # for a second, and no sign-in or trust question on it (you answer that first, up to 15 min).
    if [ -n "$s" ] && [ "$s" = "$prev" ] \
       && ! printf '%s\n' "$s" | grep -qiE 'not signed in|login method|sign in with|do you trust|trust (this|the) (folder|directory|files)' \
       && printf '%s\n' "$s" | grep -E '^[[:space:]]*(│[[:space:]]*)?(❯|›|>)( |$)' | grep -vqE '(❯|›|>)[[:space:]]*[0-9]+\.'; then
      same=$((same + 1)); [ "$same" -ge 2 ] && { ready=1; break; }
    else
      same=0
    fi
    prev="$s"; sleep 0.5
  done
  [ -n "$ready" ] || exit 0
  # Codex finds a conversation by its name: the name must be its own.
  if [ "$AGENT" = codex ] && [ -n "$name" ] && SB_N="$name" python3 -c 'import json,os,sys; n=os.environ["SB_N"]; sys.exit(0 if any(json.loads(l).get("thread_name")==n for l in open(sys.argv[1]) if l.strip()) else 1)' "${CODEX_HOME:-$AHOME/.codex}/session_index.jsonl" 2>/dev/null; then
    name="$name · ${tmp:0:4}"
  fi
  # A pane's target: "=name:" (the exact session, its window).
  target="=sb-$tmp:"
  if [ -n "$name" ]; then
    t send-keys -t "$target" -l "/rename $name"; sleep 0.4; t send-keys -t "$target" Enter
  fi
  pane="$(t display -p -t "$target" '#{pane_pid}' 2>/dev/null)"
  real=""
  for _ in $(seq 1 40); do
    [ -n "$pane" ] && real="$(find_id "$pane" "$name")"
    [ -n "$real" ] && break
    sleep 0.5
  done
  if [ -n "$real" ] && [ "$real" != "$tmp" ] && alive "$tmp"; then
    t rename-session -t "=sb-$tmp" "sb-$real" && { echo "$real" > "$STATE/alias-$tmp"; target="=sb-$real:"; }
  fi
  if [ -n "$first" ] && [ -f "$first" ]; then
    sleep 1
    t load-buffer -b "sbf-$tmp" "$first" && t paste-buffer -p -d -b "sbf-$tmp" -t "$target"
    sleep 0.6; t send-keys -t "$target" Enter
    rm -f "$first"
  fi ;;
receive)
  # A session moves here from another machine (see moveReceive).
  (
__RECEIVE__
  ) ;;
pack)
  # A session moves from here to another machine: its work, packed (see movePrep).
  ( set -- "$(expand "$1")" "$(expand "$2")"
__MOVEPREP__
  ) ;;
agy)
  # An Antigravity conversation that moves (see agyMove): agy check|pack|unpack|retire <id> <folder> [old=new…].
  ( op="${1:-}"; cid="${2:-}"; dir="$(expand "${3:-}")"; if [ $# -gt 3 ]; then shift 3; else set --; fi
    set -- "$op" "$AHOME/.gemini/antigravity-cli" "$cid" "$dir" "$AGENT_BIN" ${1+"$@"}
__AGYMOVE__
  ) ;;
gitinfo)
  # The work tree of each folder given, for the panel: "@<folder>" then its lines.
  for d in "$@"; do echo "@$d"; ( set -- "$(expand "$d")"
__GITINFO__
  ); done ;;
stop)
  id="$(rid "$1")"
  alive "$id" && t kill-session -t "=sb-$id"
  gone "$id"
  rm -f "$STATE/run-$id.sh" ;;
attach|start)
  # start: the same, with no terminal (the phone starts a session here while the Mac is away).
  id="$(rid "$1")"; login="$2"; dir="$3"; mode="$4"; first="${5:-}"
  # An agent whose own id is known now, and that does not run: resume it by that id.
  [ "$id" != "$1" ] && [ "$mode" = new ] && ! alive "$id" && mode=resume
  name="sb-$id"
  if [ "$cmd" = start ] && alive "$id"; then echo "It runs already."; exit 0; fi
  if alive "$id"; then
    if [ "$(t show-environment -t "=$name" SB_LOGIN 2>/dev/null)" = "SB_LOGIN=$login" ]; then
      infocmp "${TERM:-dumb}" >/dev/null 2>&1 || export TERM=xterm-256color
      tmux -u -L "$SOCK" -f "$CONF" attach-session -t "=$name"
      # Detached while Claude still runs (to pick up a new config): the terminal attaches again.
      alive "$id" && exit 75
      exit 0
    fi
    # Another login now (Switch login): end this Claude, resume the conversation with the new one.
    t kill-session -t "=$name"; mode=resume
  fi
  gone "$id"
  folder="$(expand "$dir")"
  infocmp "${TERM:-dumb}" >/dev/null 2>&1 || export TERM=xterm-256color
  # simplero-slot moved its work tree into ~/Simplero/.slots: it goes on there, with its conversation.
  if [ ! -d "$folder" ]; then moved="$(follow_move "$folder")"; [ -n "$moved" ] && [ -d "$moved" ] && folder="$moved"; fi
  if [ ! -d "$folder" ]; then echo "There is no folder $dir on $(hostname)."; exit 3; fi
  [ "$mode" = resume ] && follow_convo "$AGENT" "$id" "$login" "$folder"
  run="$STATE/run-$id.sh"
  {
    echo '#!/usr/bin/env bash'
    printf 'cd %q || exit 1\n' "$folder"
    if [ "$AGENT" = pi ]; then
      echo 'unset CLAUDE_CONFIG_DIR ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN CLAUDECODE CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_ENTRYPOINT'
      if [ "$login" = "~/.claude" ]; then echo 'unset PI_CLAUDE_CODE_CONFIG_DIR'; else printf 'export PI_CLAUDE_CODE_CONFIG_DIR=%q\n' "$(expand "$login")"; fi
      # The same long-lived token as for Claude (see below), only for a folder with no sign-in of its own.
      tok="$(expand "$login")/subscription-token"
      if [ -s "$tok" ] && ! signed_in "$(expand "$login")"; then
        printf 'export CLAUDE_CODE_OAUTH_TOKEN="$(cat %q)"\n' "$tok"
      fi
      # Pi blanks its command line on a Mac: Switchboard finds the id here.
      printf 'export SWITCHBOARD_PI_SESSION=%q\n' "$id"
      printf 'command -v %q >/dev/null || { echo "There is no pi on $(hostname). Install it: https://pi.dev"; sleep 20; exit 1; }\n' "${AGENT_BIN}pi"
      named=""; [ "$mode" = new ] && [ -n "${SB_NAME:-}" ] && named="--name $(printf %q "$SB_NAME")"
      if [ -n "$first" ] && [ -f "$first" ]; then
        printf 'm=$(cat %q); rm -f %q\n' "$first" "$first"
        printf 'exec %q --session-id %s %s "$m"\n' "${AGENT_BIN}pi" "$id" "$named"
      else
        printf 'exec %q --session-id %s %s\n' "${AGENT_BIN}pi" "$id" "$named"
      fi
    elif [ "$AGENT" != claude ]; then
      echo 'unset CLAUDECODE CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_ENTRYPOINT'
      # The same flags as on the Mac (cdx, gg): no approval prompts.
      case "$AGENT" in
        codex) prog=codex; args="--dangerously-bypass-approvals-and-sandbox"; res="resume" ;;
        grok) prog=grok; args="--yolo"; res="--resume" ;;
        agy) prog=agy; args="--dangerously-skip-permissions"; res="--conversation" ;;
        *) echo "Switchboard cannot start $AGENT on $(hostname)."; exit 2 ;;
      esac
      printf 'command -v %q >/dev/null || { echo "There is no %s on $(hostname)."; sleep 20; exit 1; }\n' "$AGENT_BIN$prog" "$prog"
      if [ "$mode" = resume ]; then
        printf 'exec %q %s %s %q\n' "$AGENT_BIN$prog" "$args" "$res" "$id"
      else
        printf 'exec %q %s\n' "$AGENT_BIN$prog" "$args"
      fi
    else
    if [ "$login" = "~/.claude" ]; then echo 'unset CLAUDE_CONFIG_DIR'; else printf 'export CLAUDE_CONFIG_DIR=%q\n' "$(expand "$login")"; fi
    echo 'unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN CLAUDECODE CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_ENTRYPOINT'
    # A login folder can hold a long-lived token (claude setup-token) in subscription-token. It is
    # only for a folder with no working sign-in of its own: when it is set, Claude uses it instead of
    # the folder's sign-in, and Remote Control and scheduled checks refuse it ("Claude.ai login was
    # rejected, run /login"). A /login then helps only that one run; the next start had the token again.
    tok="$(expand "$login")/subscription-token"
    if [ -s "$tok" ] && ! signed_in "$(expand "$login")"; then
      printf 'export CLAUDE_CODE_OAUTH_TOKEN="$(cat %q)"\n' "$tok"
    fi
    # Inside tmux (TERM_PROGRAM=tmux) Claude writes no links (OSC 8), and it breaks a long
    # URL into rows itself, so only its first row opened. With links, every row opens all of it.
    echo 'export FORCE_HYPERLINK=1'
    flag=--resume; [ "$mode" = new ] && flag=--session-id
    # A new session's name (SB_NAME) is Claude's name for the conversation too.
    named=""; [ "$mode" = new ] && [ -n "${SB_NAME:-}" ] && named="--name $(printf %q "$SB_NAME")"
    if [ -n "$first" ] && [ -f "$first" ]; then
      printf 'm=$(cat %q); rm -f %q\n' "$first" "$first"
      printf 'exec %q %s %s %s --dangerously-skip-permissions "$m"\n' "$CLAUDE_BIN" "$flag" "$id" "$named"
    else
      printf 'exec %q %s %s %s --dangerously-skip-permissions\n' "$CLAUDE_BIN" "$flag" "$id" "$named"
    fi
    fi
  } > "$run"
  chmod +x "$run"
  # A new Codex, Grok or Antigravity session: /rename it and send its first message once it
  # runs (on its own, so it outlives this connection).
  if [ "$AGENT" != claude ] && [ "$AGENT" != pi ] && [ "$mode" = new ]; then
    if command -v setsid >/dev/null; then
      setsid "$0" after "$id" "$first" </dev/null >"$STATE/after-$id.log" 2>&1 &
    else
      nohup "$0" after "$id" "$first" </dev/null >"$STATE/after-$id.log" 2>&1 &
    fi
  fi
  if [ "$cmd" = start ]; then
    t new-session -d -x 120 -y 40 -s "$name" -e "SB_LOGIN=$login" ${pass[@]+"${pass[@]}"} "bash -l $(printf %q "$run")"
    sleep 1; alive "$id" || { echo "Claude did not start on $(hostname)."; exit 4; }
    exit 0
  fi
  tmux -u -L "$SOCK" -f "$CONF" new-session -s "$name" -e "SB_LOGIN=$login" ${pass[@]+"${pass[@]}"} "bash -l $(printf %q "$run")"
  alive "$id" && exit 75
  exit 0 ;;
*) echo "usage: switchboard-remote attach|start|stop|list|after|receive|pack|agy|gitinfo|version"; exit 2 ;;
esac
"""#
}
