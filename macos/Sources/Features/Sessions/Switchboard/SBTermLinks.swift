import AppKit

/// Links in a session's terminal that are not web pages:
///
/// - A file: an OSC 8 link to `file:///…/x.rb#L13` (Antigravity writes these; the text shows
///   `app/x.rb:13`), or a path on the screen (`app/x.rb:13`, `app/x.rb:45-47`). It opens in the
///   File page in the pane on the right, read-only, at that line. The file is read where the
///   session runs: on this Mac, or on its machine (om01) over ssh. A relative path is in the
///   session's folder.
/// - A pull request: "PR #43655" or "#43655" opens that PR of the session's GitHub repository.
/// - A Linear issue: "ENG-22373" opens it in Linear.
///
/// Ghostty's core finds them (url.regex, url.ref_regex, OSC 8) and sends their text here.
@MainActor
enum SBTermLinks {
    /// A file, and the lines to show (start…end; nil: the top).
    struct FileRef: Equatable {
        var path: String
        var start: Int?
        var end: Int?
    }

    /// Where a terminal's session is: its machine (nil: this Mac) and the folders a relative
    /// path is in, in order.
    struct Place {
        var machine: SBMachines.Machine?
        var folders: [String]
        var key: String?
    }

    /// Open a link of a terminal if it is a file, a PR or an issue. False: not one of these
    /// (Ghostty opens it as before).
    static func open(_ value: String, osc8: Bool, surface: Ghostty.SurfaceView?) -> Bool {
        let place = place(of: surface)
        // A link Claude Code cut with "…": the whole one from the conversation.
        if !osc8, let view = surface, let sides = cutSides(value, in: view.cachedVisibleContents.get()) {
            openCut(value, sides: sides, place: place, surface: view)
            return true
        }
        return openWhole(value, osc8: osc8, surface: surface, place: place)
    }

    private static func openWhole(_ value: String, osc8: Bool, surface: Ghostty.SurfaceView?, place: Place) -> Bool {
        if !osc8 {
            if let n = prNumber(value) { openPR(n, place); return true }
            if let key = linearKey(value) {
                if let u = URL(string: "https://linear.app/simplero/issue/\(key)") { SessionsLinkOpener.open(u) }
                return true
            }
        }
        guard var ref = fileRef(value, osc8: osc8) else { return false }
        // The File page shows in a session's window.
        guard SessionsDocPanes.shownSession != nil else { return false }
        // Ghostty's match ends at a space it does not take ("…/CleanShot 2026-12-06 at 3.53.03 PM.png")
        // or at the end of a line the path wraps over: the whole path from the terminal's text.
        if place.machine == nil, !osc8, localPath(ref.path, place) == nil, let view = surface,
           let whole = wholePath(value, in: view.cachedVisibleContents.get(), exists: { localPath($0, place) != nil }),
           let r = fileRef(whole, osc8: false) {
            ref = r
            if SBPaths.quiet { SessionsLinkOpener.lastOpened.append("whole " + whole) }
            // A picture, a PDF, a folder: opens as Ghostty opens a path, but the whole one.
            if !shownHere(ref, place), let path = localPath(ref.path, place) {
                if !SBPaths.quiet { _ = Ghostty.App.openUntrustedURL(URL(filePath: path).absoluteString) }
                return true
            }
        }
        if place.machine == nil, !shownHere(ref, place) { return false }
        SessionsDocPanes.shared.openFile(ref, place)
        return true
    }

    // MARK: Links Claude Code cut

