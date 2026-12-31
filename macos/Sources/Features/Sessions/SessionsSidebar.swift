import AppKit
import SwiftUI

// The sessions sidebar: every coding-agent session (open or closed). The data comes
// from the session tracker in this app (Switchboard); the sidebar and the panel are
// web pages (SessionsWebSidebar.swift). This file has the native side: the data the
// menus use, keyboard shortcuts, focus, and actions.

// MARK: - Data from the tracker

struct SessionItem: Decodable, Identifiable, Equatable {
    let k: String
    let n: String
    let c: String?
    let lb: [String]?
    let lg: String?
    let ld: String?
    let a: String?
    let st: String?
    let u: Bool?
    let ns: String?
    let t: String?
    let ws: String?
    let sf: String?
    let o: Bool?
    let pk: Bool?
    let la: Int?
    let ca: Int?
    let cwd: String?
    let br: String?
    let rm: String?
    let rp: [[String]]?
    let art: [String]?
    let be: String?
    let sd: String?
    let lm: String?
    let wl: String?
    let ar: Bool?
    /// The key this session had before its conversation id arrived.
    let was: String?
    /// Pinned: its place in the Pinned row (0 first).
    let pn: Int?
    /// A pinned shell's command (lazygit).
    let pc: String?
    /// The folder it moves to when its turn is over (Move to folder).
    let mv: String?
    /// The other machine it runs on; nil: this Mac.
    let m: String?
    /// `mv` is a machine (it moves there with its work tree), not a folder.
    let mvm: Bool?
    /// Where it moves, as the move action takes it ("@om01", "#slot", or a folder).
    let mvr: String?
    /// Why it is not running: "off" is Turn off (its card stays in its list).
    let cr: String?

    var id: String { k }
    var isOpen: Bool { o ?? false }
    var isParked: Bool { pk ?? false }
    var isArchived: Bool { ar ?? false }
    var labels: [String] { lb ?? [] }
    var login: String { lg ?? "" }
    var isPinned: Bool { pn != nil }
    /// Turned off (not archived): its card stays in its list with "Off"; a click starts it again.
    var isOff: Bool { !isOpen && !isArchived && cr == "off" }
}

struct SpareInfo: Decodable, Equatable {
    let lg: String
    let ready: Bool
    let warming: Bool?
}

struct GroupInfo: Decodable, Equatable {
    let id: String?
    let name: String?
    let members: [String]?
}

struct OtherWorkspace: Decodable, Equatable, Identifiable {
    let id: String
    let title: String
}

struct SidebarPayload: Decodable, Equatable {
    let at: Int
    let classes: [String]?
    let labels: [String]?
    let spares: [String: SpareInfo]?
    let s: [SessionItem]
    let grp: [GroupInfo]?
    let ot: [OtherWorkspace]?
}

@MainActor
final class SessionsStore: ObservableObject {
    static let shared = SessionsStore()

    @Published var payload: SidebarPayload? {
        didSet { if let p = payload { SessionHistory.shared.remap(p.s) } }
    }
    @Published var focusedSurfaceID: String?
    @Published var now = Int(Date().timeIntervalSince1970)
    /// A clicked row highlights at once; cleared when focus catches up.
    @Published var picked: String?

    private var timer: Timer?
    private var keyMonitor: Any?
    private var flagsMonitor: Any?
    private var mouseMonitor: Any?
    private var clickMonitor: Any?
    /// Your last click in a session's window was in the page next to it (the pane): ⌘↑ ⌘↓ ⌘←
    /// ⌘→ and the zoom keys go to that page, also when the terminal took the keyboard back
    /// meanwhile (when its window came forward). A click elsewhere or another session ends it.
    var pageHasYou = false

    /// The pane's page in this window (Chrome or Safari), if there is one.
    static func docPage(in w: NSWindow?) -> DocPage? {
        guard let w else { return nil }
        return SessionsDocPanes.shared.pages.values.first { $0.currentView?.window === w }
    }
    /// The key last given to a page in the browser first (see the key monitor): when the same
    /// event comes back, the page did not take it.
    private weak var leftForPage: NSEvent?

