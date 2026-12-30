import AppKit
import Combine
import SwiftUI

/// The window's layouts (asked 2026-12-29, design A: "when I'm on the laptop, when I'm on a
/// smaller screen or just the window is smaller, then when I click into a session by default,
/// let's make the two-column version of the left sidebar narrower. And then we have the "In this
/// session" panel on the right … And then if I open the browser, then the left sidebar goes away.").
///
///   Work (no browser):  sessions sidebar | terminal | In this session
///   Browse (⌘B, a link): Compact: terminal | In this session | browser (the sidebar hides itself);
///                        Wide: the sidebar stays.
///   Review (⌘\):         Compact: In this session (or the terminal: ⌘I swaps them) | big browser;
///                        Wide: terminal | In this session | big browser (the sidebar hides itself).
///
/// Compact is a window narrower than about 1,950 points (a laptop), Wide one wider (a big
/// display). The sidebar the layout hides is not your ⌘S choice (`sessions.sidebar.visible`
/// stays as you set it): when the browser goes, the sidebar comes back only if you had it shown.
@MainActor
final class SBLayout: ObservableObject {
    static let shared = SBLayout()

    /// A window narrower than about 1,950 points. It changes at 1,920 and 2,040 points, so the
    /// panes do not flicker while you drag the window's edge near the line.
    @Published private(set) var compact = true
    private var measured = false

    /// The sidebar shows although the layout would hide it: ⌘S, ⌘1, ⌘2, ⌘P, ⌘N or the sidebar
    /// button brought it back, or you went to another session while it showed (⌘↑ ⌘↓, ⌘[ ⌘], a
    /// click on a session in it: it does not go away under you). A click in the session (terminal,
    /// browser, In this session), a link, ⌘B, ⌘\ or ⌘L lets the layout hide it again.
    @Published var held = false

    /// In Review on a Compact window: the pane next to the big browser, In this session
    /// ("session", the default) or the terminal ("terminal"). The same for every session.
    @Published var companion: String { didSet { UserDefaults.standard.set(companion, forKey: Self.companionKey) } }
    static let companionKey = "sessions.layout.companion"
    /// In this session (⌘I) is open (default open): the same for every session, also after a restart.
    static let sessionOpenKey = "sessions.sessionpane.open"
    static let sidebarKey = "sessions.sidebar.visible"

    /// Each window's sidebar as it draws it now (by its session): on screen, its width, and its
    /// right edge with the review list docked next to it (a click right of it is in the session).
    struct Side { var onScreen = false, width: CGFloat = 0, right: CGFloat = 0 }
    var sides: [String: Side] = [:]
    /// The sidebar of the window you work in.
    var side: Side {
        guard let ws = (Self.frontWindow()?.windowController as? TerminalController)?.sessionsWorkspace else { return Side() }
        return sides[ws] ?? Side()
    }

    private var bag: Set<AnyCancellable> = []
    private var monitor: Any?
    private var lastTool: String?

    private init() {
        companion = UserDefaults.standard.string(forKey: Self.companionKey) == "terminal" ? "terminal" : "session"
    }