    /// Claude Code shows a line too long for the terminal on one line that scrolls sideways, and
    /// cuts it with "…" at the start, the end or both ("…bers.simplerosites.22.test/forum/posts/…").
    /// Ghostty finds only the part on the screen: a URL without its start opened as a file, one
    /// without its end opened a page without `?autologin_user=true` (Calvin, 2026-12-23). The
    /// whole URL is in the session's conversation: open that one.
    private static func openCut(_ value: String, sides: (start: Bool, end: Bool), place: Place, surface: Ghostty.SurfaceView) {
        let sid = place.key.flatMap { Switchboard.shared.reg.sessions[$0]?.session_id }
        let machine = place.machine
        weak var weakView = surface
        Task.detached {
            var conversation = ""
            if let sid {
                if let m = machine {
                    if let t = await SBMachines.transcript(m, sid: sid) { conversation = String(decoding: t.data.suffix(8_000_000), as: UTF8.self) }
                } else if let f = SBBackground.transcriptPath(sid), let h = FileHandle(forReadingAtPath: f) {
                    let size = (try? h.seekToEnd()) ?? 0
                    try? h.seek(toOffset: size > 8_000_000 ? size - 8_000_000 : 0)
                    conversation = String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
                    try? h.close()
                }
            }
            let whole = wholeURL(value, sides: sides, in: conversation)
            await MainActor.run {
                if let whole, let u = URL(string: whole) {
                    if SBPaths.quiet { SessionsLinkOpener.lastOpened.append("cut " + whole) }
                    SessionsLinkOpener.open(u)
                    return
                }
                // Not in the conversation: what is on the screen, as before.
                if openWhole(value, osc8: false, surface: weakView, place: place) { return }
                let v = value.trimmingCharacters(in: CharacterSet(charactersIn: "\u{2026}").union(.whitespacesAndNewlines))
                if let u = URL(string: v), ["http", "https"].contains(u.scheme?.lowercased() ?? "") { SessionsLinkOpener.open(u) }
            }
        }
    }

    /// Where the screen shows the match cut with "…": at its start, its end, or both. Nil: not cut.
    nonisolated static func cutSides(_ value: String, in screen: String) -> (start: Bool, end: Bool)? {
        let ell = "\u{2026}"
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let core = v.trimmingCharacters(in: CharacterSet(charactersIn: ell))
        guard core.count >= 8 else { return nil }
        let start = v.hasPrefix(ell) || screen.contains(ell + core)
        let end = v.hasSuffix(ell) || screen.contains(core + ell)
        return start || end ? (start, end) : nil
    }