    /// A key a Chrome page did not take (its keyboard handler, SessionsCEF): Switchboard's, as the
    /// key monitor does it. True when it was one of Switchboard's keys. The action runs after
    /// Chrome's callback returned.
    func pageLeft(_ event: NSEvent) -> Bool {
        // Arrows stay the page's, also when it left them (⌘↑ ⌘↓ in a page do not switch
        // sessions; the key monitor gives them to the page the same way).
        guard event.type == .keyDown, !(123...126).contains(event.keyCode), let act = appAction(event) else { return false }
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { self.run(act, event) } }
        return true
    }

    /// For checks: the last Switchboard keys done ("⌃g", "⌘j"…), newest last.
    private(set) var appKeysDone: [String] = []

    // MARK: Keys right after ⌘T
    // Calvin, 2026-12-12: "as soon as I hit Command T that new tab instantly has focus", and "if I
    // then type an S, I think I lose the left sidebar".

    /// When a new terminal tab last opened in front, and whether ⌘ went up since then.
    private var newTabAt = Date.distantPast
    private var commandUpSinceNewTab = true
    /// Keys typed while the tab in front had nothing with the keyboard, for its terminal.
    private var heldKeys: [NSEvent] = []
    /// For checks: what the last keys after a new tab did ("held s", "plain s"…).
    private(set) var newTabKeys: [String] = []

    /// TerminalController.newTab: a tab opened in front (⌘T, + in the panel, the menu).
    func newTabOpened() {
        newTabAt = Date()
        // ⌘ is down: the key that opened it (⌘T), or the keyboard now.
        let down = NSApp.currentEvent.map { $0.type == .keyDown && $0.modifierFlags.contains(.command) } ?? false
        commandUpSinceNewTab = !(down || NSEvent.modifierFlags.contains(.command))
    }

    /// ⌘ still down from ⌘T when the next letter comes (fast typing): that letter is typed in the
    /// new tab, without ⌘. ⌘S there hid the sidebar, ⌘L opened the browser, the rest were lost.
    /// Not ⌘T ⌘W ⌘V (another tab, close it, paste): those are meant with ⌘.
    private func rolledOver(_ e: NSEvent) -> NSEvent? {
        guard !commandUpSinceNewTab, Date().timeIntervalSince(newTabAt) < 0.4, !e.isARepeat,
              e.modifierFlags.intersection([.command, .option, .control]) == .command,
              let ch = e.charactersIgnoringModifiers, ch.count == 1, let c = ch.lowercased().first,
              c.isLetter, !"twv".contains(c) else { return nil }
        let mods = e.modifierFlags.subtracting(.command)
        let typed = mods.contains(.shift) ? ch.uppercased() : ch
        newTabKeys = Array((newTabKeys + ["plain \(typed)"]).suffix(40))
        return NSEvent.keyEvent(with: .keyDown, location: e.locationInWindow, modifierFlags: mods,
                                timestamp: e.timestamp, windowNumber: e.windowNumber, context: nil,
                                characters: typed, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: e.keyCode)
    }

    /// A key while the tab in front has nothing with the keyboard (right after ⌘T, before its
    /// terminal is in the window): the terminal gets the keyboard, then the key. A terminal not in
    /// its window yet: the keys wait for it (at most 1.5 s), in order. Before, the window took
    /// them and they were lost. True: the key waits (the monitor drops it for now).
    private func strayKey(_ e: NSEvent) -> Bool {
        // Keys that came after held ones wait behind them, so the order stays.
        if !heldKeys.isEmpty, !e.modifierFlags.contains(.command) {
            heldKeys.append(e)
            newTabKeys = Array((newTabKeys + ["held \(e.charactersIgnoringModifiers ?? "")"]).suffix(40))
            return true
        }
        guard !e.modifierFlags.contains(.command), let w = NSApp.keyWindow,
              let c = w.windowController as? BaseTerminalController,
              w.firstResponder == nil || w.firstResponder === w,
              let v = c.focusedSurface ?? c.surfaceTree.root?.leaves().first else { return false }
        if v.window === w {
            w.makeFirstResponder(v)
            newTabKeys = Array((newTabKeys + ["gave \(e.charactersIgnoringModifiers ?? "")"]).suffix(40))
            return false
        }
        heldKeys.append(e)
        newTabKeys = Array((newTabKeys + ["held \(e.charactersIgnoringModifiers ?? "")"]).suffix(40))
        let start = Date()
        func flush() {
            if v.window == nil, Date().timeIntervalSince(start) < 1.5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { MainActor.assumeIsolated { flush() } }
                return
            }
            if let vw = v.window, vw.firstResponder == nil || vw.firstResponder === vw { vw.makeFirstResponder(v) }
            let keys = heldKeys
            heldKeys = []
            for k in keys { NSApp.postEvent(k, atStart: false) }
        }
        flush()
        return true
    }
    private func run(_ act: () -> Void, _ event: NSEvent) {
        let m = event.modifierFlags
        let name = (m.contains(.control) ? "⌃" : "") + (m.contains(.option) ? "⌥" : "") + (m.contains(.shift) ? "⇧" : "")
            + (m.contains(.command) ? "⌘" : "") + (event.charactersIgnoringModifiers?.lowercased() ?? "")
        appKeysDone = Array((appKeysDone + [name]).suffix(200))
        act()
    }

    /// Switchboard's own keys, in one place: the action for this key, or nil when it is not one of
    /// them. The key monitor runs it at once, or, while a page in the browser has the keyboard,
    /// only when the page did not take the key (Safari sends it again, Chrome calls pageLeft).
    /// Letters by the character the layout types, never the key code (Dvorak).
    func appAction(_ event: NSEvent) -> (() -> Void)? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        let once: (@escaping () -> Void) -> () -> Void = { f in { if !event.isARepeat { f() } } }
        // ⌘F ⌘G ⇧⌘G while the pane's page has you (the page or its find field has the keyboard,
        // or you last clicked there): find on that page, not in the terminal. After you were in
        // another app the terminal has the keyboard again, and ⌘F searched the terminal; and
        // ⌘F in the find field went to the terminal too.
        if (mods == .command && (key == "f" || key == "g")) || (mods == [.command, .shift] && key == "g"),
           let w = event.window ?? NSApp.keyWindow, let page = Self.docPage(in: w) {
            let r = w.firstResponder
            if page.hasPage(r) || page.hasFindField(r) || pageHasYou {
                if key == "f" { return { page.openFind() } }
                if !page.findText.isEmpty { return { page.find(backwards: mods.contains(.shift)) } }
            }
        }
        // ⌃G is not Switchboard's: it stays the page's and the terminal's. (Calvin, 2026-12-06:
        // "Undo the Ctrl-G. I need that in the browser. Cmd-O works.")
        // ⌃1…⌃9: the pins. The same key again goes back to the session you were in.
        if mods == .control, !event.isARepeat, let c = key, c.count == 1, let n = Int(c), (1...9).contains(n), n <= pins.count {
            return { [weak self] in self?.openPin(n) }
        }
        // ⌘⇧B: the Board; the same key again closes it (also while the Board has the keyboard:
        // the key monitor sees the key before the Board's page). ⌘B is the browser's
        // (SessionsDocPanes.handleKey).
        if mods == [.command, .shift], key == "b" {
            return once { SessionsDocPanes.shared.toggle(.board) }
        }
        // ⌘⇧I: the Map (every session as a building on an island); the same key again closes it.
        if mods == [.command, .shift], key == "i" {
            return once { SessionsDocPanes.shared.toggle(.map) }
        }
        // ⌘⇧L: the review list (what every session asks you to look at), on the left; the same
        // key again closes it (or its window, while it floats).
        if mods == [.command, .shift], key == "l" {
            return once { SBReviewPane.shared.toggle() }
        }
        // ⌘J: Conversation | Terminal for the session in front (also while the browser is
        // open: its note is ⌘⇧J). (Calvin, 2026-12-04: "Why not just command j? Make all the
        // keyboard commands as simple as possible.")
        if mods == .command, key == "j" {
            return once {
                // Another machine's session in front: its screen there, or its conversation.
                if SBPeers.shared.openKey != nil { SBPeers.shared.toggleScreen(); return }
                if let sf = SessionsStore.shared.focusedSurfaceID, let k = SBConvView.key(surfaces: [sf]) { SBConvView.shared.toggle(k) }
            }
        }
        // ⌘⇧J with no browser open (with one, it is the browser's note, SessionsDocPanes):
        // nothing. Ghostty's own ⌘⇧J would paste the screen's text as a file into the terminal.
        if mods == [.command, .shift], key == "j" { return {} }
        // ⌘S: show or hide the sessions sidebar. Always Switchboard's, also while a page in the
        // browser (Chrome or Safari), a Doc, the Board or the conversation has the keyboard: the key
        // monitor does it before any page sees the key, so a page never gets ⌘S (no web editor's
        // Save). (Calvin, 2026-12-06: "Make switchboard always take Cmd-S even when browser is in
        // focus.")
        // Where the layout hid the sidebar (SBLayout), ⌘S shows it over the layout, and again hides it.
        if mods == .command, key == "s" {
            return once { SBLayout.toggleSidebar() }
        }
        // ⌥⌘N: a new session with a plain shell (no agent).
        if mods == [.command, .option], key == "n" {
            return once { [weak self] in self?.newShellSession() }
        }
        guard mods == .command else { return nil }
        // Arrows by key code (the same on every layout). Letters by the character the layout
        // types: key code 35 is P only on QWERTY (on Dvorak it is L, and Dvorak P is key code 15).
        if event.keyCode == 126 { return { [weak self] in self?.step(-1) } }   // up arrow
        if event.keyCode == 125 { return { [weak self] in self?.step(1) } }    // down arrow
        switch key {
        case "[":
            // ⌘[ ⌘]: back and forward between sessions, like a browser.
            return { SessionHistory.shared.goBack("⌘[ (back)") }
        case "]":
            return { SessionHistory.shared.goForward("⌘] (forward)") }
        case "p", "o":
            // ⌘O (open) or ⌘P: search, to get to a session; nothing found → a new one.
            return {
                SBLayout.showSidebar()
                SessionsWeb.shared.focusSearch()
            }
        case "i":
            // ⌘I: In this session (⌘⇧B: the Board). The same key again closes it. In Review on a
            // laptop-size window it swaps with the terminal next to the big browser (SBLayout).
            return once { SBLayout.toggleSession() }
        case "n":
            // ⌘N: the New session form. Holding the keys down must not open a row of them.
            return once {
                SBLayout.showSidebar()
                SessionsWeb.shared.openNewForm()
            }
        case "1", "2":
            // ⌘1 ⌘2: the sidebar shows one column or two, as its 1 | 2 switch (the same width
            // change, the same stored value). A hidden sidebar shows, also where the layout hid it.
            let n = key == "1" ? 1 : 2
            return once {
                SBLayout.showSidebar()
                SessionsWeb.shared.setColumns(n)
            }
        case let c? where c.count == 1 && "3456789".contains(c):
            // ⌘3…⌘9: nothing. They were the session's tabs; tabs keep ⌃⇥ ⌃⇧⇥ and ⌘⇧← ⌘⇧→.
            // Taken here so Ghostty's goto_tab (and the tab bar's ⌘n) do not fire.
            return {}
        default:
            return nil
        }
    }

    /// The left column's session order, for ⌘↑ / ⌘↓.
    var navOrder: [String] = []

    func start() {
        guard timer == nil else { return }
        Switchboard.shared.start()
        SBLayout.shared.start()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        SessionsAPI.trackActiveTabs()
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { SessionSwitchLog.noteEvent() }
            Task { @MainActor in self?.refreshFocus() }
        }
        // Away in another app: the sidebar notes whether its rows move meanwhile (a click that
        // brings Switchboard back then lands on another row than the one you saw).
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                SessionsWebView.listMovedWhileAway = false
                SessionsWeb.shared.webView.evaluateJavaScript("window.Sessions && Sessions.away && Sessions.away(true)")
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                SessionSwitchLog.activeSince = Date()
                SessionSwitchLog.noteEvent("back from another app by ")
                SessionsWeb.shared.webView.evaluateJavaScript("window.Sessions && Sessions.away && Sessions.away(false)")
            }
        }
        // Keys, in the order Chrome and Safari use while a page in the browser has the keyboard:
        // 1. the browser's own keys (⌘L ⌘T ⌘W ⌘⇧T ⌘R ⌘B ⌘\ ⌘⇧J ⌘⇧O ⌘⇧M ⌥⌘I, zoom: a page cannot
        //    take them; and ⌘S, the sidebar: always Switchboard's); 2. the page; 3. a key the page
        //    did not take: Switchboard's (appAction).
        // Outside the browser's page, Switchboard's keys come first, as before (Calvin, 2026-12-04:
        // "The browser should catch the keyboard command shortcuts, not you. So Control-G inside the
        // browser should work inside the browser, and then if the browser doesn't catch it, then
        // you can handle it from there.").
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            if !event.modifierFlags.contains(.command) { self?.commandUpSinceNewTab = true }
            return event
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // The new-session form is open and has the keyboard: every key is for the form
            // (⌘↑ ⌘↓ ⌘← ⌘→ move in the text), none switches sessions.
            let page = SessionsWeb.shared.webView
            if SessionsWebView.newFormOpen, let r = page.window?.firstResponder as? NSView,
               r === page || r.isDescendant(of: page) {
                return event
            }
            // Right after ⌘T: ⌘ still down for the first letter, or a tab with nothing that has
            // the keyboard yet. The letter goes to the new tab's terminal.
            var event = event
            if let plain = self.rolledOver(event) { event = plain }
            if self.strayKey(event) { return nil }
            // ⌘S (S by the character the layout types: Dvorak): Switchboard's, before the browser
            // and any page (Calvin, 2026-12-06: "Make switchboard always take Cmd-S even when
            // browser is in focus."). The page never gets it.
            if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "s", let act = self.appAction(event) {
                self.run(act, event)
                return nil
            }
            // The browser's keys: ⌘L, ⌘\, ⌘⇧J, and ⌘T ⌘W ⌘⇧T while the browser has the keyboard.
            if SessionsDocPanes.shared.handleKey(event) { return nil }
            // A page in the pane has the keyboard (or you last clicked in it): ⌘ arrows move in it,
            // not between sessions, and ⌘+ ⌘− ⌘0 zoom it, not the terminal's text.
            // Arrows by key code (the same on every layout); + − 0 by the character the layout types.
            // Key codes 24 and 27 are = and − only on QWERTY: on Dvorak they are ] and [, so ⌘[ ⌘]
            // went to the page, not back and forward between sessions.
            let cmdOnly = event.modifierFlags.intersection([.command, .option, .control]) == .command
            let zoomKey = ["=", "+", "-", "0"].contains(event.charactersIgnoringModifiers ?? "")
            let pageKey = (123...126).contains(event.keyCode) || (cmdOnly && zoomKey)
            if pageKey, let w = event.window ?? NSApp.keyWindow {
                let r = w.firstResponder as? NSView
                if SessionsDocPanes.shared.pages.values.contains(where: { $0.hasPage(r) }) { return event }
                // The Board or In this session has the keyboard: its arrows are its own.
                if let r, sequence(first: r, next: { $0.superview }).contains(where: { $0 is ToolWebHolder }) { return event }
                // A text field has the keyboard (the address field, the find field, the note): the
                // arrows move its caret. Before, the page took the keyboard back after ⌘L, at the
                // first arrow, when you had last clicked in the page.
                if r is NSText { return event }
                if self.pageHasYou, let page = Self.docPage(in: w) {
                    page.focusPageView()
                    return event
                }
            }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            // ⌘V or ⌃V (Claude's picture paste) in a session on another machine: the clipboard's
            // files or picture go there first, and their paths there are pasted.
            // V by the character the layout types (key code 9 is V only on QWERTY; on Dvorak it is K).
            if (mods == .command || mods == .control), event.charactersIgnoringModifiers?.lowercased() == "v", !event.isARepeat,
               let view = (event.window ?? NSApp.keyWindow)?.firstResponder as? Ghostty.SurfaceView,
               Switchboard.shared.handOverClipboard(surface: view.id.uuidString, picture: mods == .control) {
                return nil
            }
            // A page in the browser has the keyboard: the key is the page's first. Safari (WebKit)
            // sends a key the page did not take through the app once more (the same event): then
            // it comes here again and is Switchboard's. Chrome tells it through its keyboard
            // handler (pageLeft).
            if let w = event.window ?? NSApp.keyWindow,
               SessionsDocPanes.shared.pages.values.contains(where: { $0.hasPage(w.firstResponder) }) {
                if event !== self.leftForPage {
                    self.leftForPage = event
                    if !mods.contains(.command) { self.noteTyped(in: event.window) }
                    return event
                }
                self.leftForPage = nil
            }
            if let act = self.appAction(event) { self.run(act, event); return nil }
            // A key you type in the session in front (its terminal, its page or the panel): the
            // session counts as a visit for back and forward, also when you leave within a second.
            if !mods.contains(.command) { self.noteTyped(in: event.window) }
            return event
        }
        // Where you click: in the pane's page or not (see pageHasYou).
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let w = event.window, let content = w.contentView {
                let hit = content.hitTest(content.convert(event.locationInWindow, from: nil))
                if event.type == .leftMouseDown {
                    let page = Self.docPage(in: w)
                    self?.pageHasYou = page?.hasPage(hit) ?? false
                        || (page?.findFields.allObjects.contains { f in hit.map { $0 === f || $0.isDescendant(of: f) } ?? false } ?? false)
                }
                // Not in a dialog or panel the dropdown opened (the folder picker of New session).
                if NSApp.modalWindow == nil, !(w is NSPanel), w.sheetParent == nil { Self.closeDropdowns(outside: hit) }
            }
            return event
        }
        // The mouse's back and forward buttons (button 4 and 5) go back and forward too.
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { event in
            switch event.buttonNumber {
            case 3: SessionHistory.shared.goBack("the mouse's back button"); return nil
            case 4: SessionHistory.shared.goForward("the mouse's forward button"); return nil
            default: return event
            }
        }
        tick()
    }

    /// A click outside a page closes that page's open dropdown (the sidebar's New session form,
    /// Deploy question and Limits this week; the session page's menu). The page cannot see a
    /// click in another view (Calvin, 2026-12-10: "make each of the dropdowns close on click outside").
    static func closeDropdowns(outside hit: NSView?) {
        let inside = { (v: NSView) in hit.map { $0 === v || $0.isDescendant(of: v) } ?? false }
        let js = "window.sbCloseDrops && sbCloseDrops()"
        let sidebar = SessionsWeb.shared.webView
        if SessionsFormState.shared.isWide, !inside(sidebar) { sidebar.evaluateJavaScript(js) }
        if let page = SessionsDocPanes.madeToolPage(.session), !inside(page.webView) { page.webView.evaluateJavaScript(js) }
    }

    /// Before Done / Close / Park: if something other than the agent still runs in the
    /// session (a server in a shell tab, an editor), ask first. The agent's conversation
    /// is saved, so it does not need asking. Returns true to go ahead.
    /// Turn off a pinned session: always a dialog, so a stray click cannot stop it.
    /// Cancel is the default button (Return keeps it running).
    func confirmTurnOff(_ k: String) -> Bool {
        guard let s = payload?.s.first(where: { $0.k == k }), s.isOpen else { return true }
        let alert = NSAlert()
        alert.messageText = "Turn off “\(s.n)”?"
        let working = s.a != "shell" && s.st == "working" ? "It is still working. Turn off stops what it does now.\n\n" : ""
        alert.informativeText = working + (s.isPinned ? "It stops and frees its memory. The pin stays. Click the pin to start it again."
            : "It stops and frees its memory. Its card stays where it is. Click it to start it again.")
        let off = alert.addButton(withTitle: "Turn off")
        let cancel = alert.addButton(withTitle: "Cancel")
        off.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        off.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        return confirmClose(k, action: "Turn off", askWorking: false)
    }

    func confirmClose(_ k: String, action: String, askWorking: Bool = true) -> Bool {
        guard let s = payload?.s.first(where: { $0.k == k }), s.isOpen, let sf = s.sf else { return true }
        // Its agent is in the middle of a turn: closing or archiving it stops that work.
        if askWorking, s.a != "shell", s.st == "working" {
            let alert = NSAlert()
            alert.messageText = "\(action) “\(s.n)”?"
            alert.informativeText = "It is still working. \(action) stops what it does now."
            alert.addButton(withTitle: action)
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() != .alertFirstButtonReturn { return false }
        }
        guard let view = SessionsAPI.surface(id: sf),
              let controller = BaseTerminalController.controller(owning: view) as? TerminalController else { return true }
        // The agent's own terminal needs no asking, but only while the agent still runs in it
        // (after it exits, the same terminal may run an editor or a server).
        let agentRuns = s.a != "shell" && (Switchboard.shared.entry(k)?.pid).map(SBProcesses.isAlive) == true
        let busy = SessionsAPI.windows(ofWorkspace: controller.sessionsWorkspace)
            .compactMap { ($0.windowController as? BaseTerminalController)?.surfaceTree.root?.leaves() }
            .flatMap { $0 }
            .filter { ($0.id.uuidString != sf || !agentRuns) && $0.needsConfirmQuit }
        guard !busy.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = "\(action) “\(s.n)”?"
        let names = busy.map { $0.title.isEmpty ? "a shell" : "“\($0.title)”" }.joined(separator: ", ")
        alert.informativeText = "Something still runs in this session: \(names). \(action) ends it."
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The pinned sessions, in the order of the Pinned row.
    var pins: [SessionItem] {
        (payload?.s ?? []).filter(\.isPinned).sorted { ($0.pn ?? 0) < ($1.pn ?? 0) }
    }

    /// The session you were in before you went to a pin: the pin's key takes you back to it.
    private var pinReturn: String?

    /// ⌃n: open pin n. When it is in front already, go back to the session you came from.
    func openPin(_ n: Int) {
        let all = pins
        guard all.indices.contains(n - 1) else { return }
        let p = all[n - 1]
        let front = payload?.s.first { $0.isOpen && $0.sf != nil && $0.sf == focusedSurfaceID }
        if let front, front.k == p.k {
            if let r = pinReturn, r != p.k, payload?.s.first(where: { $0.k == r })?.isOpen == true {
                open(key: r, via: "⌃\(n) again (back from the pin “\(p.n)”)")
            } else {
                SessionHistory.shared.goBack("⌃\(n) again (back from the pin “\(p.n)”)")
            }
            return
        }
        open(key: p.k, via: "⌃\(n) (the pin “\(p.n)”)")
    }

    /// A new session with a plain shell, in the folder of the terminal you are in.
    func newShellSession() {
        let pwd = (NSApp.keyWindow?.windowController as? BaseTerminalController)?.focusedSurface?.pwd
        send(["op": "new_shell", "cwd": pwd ?? "~"])
    }

    /// When you last looked at each session (session key → time). Drives "Visited" sort.
    @Published var visits: [String: Double] = (UserDefaults.standard.dictionary(forKey: "sessions.visits") as? [String: Double]) ?? [:]

    private func recordVisit() {
        guard let id = focusedSurfaceID, NSApp.isActive,
              let s = payload?.s.first(where: { $0.sf == id && $0.isOpen }) else { return }
        let now = Date().timeIntervalSince1970
        if let last = visits[s.k], now - last < 30 { visits[s.k] = now; return }
        visits[s.k] = now
        UserDefaults.standard.set(visits, forKey: "sessions.visits")
    }

    /// A tab shows for a moment while it opens in the background (TerminalController.newTab):
    /// not a switch.
    static var quietUntil = Date.distantPast

    /// The session back and forward last saw in front, and since when its terminal is in front.
    private var historyFront: String?
    private var frontSince = Date()
    var historyFrontKey: String? { historyFront }
    /// Look at the session in front again on the next refresh (after a restart's tabs settled).
    func forgetHistoryFront() { historyFront = nil; frontSince = Date() }

    /// You typed a key in a window: when it went to the session in front (its terminal, its
    /// page or the panel, not the sidebar), that session counts as a visit.
    func noteTyped(in window: NSWindow?) {
        let h = SessionHistory.shared
        guard !h.currentIsUsed, let k = historyFront, k == h.current,
              let w = window ?? NSApp.keyWindow, w.windowController is BaseTerminalController else { return }
        let side = SessionsWeb.shared.webView
        if let r = w.firstResponder as? NSView, r === side || r.isDescendant(of: side) { return }
        h.used()
    }

    func refreshFocus() {
        guard Date() >= Self.quietUntil else { return }
        // In another app no window is key: the session in front is still the one the window
        // shows (it keeps its place in the list, and a switch meanwhile shows in the log).
        let shownWindow = NSApp.keyWindow ?? (NSApp.isActive ? nil : SessionsAPI.mainWindow().map { $0.tabGroup?.selectedWindow ?? $0 })
        let controller = shownWindow?.windowController as? BaseTerminalController
        var id = controller?.focusedSurface?.id.uuidString
        // In another tab of a session (a shell next to Claude) the session in front is still
        // that session: report its own terminal, so the sidebar keeps it selected.
        if let shown = id, payload?.s.contains(where: { $0.sf == shown && $0.isOpen }) != true,
           let tc = controller as? TerminalController {
            let ids = Set(SessionsAPI.windows(ofWorkspace: tc.sessionsWorkspace).flatMap {
                ($0.windowController as? BaseTerminalController)?.surfaceTree.root?.leaves().map { $0.id.uuidString } ?? []
            })
            if let s = payload?.s.first(where: { $0.isOpen && $0.sf.map { ids.contains($0) } == true }) { id = s.sf }
        }
        if id != focusedSurfaceID {
            // Another terminal of this Mac came to the front: another machine's conversation gives way.
            if focusedSurfaceID != nil, id != nil { SBPeers.shared.close() }
            let was = payload?.s.first { $0.isOpen && $0.sf != nil && $0.sf == focusedSurfaceID }
            if let was, !was.isPinned, let id, payload?.s.first(where: { $0.sf == id && $0.isOpen })?.isPinned == true { pinReturn = was.k }
            focusedSurfaceID = id
            frontSince = Date()
            SessionsWeb.shared.setFocus(id)
            SessionsWeb.banner.pushBannerContext()
            if let id, let s = payload?.s.first(where: { $0.sf == id && $0.isOpen }) {
                SessionSwitchLog.front(s)
            }
        }
        // Back and forward, like a browser: the session in front. Also when its row comes some
        // seconds after its terminal (a new session, a reopened one, a pin's new terminal): the
        // terminal is in front first, and only then do we know which session it is.
        if let id, let s = payload?.s.first(where: { $0.sf == id && $0.isOpen }), s.k != historyFront {
            historyFront = s.k
            SessionHistory.shared.visited(s.k, at: frontSince)
        }
        recordVisit()
        if let p = picked, let s = payload?.s.first(where: { $0.k == p }), s.sf == id { picked = nil }
    }

    private func tick() {
        now = Int(Date().timeIntervalSince1970)
        refreshFocus()
        SessionsWeb.banner.pushBannerContext()
        SessionsDocPanes.shared.browserTick()
    }

    /// Close windows that hold one plain shell nobody used, when other session windows exist.
    static func closeUntouched(_ windows: [NSWindow]) {
        let all = NSApp.windows.filter { $0.windowController is BaseTerminalController && $0.isVisible }
        guard all.contains(where: { w in !windows.contains(where: { $0 === w }) }) else { return }
        for w in windows {
            guard let controller = w.windowController as? BaseTerminalController,
                  // Alone in its session (its own tab, nothing else of it).
                  SessionsAPI.windows(ofWorkspace: (controller as? TerminalController)?.sessionsWorkspace ?? "").count <= 1,
                  let leaves = controller.surfaceTree.root?.leaves(), leaves.count == 1,
                  let view = leaves.first, !view.needsConfirmQuit else { continue }
            controller.closeSurface(view, withConfirmation: false)
        }
    }

    /// Run an action. Never fails silently: when it does not work, say why.
    func send(_ op: [String: Any], then: (@MainActor (Bool) -> Void)? = nil) {
        Task { @MainActor in
            let (ok, message) = await Switchboard.shared.dispatch(op)
            then?(ok)
            if !ok { showFailure(message) }
        }
    }

    func showFailure(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "That did not work"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if let window = NSApp.keyWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    func open(_ s: SessionItem) { open(key: s.k, name: s.n, surface: s.isOpen ? s.sf : nil) }

    /// Open a session by its key (a search result may not be in the sidebar's data).
    func open(key k: String, via: String? = nil) {
        if let via { SessionSwitchLog.because(via) }
        let e = Switchboard.shared.entry(k)
        open(key: k, name: e?.name ?? "This session", surface: e?.isOpen == true ? e?.surface_id : nil)
    }

    private func open(key k: String, name: String, surface sf: String?) {
        // A session of this Mac: another machine's conversation (SBPeers) gives way.
        SBPeers.shared.close()
        picked = k
        SBLayout.shared.sessionPicked()   // the sidebar does not go away under you
        pageHasYou = false   // another session: the keys are the terminal's again
        if let sf, let view = SessionsAPI.surface(id: sf) {
            SessionsAPI.focus(view)
            Switchboard.shared.startPinCommandIfIdle(k)
            return
        }
        // Closed, parked or archived: resume it here. A conversation that still runs in cmux
        // or another terminal would then run twice: ask first, and end it there.
        if Switchboard.shared.runningElsewhere(k) != nil {
            let alert = NSAlert()
            if Switchboard.shared.entry(k)?.backend == "claude-app" {
                alert.messageText = "“\(name)” runs in the Claude app"
                alert.informativeText = "Move here stops it in the Claude app and resumes the same conversation here. After that, continue it only here: if you type in it in the Claude app again, the conversation splits in two."
                alert.addButton(withTitle: "Move here")
            } else {
                alert.messageText = "“\(name)” still runs outside Switchboard"
                alert.informativeText = "It runs in cmux or another terminal. Reopen it here ends it there (its tab there stays, at a shell prompt) and resumes the same conversation here."
                alert.addButton(withTitle: "Reopen here")
            }
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { picked = nil; return }
            send(["op": "open", "k": k, "end_elsewhere": true])
            return
        }
        send(["op": "open", "k": k])
    }

    /// Go to the previous (-1) or next (+1) session that is open, in the order of the sidebar
    /// column you last opened a session from (the page sends it as `nav`).
    func step(_ delta: Int) {
        guard let all = payload?.s else { return }
        let byKey = Dictionary(all.map { ($0.k, $0) }, uniquingKeysWith: { a, _ in a })
        let order = (navOrder.isEmpty ? all.map(\.k) : navOrder)
            .compactMap { byKey[$0] }
            .filter { $0.isOpen && !$0.isPinned }
        guard !order.isEmpty else { return }
        let current = order.firstIndex(where: { $0.sf == focusedSurfaceID }) ?? (delta > 0 ? -1 : order.count)
        let next = (current + delta + order.count) % order.count
        // Which view had the keyboard, so a switch you did not expect can be traced.
        let r = (NSApp.keyWindow?.firstResponder).map { String(describing: type(of: $0)) } ?? "nothing"
        SessionSwitchLog.because((delta > 0 ? "⌘↓ (next session)" : "⌘↑ (previous session)") + " [keyboard in \(r)]")
        open(order[next])
    }
}

/// Wraps a terminal window's content with the sessions sidebar on the left.
struct SessionsSidebarContainer<Content: View>: View {
    @AppStorage("sessions.sidebar.visible") private var visible = true
    @AppStorage("sessions.sidebar.width") private var width: Double = 460
    @AppStorage("sessions.docpane.width") private var paneWidth: Double = 560
    /// Bigger: how much wider than the layout makes it you dragged it (its left edge), as last.
    @AppStorage("sessions.browser.bigextra") private var bigExtra: Double = 0
    /// The terminal's width next to the browser: on a laptop-size window, and on a big display.
    /// The browser gets the rest (dragging the browser's edge sets these).
    @AppStorage("sessions.layout.term.compact") private var termCompact: Double = 440
    @AppStorage("sessions.layout.term.wide") private var termWide: Double = 600
    /// The sidebar on a laptop-size window is at most this wide (two columns, narrower).
    @AppStorage("sessions.sidebar.compactMax") private var compactMax: Double = 400
    @ObservedObject private var lay = SBLayout.shared
    /// In this session's (⌘I) own width, as you dragged it last (its own: the browser can show next to it).
    @AppStorage("sessions.sessionpane.width") private var sessionWidth: Double = 360
    /// ⌘I's width while the sessions sidebar is hidden (0: not dragged yet, so its width with the
    /// sidebar plus the sidebar's: the room the sidebar gave up goes to ⌘I, not to the terminal).
    @AppStorage("sessions.sessionpane.widthNoSidebar") private var sessionWidthNoSide: Double = 0
    @State private var dragStart: Double?
    @State private var paneDragStart: Double?
    @State private var sessionDragStart: Double?
    @State private var bigDragStart: Double?
    @ObservedObject private var panes = SessionsDocPanes.shared
    @ObservedObject private var form = SessionsFormState.shared
    @ObservedObject private var conv = SBConvView.shared
    @ObservedObject private var peers = SBPeers.shared
    @ObservedObject private var review = SBReviewPane.shared
    @State private var reviewDragStart: Double?
    let surfaceIDs: [String]
    /// Off for the quick terminal: the sidebar and panel belong to the session window.
    let enabled: Bool
    let content: Content

    init(surfaceIDs: [String] = [], enabled: Bool = true, @ViewBuilder content: () -> Content) {
        self.surfaceIDs = surfaceIDs
        self.enabled = enabled
        self.content = content()
    }

    var body: some View {
        if enabled { withSidebar } else { content }
    }

    private var withSidebar: some View {
        GeometryReader { geo in
            layout(total: geo.size.width)
                .onAppear { report(total: geo.size.width) }
                .onChange(of: geo.size.width) { report(total: $0) }
                .onChange(of: sidebarShown) { _ in report(total: geo.size.width) }
                .onChange(of: sideWidth) { _ in report(total: geo.size.width) }
                .onChange(of: shownBrowser?.big) { _ in report(total: geo.size.width) }
                .onChange(of: leftWidth(total: geo.size.width)) { _ in report(total: geo.size.width) }
        }
            // Bigger (⌘\): a width at the right edge of the window, drawn over whatever is to its
            // left (the terminal, the sidebar too). Nothing under it moves or resizes; it is only
            // covered (Calvin, 2026-11-29: "it just has a width and it just covers up whatever it
            // needs to cover up in order to be that wide"). Its left edge is a handle: drag it as far
            // as the left edge of the window (Calvin, 2026-11-30: "I can make it take up the entire
            // window if that's what I wanted to"). It is never narrower than the browser at its normal
            // width, so it always covers that place.
            // In this session (⌘I) next to it: its column directly left of the big browser, so both show.
            // Review (SBLayout): on a laptop-size window one pane next to it, In this session or the
            // terminal (⌘I swaps them); on a big display the terminal and In this session. By default
            // it takes all the room right of that pane; drag its edge for more.
            .overlay {
                if panes.tool == nil || panes.tool == SBToolPage.Kind.board.rawValue || panes.tool == SBToolPage.Kind.map.rawValue || sessionBeside, let b = shownBrowser, b.big {
                    GeometryReader { geo in
                        let total = geo.size.width
                        let g = bigGeometry(total: total)
                        HStack(spacing: 0) {
                            Color.clear.allowsHitTesting(false)
                            if g.session > 0 {
                                // On a laptop-size window it covers the terminal: its divider too.
                                sessionColumn(total: total, width: g.session, browser: g.browser)
                                    .background(lay.compact ? Color(nsColor: .windowBackgroundColor) : .clear)
                            }
                            BigBrowserView(browser: b) { dx in
                                if bigDragStart == nil { bigDragStart = Double(g.browser) }
                                bigExtra = Double((CGFloat(bigDragStart ?? 0) - dx - g.base).rounded())
                            } ended: { bigDragStart = nil }
                                .frame(width: g.browser)
                        }
                    }
                }
            }
            // ⌘⇧B: the Board takes the whole window. The sessions stay underneath (their
            // terminals keep running and keep their place); ⌘⇧B or esc goes back.
            .overlay {
                if panes.tool == SBToolPage.Kind.board.rawValue {
                    ToolPaneView(page: panes.toolPage(.board)) { panes.tool = nil }
                } else if panes.tool == SBToolPage.Kind.map.rawValue {
                    // ⌘⇧I: the Map takes the whole window too.
                    ToolPaneView(page: panes.toolPage(.map)) { panes.tool = nil }
                }
            }
    }

    /// The pane's width: what you dragged it to, but never so wide that the terminal gets
    /// less than 420 points (nor narrower than 320).
    private func paneShown(total: CGFloat) -> CGFloat {
        max(SessionBrowser.minWidth, min(CGFloat(paneWidth), paneMost(total: total)))
    }

    /// The widest the pane gets: the terminal keeps 420 points.
    private func paneMost(total: CGFloat) -> CGFloat {
        total - leftWidth(total: total) - EdgeHandle.width - 420
    }

    /// In this session (⌘I) with the session's browser showing: its own column between the
    /// terminal and the browser (Calvin, 2026-12-06: "I need to be able to see command I while I'm
    /// seeing the browser").
    private var sessionBeside: Bool {
        panes.tool == SBToolPage.Kind.session.rawValue && shownBrowser != nil
    }

    /// ⌘I's width when it shows alone on the right: its own, never so wide that the terminal
    /// gets less than 420 points (nor narrower than 320).
    private func sessionAlone(total: CGFloat) -> CGFloat {
        if sidebarShown { return max(320, min(CGFloat(sessionWidth), paneMost(total: total))) }
        // Sidebar hidden (asked 2026-12-29: "now I hide the left sidebar … this guy gets more
        // space … there's no need for the terminal to be this big"): the terminal keeps 520 points.
        let want = sessionWidthNoSide > 0 ? sessionWidthNoSide : sessionWidth + Double(sideWidth) + 7
        let most = total - leftWidth(total: total) - EdgeHandle.width - 520
        return max(320, min(CGFloat(want), most))
    }

    /// The widths with the browser at its normal size: the terminal its own (440 points on a
    /// laptop-size window, 600 on a big display, or what you dragged), In this session its own, and
    /// the browser the rest (design A, 2026-12-29: the browser gets the room the sidebar gave
    /// up). Short of room the browser gives way first (down to its least), then In this
    /// session (down to 320), then the terminal (down to 320).
    private func browseWidths(total: CGFloat, beside: Bool) -> (session: CGFloat, browser: CGFloat, term: CGFloat) {
        let room = total - leftWidth(total: total) - EdgeHandle.width
        let gap: CGFloat = beside ? 7 : 0
        let minB = SessionBrowser.minWidth, minT: CGFloat = 320
        var s: CGFloat = beside ? max(320, CGFloat(sessionWidth)) : 0
        if beside && room - gap - s - minB < minT { s = max(320, room - gap - minB - minT) }
        let t = max(minT, min(CGFloat(lay.compact ? termCompact : termWide), room - gap - s - minB))
        return (s, max(minB, room - gap - s - t), t)
    }

    /// Bigger's place: where it starts, In this session's column left of it (0: none), its width,
    /// and its width before your drag. On a laptop-size window it starts right of the sidebar strip
    /// with In this session, or right of the terminal (⌘I swaps them); on a big display right of
    /// the terminal, with In this session when that is open. The terminal keeps its size (Bigger
    /// is drawn over the window), so ⌘\ never re-wraps it.
    private func bigGeometry(total: CGFloat) -> (session: CGFloat, browser: CGFloat, base: CGFloat) {
        let left = leftWidth(total: total)
        let under = browseWidths(total: total, beside: sessionBeside)
        let withSession = sessionBeside && (!lay.compact || lay.companion == "session")
        let start = lay.compact && withSession ? left : left + under.term
        let least = SessionBrowser.minWidth + EdgeHandle.width
        let s: CGFloat = withSession ? max(320, min(CGFloat(sessionWidth), total - start - 7 - least)) : 0
        let side: CGFloat = withSession ? s + 7 : 0
        let base = max(least, total - start - side)
        return (s, max(least, min(total - side, base + CGFloat(bigExtra))), base)
    }

    /// The sidebar shows: you have it on (⌘S), and the layout does not hide it (SBLayout: the
    /// browser on a laptop-size window, or Bigger), or you brought it back over the layout.
    private var sidebarShown: Bool { visible && !lay.hidesSidebar(shownBrowser) }

    /// The sidebar's width: on a laptop-size window at most 400 points (two narrower columns).
    private var sideWidth: CGFloat { lay.compact ? min(CGFloat(width), CGFloat(compactMax)) : CGFloat(width) }

    /// The layout learns the window's width and where the sidebar ends.
    private func report(total: CGFloat, tries: Int = 20) {
        let window = surfaceIDs.lazy.compactMap { SessionsAPI.surface(id: $0)?.window }.first
        // The terminal joins its window a moment after the window opens: try again until it has.
        guard let ws = sessionID, window != nil else {
            if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { report(total: total, tries: tries - 1) } }
            return
        }
        lay.report(ws: ws, window: window, total: total,
                   side: .init(onScreen: sidebarShown, width: sidebarShown ? sideWidth : 0, right: leftWidth(total: total)))
    }

    /// ⌘I's column next to the browser, with its handle on the left (drag: its own width).
    private func sessionColumn(total: CGFloat, width: CGFloat, browser: CGFloat) -> some View {
        HStack(spacing: 0) {
            ResizeHandle { dx in
                if sessionDragStart == nil { sessionDragStart = Double(width) }
                let most = max(320, paneMost(total: total) - 7 - browser)
                sessionWidth = Double(max(320, min(most, CGFloat(sessionDragStart ?? sessionWidth) - dx)).rounded())
            } ended: { sessionDragStart = nil }
            ToolPaneView(page: panes.toolPage(.session)) { panes.tool = nil }
                .frame(width: width)
        }
    }

    /// The width of the sidebar and its divider (or the thin show-sidebar strip).
    private func leftWidth(total: CGFloat) -> CGFloat {
        (sidebarShown ? sideWidth + 7 : 22) + (review.docked ? reviewShown(total: total) + 7 : 0)
    }

    /// The review list's width next to the sidebar: what you dragged it to, but the terminal keeps
    /// 320 points (the list gets no narrower than 260: in a small window, float it instead).
    private func reviewShown(total: CGFloat) -> CGFloat {
        let side = sidebarShown ? sideWidth + 7 : 22
        return max(260, min(CGFloat(review.width), total - side - 7 - 320))
    }

    /// The browser of this window's session, while it has tabs and is not in a window of its own.
    private var shownBrowser: SessionBrowser? {
        guard let ws = sessionID, let b = panes.browsers[ws], b.isOpen, !b.popped, !b.hidden else { return nil }
        return b
    }

    private func layout(total: CGFloat) -> some View {
        HStack(spacing: 0) {
            if sidebarShown {
                ZStack(alignment: .topTrailing) {
                    // A dropdown open (the New session form, the Deploy question): the page is
                    // wider than its column, over the window (outside its column it is clear, so
                    // the window shows through).
                    SessionsWebSidebar()
                        .frame(width: form.pageWidth(sidebar: sideWidth, total: total), alignment: .leading)
                        .frame(width: sideWidth, alignment: .leading)
                    Button { SBLayout.toggleSidebar() } label: {
                        Image(systemName: "sidebar.left").font(.system(size: 12)).foregroundStyle(.secondary)
                            .padding(8)
                    }
                    .buttonStyle(.plain)
                    .help("Hide the sessions sidebar (⌘S)")
                    .opacity(form.open ? 0 : 1)
                }
                    .frame(width: sideWidth)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .zIndex(form.isWide ? 10 : 0)   // over the terminal while a dropdown is open
                ResizeHandle { dx in
                    if dragStart == nil { dragStart = Double(sideWidth) }
                    width = min(1000, max(300, (dragStart ?? width) + dx))
                    if lay.compact { compactMax = width }
                } ended: { dragStart = nil }
            } else {
                Button { SBLayout.toggleSidebar() } label: {
                    Image(systemName: "sidebar.left").font(.system(size: 12)).foregroundStyle(.secondary)
                        .frame(width: 22).frame(maxHeight: .infinity, alignment: .top).padding(.top, 10)
                }
                .buttonStyle(.plain)
                .help("Show the sessions sidebar (⌘S)")
            }
            // The review list (⌘⇧L): next to the sidebar, unless it floats in its own window.
            if review.docked {
                ReviewPaneView(page: review.dockPage, floating: false)
                    .frame(width: reviewShown(total: total))
                ResizeHandle { dx in
                    if reviewDragStart == nil { reviewDragStart = Double(reviewShown(total: total)) }
                    review.setWidth((reviewDragStart ?? review.width) + dx)
                } ended: { reviewDragStart = nil }
            }
            VStack(spacing: 0) {
                WebBanner()
                // The conversation view (Conversation | Terminal): over this tab's terminal, which
                // keeps running under it. Off (the default): only the terminal.
                ZStack {
                    content
                    // Or a session of another machine (SBPeers), which has no terminal here.
                    if let k = peers.openKey ?? convKey {
                        SessionsWebSidebar(page: SessionsWeb.conv, convKey: k)
                            .background(Color(nsColor: .windowBackgroundColor))
                    }
                }
            }
            // Changes or File: on the right, over the browser while open. In this session (⌘I) too
            // when the session has no browser showing; with one, it is a column of its own (below).
            if let t = panes.tool, let kind = SBToolPage.Kind(rawValue: t), kind == .diff || kind == .file || kind == .display || (kind == .session && !sessionBeside) {
                let alone = kind == .session
                ResizeHandle { dx in
                    if alone {
                        if sessionDragStart == nil { sessionDragStart = Double(sessionAlone(total: total)) }
                        let w = min(1400, max(320, (sessionDragStart ?? sessionWidth) - dx))
                        if sidebarShown { sessionWidth = w } else { sessionWidthNoSide = w }
                    } else {
                        if paneDragStart == nil { paneDragStart = Double(paneShown(total: total)) }
                        paneWidth = min(1400, max(320, (paneDragStart ?? paneWidth) - dx))
                    }
                } ended: { paneDragStart = nil; sessionDragStart = nil }
                ToolPaneView(page: panes.toolPage(kind)) { panes.tool = nil }
                    .frame(width: alone ? sessionAlone(total: total) : paneShown(total: total))
            }
            // The session's browser: on the right, from the top of the window to the bottom, with
            // In this session (⌘I) left of it when that is open. Bigger: the browser (and ⌘I) are
            // drawn over the window (above), and their place here stays empty, so the terminal
            // keeps its size.
            else if let b = shownBrowser {
                let beside = sessionBeside
                let both = browseWidths(total: total, beside: beside)
                let w = both.browser
                if beside {
                    if b.big { Color.clear.frame(width: both.session + 7) }
                    else { sessionColumn(total: total, width: both.session, browser: both.browser) }
                }
                EdgeHandle(name: "normal") { dx in
                    // The browser's edge sets the terminal's width (the browser gets the rest), for
                    // this size of window: laptop-size or big display.
                    if paneDragStart == nil { paneDragStart = Double(both.term) }
                    let t = Double(max(320, CGFloat(paneDragStart ?? 0) + dx).rounded())
                    if lay.compact { termCompact = t } else { termWide = t }
                } ended: { paneDragStart = nil }
                if b.big {
                    Color.clear.frame(width: w)
                } else {
                    BrowserPaneView(browser: b).frame(width: w)
                }
            }
        }
    }

    /// This tab's agent session, when it shows the conversation view.
    private var convKey: String? {
        guard !conv.on.isEmpty, let k = SBConvView.key(surfaces: surfaceIDs), conv.on.contains(k) else { return nil }
        return k
    }

    /// The session this window belongs to.
    private var sessionID: String? {
        for id in surfaceIDs {
            if let view = SessionsAPI.surface(id: id),
               let controller = BaseTerminalController.controller(owning: view) as? TerminalController {
                return controller.sessionsWorkspace
            }
        }
        return nil
    }
}

/// A divider you drag: 7 points wide in the row itself (a 1-point line in the middle), so no
/// terminal or web view sits on top of it and takes the mouse.
struct ResizeHandle: View {
    let changed: (CGFloat) -> Void
    let ended: () -> Void
    @State private var hovering = false

    var body: some View {
        ZStack {
            Color.clear
            Rectangle().fill(Color.gray.opacity(hovering ? 0.5 : 0.25)).frame(width: 1)
        }
        .frame(width: 7)
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .highPriorityGesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { changed($0.translation.width) }
            .onEnded { _ in ended() })
    }
}

/// The panel above the terminal (a web page shipped in the app).
struct WebBanner: View {
    @ObservedObject var page = SessionsWeb.banner

    var body: some View {
        SessionsWebSidebar(page: page)
            .frame(height: SessionsWeb.bannerHeight)
    }
}