    func start() {
        guard monitor == nil else { return }
        let panes = SessionsDocPanes.shared
        let session = SBToolPage.Kind.session.rawValue
        if UserDefaults.standard.object(forKey: Self.sessionOpenKey) as? Bool ?? true, panes.tool == nil {
            panes.tool = session
            panes.toolPage(.session).push()
        }
        lastTool = panes.tool
        panes.$tool.dropFirst().removeDuplicates().sink { [weak self] t in self?.toolChanged(t) }.store(in: &bag)
        // The window you work in changed size (or another window became it).
        for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                MainActor.assumeIsolated {
                    guard let w = n.object as? NSWindow, w === Self.frontWindow() else { return }
                    self?.measure(w.frame.width)
                }
            }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
            MainActor.assumeIsolated { self?.clicked(e) }
            return e
        }
    }

    /// A window's sidebar as it draws it; the window you work in also sets Compact or Wide.
    func report(ws: String?, window: NSWindow?, total: CGFloat, side: Side) {
        if let ws { sides[ws] = side }
        if let window, window === Self.frontWindow() { measure(window.frame.width) }
    }

    /// The width of the window you work in: Compact or Wide. Only that window counts: a tab
    /// behind it can still have its old width, and two widths made the layout flip back and
    /// forth until AppKit gave up (a crash on the test copy). The change waits for the layout
    /// pass in progress to end.
    func measure(_ w: CGFloat) {
        guard w > 200 else { return }
        let c = !measured ? w < 1950 : (compact ? w <= 2040 : w < 1920)
        measured = true
        if c != compact { DispatchQueue.main.async { if self.compact != c { self.compact = c } } }
    }

    /// The layout would hide the sidebar for this browser (shown in the window, not popped out):
    /// Compact with the browser, or Bigger.
    func wantsSidebarHidden(_ b: SessionBrowser?) -> Bool {
        guard let b, b.isOpen, !b.popped, !b.hidden else { return false }
        return compact || b.big
    }

    /// The layout hides the sidebar now.
    func hidesSidebar(_ b: SessionBrowser?) -> Bool { wantsSidebarHidden(b) && !held }

    /// Review on a Compact window: one pane next to the big browser.
    func compactReview(_ b: SessionBrowser?) -> Bool {
        guard let b, b.isOpen, !b.popped, !b.hidden, b.big else { return false }
        return compact
    }

    /// In this session opened, closed, or gave way to Changes or a File.
    private func toolChanged(_ t: String?) {
        let session = SBToolPage.Kind.session.rawValue
        let before = lastTool
        lastTool = t
        let panes = SessionsDocPanes.shared
        if t == session { UserDefaults.standard.set(true, forKey: Self.sessionOpenKey); return }
        guard t == nil else { return }
        if before == session {
            // Closed while it records: it stays (its stop button is there).
            if SBReviewRecorder.shared.id != nil {
                NSSound.beep()
                DispatchQueue.main.async { if panes.tool == nil { panes.tool = session } }
                return
            }
            UserDefaults.standard.set(false, forKey: Self.sessionOpenKey)
        } else if before != nil, UserDefaults.standard.object(forKey: Self.sessionOpenKey) as? Bool ?? true {
            // Changes, a File, the Board or the Map closed: In this session is back.
            DispatchQueue.main.async {
                if panes.tool == nil { panes.tool = session; panes.toolPage(.session).push() }
            }
        }
    }

    private func clicked(_ e: NSEvent) {
        guard held, let w = e.window, let c = w.windowController as? TerminalController else { return }
        if SessionsFormState.shared.open { return }   // a dropdown of the sidebar, wider than it
        let right = sides[c.sessionsWorkspace]?.right ?? 0
        if e.locationInWindow.x > right + 2 { held = false }
    }

    /// Another session from the sidebar or the keys: the sidebar stays while it shows (P-2).
    func sessionPicked() { if side.onScreen { held = true } }

    /// A link, ⌘B, ⌘\ or ⌘L: the layout may hide the sidebar again.
    func browserAsked() { held = false }

    // MARK: Keys

    /// The window you work in: the key window, else the main one.
    static func frontWindow() -> NSWindow? {
        // Not NSApp.mainWindow: with no key window (the app in the background) it can be an older
        // window, not the one in front.
        if let w = NSApp.keyWindow, w.windowController is TerminalController { return w }
        return SessionsAPI.mainWindow()
    }

    /// The browser of the session in that window.
    static func frontBrowser() -> SessionBrowser? {
        guard let ws = (frontWindow()?.windowController as? TerminalController)?.sessionsWorkspace else { return nil }
        return SessionsDocPanes.shared.browsers[ws]
    }

    /// ⌘S and the sidebar button: show or hide the sidebar. Where the layout hides it, ⌘S shows it
    /// over the layout (and again hides it); your own choice stays as it is.
    static func toggleSidebar() {
        let d = UserDefaults.standard, L = shared
        let visible = d.object(forKey: sidebarKey) as? Bool ?? true
        if L.wantsSidebarHidden(frontBrowser()) {
            if visible && L.held { L.held = false } else { d.set(true, forKey: sidebarKey); L.held = true }
        } else {
            d.set(!visible, forKey: sidebarKey)
            L.held = false
        }
    }

    /// ⌘1 ⌘2 ⌘P ⌘N: the sidebar shows, also where the layout hid it.
    static func showSidebar() {
        UserDefaults.standard.set(true, forKey: sidebarKey)
        shared.held = true
    }

    /// ⌘I: In this session shows or hides. In Review on a Compact window it swaps with the
    /// terminal next to the big browser. It does not go away while it records.
    static func toggleSession() {
        let L = shared, panes = SessionsDocPanes.shared
        let session = SBToolPage.Kind.session.rawValue
        let recording = SBReviewRecorder.shared.id != nil
        if let b = frontBrowser(), L.compactReview(b), panes.tool == nil || panes.tool == session {
            if panes.tool == session && L.companion == "session" {
                if recording { NSSound.beep(); return }
                L.companion = "terminal"
                focusTerminal(b)
            } else {
                // In this session takes the terminal's place (it opens if it was closed).
                L.companion = "session"
                if panes.tool == nil { panes.toggle(.session) }
                if terminalHasKeyboard(b) { b.focusPage() }   // the terminal went out of sight
            }
            return
        }
        if panes.tool == session && recording { NSSound.beep(); return }
        panes.toggle(.session)
    }

    /// The terminal of the browser's session takes the keyboard, the browser stays big.
    static func focusTerminal(_ b: SessionBrowser) {
        let windows = SessionsAPI.windows(ofWorkspace: b.ws)
        let w = windows.first { $0.isKeyWindow } ?? windows.first { $0 === frontWindow() } ?? windows.first
        guard let w, let c = w.windowController as? BaseTerminalController, let v = c.focusedSurface else { return }
        c.focusSurface(v)
        w.makeFirstResponder(v)
    }

    static func terminalHasKeyboard(_ b: SessionBrowser) -> Bool {
        let windows = SessionsAPI.windows(ofWorkspace: b.ws)
        guard let w = windows.first(where: { $0.isKeyWindow }) ?? windows.first(where: { $0 === frontWindow() }) ?? windows.first else { return false }
        return w.firstResponder is Ghostty.SurfaceView
    }

    // MARK: Checks

    /// For checks: the layout of the key window as it is now.
    func state() -> [String: Any] {
        let b = Self.frontBrowser()
        let panes = SessionsDocPanes.shared
        func frame(_ v: NSView?) -> [CGFloat] {
            guard let v, v.window != nil, !v.isHiddenOrHasHiddenAncestor else { return [] }
            let f = v.convert(v.bounds, to: nil)
            return [f.minX.rounded(), f.width.rounded()]
        }
        let w = Self.frontWindow()
        let term = (w?.windowController as? BaseTerminalController)?.focusedSurface
        let sessionPage = SessionsDocPanes.madeToolPage(.session)?.webView
        return [
            "compact": compact, "held": held, "companion": companion,
            "window_width": w?.frame.width ?? 0,
            "sidebar_visible_setting": UserDefaults.standard.object(forKey: Self.sidebarKey) as? Bool ?? true,
            "sidebar_right": side.right,
            "sidebar": side.onScreen ? [0, side.width.rounded()] : [],
            "terminal": frame(term),
            "session": panes.tool == SBToolPage.Kind.session.rawValue ? frame(sessionPage) : [],
            "tool": panes.tool ?? "",
            "browser": frame(b?.front?.currentView),
            "big": b?.big ?? false, "browser_hidden": b?.hidden ?? true, "browser_open": b?.isOpen ?? false,
            "keyboard": SessionsAPI.responderName(w?.firstResponder),
            "recording": SBReviewRecorder.shared.id != nil,
        ]
    }
}