    /// The newest URL in the conversation that the cut match is part of: one that starts with it
    /// (cut at the end only) or has it inside (cut at the start). Nil: none.
    nonisolated static func wholeURL(_ value: String, sides: (start: Bool, end: Bool), in conversation: String) -> String? {
        let core = value.trimmingCharacters(in: CharacterSet(charactersIn: "\u{2026}").union(.whitespacesAndNewlines))
        guard core.count >= 8, !conversation.isEmpty,
              let re = try? NSRegularExpression(pattern: #"https?://[^\s"'<>`\\\])]+"#) else { return nil }
        var best: String?
        for m in re.matches(in: conversation, range: NSRange(conversation.startIndex..., in: conversation)) {
            guard let r = Range(m.range, in: conversation) else { continue }
            var u = String(conversation[r])
            while let l = u.last, ".,;:".contains(l) { u.removeLast() }
            guard u.count > core.count else { continue }
            if sides.start ? u.contains(core) : u.hasPrefix(core) { best = u }
        }
        return best
    }

    /// The whole path a cut match stands for: the match found in the terminal's text, then the
    /// longest stretch after it (over spaces, and over a line break the path wraps at, read as
    /// a space or as nothing) that `exists`. Nil when no longer path exists.
    nonisolated static func wholePath(_ value: String, in text: String, exists: (String) -> Bool) -> String? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return nil }
        let bare = v.replacingOccurrences(of: "\\ ", with: " ")
        // The text as the terminal shows it; with each line break (and the indent after it) as a
        // space (a wrapped sentence); and as nothing (a long word cut at the edge).
        let variants = [text,
                        text.replacingOccurrences(of: #"[ \t]*\n[ \t]*"#, with: " ", options: .regularExpression),
                        text.replacingOccurrences(of: #"[ \t]*\n[ \t]*"#, with: "", options: .regularExpression)]
        var best: String?
        for t in variants {
            var from = t.startIndex
            while let r = t.range(of: v, range: from..<t.endIndex) {
                from = r.upperBound
                // What follows, up to the end of its line, at most 300 characters.
                let rest = t[r.upperBound...].prefix(300).prefix { $0 != "\n" }
                var cand = v
                for (i, c) in rest.enumerated() {
                    cand.append(c)
                    // A candidate ends before a space or at the end of what follows.
                    let next = rest.dropFirst(i + 1).first
                    guard c != " ", next == nil || next == " " else { continue }
                    // A shell-quoted path ("Calvin\ Correli") names the file without its backslashes.
                    var p = cand.replacingOccurrences(of: "\\ ", with: " ")
                    while let l = p.last, ".,;:)]'\"`".contains(l) { p.removeLast() }
                    guard p.count > bare.count, p.count > (best?.count ?? 0) else { continue }
                    let path = fileRef(p, osc8: false)?.path ?? p
                    if exists(path) { best = p }
                }
            }
        }
        return best
    }

    // MARK: Reading the text

    /// "PR #43655", "PRs #43655", "#43655" → 43655.
    nonisolated static func prNumber(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let m = t.range(of: #"^(?:PRs? ?)?#([1-9][0-9]{3,5})(?=[).,;:]*$)"#, options: .regularExpression) else { return nil }
        return Int(t[m].drop { $0 != "#" }.dropFirst())
    }

    /// "ENG-22373" → itself.
    nonisolated static func linearKey(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let m = t.range(of: #"^[A-Z]{2,6}-[0-9]{1,6}(?=[).,;:]*$)"#, options: .regularExpression) else { return nil }
        return String(t[m])
    }

    /// A file link: `file:///a/b.rb#L13`, `file:///a/b.rb#L4-L7`, `a/b.rb:13`, `a/b.rb:45-47`,
    /// `a/b.rb:13:5` (line 13, column 5), `~/a/b.rb`. Nil for other links (https:, mailto:…).
    nonisolated static func fileRef(_ s: String, osc8: Bool) -> FileRef? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let colon = t.firstIndex(of: ":"), t[..<colon].range(of: #"^[A-Za-z][A-Za-z0-9+.-]*$"#, options: .regularExpression) != nil,
           t[..<colon].count > 1 {
            // A URL: only file: is a file. (A one-letter "scheme" would be a Windows drive.)
            guard t[..<colon].lowercased() == "file", let u = URL(string: t) else { return nil }
            // file://host/… names another computer's file: not one we can read.
            if let h = u.host, !h.isEmpty, h != "localhost" { return nil }
            let path = u.path(percentEncoded: false)
            guard !path.isEmpty else { return nil }
            var ref = FileRef(path: path)
            if let f = u.fragment { lines(f, into: &ref) }
            // Some programs put the line after the path (file:///a/b.rb:13).
            if ref.start == nil { suffixLines(&ref) }
            return ref
        }
        // OSC 8 targets without a scheme are not files we know of.
        if osc8 { return nil }
        // A path on the screen: what Ghostty's regex matched, maybe with a sentence's punctuation.
        while let c = t.last, ".,;:)]'\"".contains(c) { t.removeLast() }
        guard t.contains("/") || t.hasPrefix("~") else { return nil }
        var ref = FileRef(path: t)
        if let hash = t.range(of: #"#L[0-9]+(?:C[0-9]+)?(?:-L?[0-9]+(?:C[0-9]+)?)?$"#, options: .regularExpression) {
            ref.path = String(t[..<hash.lowerBound])
            lines(String(t[hash].dropFirst()), into: &ref)
        } else {
            suffixLines(&ref)
        }
        return ref.path.isEmpty ? nil : ref
    }

    /// "L13", "L13C5", "L4-L7", "L45-47" → the lines.
    nonisolated private static func lines(_ fragment: String, into ref: inout FileRef) {
        // The number after each L (a C number after it is a column).
        let parts = fragment.components(separatedBy: "-").map { p -> Int? in
            Int(p.drop { !$0.isNumber }.prefix { $0.isNumber })
        }
        guard fragment.first == "L" || fragment.first == "l", let a = parts.first ?? nil else { return }
        ref.start = a
        if parts.count > 1, let b = parts[1], b >= a { ref.end = b }
    }

    /// "a/b.rb:13", "a/b.rb:45-47", "a/b.rb:13:5" → the path and its lines.
    nonisolated private static func suffixLines(_ ref: inout FileRef) {
        let p = ref.path
        guard let m = p.range(of: #":([0-9]+)(?:([-:])([0-9]+))?$"#, options: .regularExpression) else { return }
        let tail = p[m].dropFirst()
        let base = String(p[..<m.lowerBound])
        guard !base.isEmpty else { return }
        if let dash = tail.firstIndex(of: "-") {
            ref.start = Int(tail[..<dash]); let b = Int(tail[tail.index(after: dash)...])
            if let a = ref.start, let b, b >= a { ref.end = b }
        } else if let colon = tail.firstIndex(of: ":") {
            ref.start = Int(tail[..<colon])   // then a column
        } else {
            ref.start = Int(tail)
        }
        ref.path = base
    }

    // MARK: The session

    /// The session a terminal shows: its machine and folders.
    static func place(of view: Ghostty.SurfaceView?) -> Place {
        let sf = view?.id.uuidString ?? SessionsStore.shared.focusedSurfaceID
        let sb = Switchboard.shared
        let rows = sb.reg.sessions.values.filter { $0.isOpen && $0.surface_id != nil && $0.surface_id == sf }
        let e = rows.first { $0.agent != "shell" } ?? rows.first
        var folders: [String] = []
        if let pwd = view?.pwd, e?.machine == nil { folders.append(pwd) }
        if let cwd = e?.cwd, !cwd.isEmpty { folders.append(cwd) }
        if let k = e?.key, let wt = sb.worktreeFor(k), !folders.contains(wt.folder) { folders.append(wt.folder) }
        var seen = Set<String>()
        folders = folders.filter { seen.insert($0).inserted }
        return Place(machine: SBMachines.named(e?.machine), folders: folders, key: e?.key)
    }

    // MARK: Pull requests

    /// "owner/repo" of a folder on a machine (cached).
    private static var repos: [String: String] = [:]

    private static func openPR(_ n: Int, _ place: Place) {
        Task {
            var slug: String?
            for dir in place.folders {
                let cacheKey = (place.machine?.name ?? "") + "|" + dir
                if let hit = repos[cacheKey] { slug = hit; break }
                if let m = place.machine {
                    let r = await SBMachines.run(m, "d=\(SBMachines.shq(dir)); case \"$d\" in \"~\"*) d=\"$HOME${d#\\~}\";; esac; git -C \"$d\" remote get-url origin", timeout: 10)
                    if r.status == 0 { slug = SBPRs.slug(r.out) }
                } else {
                    let d = SBPaths.expand(dir)
                    slug = await Task.detached(priority: .userInitiated) { SBPRs.repo(of: d) }.value
                }
                if let slug { repos[cacheKey] = slug; break }
            }
            guard let slug, let u = URL(string: "https://github.com/\(slug)/pull/\(n)") else {
                // Not in a GitHub repository: there is no pull request to open.
                if SBPaths.quiet { SessionsLinkOpener.lastOpened.append("no repo #\(n)") } else { NSSound.beep() }
                return
            }
            SessionsLinkOpener.open(u)
        }
    }

    // MARK: Files

    /// A file on this Mac shows in the File page when it is text. A folder, a picture, a PDF,
    /// a web page and the like open as before (Finder, Preview, the browser).
    private static func shownHere(_ ref: FileRef, _ place: Place) -> Bool {
        guard let path = localPath(ref.path, place) else { return true }   // not there: the page says so
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &dir), !dir.boolValue else { return false }
        let ext = (path as NSString).pathExtension.lowercased()
        if ["html", "htm", "xhtml", "svg", "webarchive", "pdf"].contains(ext) { return false }
        guard let h = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 8192)) ?? Data()
        return !head.contains(0)
    }

    /// The file's path on this Mac, if it is there: as it is when absolute, else in the first of
    /// the session's folders that has it.
    nonisolated static func localPath(_ path: String, _ place: Place) -> String? {
        let p = SBPaths.expand(path)
        if p.hasPrefix("/") { return FileManager.default.fileExists(atPath: p) ? p : nil }
        for dir in place.folders {
            let full = (SBPaths.expand(dir) as NSString).appendingPathComponent(p)
            if FileManager.default.fileExists(atPath: full) { return URL(fileURLWithPath: full).standardized.path }
        }
        return nil
    }

    /// The most of a file the page shows.
    nonisolated static let maxBytes = 3_000_000
    /// Pictures on another machine show in the File page, up to this size.
    nonisolated static let maxImageBytes = 25_000_000
    nonisolated static let imageTypes = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
                                         "gif": "image/gif", "webp": "image/webp"]

    /// Read the file where the session runs. The answer for the page: "path" (where it is),
    /// "text", or "error" (not there, not text, could not reach the machine).
    nonisolated static func read(_ ref: FileRef, _ place: Place) async -> [String: Any] {
        var out: [String: Any] = ["start": ref.start ?? 0, "end": ref.end ?? ref.start ?? 0, "machine": place.machine?.name ?? ""]
        let shown = ref.path
        let whereText = place.machine.map { " on \($0.name)" } ?? ""
        let inFolder = ref.path.hasPrefix("/") || ref.path.hasPrefix("~") ? "" : place.folders.first.map { " in \(SBPaths.tilde($0))" } ?? ""
        if let m = place.machine, let mime = imageTypes[(ref.path as NSString).pathExtension.lowercased()] {
            // A picture on the machine (a screenshot an agent took there): its bytes, to show here.
            let script = """
            p="$1"; shift
            for d in "$@" ""; do
              case "$d" in "~"*) d="$HOME${d#\\~}";; esac
              case "$p" in "~/"*) f="$HOME/${p#\\~/}";; /*) f="$p";; *) [ -n "$d" ] || continue; f="$d/$p";; esac
              if [ -f "$f" ]; then
                if [ ! -r "$f" ]; then echo "SB-NOREAD $f"; exit 0; fi
                n=$(wc -c < "$f" | tr -d ' ')
                if [ "$n" -gt \(maxImageBytes) ]; then echo "SB-BIG $n $f"; exit 0; fi
                echo "SB-IMG $n $f"; base64 < "$f" | tr -d '\\n'; exit 0
              fi
              case "$p" in /*|"~/"*) break;; esac
            done
            echo "SB-MISSING"
            """
            let args = ([ref.path] + place.folders).map(SBMachines.shq).joined(separator: " ")
            let r = await SBMachines.run(m, "bash -s -- " + args, input: Data(script.utf8), timeout: 60)
            let lines = r.out.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let head = lines.first.map(String.init) ?? ""
            func pathAfterSize(_ s: Substring) -> String { String(s.drop { $0.isNumber }.dropFirst()) }
            if r.status == 0, head.hasPrefix("SB-IMG "), lines.count > 1 {
                out["path"] = pathAfterSize(head.dropFirst(7))
                out["image"] = "data:\(mime);base64," + lines[1].trimmingCharacters(in: .whitespacesAndNewlines)
            } else if head.hasPrefix("SB-BIG ") {
                let path = pathAfterSize(head.dropFirst(7))
                out["path"] = path
                out["error"] = "\(SBPaths.tildeOn(path, place.machine)) is larger than \(maxImageBytes / 1_000_000) MB, too large to show here."
            } else if head.hasPrefix("SB-NOREAD ") {
                out["path"] = String(head.dropFirst(10))
                out["error"] = "Switchboard may not read \(shown)\(whereText)."
            } else if head.hasPrefix("SB-MISSING") {
                out["path"] = shown
                out["error"] = "There is no file \(shown)\(inFolder)\(whereText)."
            } else {
                out["path"] = shown
                out["error"] = "Switchboard could not reach \(m.name) to read \(shown)."
            }
            return out
        }
        if let m = place.machine {
            let script = """
            p="$1"; shift
            for d in "$@" ""; do
              case "$d" in "~"*) d="$HOME${d#\\~}";; esac
              case "$p" in "~/"*) f="$HOME/${p#\\~/}";; /*) f="$p";; *) [ -n "$d" ] || continue; f="$d/$p";; esac
              if [ -d "$f" ]; then echo "SB-DIR $f"; exit 0; fi
              if [ -f "$f" ]; then
                if [ ! -r "$f" ]; then echo "SB-NOREAD $f"; exit 0; fi
                echo "SB-FILE $(wc -c < "$f" | tr -d ' ') $f"; head -c \(maxBytes) "$f"; exit 0
              fi
              case "$p" in /*|"~/"*) break;; esac
            done
            echo "SB-MISSING"
            """
            let args = ([ref.path] + place.folders).map(SBMachines.shq).joined(separator: " ")
            let r = await SBMachines.run(m, "bash -s -- " + args, input: Data(script.utf8), timeout: 30)
            let lines = r.out.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let head = lines.first.map(String.init) ?? ""
            guard r.status == 0, head.hasPrefix("SB-") else {
                out["path"] = shown
                out["error"] = "Switchboard could not reach \(m.name) to read \(shown)."
                return out
            }
            if head.hasPrefix("SB-FILE ") {
                let rest = head.dropFirst(8)
                let size = Int(rest.prefix { $0.isNumber }) ?? 0
                let path = String(rest.drop { $0.isNumber }.dropFirst())
                out["path"] = path
                let body = lines.count > 1 ? String(lines[1]) : ""
                if body.contains("\u{0}") || body.unicodeScalars.prefix(8192).filter({ $0 == "\u{FFFD}" }).count > 8 {
                    out["error"] = "\(SBPaths.tildeOn(path, place.machine)) is not a text file."
                    return out
                }
                out["text"] = body
                if size > maxBytes { out["cut"] = true }
            } else if head.hasPrefix("SB-DIR ") {
                out["path"] = String(head.dropFirst(7))
                out["error"] = "\(shown) is a folder\(whereText), not a file."
            } else if head.hasPrefix("SB-NOREAD ") {
                out["path"] = String(head.dropFirst(10))
                out["error"] = "Switchboard may not read \(shown)\(whereText)."
            } else {
                out["path"] = shown
                out["error"] = "There is no file \(shown)\(inFolder)\(whereText)."
            }
            return out
        }
        guard let path = localPath(ref.path, place) else {
            out["path"] = shown
            out["error"] = "There is no file \(shown)\(inFolder)."
            return out
        }
        out["path"] = path
        guard let h = FileHandle(forReadingAtPath: path) else {
            out["error"] = "Switchboard may not read \(SBPaths.tilde(path))."
            return out
        }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: maxBytes)) ?? Data()
        if data.contains(0) {
            out["error"] = "\(SBPaths.tilde(path)) is not a text file."
            return out
        }
        out["text"] = String(decoding: data, as: UTF8.self)
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
        if size > maxBytes { out["cut"] = true }
        return out
    }
}

extension SBPaths {
    /// A path on a machine with its home as ~ (/home/calvin/x → ~/x).
    nonisolated static func tildeOn(_ p: String, _ m: SBMachines.Machine?) -> String {
        guard m != nil else { return tilde(p) }
        return p.replacingOccurrences(of: #"^/(home|Users)/[^/]+"#, with: "~", options: .regularExpression)
    }
}

extension SessionsDocPanes {
    /// Show a file in the File page, in the pane on the right. The keyboard stays where it is.
    func openFile(_ ref: SBTermLinks.FileRef, _ place: SBTermLinks.Place) {
        let page = toolPage(.file)
        let gen = page.nextFile()
        let base: [String: Any] = ["loading": true, "path": ref.path, "start": ref.start ?? 0, "end": ref.end ?? ref.start ?? 0,
                                   "machine": place.machine?.name ?? "", "home": SBPaths.home, "folder": place.folders.first ?? ""]
        page.setFile(base, gen: gen)
        tool = SBToolPage.Kind.file.rawValue
        if SBPaths.quiet {
            SessionsLinkOpener.lastOpened.append("file " + (place.machine.map { $0.name + ":" } ?? "") + ref.path
                                                 + (ref.start.map { ":\($0)" } ?? "") + (ref.end.map { "-\($0)" } ?? ""))
        }
        Task {
            var r = await SBTermLinks.read(ref, place)
            r["home"] = SBPaths.home
            r["folder"] = place.folders.first ?? ""
            page.setFile(r, gen: gen)
        }
    }
}
