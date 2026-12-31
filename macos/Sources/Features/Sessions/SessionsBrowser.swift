import AppKit
import Combine
import SwiftUI
import WebKit

// The browser of a session: on the right of the terminal, from the top of the window to the
// bottom. Every link the session's terminal opens, and every link you click in the panel or
// ⌘-click in the terminal, opens as a tab here (sign-in pages still go to your own browser).
//
// - Tabs: web pages on the left, Simplero Docs on the right (amber, with a page sign ▤).
// - Toolbar: back, forward, reload, the address (a web address, or words to search for),
//   Note (⌘⇧J), Bigger (⌘\), Pop out.
// - The sticky note: the session's text, then yours ("You"). A small note over the window that
//   takes no room of its own. It starts over the right edge of the terminal, just left of the
//   page, so it does not cover the page; drag it by its top bar to any place (also over the
//   page). The session writes it with `switchboard-open URL --note "…"` and reads it with
//   `switchboard-note`.
// - Bigger: the terminal folds into a thin rail with the session's state; ⌘\ brings it back.
// - Pop out: the browser, its tabs and its note go into a window of their own.
//
// Each session keeps its own tabs and note, also after a restart (browser.json in Switchboard's
// data folder).

// MARK: - One session's browser

@MainActor
final class SessionBrowser: ObservableObject {
    /// The session (TerminalController.sessionsWorkspace).
    let ws: String
    /// When the session last showed (in front, or its browser in a window of its own).
    var lastShown = Date()
    /// A session that did not show for this long lets go of its Chrome pages (DocPage.sleep).
    static let sleepAfter: TimeInterval = {
        // A test copy can make it short.
        if SBPaths.quiet, let s = ProcessInfo.processInfo.environment["SWITCHBOARD_QA_BROWSER_SLEEP"], let v = Double(s) { return v }
        return 30 * 60
    }()
    /// The session shows now: it is in front, or its browser is in a window of its own.
    var isShown: Bool { popped || SessionsDocPanes.shownSession == ws }
    /// The session's key (claude:<id>), for the saved tabs. "ws:<id>" until it is known.
    var key: String

    @Published private(set) var tabs: [DocPage] = [] {
        didSet { if tabs.isEmpty != oldValue.isEmpty { SessionsDocPanes.shared.layoutChanged() } }
    }
    @Published private(set) var front: DocPage? {
        didSet { if !noteShown { noteView.removeFromSuperview() } }   // a tab without a note shows none
    }
    /// Bigger: the terminal folds into a thin rail.
    @Published private(set) var big = false { didSet { if big != oldValue { SessionsDocPanes.shared.layoutChanged() } } }

    /// Bigger or Smaller (⌘\). Bigger: the terminal is out of sight, so the page takes the
    /// keyboard. Smaller: the browser keeps the keyboard when it had it.
    func setBig(_ on: Bool) {
        guard on != big, !(on && (popped || !isOpen)) else { return }
        let had = hasKeyboardInSession
        big = on
        if on || had { focusPage() }
    }
    /// The browser is in a window of its own.
    @Published private(set) var popped = false { didSet { SessionsDocPanes.shared.layoutChanged() } }
    /// Hidden (⌘B): out of the way, the terminal takes the full width. Its tabs, notes, phone
    /// modes and places stay; ⌘B, ⌘L or a new link shows it again.
    @Published private(set) var hidden = false { didSet { if hidden != oldValue { SessionsDocPanes.shared.layoutChanged(); changed() } } }

    /// The browser was in Bigger when it was hidden: it shows in Bigger again. Its widths (normal
    /// and Bigger) are the window's, and hiding does not change them (Calvin, 2026-12-05: "Remember
    /// browser width when I hit cmd-B. If it was expanded, re-open exapnded.").
    private(set) var bigWhenShown = false

    /// Hide the browser or show it again (⌘B, the toolbar's Hide button, the panel's Browser
    /// button, a new link). It shows again as it was: in Bigger if it was in Bigger.
    func setHidden(_ on: Bool) {
        guard on != hidden else { return }
        if on {
            let had = hasKeyboardInSession || popWindow?.isKeyWindow == true
            if popped { popIn() }
            bigWhenShown = big
            big = false
            hidden = true
            // The note goes with the browser (it comes back with it, at its place). It stayed in
            // the window before, where nothing placed it any more: ✕ and dragging did nothing.
            noteView.removeFromSuperview()
            if had { focusTerminal() }
        } else {
            let wasBig = bigWhenShown
            bigWhenShown = false
            hidden = false
            if wasBig { setBig(true) }   // Bigger takes the keyboard, as ⌘\ does
        }
    }

    // The sticky note belongs to a tab (DocPage): its text, the session's part and yours ("You").
    // These are the note of the tab in front. The browser keeps how the note shows: folded or
    // not, and where it sits: from the top left corner of the page to the note's top left
    // corner (nil: its first place, just left of the page).
    var noteAgent: String { get { front?.noteAgent ?? "" } set { front?.noteAgent = newValue } }
    var noteYou: String { get { front?.noteYou ?? "" } set { front?.noteYou = newValue } }
    /// ⌘↩ could not send your part: why, under it.
    @Published var noteSendProblem: String?
    var noteAt: Double { front?.noteAt ?? 0 }
    /// The note of the tab in front shows (a tab with no note shows none).
    var noteShown: Bool { get { front?.noteShown ?? false } set { front?.noteShown = newValue } }
    /// A tab started or stopped loading: the line at the page's bottom left shows it.
    func loadChanged() { objectWillChange.send() }

    /// A tab's note changed: the note view and the page's place show it, and it is saved. A note
    /// turned off (its ✕) leaves the window at once, also when no page place is there to do it.
    func noteChanged() {
        if !noteShown { noteView.removeFromSuperview() }
        objectWillChange.send()
        changed()
    }
    @Published var noteFolded = false { didSet { if noteFolded != oldValue { changed() } } }
    @Published var notePos: CGPoint?
    /// The page came from a card of the review list: the note's first place is at the bottom, under
    /// the cards, not over them (Calvin, 2026-12-31: "when I click to open one of these cards and
    /// open it in the browser, then move the Post-it note down below").
    @Published var noteBottom = false
    /// The link a review card opens next (SBReviewPane sets it just before it opens the link).
    static var nextOpenFromReview: URL?
    /// Where the note shows now (its place after it is kept inside the window), for a drag.
    var noteShownAt = CGPoint.zero
    /// The tallest the note gets: 40% of the window it is in. Its text scrolls past that.
    @Published var noteMaxHeight: CGFloat = 400
    /// Where the tab row is in its window (for checks).
    var tabRowFrame: CGRect = .zero
    /// Where the tab row's + button is (SwiftUI's global frame), for checks of its menu.
    var plusFrame: CGRect = .zero
    /// The note's ✕ or − under the mouse ("close", "fold"), for their hover background.
    @Published var noteHover: String?
    /// Where the note's parts are (its title bar and its buttons), from its top left corner.
    var noteZones: [String: CGRect] = [:]
    /// The note is being dragged by its title bar.
    var noteDragging = false
    static let noteWidth: CGFloat = 260
    /// The narrowest the browser gets, at its normal width and in Bigger (so the page never goes away).
    static let minWidth: CGFloat = 320

    /// Tabs you closed, last one last (⌘⇧T opens it again).
    private var closedTabs: [(url: URL, doc: Bool, engine: DocPage.Engine)] = []
    /// The address fields (one per place the browser shows; the one in the window the page is in counts).
    let addressFields = NSHashTable<NSTextField>.weakObjects()
    private(set) var popWindow: NSWindow?
    private var popDelegate: PopOutDelegate?

    /// The note is a view of its own on top of the window (over the terminal, the page and all
    /// else), so it takes no room in the layout.
    lazy var noteView: NoteHostingView = {
        let v = NoteHostingView(rootView: StickyNoteView(browser: self))
        v.browser = self
        v.appearance = NSAppearance(named: .aqua)   // a sticky note is yellow paper, also in dark mode
        v.wantsLayer = true
        v.layer?.masksToBounds = false
        v.layer?.shadowColor = NSColor.black.cgColor
        v.layer?.shadowOpacity = 0.35
        v.layer?.shadowRadius = 14
        v.layer?.shadowOffset = CGSize(width: 0, height: -8)
        return v
    }()

    init(ws: String, key: String) {
        self.ws = ws
        self.key = key
    }

    /// The browser shows: it has at least one tab.
    var isOpen: Bool { !tabs.isEmpty }

    /// The tabs in the order the tab row shows them: web pages, then Docs.
    var shownTabs: [DocPage] { tabs.filter { !$0.isDoc } + tabs.filter { $0.isDoc } }

    var sessionName: String {
        Switchboard.shared.entry(key)?.name ?? SessionsStore.shared.payload?.s.first { $0.k == key }?.n ?? "This session"
    }

    // MARK: Tabs

    func add(_ page: DocPage, after: DocPage? = nil, show: Bool = true) {
        page.browser = self
        if let after, let i = tabs.firstIndex(where: { $0 === after }) { tabs.insert(page, at: i + 1) } else { tabs.append(page) }
        if show || front == nil { front = page }
        changed()
    }

    /// Open a link as a tab. A tab that shows the same page already comes to the front and loads
    /// it again (the session opens it again after a change).
    func open(_ link: URL, show: Bool = true) {
        if show { setHidden(false) }   // a new link shows the browser again (in Bigger if it was)
        let fromCard = Self.nextOpenFromReview.map { Self.samePage($0, link) } ?? false
        Self.nextOpenFromReview = nil
        if fromCard { notePos = nil }   // a card puts the note at its first place: the bottom
        if fromCard != noteBottom { noteBottom = fromCard }
        let (url, phone) = Self.phoneMark(link)
        if let same = tab(for: url) {
            if show { front = same }
            same.openedURL = url
            same.noteFromHelper = false   // opened again: the session's newest Review line counts (or a new --note)
            if phone { same.setPhone(true, reload: false) }
            same.load(url)
            changed()
            fillReview(same)
            return
        }
        let page = DocPage()
        page.isDoc = SessionsDocPanes.isDoc(url)
        page.openedURL = url
        add(page, show: show)
        if phone { page.setPhone(true, reload: false) }
        page.load(url)
        fillReview(page)
    }

    /// A link a session wrote for a phone-width check carries `sb=phone` in its query (Calvin,
    /// 2026-12-10: "a way that the AI can tell you that this is a mobile view and then … when I
    /// click it opens the mobile version … right away"). The tab opens with Phone on (⌘⇧M), and
    /// the page loads without the mark. In any other browser the mark does nothing.
    nonisolated static func phoneMark(_ u: URL) -> (URL, Bool) {
        guard var c = URLComponents(url: u, resolvingAgainstBaseURL: false),
              let items = c.queryItems, items.contains(where: { $0.name == "sb" && $0.value?.lowercased() == "phone" })
        else { return (u, false) }
        let rest = items.filter { $0.name != "sb" }
        c.queryItems = rest.isEmpty ? nil : rest
        return (c.url ?? u, true)
    }

    /// The tab that shows this link (also after the page sent it on: by the link it opened with).
    func tab(for url: URL) -> DocPage? {
        tabs.first { Self.samePage($0.url, url) || Self.samePage($0.openedURL, url) }
    }

    /// The tab's note from the session's own words: the "Review:" bullets the session wrote under
    /// this link (SBReview). Only a Review with 2 or more bullets makes a note: a one-sentence
    /// Review is for a link you asked for, and needs no note (Calvin, 2026-11-30: "if I ask for a
    /// thing and I get the thing, I don't need a sticky … if we're 10 iterations deep and there's
    /// like three things I need to review … bullet, bullet, bullet"). The conversation may get it a
    /// moment after the link opened: look again every 3 seconds, for 30 seconds. A note the session
    /// gave with switchboard-open --note stays.
    ///
    /// A page the session put on the review list takes its note from that item instead: only its
    /// --note, never its check, which the card already shows. No --note: no note.
    func fillReview(_ page: DocPage) {
        guard let link = page.openedURL else { return }
        page.reviewGen += 1
        let gen = page.reviewGen, key = key
        Task { @MainActor [weak self, weak page] in
            for _ in 0..<11 {
                guard let page, page.reviewGen == gen, !page.noteFromHelper else { return }
                if let it = self?.reviewItem(for: link) { self?.useItemNote(it, on: page); return }
                if let e = Switchboard.shared.entry(key), let r = await SBReview.review(for: link, entry: e) {
                    guard page.reviewGen == gen, !page.noteFromHelper else { return }
                    if r.makesNote, page.noteAgent != r.note { self?.setNote(r.note, on: page) }
                    return
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    /// This session's review item for a page (the newest, when there are more).
    func reviewItem(for url: URL) -> SBReviewItem? {
        let list = SBReviewList.shared
        return list.items.filter { it in
            guard let s = it.url, let u = URL(string: s) else { return false }
            return (it.k == key || list.currentKey(it.k) == key) && Self.samePage(Self.phoneMark(u).0, url)
        }.max { $0.updated < $1.updated }
    }

    /// The note of a page from its review item: the item's note, or none. Your own words stay.
    func useItemNote(_ it: SBReviewItem, on page: DocPage) {
        guard !page.noteFromHelper else { return }
        page.reviewGen += 1   // a look for a Review line that still runs stops
        let n = (it.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty {
            let text = SBReview.bulleted(n)
            guard page.noteAgent != text || !page.noteShown else { return }
            page.noteAgent = text
            page.noteAt = Date().timeIntervalSince1970
            page.noteShown = true
            noteFolded = false
        } else {
            guard !page.noteAgent.isEmpty else { return }
            page.noteAgent = ""
            if page.noteYou.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { page.noteShown = false }
        }
        noteChanged()
    }

    /// A review item was added or changed: the open tabs of its page show its note.
    func reviewItemChanged(_ it: SBReviewItem) {
        guard it.k == key || SBReviewList.shared.currentKey(it.k) == key,
              let s = it.url, let u = URL(string: s) else { return }
        let url = Self.phoneMark(u).0
        for page in tabs where Self.samePage(page.url, url) || Self.samePage(page.openedURL, url) {
            if let newest = reviewItem(for: url), newest.id == it.id { useItemNote(it, on: page) }
        }
    }

    private static func samePage(_ a: URL?, _ b: URL) -> Bool {
        guard let a else { return false }
        let cut = { (u: URL) in u.absoluteString.split(separator: "#", maxSplits: 1).first.map(String.init) ?? u.absoluteString }
        return cut(a) == cut(b)
    }

    func select(_ page: DocPage) {
        guard tabs.contains(where: { $0 === page }) else { return }
        front = page
        page.loadIfPending()
        changed()
    }

    /// The next (+1) or previous (-1) tab in the tab row, round (⌃⇥ ⌘⇧→, ⌃⇧⇥ ⌘⇧←).
    func step(_ d: Int) {
        let order = shownTabs
        guard let f = front, let i = order.firstIndex(where: { $0 === f }), order.count > 1 else { return }
        select(order[(i + d + order.count) % order.count])
        focusPage()
    }

    /// A new tab next to `after` that loads `url` (a link ⌘-clicked or opened from a page's menu).
    func openTab(_ url: URL, after: DocPage?, engine: DocPage.Engine? = nil) {
        let page = DocPage(engine: engine)
        page.isDoc = SessionsDocPanes.isDoc(url)
        page.openedURL = url
        add(page, after: after)
        page.load(url)
    }

    /// A new empty tab, with the keyboard in the address field (⌘T, +; "New tab in Safari").
    func newTab(engine: DocPage.Engine? = nil) {
        let page = DocPage(engine: engine)
        add(page)
        if popped { popWindow?.makeKeyAndOrderFront(nil) }
        focusAddress()
    }

    func close(_ page: DocPage) {
        guard let i = tabs.firstIndex(where: { $0 === page }) else { return }
        remember(page)
        let order = shownTabs
        let j = order.firstIndex { $0 === page } ?? 0
        let hadKeyboard = page.currentView?.window.map { hasKeyboard(in: $0) } ?? false
        retire(page)
        tabs.remove(at: i)
        if front === page {
            // The tab on its right comes to the front, else the one on its left.
            let rest = order.filter { $0 !== page }
            front = rest.isEmpty ? nil : rest[min(j, rest.count - 1)]
            front?.loadIfPending()
            if hadKeyboard, front != nil { focusPage() }
        }
        if tabs.isEmpty { lastTabClosed() }
        changed()
    }

    /// Close every tab: the browser closes (its note stays for the session).
    func closeAll() {
        guard !tabs.isEmpty else { return }
        for p in shownTabs { remember(p); retire(p) }
        tabs = []
        front = nil
        lastTabClosed()
        changed()
    }

    func closeOthers(_ keep: DocPage) {
        for p in tabs where p !== keep { remember(p); retire(p) }
        tabs = tabs.filter { $0 === keep }
        front = keep
        keep.loadIfPending()
        changed()
    }

    /// ⌘⇧T: the tab you closed last opens again.
    func reopenClosed() {
        guard let last = closedTabs.popLast() else { return }
        let page = DocPage(engine: last.engine)
        page.isDoc = last.doc
        add(page)
        page.load(last.url)
    }

    private func remember(_ page: DocPage) {
        guard let u = page.url, u.absoluteString != "about:blank" else { return }
        closedTabs.append((u, page.isDoc, page.engine))
        if closedTabs.count > 30 { closedTabs.removeFirst() }
    }

    private func retire(_ page: DocPage) {
        page.webView.stopLoading()
        page.webView.removeFromSuperview()
        page.closeEngine()
        page.browser = nil
    }

    /// The last tab closed: the browser closes, and the terminal has the keyboard again.
    private func lastTabClosed() {
        noteView.removeFromSuperview()
        big = false
        bigWhenShown = false
        if popped { popIn() }
        focusTerminal()
    }

    /// The pages of a session that is gone (its tabs stay saved for when it runs again).
    func discard() {
        if popped { popIn() }
        for p in tabs { retire(p) }
        tabs = []
        front = nil
        noteView.removeFromSuperview()
    }

    /// What you typed in the address field: a web address, or words to search for.
    func go(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let url = Self.address(t)
        if let page = front {
            page.load(url)
        } else {
            let page = DocPage()
            add(page)
            page.load(url)
        }
        focusPage()
    }

    /// "us.simplero.6.test/admin" → https://…; "localhost:3000" → http://…; words → a Google search.
    nonisolated static func address(_ t: String) -> URL {
        if let u = URL(string: t), let s = u.scheme?.lowercased(), ["http", "https", "file", "about", "data"].contains(s) { return u }
        let host = String(t.split(separator: "/", maxSplits: 1).first ?? "")
        let bare = host.split(separator: ":").first.map(String.init) ?? host
        let local = ["localhost", "127.0.0.1", "0.0.0.0"].contains(bare.lowercased())
        if !t.contains(" "), local || (bare.contains(".") && Double(bare) == nil && !bare.hasPrefix(".") && !bare.hasSuffix(".")),
           let u = URL(string: (local ? "http://" : "https://") + t) {
            return u
        }
        var c = URLComponents(string: "https://www.google.com/search")!
        c.queryItems = [URLQueryItem(name: "q", value: t)]
        return c.url!
    }

    /// "Open in browser" (⌘⇧O): the page in front opens in your own browser; its tab stays.
    func openFrontInSystemBrowser() {
        guard let u = front?.liveURL ?? front?.url, u.absoluteString != "about:blank" else { return }
        SessionsLinkOpener.openInSystemBrowser(u)
    }

    // MARK: Bigger, pop out

    func popOut() {
        if popped { popWindow?.makeKeyAndOrderFront(nil); return }
        guard isOpen else { return }
        big = false
        let main = SessionsAPI.windows(ofWorkspace: ws).first ?? SessionsAPI.mainWindow()
        let size = NSSize(width: min(1200, (main?.frame.width ?? 1400) * 0.7), height: min(900, (main?.frame.height ?? 1000) * 0.8))
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.title = "\(sessionName) · browser"
        w.minSize = NSSize(width: 480, height: 360)
        let host = NSHostingView(rootView: BrowserPaneView(browser: self, popped: true))
        w.contentView = host
        if let main {
            let f = main.frame
            w.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.midY - size.height / 2))
        } else {
            w.center()
        }
        let d = PopOutDelegate(self)
        w.delegate = d
        popDelegate = d
        popWindow = w
        popped = true
        // The pages leave the session window, so the window of their own takes them.
        for p in tabs { p.currentView?.removeFromSuperview() }
        noteView.removeFromSuperview()
        if SBPaths.quiet { w.orderFront(nil) } else { w.makeKeyAndOrderFront(nil) }
        changed()
    }

    /// Back into the session (also when you close the window of its own).
    func popIn() {
        guard popped else { return }
        let w = popWindow
        popWindow = nil
        w?.delegate = nil
        popDelegate = nil
        for p in tabs where p.currentView?.window === w { p.currentView?.removeFromSuperview() }
        if noteView.window === w { noteView.removeFromSuperview() }
        w?.contentView = nil
        w?.orderOut(nil)
        popped = false
        changed()
    }

    // MARK: Keyboard

    /// The keyboard is in this browser in that window: a page, the address field, the find
    /// field or the note.
    func hasKeyboard(in w: NSWindow) -> Bool {
        guard let r = w.firstResponder else { return false }
        if let v = r as? NSView {
            if tabs.contains(where: { $0.hasPage(v) }) { return true }
            if v.isDescendant(of: noteView) { return true }
        }
        // A text field's editor: the address field or the find field.
        if let f = (r as? NSTextView)?.delegate as? NSTextField {
            if addressFields.contains(f) || tabs.contains(where: { $0.findFields.contains(f) }) { return true }
        }
        return false
    }

    /// The keyboard is in this browser in one of the session's windows.
    private var hasKeyboardInSession: Bool {
        SessionsAPI.windows(ofWorkspace: ws).contains { $0.isKeyWindow && hasKeyboard(in: $0) }
    }

    /// The address field takes the keyboard, with its text selected (⌘L). The field may come a
    /// moment later (the browser just opened): try again for half a second.
    func focusAddress(tries: Int = 15) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let fields = self.addressFields.allObjects.filter { $0.window != nil }
            let place = self.front?.currentView?.window
            let f = fields.first { $0.window === place && $0.window?.isKeyWindow == true }
                ?? fields.first { $0.window?.isKeyWindow == true } ?? fields.first { $0.window === place } ?? fields.first
            guard let f, let w = f.window, tries < 15 || place != nil || self.front == nil else {
                if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { self.focusAddress(tries: tries - 1) } }
                return
            }
            w.makeFirstResponder(f)
            f.currentEditor()?.selectAll(nil)
        }
    }

    /// The page in front takes the keyboard. After a tab switch the page joins its window a
    /// moment later: try again for half a second (else the keyboard landed nowhere).
    func focusPage(tries: Int = 15) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let page = self.front else { return }
            guard page.currentView?.window != nil, page.keyView != nil else {
                if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { self.focusPage(tries: tries - 1) } }
                return
            }
            page.focusPageView()
        }
    }

    /// The session's terminal takes the keyboard (esc in the address field, the last tab closed).
    func focusTerminal() {
        // Bigger hides the terminal: it comes back first.
        if big { big = false }
        let windows = SessionsAPI.windows(ofWorkspace: ws)
        let w = windows.first { $0.isKeyWindow } ?? windows.first { $0 === $0.tabGroup?.selectedWindow } ?? windows.first
        guard let w, let c = w.windowController as? BaseTerminalController, let v = c.focusedSurface else { return }
        if popWindow?.isKeyWindow == true { SessionsAPI.bringForward(w) }
        c.focusSurface(v)
        w.makeFirstResponder(v)
    }

    // MARK: The note

    /// The session wrote the note of a tab (its Review line, or switchboard-open --note): it
    /// shows, unfolded. No tab given: the tab in front.
    /// A note from switchboard-open --note always shows; each of its lines is a bullet when it has
    /// more than one.
    func setNote(_ text: String, on tab: DocPage? = nil, fromHelper: Bool = false) {
        guard let page = tab ?? front else { return }
        if fromHelper { page.noteFromHelper = true }
        page.noteAgent = fromHelper ? SBReview.bulleted(text) : text.trimmingCharacters(in: .whitespacesAndNewlines)
        page.noteAt = Date().timeIntervalSince1970
        page.noteShown = true
        noteFolded = false
        noteChanged()
    }

    /// The note as the session reads it (switchboard-note): its part, then yours, then what you
    /// sent with ⌘↩ last.
    var noteText: String {
        var out = noteAgent
        if !out.isEmpty { out += "\n\n" }
        out += "You:\n" + noteYou + "\n"
        if let s = front?.noteSent, !s.isEmpty { out += "\nYou (sent):\n" + s + "\n" }
        return out
    }

    /// ⌘↩ in your part: it goes to the session as your message, with what it answers (the page
    /// and the session's note), and is sent. A busy agent gets it too (it keeps typed messages
    /// for later). Your part is then empty, and a line under it says where it went (Calvin,
    /// 2026-11-30: "if I hit command enter, I would expect this to then be submitted into the
    /// conversation … Otherwise, honestly, what's the point of me typing something there?").
    @discardableResult
    func sendYou() -> Bool {
        guard let page = front else { return false }
        let you = page.noteYou.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !you.isEmpty else { return false }
        let url = page.liveURL ?? page.openedURL
        // The same way as a message from the sidebar (the "send" operation).
        guard Switchboard.shared.send(key, Self.youMessage(url: url, note: page.noteAgent, you: you)).0 else {
            noteSendProblem = "The session does not run. Start it, then press ⌘↩ again."
            return false
        }
        noteSendProblem = nil
        page.noteSent = you
        page.noteSentAt = Date().timeIntervalSince1970
        page.noteSentTo = sessionName
        page.noteYou = ""
        changed()
        return true
    }

    /// One line: `About <page> — your note: "<the note>" — <your first name>: <what you wrote>`.
    /// The note's lines (its bullets) are joined with "; ".
    static func youMessage(url: URL?, note: String, you: String) -> String {
        let one = { (s: String) in s.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        let lines = one(note).map { $0.hasPrefix("• ") ? String($0.dropFirst(2)) : $0 }
        let name = NSFullUserName().split(separator: " ").first.map(String.init) ?? "Me"
        var parts: [String] = []
        if let url { parts.append("About " + url.absoluteString) }
        if !lines.isEmpty { parts.append("your note: \"" + lines.joined(separator: "; ") + "\"") }
        parts.append(name + ": " + one(you).joined(separator: " "))
        return parts.joined(separator: " — ")
    }

    /// ⌘⇧J: the note shows and takes the keyboard; again (while it has the keyboard) it hides.
    func toggleNote() {
        if noteShown && !noteFolded && noteHasKeyboard {
            noteShown = false
            focusPage()
            return
        }
        noteShown = true
        noteFolded = false
        if popped { popWindow?.makeKeyAndOrderFront(nil) }
        focusNote()
    }

    var noteHasKeyboard: Bool {
        guard let r = noteView.window?.firstResponder as? NSView else { return false }
        return r.isDescendant(of: noteView)
    }

    /// Your part of the note takes the keyboard. The note may join the page a moment later.
    /// The note's text views, the session's part first, yours last.
    private var noteTexts: [NSTextView] {
        var texts: [NSTextView] = []
        var stack: [NSView] = [noteView]
        while let v = stack.popLast() {
            if let t = v as? NSTextView { texts.append(t) } else { stack += v.subviews.reversed() }
        }
        return texts.sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
    }

    /// For checks: your part takes the keyboard now (a test copy's window is never the key
    /// window, and SwiftUI gives the keyboard back to the window a moment later there).
    func focusYouNow() -> Bool {
        guard let t = noteTexts.last, let w = t.window else { return false }
        return w.makeFirstResponder(t)
    }

    /// Your part of the note has the keyboard (⌘↩ sends it).
    var noteYouHasKeyboard: Bool {
        guard let r = noteView.window?.firstResponder as? NSTextView, let you = noteTexts.last else { return false }
        return r === you
    }

    func focusNote(tries: Int = 15) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let t = self.noteTexts.last, let w = t.window else {
                self.objectWillChange.send()
                if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { self.focusNote(tries: tries - 1) } }
                return
            }
            w.makeFirstResponder(t)
            t.setSelectedRange(NSRange(location: (t.string as NSString).length, length: 0))
        }
    }

    // MARK: Saving

    /// Something changed that is saved (tabs, the tab in front, the note): save soon.
    func changed() {
        BrowserStore.shared.scheduleSave()
    }

    var state: [String: Any] {
        let kept = shownTabs.filter { $0.url != nil && $0.url?.absoluteString != "about:blank" }
        var d: [String: Any] = [
            "tabs": kept.map { p in
                var t: [String: Any] = ["u": p.url?.absoluteString ?? "", "t": p.title, "d": p.isDoc]
                if !p.noteAgent.isEmpty || !p.noteYou.isEmpty || p.noteShown || !p.noteSent.isEmpty {
                    t["n"] = ["a": p.noteAgent, "you": p.noteYou, "at": p.noteAt, "shown": p.noteShown, "own": p.noteFromHelper,
                              "sent": p.noteSent, "sat": p.noteSentAt, "sto": p.noteSentTo] as [String: Any]
                }
                if let o = p.openedURL { t["o"] = o.absoluteString }
                if p.phone { t["ph"] = true }
                if p.engine != DocPage.defaultEngine { t["e"] = p.engine.rawValue }
                if abs(p.zoom - 1) > 0.001 { t["z"] = Double(p.zoom) }
                return t
            },
            "at": Date().timeIntervalSince1970,
            "note": ["fold": noteFolded] as [String: Any],
            "hidden": hidden,
        ]
        if hidden && bigWhenShown { d["hb"] = true }   // hidden from Bigger: it shows in Bigger again
        if let p = notePos, var n = d["note"] as? [String: Any] { n["nx"] = Double(p.x); n["ny"] = Double(p.y); d["note"] = n }
        if let f = front, let i = kept.firstIndex(where: { $0 === f }) { d["f"] = i }
        return d
    }

    /// The tabs and note saved for this session. Only the tab in front loads now; the others
    /// load when you first look at them.
    func restore(_ st: [String: Any]) {
        let rows = (st["tabs"] as? [[String: Any]]) ?? []
        for r in rows {
            guard let s = r["u"] as? String, let u = URL(string: s) else { continue }
            let page = DocPage(engine: (r["e"] as? String).flatMap(DocPage.Engine.init(rawValue:)))
            page.isDoc = r["d"] as? Bool ?? SessionsDocPanes.isDoc(u)
            page.setPending(u, title: r["t"] as? String ?? "")
            page.openedURL = (r["o"] as? String).flatMap(URL.init(string:))
            if r["ph"] as? Bool == true { page.setPhone(true, reload: false) }
            if let z = (r["z"] as? NSNumber)?.doubleValue { page.setZoom(CGFloat(z)) }
            if let n = r["n"] as? [String: Any] {
                page.noteAgent = n["a"] as? String ?? ""
                page.noteYou = n["you"] as? String ?? ""
                page.noteAt = (n["at"] as? NSNumber)?.doubleValue ?? 0
                page.noteShown = n["shown"] as? Bool ?? false
                page.noteFromHelper = n["own"] as? Bool ?? false
                page.noteSent = n["sent"] as? String ?? ""
                page.noteSentAt = (n["sat"] as? NSNumber)?.doubleValue ?? 0
                page.noteSentTo = n["sto"] as? String ?? ""
            }
            page.browser = self
            tabs.append(page)
        }
        let order = shownTabs
        if !order.isEmpty { front = order[min(max(0, st["f"] as? Int ?? 0), order.count - 1)] }
        hidden = st["hidden"] as? Bool ?? false
        bigWhenShown = hidden && st["hb"] as? Bool == true
        front?.loadIfPending()
        if let n = st["note"] as? [String: Any] {
            noteFolded = n["fold"] as? Bool ?? false
            if let x = (n["nx"] as? NSNumber)?.doubleValue, let y = (n["ny"] as? NSNumber)?.doubleValue { notePos = CGPoint(x: x, y: y) }
        }
    }
}

/// The keys of a real browser (Chrome, Safari), while the browser has the keyboard. Letters and
/// signs by the character the layout types, never the key code.
///   ⌘R reload · ⌘⇧R reload past the cache · ⌘. stop (and esc in the page while it loads)
///   ⌘← ⌘→ back, forward (while no text field in the page has the keyboard: there they move the caret)
///   ⌘+ ⌘− ⌘0 zoom the page (a web tab; a Doc zooms itself)
///   ⌘⇧← ⌘⇧→ and ⌃⇧⇥ ⌃⇥ the tab before, after (⌘⇧← ⌘⇧→ select text in a text field instead)
///   ⌥⌘I the page's developer tools (Chrome's DevTools, Safari's Web Inspector)
/// ⌘[ ⌘] stay the sessions' back and forward, ⌘⇧[ ⌘⇧] stay Ghostty's, ⌘1…⌘9 stay Switchboard's
/// (⌘1 ⌘2 the sidebar's columns) (Calvin, 2026-11-29: "keep cmd-[] for the sessions"). ⌘F ⌘G
/// ⇧⌘G find (SessionsSidebar). Those, and every other key that is not the browser's, go to the
/// page first; Switchboard does them only when the page does not take them (SessionsStore.appAction).
@MainActor
enum BrowserKeys {
    static let zooms: [CGFloat] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    /// The last key passed on to a text field in the page (see handle).
    private static weak var passedOn: NSEvent?

    static func handle(_ event: NSEvent, mods: NSEvent.ModifierFlags, ch: String, browser b: SessionsBrowserRef, window w: NSWindow) -> Bool {
        guard let page = b.front else { return false }
        // The page itself has the keyboard (not the address field, the find field or the note).
        let inPage = page.hasPage(w.firstResponder)
        let repeatOK = !event.isARepeat
        // An event this code passed on to a text field in the page, back again (WebKit sends a key
        // the page did not take through the app once more): it is not ours.
        if event === passedOn { return false }
        // An Edit key a system shortcut shares the physical key with (Dvorak's ⇧⌘Z): neither the
        // Chrome page nor the Edit menu gets it, so it is done here (SessionsKeys).
        if let edit = SessionsKeys.editKeyTakenBySystem(event) {
            if inPage, page.engine == .chrome, let c = page.cefPage { if repeatOK { c.edit(edit) }; return true }
            if let t = w.firstResponder as? NSTextView { if repeatOK { NSApp.sendAction(Selector(edit + ":"), to: t, from: nil) }; return true }
        }
        switch (mods, ch) {
        case ([], "\u{1b}") where inPage && page.loading:
            page.stopLoading(); return true
        case (.command, "r"):
            if repeatOK { page.reloadPage() }; return true
        case ([.command, .shift], "r"):
            if repeatOK { page.reloadPastCache() }; return true
        case (.command, "."):
            page.stopLoading(); return true
        case ([.command, .option], "i"):
            if repeatOK { page.toggleDevTools() }; return true
        case (.command, "\u{f702}") where inPage, (.command, "\u{f703}") where inPage,
             ([.command, .shift], "\u{f702}") where inPage, ([.command, .shift], "\u{f703}") where inPage:
            // ⌘← ⌘→ back, forward; ⌘⇧← ⌘⇧→ the tab before, after. Unless a text field in the page
            // has the keyboard: then the key is the field's (the caret moves, text is selected).
            let left = ch == "\u{f702}", tabs = mods.contains(.shift)
            let act = {
                if tabs { b.step(left ? -1 : 1) } else if left { page.goBack() } else { page.goForward() }
            }
            if page.engine == .chrome {
                // Chrome's page script says at once whether a text field has the keyboard; when it
                // says no, the page is asked (a field can take the keyboard while the page has none).
                if page.chromeEditableFocused { return false }
                page.evaluate("(function(){var e=document.activeElement;return !!e&&(e.isContentEditable||/^(INPUT|TEXTAREA|SELECT|IFRAME)$/.test(e.tagName))})()") { v in
                    if v as? Bool == true, let r = page.keyView { passedOn = event; r.keyDown(with: event); return }
                    act()
                }
                return true
            }
            let web = page.webView
            web.evaluateJavaScript("(function(){var e=document.activeElement;return !!e&&(e.isContentEditable||/^(INPUT|TEXTAREA|SELECT)$/.test(e.tagName))})()") { v, _ in
                MainActor.assumeIsolated {
                    if v as? Bool == true { passedOn = event; web.keyDown(with: event); return }
                    act()
                }
            }
            return true
        case (.command, "="), (.command, "+"), ([.command, .shift], "="), ([.command, .shift], "+"):
            guard !page.isDoc else { return false }
            page.setZoom(zooms.first { $0 > page.zoom + 0.001 } ?? zooms.last!); return true
        case (.command, "-"):
            guard !page.isDoc else { return false }
            page.setZoom(zooms.last { $0 < page.zoom - 0.001 } ?? zooms.first!); return true
        case (.command, "0"):
            guard !page.isDoc else { return false }
            page.setZoom(1); return true
        case (.control, "\t"):
            if repeatOK { b.step(1) }; return true
        case ([.control, .shift], "\t"), ([.control, .shift], "\u{19}"):
            if repeatOK { b.step(-1) }; return true
        default:
            return false
        }
    }
}
typealias SessionsBrowserRef = SessionBrowser

/// The pop-out window closed: the browser goes back into the session (nothing is lost).
private final class PopOutDelegate: NSObject, NSWindowDelegate {
    weak var browser: SessionBrowser?
    init(_ b: SessionBrowser) { browser = b }
    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.browser?.popIn() } }
    }
}

// MARK: - Saved tabs and notes (browser.json)

@MainActor
final class BrowserStore {
    static let shared = BrowserStore()
    static var path: String { SBPaths.data + "/browser.json" }
    /// Session key → its tabs and note.
    private(set) var saved: [String: [String: Any]] = [:]
    private var pending: DispatchWorkItem?

    private init() {
        guard let d = FileManager.default.contents(atPath: Self.path),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] else { return }
        // A session not seen for 30 days lets go of its tabs.
        let cutoff = Date().timeIntervalSince1970 - 30 * 86400
        saved = j.filter { (($0.value["at"] as? NSNumber)?.doubleValue ?? 0) > cutoff }
    }

    func scheduleSave() {
        pending?.cancel()
        let w = DispatchWorkItem { MainActor.assumeIsolated { BrowserStore.shared.saveNow() } }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    func saveNow() {
        pending?.cancel()
        pending = nil
        let panes = SessionsDocPanes.shared
        for b in panes.browsers.values {
            if b.key.hasPrefix("ws:"), let k = panes.sessionKey(b.ws) { b.key = k }
            guard !b.key.hasPrefix("ws:") else { continue }   // not known yet: nothing to come back to
            let st = b.state
            let keep = !((st["tabs"] as? [Any]) ?? []).isEmpty
            saved[b.key] = keep ? st : nil
        }
        guard let d = try? JSONSerialization.data(withJSONObject: saved, options: [.sortedKeys]) else { return }
        let path = Self.path
        SBFiles.queue.async { _ = SBFiles.writeAtomic(d, path) }
    }
}

// MARK: - All sessions' browsers

extension SessionsDocPanes {
    /// A review item was added or changed: its session's browser shows its note on its page.
    func reviewItemChanged(_ it: SBReviewItem) {
        for b in browsers.values { b.reviewItemChanged(it) }
    }

    /// The browser of a session. `create: false` gives one only when it has saved tabs or a note.
    func browser(_ ws: String, create: Bool) -> SessionBrowser? {
        if let b = browsers[ws] { return b }
        let key = sessionKey(ws)
        let saved = key.flatMap { BrowserStore.shared.saved[$0] }
        guard create || saved != nil else { return nil }
        let b = SessionBrowser(ws: ws, key: key ?? "ws:" + ws)
        if let saved { b.restore(saved) }
        browsers[ws] = b
        return b
    }

    /// The browser of a window: a session window's, or a pop-out window's own.
    func browser(in w: NSWindow?) -> SessionBrowser? {
        guard let w else { return nil }
        if let b = browsers.values.first(where: { $0.popWindow === w }) { return b }
        guard let ws = (w.windowController as? TerminalController)?.sessionsWorkspace else { return nil }
        return browsers[ws]
    }

    /// The key of the session in a set of windows: its agent's row, else its shell's.
    func sessionKey(_ ws: String) -> String? {
        let ids = Set(SessionsAPI.windows(ofWorkspace: ws).flatMap {
            ($0.windowController as? BaseTerminalController)?.surfaceTree.root?.leaves().map { $0.id.uuidString } ?? []
        })
        guard !ids.isEmpty, let all = SessionsStore.shared.payload?.s else { return nil }
        let rows = all.filter { $0.isOpen && ids.contains($0.sf ?? "") }
        return (rows.first { $0.a != "shell" } ?? rows.first)?.k
    }

    /// A browser opened, closed, got bigger or popped out: the windows lay out again.
    func layoutChanged() {
        objectWillChange.send()
        DispatchQueue.main.async { SessionsWeb.banner.pushBannerContext() }   // the panel's Browser button
    }

    /// Once a second: the session in front gets its saved tabs back, and the browsers of
    /// sessions that are gone let go of their pages.
    func browserTick() {
        if let ws = Self.shownSession, browsers[ws] == nil { _ = browser(ws, create: false) }
        // Pages of sessions that did not show for a while go to sleep; the tab in front of the
        // session that shows wakes (also when no window event woke it).
        let now = Date()
        for b in browsers.values {
            if b.isShown {
                b.lastShown = now
                if let f = b.front, f.asleep { f.loadIfPending() }
            } else if now.timeIntervalSince(b.lastShown) > SessionBrowser.sleepAfter {
                for p in b.tabs { p.sleep() }
            }
        }
        for (ws, b) in browsers where SessionsAPI.windows(ofWorkspace: ws).isEmpty {
            BrowserStore.shared.saveNow()
            b.discard()
            browsers[ws] = nil
        }
    }

    /// A link opens as a tab here: a dev page (.test, .internal, .om01…, this Mac's localhost) or a Doc
    /// (Calvin, 2026-11-29: "it's only .test and .internal links and then doc links that should
    /// open in the switchboard browser; everything else loads in the system browser").
    nonisolated static func belongsInBrowser(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && !isSignInPage(url) && (isDevHost(url) || isDoc(url))
    }

    /// A dev server's page: a host on a dev TLD (.test, .internal, a machine's own such as .om01:
    /// SBDevHosts; any part before it, any port), or a server on this Mac (localhost).
    nonisolated static func isDevHost(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return SBDevHosts.isDevHost(host) || ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    /// A sign-in page (Claude, Codex, Google, GitHub, Grok…, any OAuth page, a sign-in answer to
    /// a program on this Mac): it opens in your own browser, where you are signed in and where
    /// the program that waits for the answer expects it.
    nonisolated static func isSignInPage(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let path = url.path.lowercased(), query = (url.query ?? "").lowercased()
        if path.contains("oauth") || path.contains("authorize") || query.contains("redirect_uri=") { return true }
        let signInHosts = ["accounts.google.com", "auth.openai.com", "login.microsoftonline.com", "appleid.apple.com",
                           "accounts.x.ai", "auth.x.ai"]
        if signInHosts.contains(host) { return true }
        if host == "github.com" && (path.hasPrefix("/login") || path.hasPrefix("/session")) { return true }
        if host == "claude.ai" || host.hasSuffix(".claude.ai") || host == "anthropic.com" || host.hasSuffix(".anthropic.com") {
            if path.hasPrefix("/login") || path.hasPrefix("/magic-link") || path.hasPrefix("/cli") { return true }
        }
        if host == "x.ai" || host.hasSuffix(".x.ai") {
            if path.contains("sign-in") || path.contains("signin") || path.contains("login") { return true }
        }
        if ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host),
           path.contains("callback") || query.contains("code=") || query.contains("token=") { return true }
        return false
    }

    /// The browser's keys. Letters by the character the layout types (never the key code: on
    /// Dvorak the keys sit elsewhere). True when the key was the browser's.
    ///   ⌘L   open the browser, the keyboard in the address field
    ///   ⌘\   Bigger / Smaller
    ///   ⌘⇧J  show the note with the keyboard in it; again, hide it (⌘J is Conversation | Terminal)
    ///   ⌘⇧O  open the page in front in your own browser (its tab stays)
    ///   ⌘⇧M  the tab in front as on a phone (iPhone 16), or full width again
    ///   ⌘B   hide the browser, or show it again (its tabs and all stay); no tabs yet: as ⌘L.
    ///        While the Board is open: the Board closes and the browser shows.
    ///   ⌘T ⌘W ⌘⇧T   new tab, close the tab, open the last closed tab again: only while the
    ///        browser has the keyboard (else they stay Ghostty's: new tab, close)
    func handleKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""
        guard let w = event.window ?? NSApp.keyWindow else { return false }
        // The Board and the Map cover the window and have their own keys; only ⌘B is the
        // browser's (it closes them and shows the browser).
        if tool == SBToolPage.Kind.board.rawValue || tool == SBToolPage.Kind.map.rawValue, !(mods == .command && ch == "b") { return false }
        let popB = browsers.values.first { $0.popWindow === w }
        guard let ws = popB?.ws ?? (w.windowController as? TerminalController)?.sessionsWorkspace else { return false }
        let b = popB ?? browsers[ws]
        let inBrowser = b?.hasKeyboard(in: w) ?? false
        // ⌘↩ in your part of the note: it goes to the session.
        if let b, mods == .command, ch == "\r", b.noteYouHasKeyboard { b.sendYou(); return true }
        // A real browser's keys, while the browser has the keyboard (BrowserKeys).
        if inBrowser, let b, BrowserKeys.handle(event, mods: mods, ch: ch, browser: b, window: w) { return true }
        guard mods == .command || mods == [.command, .shift] else { return false }
        if mods == [.command, .shift] {
            // ⌘⇧O: the page in front opens in your own browser (while the browser shows).
            if ch == "o", let b, b.isOpen {
                if !event.isARepeat { b.openFrontInSystemBrowser() }
                return true
            }
            // ⌘⇧M: the tab in front as on a phone, or full width again.
            if ch == "m", let b, let f = b.front {
                if !event.isARepeat { f.setPhone(!f.phone) }
                return true
            }
            // ⌘⇧J: the note shows with the keyboard in it; again, it hides (while the browser shows).
            if ch == "j", let b, b.isOpen {
                if !event.isARepeat { b.toggleNote() }
                return true
            }
            guard ch == "t", inBrowser, let b else { return false }
            if !event.isARepeat { b.reopenClosed() }
            return true
        }
        // ⌘L ⌘B ⌘\: the layout may hide the sidebar again (SBLayout).
        if ch == "l" || ch == "b" || ch == "\\" { SBLayout.shared.browserAsked() }
        switch ch {
        case "l":
            if event.isARepeat { return true }
            return openAddress(ws, b)
        case "b":
            // ⌘B: hide the browser, or show it again (its tabs and all stay). A pane over it
            // (Changes, a File, the Board) goes and the browser shows. In this session (⌘I) is
            // next to it, not over it: it stays. No tabs yet: as ⌘L.
            if event.isARepeat { return true }
            guard let b, b.isOpen else { return openAddress(ws, b) }
            let over = tool != nil && tool != SBToolPage.Kind.session.rawValue
            if b.hidden || over {
                if over { tool = nil }
                b.setHidden(false)
                if b.popped { b.popWindow?.makeKeyAndOrderFront(nil) }
            } else {
                b.setHidden(true)
            }
            return true
        case "\\":
            guard let b, b.isOpen, !b.popped else { return false }
            if !event.isARepeat { b.setBig(!b.big) }
            return true
        case "t":
            guard inBrowser, let b else { return false }
            if !event.isARepeat { b.newTab() }
            return true
        case "w":
            guard inBrowser, let b else { return false }
            if !event.isARepeat, let f = b.front { b.close(f) }
            return true
        default:
            return false
        }
    }

    /// ⌘L: the browser shows (a pane over it goes), the keyboard in its address field; no tabs
    /// yet: a new tab. ⌘B with no tabs does the same.
    private func openAddress(_ ws: String, _ b: SessionBrowser?) -> Bool {
        guard let b = b ?? browser(ws, create: true) else { return false }
        // Changes, a File or the Board is over the browser: the browser comes back. In this
        // session (⌘I) shows next to it and stays.
        if tool != nil && tool != SBToolPage.Kind.session.rawValue { tool = nil }
        b.setHidden(false)
        if b.isOpen {
            if b.popped { b.popWindow?.makeKeyAndOrderFront(nil) }
            b.focusAddress()
        } else {
            b.newTab()
        }
        return true
    }
}

extension SessionsAPI {
    /// The session of a terminal, by its tty ("ttys012" or "/dev/ttys012").
    static func session(ofTTY raw: String?) -> String? {
        let tty = (raw ?? "").replacingOccurrences(of: "/dev/", with: "")
        guard !tty.isEmpty else { return nil }
        let term = terminalList().first { $0.tty.hasSuffix("/" + tty) || $0.tty == tty }
        return term.flatMap { surface(id: $0.id) }
            .flatMap { BaseTerminalController.controller(owning: $0) as? TerminalController }?.sessionsWorkspace
    }

    /// For checks: a session's browser as it is now.
    static func browserState(_ ws: String, window: NSWindow?) -> [String: Any] {
        // "tool": the pane over the browser or the window (board, session, diff; "" none).
        guard let b = SessionsDocPanes.shared.browsers[ws] else { return ["open": false, "tabs": [], "tool": SessionsDocPanes.shared.tool ?? ""] }
        let tabs: [[String: Any]] = b.shownTabs.map { p in
            ["title": p.name, "url": p.url?.absoluteString ?? "", "doc": p.isDoc, "front": p === b.front,
             "note": p.noteAgent, "you": p.noteYou, "note_shown": p.noteShown, "note_own": p.noteFromHelper,
             "phone": p.phone, "devtools": p.devToolsOpen, "progress": p.progress, "status": p.statusText, "zoom": Double(p.zoom), "page_url": p.liveURL?.absoluteString ?? "", "engine": p.engine.rawValue, "engine_live": p.cefPage != nil ? "chrome" : (p.engine == .safari ? "safari" : "none"),
             "trouble": p.trouble.map { ["what": $0.what, "cause": $0.cause, "attempt": $0.attempt, "stopped": $0.stopped, "server": $0.server] as [String: Any] } as Any? ?? NSNull(),
             "loading": p.loading, "loaded": p.liveURL != nil, "favicon": p.favicon != nil,
             "finding": p.finding, "find_result": p.findResult]
        }
        let web = b.front?.currentView
        let keyWindow = b.popWindow?.isKeyWindow == true ? b.popWindow : window
        return [
            "open": b.isOpen, "key": b.key, "tabs": tabs, "tool": SessionsDocPanes.shared.tool ?? "", "big": b.big, "popped": b.popped, "hidden": b.hidden, "big_when_shown": b.bigWhenShown,
            "pop_frame": b.popWindow.map { [$0.frame.minX, $0.frame.minY, $0.frame.width, $0.frame.height] } ?? [],
            "page_window": web?.window === b.popWindow && b.popped ? "popout" : web?.window === window ? "session" : web?.window == nil ? "none" : "other",
            "page_frame": web.map { w in let f = w.convert(w.bounds, to: nil); return [f.minX, f.minY, f.width, f.height] } ?? [],
            // A Chrome page: the frames of its own views (ours, CEF's, Chromium's), in the window, and
            // the holder it should fill. They must all be the same.
            "chrome_frames": { () -> [[CGFloat]] in
                guard let c = b.front?.cefPage else { return [] }
                var out: [[CGFloat]] = []
                var v: NSView? = c.view
                while let x = v {
                    let f = x.convert(x.bounds, to: nil)
                    out.append([f.minX, f.minY, f.width, f.height])
                    v = x.subviews.first
                    if out.count >= 5 { break }
                }
                return out
            }(),
            "holder_frame": { () -> [CGFloat] in
                guard let h = b.front?.cefPage?.view.superview else { return [] }
                let f = h.convert(h.bounds, to: nil); return [f.minX, f.minY, f.width, f.height]
            }(),
            "note": ["agent": b.noteAgent, "you": b.noteYou, "at": b.noteAt, "shown": b.noteShown, "folded": b.noteFolded,
                     "pos": b.notePos.map { [$0.x, $0.y] } ?? [], "shown_at": [b.noteShownAt.x, b.noteShownAt.y],
                     "frame": { let v = b.noteView; guard v.window != nil else { return [] as [CGFloat] }
                                let f = v.convert(v.bounds, to: nil); return [f.minX, f.minY, f.width, f.height] }(),
                     "text": b.noteText, "sent": b.front?.noteSent ?? "", "sent_to": b.front?.noteSentTo ?? "",
                     "sent_at": b.front?.noteSentAt ?? 0, "problem": b.noteSendProblem ?? "", "you_keyboard": b.noteYouHasKeyboard],
            "keyboard": keyWindow.map { b.hasKeyboard(in: $0) ? (b.noteHasKeyboard ? "note" : (($0.firstResponder as? NSTextView)?.delegate is AddressTextField ? "address" : "browser")) : SessionsAPI.responderName($0.firstResponder) } ?? "nothing",
            "saved": BrowserStore.shared.saved[b.key] != nil,
            // The note's window, and the sidebar's page in the session's window (the note can go over it).
            "note_window": b.noteView.window == nil ? "none" : b.noteView.window === b.popWindow ? "popout" : b.noteView.window === window ? "session" : "other",
            "tabrow_frame": [b.tabRowFrame.minX, b.tabRowFrame.width],
            "sidebar_frame": { let v = SessionsWeb.shared.webView; guard v.window != nil, v.window === window else { return [] as [CGFloat] }
                               let f = v.convert(v.bounds, to: nil); return [f.minX, f.minY, f.width, f.height] }(),
        ]
    }

    /// A picture of a window as you see it. Web views and terminals come out blank when a window
    /// draws itself into a picture, so each is drawn in from its own picture, and the notes over
    /// the pages last.
    static func windowPicture(_ window: NSWindow, done: @escaping @MainActor (Data?) -> Void) {
        guard let root = window.contentView?.superview ?? window.contentView else { done(nil); return }
        // The sidebar, the panel and the browser's page sit in the window in front. A test copy is
        // never the active app: move them into this window first, as its coming to the front does.
        var stack0: [NSView] = [root]
        while let v = stack0.popLast() {
            if let h = v as? SessionsWebHolder { h.adopt() }
            else if let h = v as? BrowserPageHolder { h.adopt() }
            else { stack0 += v.subviews }
        }
        root.layoutSubtreeIfNeeded()
        // The pages need a moment to draw in their new place.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            MainActor.assumeIsolated { picture(root, done: done) }
        }
    }

    private static func picture(_ root: NSView, done: @escaping @MainActor (Data?) -> Void) {
        guard let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { done(nil); return }
        root.cacheDisplay(in: root.bounds, to: rep)
        var webs: [WKWebView] = [], terms: [Ghostty.SurfaceView] = [], notes: [NSView] = []
        var chromes: [DocPage] = []
        let chromePages = SessionsDocPanes.shared.allPages.filter { $0.engine == .chrome && $0.cefPage != nil }
        var stack: [NSView] = [root]
        while let v = stack.popLast() {
            if v.isHidden || v.bounds.width < 1 || v.bounds.height < 1 { continue }
            if let w = v as? WKWebView { webs.append(w); continue }
            // A Chrome page: DevTools draws it (a window picture leaves it blank).
            if let p = chromePages.first(where: { $0.cefPage?.view === v }) { chromes.append(p); continue }
            if let t = v as? Ghostty.SurfaceView { terms.append(t); continue }
            if SessionsDocPanes.shared.browsers.values.contains(where: { $0.noteView === v }) { notes.append(v); continue }
            // The line over the page while it loads: drawn after the page, as it shows.
            if v is LoadStatusView { notes.append(v); continue }
            stack += v.subviews
        }
        let rect = { (v: NSView) in v.convert(v.bounds, to: root) }
        // Only what shows: each view is drawn only where nothing covers it (a grid of test points;
        // the terminal under Bigger, the sidebar under Bigger on a laptop).
        let visible = { (v: NSView) -> NSBezierPath? in
            let r = rect(v)
            let step = max(8, min(r.width, r.height) / 40)
            let clip = NSBezierPath()
            var any = false
            var y = r.minY
            while y < r.maxY {
                var x = r.minX
                while x < r.maxX {
                    let cell = NSRect(x: x, y: y, width: min(step, r.maxX - x), height: min(step, r.maxY - y))
                    if let h = root.hitTest(NSPoint(x: cell.midX, y: cell.midY)), h === v || h.isDescendant(of: v) { clip.appendRect(cell); any = true }
                    x += step
                }
                y += step
            }
            return any ? clip : nil
        }
        var clips: [ObjectIdentifier: NSBezierPath] = [:]
        webs = webs.filter { v in visible(v).map { clips[ObjectIdentifier(v)] = $0; return true } ?? false }
        chromes = chromes.filter { p in p.cefPage.flatMap { v in visible(v.view).map { clips[ObjectIdentifier(v.view)] = $0; return true } } ?? false }
        terms = terms.filter { v in visible(v).map { clips[ObjectIdentifier(v)] = $0; return true } ?? false }
        var shots: [(NSRect, NSImage, NSBezierPath?)] = []
        let group = DispatchGroup()
        for web in webs {
            group.enter()
            let r = rect(web), clip = clips[ObjectIdentifier(web)]
            web.takeSnapshot(with: nil) { img, _ in
                if let img { shots.append((r, img, clip)) }
                group.leave()
            }
        }
        for p in chromes {
            guard let v = p.cefPage?.view else { continue }
            group.enter()
            let r = rect(v), clip = clips[ObjectIdentifier(v)]
            p.snapshot { img in
                if let img { shots.append((r, img, clip)) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            MainActor.assumeIsolated {
                guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { done(nil); return }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = ctx
                let drawClipped = { (img: NSImage, r: NSRect, clip: NSBezierPath?) in
                    NSGraphicsContext.saveGraphicsState()
                    clip?.addClip()
                    img.draw(in: r)
                    NSGraphicsContext.restoreGraphicsState()
                }
                for (r, img, clip) in shots { drawClipped(img, r, clip) }
                for t in terms {
                    if let png = drawnPicture(t), let img = NSImage(data: png) { drawClipped(img, rect(t), clips[ObjectIdentifier(t)]) }
                }
                for n in notes {
                    guard let nr = n.bitmapImageRepForCachingDisplay(in: n.bounds) else { continue }
                    n.cacheDisplay(in: n.bounds, to: nr)
                    let img = NSImage(size: n.bounds.size)
                    img.addRepresentation(nr)
                    img.draw(in: rect(n))
                }
                NSGraphicsContext.restoreGraphicsState()
                done(rep.representation(using: .png, properties: [:]))
            }
        }
    }
}

// MARK: - Colors (from the design; light mode has its own)

private func rgb(_ v: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
}

private func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { a in rgb(a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light) })
}

private enum BP {
    static let strip = dyn(0xE4E4E9, 0x18181D)
    static let tab = dyn(0xD6D6DC, 0x24242B)
    static let tabOn = dyn(0xF7F7F9, 0x2B2B33)
    static let tabText = dyn(0x55555F, 0xA9A9B4)
    static let tabTextOn = dyn(0x17171A, 0xFFFFFF)
    static let docTab = dyn(0xF2E1AC, 0x3A2F12)
    static let docTabOn = dyn(0xFBEFC7, 0x4A3C14)
    static let docText = dyn(0x6B4E00, 0xF3D98B)
    static let docTextOn = dyn(0x3D2C00, 0xFFF3CC)
    static let bar = dyn(0xF7F7F9, 0x2B2B33)
    static let url = dyn(0xFFFFFF, 0x16161B)
    static let urlLine = dyn(0xD2D1CB, 0x16161B)
    static let btn = dyn(0xE4E4E9, 0x3A3A43)
    static let btnHover = dyn(0xD8D8DE, 0x46464F)
    static let kbd = dyn(0xD0D0D7, 0x2A2A31)
    static let kbdText = dyn(0x55555F, 0xB8B8C4)
    static let accent = Color(nsColor: rgb(0x4C7DFF))
    static let accentKbd = Color(nsColor: rgb(0x3A63D8))
    static let line = dyn(0xD6D6DC, 0x34343C)
    static let secure = dyn(0x1E7A4C, 0x4CC38A)
    // The sticky note: always yellow paper.
    static let paper = Color(nsColor: rgb(0xF7E27A))
    static let paperTop = Color(nsColor: rgb(0xEED35A))
    static let paperHead = Color(nsColor: rgb(0x5D5112))
    static let paperInk = Color(nsColor: rgb(0x2B2608))
    static let paperMine = Color(nsColor: rgb(0x1D2A66))
    static let paperLine = Color(nsColor: rgb(0xC9B247))
    static let paperLabel = Color(nsColor: rgb(0x6B5D14))
}

/// A shape with round top corners only (a tab).
private struct TopRounded: Shape {
    var r: CGFloat
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

// MARK: - The browser: tabs, toolbar, page

struct BrowserPaneView: View {
    @ObservedObject var browser: SessionBrowser
    /// In the window of its own: "Back into the session" instead of Bigger and Pop out.
    var popped = false

    var body: some View {
        VStack(spacing: 0) {
            BrowserTabRow(browser: browser)
            if let page = browser.front {
                BrowserToolbar(browser: browser, page: page, popped: popped)
                    .overlay(alignment: .bottomLeading) { LoadBar(page: page) }
                PageStrips(page: page)
            }
            BrowserPageHolderView(browser: browser)
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(BP.bar)
        .clipped()
    }
}

/// The tab row: web pages on the left with +, Docs on the right. The web tabs get narrower (200
/// down to 72 points) so they all fit; with more than fit, that part of the row scrolls (+ stays in
/// view), and the tab in front scrolls into view. The row is never wider than the browser: before, 14 tabs made it
/// wider, and the whole browser (toolbar and page) moved right of its place, with an empty band
/// over the terminal (Calvin, 2026-11-30: "it's not taking up the full window").
private struct BrowserTabRow: View {
    @ObservedObject var browser: SessionBrowser

    var body: some View {
        let web = browser.tabs.filter { !$0.isDoc }
        HStack(alignment: .bottom, spacing: 2) {
            GeometryReader { g in
                let w = web.isEmpty ? 200 : min(200, max(72, (g.size.width / CGFloat(web.count) - 2).rounded(.down)))
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .bottom, spacing: 2) {
                            ForEach(web, id: \.self) { BrowserTab(browser: browser, page: $0).frame(width: w).id(ObjectIdentifier($0)) }
                        }
                        .frame(minWidth: g.size.width, minHeight: g.size.height, alignment: .bottomLeading)
                    }
                    .onAppear { show(proxy) }
                    .onChange(of: browser.front.map(ObjectIdentifier.init)) { _ in show(proxy) }
                }
            }
            .frame(maxWidth: CGFloat(max(1, web.count)) * 202)   // + right after the tabs while they all fit
            .layoutPriority(1)
            plus
            Spacer(minLength: 0)
            ForEach(browser.tabs.filter { $0.isDoc }, id: \.self) { BrowserTab(browser: browser, page: $0) }
        }
        .padding(.horizontal, 8)
        .frame(height: 40, alignment: .bottom)
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(GeometryReader { g in
            Color.clear.onAppear { browser.tabRowFrame = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { browser.tabRowFrame = $0 }
        })
        .background(BP.strip)
        .overlay(alignment: .bottom) { Rectangle().fill(BP.line).frame(height: 1) }
    }
}

extension BrowserTabRow {
    private var plus: some View {
        Button { browser.newTab() } label: {
            Image(systemName: "plus").font(.system(size: 14, weight: .medium))
                .frame(width: 30, height: 30).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(BP.tabText)
        .help("New tab (⌘T)")
        .accessibilityLabel("New tab")
        .background(GeometryReader { g in
            Color.clear.onAppear { browser.plusFrame = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { browser.plusFrame = $0 }
        })
        .contextMenu {
            Button("New tab") { browser.newTab() }
            Button("New tab in Safari") { browser.newTab(engine: .safari) }
        }
    }

    private func show(_ proxy: ScrollViewProxy) {
        guard let f = browser.front, !f.isDoc else { return }
        DispatchQueue.main.async { proxy.scrollTo(ObjectIdentifier(f)) }
    }
}

private struct BrowserTab: View {
    @ObservedObject var browser: SessionBrowser
    @ObservedObject var page: DocPage
    @State private var hover = false

    var body: some View {
        let on = browser.front === page
        HStack(spacing: 7) {
            icon
            Text(page.name)
                .font(.system(size: 12.5, weight: on ? .semibold : .regular))
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 2)
            Button { browser.close(page) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(on || hover ? 1 : 0.7)
            .help(on ? "Close this tab (⌘W)" : "Close this tab")
            .accessibilityLabel("Close \(page.name)")
        }
        .padding(.leading, 10).padding(.trailing, 6)
        .foregroundStyle(page.isDoc ? (on ? BP.docTextOn : BP.docText) : (on ? BP.tabTextOn : BP.tabText))
        .frame(minWidth: 72, idealWidth: page.isDoc ? 190 : 200, maxWidth: page.isDoc ? 190 : 200, minHeight: 32, maxHeight: 32)
        .background(TopRounded(r: 9).fill(page.isDoc ? (on ? BP.docTabOn : BP.docTab) : (on ? BP.tabOn : BP.tab)).opacity(hover && !on ? 0.85 : 1))
        .contentShape(Rectangle())
        .onTapGesture { browser.select(page) }
        .onHover { hover = $0 }
        .help((page.url?.absoluteString ?? page.name) + "\n⌘⇧← ⌘⇧→ or ⌃⇧⇥ ⌃⇥: the tab before or after")
        .accessibilityElement(children: .contain)
        .accessibilityLabel((page.isDoc ? "Doc: " : "Tab: ") + page.name + (on ? ", in front" : ""))
        .contextMenu {
            Button("Open in browser") { if let u = page.url { SessionsLinkOpener.openInSystemBrowser(u) } }
            Button("Copy link") {
                guard let u = page.url else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(u.absoluteString, forType: .string)
            }
            Button("Copy page report") { page.copyReport() }
            Divider()
            Button(page.engine == .chrome ? "Load in Safari" : "Load in Chrome") { page.setEngine(page.engine == .chrome ? .safari : .chrome) }
                .disabled(page.engine == .safari && !SessionsCEF.available)
            Button("New tab in Safari") { browser.newTab(engine: .safari) }
            if page.engine == .chrome, SessionsCEF.onePasswordPath != nil {
                Button("1Password") { OnePasswordPopover.show() }
            }
            Divider()
            Button("Close other tabs") { browser.closeOthers(page) }.disabled(browser.tabs.count < 2)
            Button("Close tab") { browser.close(page) }
        }
    }

    /// A Doc: the page sign (▤), so a Doc tab differs by shape as well as by color. A web page:
    /// its site icon, else the first letter of its site.
    @ViewBuilder private var icon: some View {
        if page.loading {
            // Loading: a spinner in place of the icon (Chrome does the same).
            ProgressView().controlSize(.mini).frame(width: 14, height: 14).accessibilityLabel("Loading")
        } else if page.isDoc {
            Text("▤").font(.system(size: 13, weight: .bold)).frame(width: 14, height: 14)
        } else if let img = page.favicon {
            Image(nsImage: img).resizable().interpolation(.high).frame(width: 14, height: 14)
                .clipShape(RoundedRectangle(cornerRadius: 3))
        } else {
            Text(letter).font(.system(size: 9, weight: .heavy)).foregroundColor(.white)
                .frame(width: 14, height: 14)
                .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: .systemGray)))
        }
    }

    private var letter: String {
        var h = page.url?.host ?? ""
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h.first.map { String($0).uppercased() } ?? "•"
    }
}

/// Back, forward, reload, the address, then Note, Bigger and Pop out (or Back into the session).
private struct BrowserToolbar: View {
    @ObservedObject var browser: SessionBrowser
    @ObservedObject var page: DocPage
    let popped: Bool

    /// How the buttons on the right show: with their word and key; as a sign and key; as a sign.
    enum Fit { case full, keys, signs }

    /// One button on the right: its sign, its word, its key.
    private struct Pill {
        let symbol: String, word: String, key: String?, help: String, primary: Bool
        /// Its word shows at every width (the engine button says which engine, in words).
        var alwaysWord = false
        let action: () -> Void
    }

    private var pills: [Pill] {
        var out: [Pill] = []
        // The tab's engine, in words: Chrome or Safari. A click loads the page in the other one.
        if SessionsCEF.available {
            let chrome = page.engine == .chrome
            out.append(Pill(symbol: chrome ? "circle.circle" : "safari", word: chrome ? "Chrome" : "Safari", key: nil,
                            help: chrome ? "This tab uses Chrome. Click to load this page in Safari"
                                         : "This tab uses Safari. Click to load this page in Chrome",
                            primary: false, alwaysWord: true) { page.setEngine(chrome ? .safari : .chrome) })
            // 1Password's extension, in a Chrome tab: its popup (as its button in Chrome's toolbar).
            if chrome, SessionsCEF.onePasswordPath != nil {
                out.append(Pill(symbol: "key.fill", word: "1Password", key: nil,
                                help: "1Password: open the 1Password extension (fill, save, sign in)", primary: false) { OnePasswordPopover.show() })
            }
        }
        out.append(Pill(symbol: "pencil", word: "Note", key: "⌘⇧J", help: "Note: show the sticky note, with the keyboard in it (⌘⇧J)", primary: false) { browser.toggleNote() })
        // Phone: on, it is filled and has a check mark (not only another color).
        out.append(Pill(symbol: page.phone ? "checkmark" : "iphone", word: "Phone", key: "⌘⇧M",
                        help: page.phone ? "Phone is on: the page shows as on an iPhone. Click to show it full width again (⌘⇧M)"
                                         : "Phone: show this page as on an iPhone, 393 × 852 (⌘⇧M)",
                        primary: page.phone) { page.setPhone(!page.phone) })
        if popped {
            out.append(Pill(symbol: "arrow.up.forward.app", word: "Open in browser", key: "⌘⇧O",
                            help: "Open in browser: open this page in your own browser (⌘⇧O)", primary: false) { browser.openFrontInSystemBrowser() })
            out.append(Pill(symbol: "arrow.down.to.line", word: "Back into the session", key: nil,
                            help: "Back into the session: put the browser back next to the terminal", primary: false) { browser.popIn() })
        } else {
            out.append(Pill(symbol: browser.big ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                            word: browser.big ? "Smaller" : "Bigger", key: "⌘\\",
                            help: browser.big ? "Smaller: show the terminal again (⌘\\)" : "Bigger: give the page most of the window (⌘\\)",
                            primary: browser.big) { browser.setBig(!browser.big) })
            out.append(Pill(symbol: "arrow.up.forward.app", word: "Open in browser", key: "⌘⇧O",
                            help: "Open in browser: open this page in your own browser (⌘⇧O)", primary: false) { browser.openFrontInSystemBrowser() })
            out.append(Pill(symbol: "macwindow.on.rectangle", word: "Pop out", key: nil,
                            help: "Pop out: move the browser into a window of its own", primary: false) { browser.popOut() })
            out.append(Pill(symbol: "sidebar.right", word: "Hide browser", key: "⌘B",
                            help: "Hide browser: the terminal takes the full width; its tabs stay (⌘B shows it again)", primary: false) { browser.setHidden(true) })
        }
        return out
    }

    /// The address keeps at least 45% of the toolbar: when the buttons with their words do not
    /// leave it that, they show as a sign and their key, then as a sign only (each says its
    /// word and key in its tooltip).
    private func fit(_ width: CGFloat) -> Fit {
        let fixed: CGFloat = 20 + 3 * 30 + 4 * 6   // the edges, back, forward, reload, the gaps
        for f in [Fit.full, .keys] {
            let buttons = pills.reduce(CGFloat(0)) { $0 + Self.width($1, f) + 6 }
            if width - fixed - buttons >= width * 0.45 { return f }
        }
        return .signs
    }

    /// The buttons that fit: at the narrowest, the 1Password button goes first (it is also on the
    /// tab's menu), so the address keeps its room and no button is cut off at the edge.
    private func fitting(_ width: CGFloat, _ f: Fit) -> [Pill] {
        let fixed: CGFloat = 20 + 3 * 30 + 4 * 6
        var out = pills
        let room = { (ps: [Pill]) in width - fixed - ps.reduce(CGFloat(0)) { $0 + Self.width($1, f) + 6 } }
        if f == .signs, room(out) < 160 { out.removeAll { $0.word == "1Password" } }
        return out
    }

    private static let wordFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let keyFont = NSFont.systemFont(ofSize: 11, weight: .medium)

    private static func width(_ p: Pill, _ f: Fit) -> CGFloat {
        let pad: CGFloat = f == .full ? 20 : 14, sign: CGFloat = 13
        var w = pad + sign
        if f == .full || p.alwaysWord { w += 6 + ceil((p.word as NSString).size(withAttributes: [.font: wordFont]).width) }
        if f != .signs, let k = p.key { w += (f == .full ? 6 : 4) + 8 + ceil((k as NSString).size(withAttributes: [.font: keyFont]).width) }
        return w
    }

    var body: some View {
        GeometryReader { g in
            let f = fit(g.size.width)
            HStack(spacing: 6) {
                icon("chevron.left", "Back", key: "⌘←") { page.goBack() }.disabled(!page.canGoBack)
                icon("chevron.right", "Forward", key: "⌘→") { page.goForward() }.disabled(!page.canGoForward)
                icon(page.loading ? "xmark" : "arrow.clockwise", page.loading ? "Stop loading" : "Reload this page",
                     key: page.loading ? "⌘." : "⌘R") {
                    if page.loading { page.stopLoading() } else { page.reloadPage() }
                }
                let shown = fitting(g.size.width, f)
                // The address keeps 45% when it can; when the buttons need more, it gets narrower
                // (never under 120 points) so no button is cut off at the edge.
                let buttons = shown.reduce(CGFloat(0)) { $0 + Self.width($1, f) + 6 }
                AddressBox(browser: browser, page: page)
                    .frame(minWidth: min(g.size.width * 0.45, max(120, g.size.width - (20 + 3 * 30 + 4 * 6) - buttons)))
                ForEach(shown.indices, id: \.self) { i in pill(shown[i], f) }
            }
            .padding(.horizontal, 10)
            .frame(width: g.size.width, height: 42)
        }
        .frame(height: 42)
        .background(BP.bar)
        .overlay(alignment: .bottom) { Rectangle().fill(BP.line).frame(height: 1) }
    }

    /// An icon button: its tooltip says what it does and its key.
    private func icon(_ symbol: String, _ help: String, key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold))
                .frame(width: 30, height: 30).contentShape(Rectangle())
        }
        .buttonStyle(IconButtonStyle())
        .help("\(help) (\(key))")
        .accessibilityLabel(help)
    }

    private func pill(_ p: Pill, _ f: Fit) -> some View {
        Button(action: p.action) {
            HStack(spacing: f == .full ? 6 : 4) {
                Image(systemName: p.symbol).font(.system(size: 11.5, weight: .bold))
                if f == .full || p.alwaysWord { Text(p.word).font(.system(size: 12.5, weight: .semibold)).lineLimit(1) }
                if f != .signs, let key = p.key {
                    Text(key).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(p.primary ? Color(nsColor: rgb(0xE6EDFF)) : BP.kbdText)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4).fill(p.primary ? BP.accentKbd : BP.kbd))
                }
            }
            .padding(.horizontal, f == .full ? 10 : 7)
            .frame(height: 30)
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(PillButtonStyle(primary: p.primary))
        .help(p.help)
        .accessibilityLabel(p.word)
    }
}

private struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration) }
    private struct Styled: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false
        var body: some View {
            configuration.label
                .foregroundStyle(BP.tabText)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(configuration.isPressed ? 0.16 : hover ? 0.09 : 0)))
                .opacity(enabled ? 1 : 0.35)
                .onHover { hover = $0 }
        }
    }
}

private struct PillButtonStyle: ButtonStyle {
    let primary: Bool
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, primary: primary) }
    private struct Styled: View {
        let configuration: ButtonStyle.Configuration
        let primary: Bool
        @State private var hover = false
        var body: some View {
            configuration.label
                .foregroundStyle(primary ? Color.white : Color.primary)
                .background(RoundedRectangle(cornerRadius: 8).fill(primary ? BP.accent : (hover ? BP.btnHover : BP.btn)))
                .opacity(configuration.isPressed ? 0.8 : 1)
                .onHover { hover = $0 }
        }
    }
}

/// The address: a lock for a secure page (a globe for one that is not), then the field.
private struct AddressBox: View {
    let browser: SessionBrowser
    @ObservedObject var page: DocPage

    var body: some View {
        let scheme = page.url?.scheme?.lowercased() ?? ""
        let blank = page.url == nil || page.url?.absoluteString == "about:blank"
        HStack(spacing: 7) {
            Image(systemName: blank ? "magnifyingglass" : scheme == "https" ? "lock.fill" : "globe")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(scheme == "https" ? BP.secure : BP.tabText)
                .accessibilityLabel(blank ? "Search" : scheme == "https" ? "Secure page" : "Not a secure page")
            AddressField(browser: browser, url: page.url)
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8).fill(BP.url))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(BP.urlLine))
    }
}

/// The address field: the site in full color and the rest lighter while you read it; the
/// whole address, selected, while you type. ↩ goes there (or searches), esc goes back to the
/// terminal.
private struct AddressField: NSViewRepresentable {
    let browser: SessionBrowser
    let url: URL?

    func makeCoordinator() -> Coordinator { Coordinator(browser: browser) }

    func makeNSView(context: Context) -> AddressTextField {
        let f = AddressTextField()
        f.isBordered = false
        f.isBezeled = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.font = .systemFont(ofSize: 13)
        f.usesSingleLineMode = true
        f.cell?.isScrollable = true
        f.cell?.wraps = false
        f.lineBreakMode = .byTruncatingTail
        f.placeholderString = "Search Google or type a web address"
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        f.delegate = context.coordinator
        f.setAccessibilityLabel("Address")
        browser.addressFields.add(f)
        f.show(url)
        return f
    }

    func updateNSView(_ f: AddressTextField, context: Context) {
        context.coordinator.browser = browser
        browser.addressFields.add(f)
        f.show(url)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var browser: SessionBrowser
        init(browser: SessionBrowser) { self.browser = browser }

        func controlTextDidEndEditing(_ note: Notification) {
            guard let f = note.object as? AddressTextField else { return }
            MainActor.assumeIsolated { f.show(f.shownURL) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            MainActor.assumeIsolated {
                switch selector {
                case #selector(NSResponder.insertNewline(_:)):
                    browser.go(control.stringValue)
                    return true
                case #selector(NSResponder.cancelOperation(_:)):
                    (control as? AddressTextField).map { $0.show($0.shownURL) }
                    browser.focusTerminal()
                    return true
                default: return false
                }
            }
        }
    }
}

final class AddressTextField: NSTextField {
    private(set) var shownURL: URL?
    private var editing: Bool { currentEditor() != nil }

    func show(_ url: URL?) {
        shownURL = url
        guard !editing else { return }
        attributedStringValue = Self.pretty(url)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            stringValue = Self.plain(shownURL)
            currentEditor()?.selectAll(nil)
        }
        return ok
    }

    static func plain(_ u: URL?) -> String {
        guard let u, u.absoluteString != "about:blank" else { return "" }
        return u.absoluteString
    }

    /// "us.simplero.6.test/admin/products": the site in full color, the rest lighter.
    static func pretty(_ u: URL?) -> NSAttributedString {
        let out = NSMutableAttributedString()
        guard let u, u.absoluteString != "about:blank" else { return out }
        let font = NSFont.systemFont(ofSize: 13)
        let host = u.host ?? ""
        guard !host.isEmpty, let r = u.absoluteString.range(of: host) else {
            return NSAttributedString(string: u.absoluteString, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        }
        let scheme = u.scheme?.lowercased() == "https" ? "" : String(u.absoluteString[..<r.lowerBound])
        let rest = String(u.absoluteString[r.upperBound...])
        out.append(NSAttributedString(string: scheme, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        out.append(NSAttributedString(string: host, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.labelColor]))
        out.append(NSAttributedString(string: rest == "/" ? "" : rest, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        return out
    }
}

/// While the page loads: a thin bar along the bottom of the toolbar, as long as the part loaded.
private struct LoadBar: View {
    @ObservedObject var page: DocPage

    var body: some View {
        GeometryReader { g in
            if page.loading {
                Rectangle()
                    .fill(BP.accent)
                    .frame(width: max(12, g.size.width * min(1, max(0.08, page.progress))), height: 2.5)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .animation(.easeOut(duration: 0.2), value: page.progress)
                    .accessibilityLabel("Loading, \(Int(page.progress * 100)) percent")
            }
        }
        .allowsHitTesting(false)
    }
}

/// Under the toolbar: the find bar (⌘F), and a strip when Simplero needs a sign-in.
private struct PageStrips: View {
    @ObservedObject var page: DocPage

    var body: some View {
        if page.finding {
            FindBar(page: page)
            Divider()
        }
        if page.needsPhoneLink {
            HStack(spacing: 8) {
                Image(systemName: "key").font(.system(size: 11))
                Text("Sign in once with Phone Link, and pages here sign in by themselves.")
                    .font(.system(size: 12)).lineLimit(2)
                Spacer(minLength: 4)
                Button("Phone Link…") { PhoneLinkWindow.show() }.controlSize(.small)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.12))
            Divider()
        }
    }
}

// MARK: - The page and its note

/// Holds the page in front and the note over it, in one window. A session's tabs are separate
/// windows (and the browser can pop out), so the page moves into the one in front.
private struct BrowserPageHolderView: NSViewRepresentable {
    let browser: SessionBrowser
    func makeNSView(context: Context) -> BrowserPageHolder { BrowserPageHolder(browser: browser) }
    func updateNSView(_ v: BrowserPageHolder, context: Context) { v.browser = browser; v.adoptIfFront() }
}

final class BrowserPageHolder: NSView {
    var browser: SessionBrowser { didSet { if browser !== oldValue { watch() } } }
    private var keyObserver: Any?
    private var sub: AnyCancellable?

    override var isFlipped: Bool { true }

    init(browser: SessionBrowser) {
        self.browser = browser
        super.init(frame: .zero)
        watch()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func watch() {
        sub = browser.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.adoptIfFront(); self?.needsLayout = true } }
        }
    }

    /// This place leaves its window: the note it placed there leaves too (the place that shows
    /// the browser now puts it back). Else it stayed where nothing placed it any more.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, let w = window, browser.noteView.window === w { browser.noteView.removeFromSuperview() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
        guard let window else {
            // This place left its window (Bigger, Smaller, another tab): the place that shows the
            // browser now takes the page and the note. Without this, they stayed in the place
            // that left, and the new place was empty.
            let b = browser
            DispatchQueue.main.async { MainActor.assumeIsolated { b.objectWillChange.send() } }
            return
        }
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.adopt() }
        }
        adoptIfFront()
        // The place it replaces may leave its window only after this one joined.
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.adoptIfFront() } }
    }

    @MainActor func adoptIfFront() {
        guard let window, browser.popped == (window === browser.popWindow) else { return }
        guard let web = browser.front?.pageView else { adopt(); return }
        if window.isKeyWindow || web.superview == nil || web.window == nil || web.superview === self { adopt() }
    }

    @MainActor func adopt() {
        guard let window, browser.popped == (window === browser.popWindow) else { return }
        // A tab that went to sleep while its session did not show loads again now that it shows.
        if let f = browser.front, f.asleep, window.isKeyWindow || window.occlusionState.contains(.visible) { f.loadIfPending() }
        let note = browser.noteView
        guard let web = browser.front?.pageView else {
            for v in subviews { v.removeFromSuperview() }
            return
        }
        // Another tab's page leaves.
        for v in subviews where v !== web && v !== bezel && v !== status && v !== panel { v.removeFromSuperview() }
        if panel.superview !== self { addSubview(panel, positioned: .above, relativeTo: nil) }
        if status.superview !== self { addSubview(status, positioned: .above, relativeTo: nil) }
        if bezel.superview !== self { addSubview(bezel, positioned: .below, relativeTo: nil) }
        if web.superview !== self {
            web.removeFromSuperview()
            web.frame = bounds
            web.autoresizingMask = [.width, .height]
            addSubview(web, positioned: .above, relativeTo: bezel)   // over the phone frame
        }
        // The note: on top of the whole window (the window's frame view holds it, above the
        // content), so it lies over the terminal and the page and takes no room.
        if browser.noteShown, let top = window.contentView?.superview ?? window.contentView {
            if note.superview !== top {
                note.removeFromSuperview()
                top.addSubview(note, positioned: .above, relativeTo: nil)
            }
        } else if note.window === window {
            note.removeFromSuperview()
        }
        needsLayout = true
    }

    /// Phone: the frame around the page, on a plain background.
    private let bezel = PhoneBezel()
    /// While the page loads: "Waiting for us.simplero.12.test…" at its bottom left.
    private let status = LoadStatusView()
    /// A page that does not come, or crashed: what happened, in words, over the page.
    private lazy var panel = NSHostingView(rootView: TroublePanel(browser: browser))

    override func layout() {
        super.layout()
        if let page = browser.front, let web = page.currentView, web.superview === self {
            if page.phone {
                // An iPhone 16 in the middle; shorter when the place is not 852 points tall.
                let size = DocPage.phoneSize, pad: CGFloat = 16
                let h = min(size.height, max(200, bounds.height - 2 * pad)), w = min(size.width, max(200, bounds.width - 2 * pad))
                web.autoresizingMask = []
                web.frame = NSRect(x: ((bounds.width - w) / 2).rounded(), y: max(pad, ((bounds.height - h) / 2).rounded()), width: w, height: h)
                web.wantsLayer = true
                web.layer?.cornerRadius = 22
                web.layer?.masksToBounds = true
                bezel.isHidden = false
                bezel.frame = bounds
                bezel.phone = web.frame
            } else {
                web.layer?.cornerRadius = 0
                web.frame = bounds
                web.autoresizingMask = [.width, .height]
                bezel.isHidden = true
            }
            // A page that does not come: the panel over it, never a white page.
            panel.isHidden = page.trouble == nil
            if page.trouble != nil {
                if panel.superview === self { addSubview(panel, positioned: .above, relativeTo: nil) }
                panel.frame = web.frame
            }
            // Over the page, at its bottom left, while it loads.
            let text = page.statusText
            status.isHidden = text.isEmpty
            if !text.isEmpty {
                if status.superview === self { addSubview(status, positioned: .above, relativeTo: nil) }
                status.text = text
                let size = status.fittingSize
                let w = min(size.width, max(80, web.frame.width - 8))
                status.frame = NSRect(x: web.frame.minX, y: web.frame.maxY - size.height, width: w, height: size.height)
            }
        }
        placeNote()
    }

    /// The note at its place from the page's top left corner (first: just left of the page, near
    /// its top, or at the window's bottom for a page from a review card; in a window of its own: the window's top left corner). It goes anywhere in the
    /// window, over the terminal and the sidebar too (Calvin, 2026-11-30: "I can't move it out past
    /// here"); only its title bar must stay inside, so you can always take it again.
    private func placeNote() {
        let note = browser.noteView
        guard let window, let top = note.superview, note.window === window, let content = window.contentView else { return }
        let maxH = max(120, (content.bounds.height * 0.4).rounded())
        if abs(browser.noteMaxHeight - maxH) > 1 { browser.noteMaxHeight = maxH }
        let page = convert(bounds, to: top)
        let area = content.convert(content.bounds, to: top)
        let w = SessionBrowser.noteWidth, h = min(note.fittingSize.height, maxH)
        let pageTop = top.isFlipped ? page.minY : page.maxY, areaTop = top.isFlipped ? area.minY : area.maxY
        let fromTop = abs(pageTop - areaTop)
        // From a review card: at the bottom of the window, under the cards.
        let firstY = browser.noteBottom ? area.height - 16 - h - fromTop : 16
        let off = browser.notePos ?? (browser.popped ? CGPoint(x: 12, y: 12) : CGPoint(x: -(w + 10), y: firstY))
        // Inside the window, 4 points from its edges, while the window is big enough for the whole
        // note; when it is not, the note goes past the bottom edge, never past the top.
        let left = max(area.minX + 4 - page.minX, min(off.x, area.maxX - 4 - w - page.minX))
        let down = max(4 - fromTop, min(off.y, max(4, area.height - 4 - h) - fromTop))
        browser.noteShownAt = CGPoint(x: left, y: down)
        let y = top.isFlipped ? pageTop + down : pageTop - down - h
        note.frame = NSRect(x: page.minX + left, y: y, width: w, height: h).integral
    }

    deinit {
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
    }
}

/// A page that does not come, or crashed: what happened, since when, what Switchboard does
/// about it, and Reload now.
struct TroublePanel: View {
    @ObservedObject var browser: SessionBrowser

    var body: some View {
        if let page = browser.front, let t = page.trouble {
            VStack(spacing: 14) {
                Image(systemName: t.cause == "crash" ? "bolt.trianglebadge.exclamationmark" : t.stopped ? "exclamationmark.triangle" : "arrow.triangle.2.circlepath")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(t.what)
                    .font(.system(size: 16, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if !t.server.isEmpty {
                    Text(t.server).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(line(t, now: ctx.date)).font(.system(size: 12.5)).foregroundStyle(.secondary).monospacedDigit()
                        .multilineTextAlignment(.center)
                }
                Button { page.reloadNow() } label: {
                    Label("Reload now", systemImage: "arrow.clockwise").font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                Text(t.url.absoluteString).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .padding(28)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    /// "Since 14:02:11 · Trying again… (attempt 4, 12 s)", or that it stopped.
    private func line(_ t: DocPage.Trouble, now: Date) -> String {
        let f = DateFormatter()
        f.timeStyle = .medium
        f.dateStyle = .none
        let since = "Since " + f.string(from: t.since)
        if t.stopped { return since + (t.cause == "crash" ? "" : " · Stopped trying after \(Int(DocPage.tryFor / 60)) minutes.") }
        if t.cause == "crash" { return since }
        return since + " · Trying again… (attempt \(max(1, t.attempt)), \(Int(now.timeIntervalSince(t.since))) s)"
    }
}

/// The line at the page's bottom left while it loads, as in Chrome: a small box with a round
/// top right corner.
final class LoadStatusView: NSView {
    private let label = NSTextField(labelWithString: "")
    var text: String {
        get { label.stringValue }
        set { label.stringValue = newValue; setAccessibilityLabel(newValue) }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.maskedCorners = [.layerMaxXMaxYCorner]
        layer?.borderWidth = 1
        label.font = .systemFont(ofSize: 11.5)
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = (dark ? NSColor(white: 0.16, alpha: 0.96) : NSColor(white: 0.97, alpha: 0.96)).cgColor
        layer?.borderColor = (dark ? NSColor(white: 0.32, alpha: 1) : NSColor(white: 0.75, alpha: 1)).cgColor
        label.textColor = dark ? NSColor(white: 0.85, alpha: 1) : NSColor(white: 0.25, alpha: 1)
    }
    override var wantsUpdateLayer: Bool { true }
}

/// Phone: a plain background over the whole page place, and a thin rounded frame around the
/// phone-sized page.
final class PhoneBezel: NSView {
    var phone: NSRect = .zero { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.9, alpha: 1)).setFill()
        bounds.fill()
        let frame = NSBezierPath(roundedRect: phone.insetBy(dx: -5, dy: -5), xRadius: 27, yRadius: 27)
        (dark ? NSColor(white: 0.03, alpha: 1) : NSColor(white: 0.16, alpha: 1)).setFill()
        frame.fill()
        // A thin light edge, so the phone shows on a dark background too.
        frame.lineWidth = 1.5
        (dark ? NSColor(white: 0.42, alpha: 1) : NSColor(white: 0.55, alpha: 1)).setStroke()
        frame.stroke()
    }
}

/// The sticky note: the session's text, then yours. Drag it by its top bar; – folds it,
/// ✕ hides it (⌘⇧J shows it again).
struct StickyNoteView: View {
    @ObservedObject var browser: SessionBrowser
    /// A drag: where the mouse and the note were when it started.
    @State private var dragStart: (mouse: NSPoint, at: CGPoint)?
    /// The height of the note's text, for its own scroll past the tallest it gets.
    @State private var textHeight: CGFloat = 0
    /// The session's bullets are edited as text (after a click on the list).
    @State private var editAgent = false

    /// "11:46 AM": a clock time in this Mac's time zone.
    static func clock(_ t: Double) -> String {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !browser.noteFolded {
                ScrollView(.vertical) {
                    text.background(GeometryReader { g in Color.clear.preference(key: NoteHeightKey.self, value: g.size.height) })
                }
                .frame(height: min(max(textHeight, 40), max(60, browser.noteMaxHeight - 30)))
                .onPreferenceChange(NoteHeightKey.self) { textHeight = $0 }
            }
        }
        .frame(width: SessionBrowser.noteWidth)
        .background(BP.paper)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .environment(\.colorScheme, .light)
        .coordinateSpace(name: "note")
        .onPreferenceChange(NoteZonesKey.self) { browser.noteZones = $0 }
    }

    /// Under the mouse, ✕ and − get a darker square behind them (not only another color).
    private func hoverBack(_ zone: String) -> some View {
        RoundedRectangle(cornerRadius: 4).fill(BP.paperHead.opacity(browser.noteHover == zone ? 0.18 : 0))
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Bullets show as a list; a click on it edits the text.
            Group {
                if browser.noteAgent.contains("• ") && !editAgent {
                    NoteList(text: browser.noteAgent)
                        .onTapGesture { editAgent = true }
                        .help("Click to edit")
                } else {
                    NoteEditor(text: $browser.noteAgent, placeholder: "No note from the session yet.", color: BP.paperInk, maxLines: 400)
                }
            }
                .accessibilityLabel("The session's note")
                .onChange(of: browser.noteAt) { _ in editAgent = false }
            Rectangle()
                .stroke(style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .foregroundStyle(BP.paperLine)
                .frame(height: 1)
                .padding(.horizontal, 5)
                .padding(.top, 8)
            Text("You")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(BP.paperLabel)
                .padding(.leading, 5).padding(.top, 7).padding(.bottom, 1)
            NoteEditor(text: $browser.noteYou, placeholder: "Your notes on this page… ⌘↩ sends them to the session", color: BP.paperMine, maxLines: 200)
                .accessibilityLabel("Your note. Command Return sends it to the session.")
                .onChange(of: browser.noteYou) { _ in if browser.noteSendProblem != nil { browser.noteSendProblem = nil } }
            if let problem = browser.noteSendProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(BP.paperHead)
                    .padding(.leading, 5).padding(.top, 4)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let page = browser.front, !page.noteSent.isEmpty {
                Label("Sent to \(page.noteSentTo.isEmpty ? browser.sessionName : page.noteSentTo) · \(Self.clock(page.noteSentAt))", systemImage: "paperplane")
                    .font(.system(size: 11.5))
                    .foregroundStyle(BP.paperLabel)
                    .lineLimit(1)
                    .padding(.leading, 5).padding(.top, 4)
                    .help(page.noteSent)
                    .accessibilityHint("You sent: " + page.noteSent)
            }
        }
        .padding(.horizontal, 9)
        .padding(.top, 9)
        .padding(.bottom, 11)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("⋮⋮").font(.system(size: 12, weight: .heavy)).tracking(-2).accessibilityHidden(true)
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                Text(title).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 4)
            Button { browser.noteFolded.toggle() } label: {
                Image(systemName: browser.noteFolded ? "plus" : "minus").font(.system(size: 10, weight: .bold))
                    .frame(width: 18, height: 18).background(hoverBack("fold")).contentShape(Rectangle())
            }
            .noteZone("fold")
            .buttonStyle(.plain)
            .help(browser.noteFolded ? "Unfold the note" : "Fold the note")
            .accessibilityLabel(browser.noteFolded ? "Unfold the note" : "Fold the note")
            Button { browser.noteShown = false; browser.focusPage() } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                    .frame(width: 18, height: 18).background(hoverBack("close")).contentShape(Rectangle())
            }
            .noteZone("close")
            .buttonStyle(.plain)
            .help("Hide the note (⌘⇧J shows it again)")
            .accessibilityLabel("Hide the note")
        }
        .font(.system(size: 12))
        .foregroundStyle(BP.paperHead)
        .padding(.leading, 10).padding(.trailing, 6)
        .frame(height: 30)
        .background(BP.paperTop)
        .contentShape(Rectangle())
        .noteZone("header")
        // By the mouse on the screen: the note moves while you drag it, so its own coordinates do too.
        .gesture(DragGesture(minimumDistance: 2)
            .onChanged { _ in
                browser.noteDragging = true
                NSCursor.closedHand.set()
                let m = NSEvent.mouseLocation
                if dragStart == nil { dragStart = (m, browser.noteShownAt) }
                guard let s = dragStart else { return }
                browser.notePos = CGPoint(x: s.at.x + m.x - s.mouse.x, y: s.at.y - (m.y - s.mouse.y))
            }
            .onEnded { _ in
                dragStart = nil
                browser.noteDragging = false
                NSCursor.openHand.set()
                browser.notePos = browser.noteShownAt   // where it shows: inside the window
                browser.changed()
            })
    }

    /// "ui-upgrades · 2 min ago": the session, and when it wrote its note.
    private var title: String {
        guard browser.noteAt > 0 else { return browser.sessionName }
        let d = max(0, Date().timeIntervalSince1970 - browser.noteAt)
        let ago = d < 60 ? "just now" : d < 3600 ? "\(Int(d / 60)) min ago" : d < 86400 ? "\(Int(d / 3600)) h ago" : "\(Int(d / 86400)) d ago"
        return "\(browser.sessionName) · \(ago)"
    }
}

private struct NoteHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// A text you can edit that is as tall as its text (up to `maxLines`; then it scrolls).
/// Where the note's parts are, from its top left corner (for the pointer over each).
struct NoteZonesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

extension View {
    /// This part of the note, by name, for NoteHostingView's pointer.
    func noteZone(_ name: String) -> some View {
        background(GeometryReader { g in Color.clear.preference(key: NoteZonesKey.self, value: [name: g.frame(in: .named("note"))]) })
    }
}

/// The note on top of the window. It sets the pointer itself, from where the mouse is on it: the
/// pointing hand over ✕ and −, the open hand over the title bar (closed while you drag), the
/// I-beam over the text. A page or a terminal under the note sets its own pointer when the mouse
/// moves, so the note sets its pointer again a moment after (Calvin, 2026-11-30: "if I hover the
/// mouse over the X or the minimize, that it shows the correct cursor").
final class NoteHostingView: NSHostingView<StickyNoteView> {
    weak var browser: SessionBrowser?
    private var area: NSTrackingArea?
    /// For checks: the pointer the note set last.
    private(set) var lastPointer = ""

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }

    /// The part of the note at a point of this view.
    func zone(at p: NSPoint) -> String {
        let top = isFlipped ? p : NSPoint(x: p.x, y: bounds.height - p.y)
        let zones = browser?.noteZones ?? [:]
        for name in ["close", "fold"] where zones[name]?.insetBy(dx: -2, dy: -2).contains(top) == true { return name }
        if zones["header"]?.contains(top) == true { return "header" }
        return "text"
    }

    private func pointer(for zone: String) -> NSCursor {
        switch zone {
        case "close", "fold": return .pointingHand
        case "header": return browser?.noteDragging == true ? .closedHand : .openHand
        default: return .iBeam
        }
    }

    /// Set the pointer and the hover of ✕ and − for the mouse at this event.
    func track(_ event: NSEvent) {
        let z = zone(at: convert(event.locationInWindow, from: nil))
        let hover: String? = z == "close" || z == "fold" ? z : nil
        if browser?.noteHover != hover { browser?.noteHover = hover }
        let c = pointer(for: z)
        c.set()
        lastPointer = z == "close" || z == "fold" ? "pointingHand" : z == "header" ? (c == NSCursor.closedHand ? "closedHand" : "openHand") : "iBeam"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, let w = self.window else { return }
            let now = self.convert(w.mouseLocationOutsideOfEventStream, from: nil)
            guard self.bounds.contains(now), self.zone(at: now) == z else { return }
            c.set()
        }
    }

    override func cursorUpdate(with event: NSEvent) { track(event) }
    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); track(event) }
    override func mouseMoved(with event: NSEvent) { super.mouseMoved(with: event); track(event) }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if browser?.noteHover != nil { browser?.noteHover = nil }
    }
}

/// The session's note as a list: one line per bullet, with its mark, wrapped lines indented.
private struct NoteList: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                if line.hasPrefix("• ") {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").accessibilityHidden(true)
                        Self.rich(String(line.dropFirst(2)))
                    }
                } else if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    Self.rich(line)
                }
            }
        }
        .font(.system(size: 14))
        .foregroundColor(BP.paperInk)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 5)
        .contentShape(Rectangle())
    }

    /// `code` and **bold** as the session wrote them.
    private static func rich(_ s: String) -> some View {
        Text((try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s))
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct NoteEditor: View {
    @Binding var text: String
    let placeholder: String
    let color: Color
    let maxLines: Int
    private let font = Font.system(size: 14)

    var body: some View {
        // The hidden text sets the height (the placeholder's, while empty); the editor lies over it.
        Text(text.isEmpty ? placeholder : text + " ")
            .font(font)
            .lineLimit(maxLines)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 5)
            .opacity(0)
            .accessibilityHidden(true)
            .overlay(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(font)
                    .foregroundColor(color)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.never)
                    .background(Color.clear)
            }
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder).font(font).foregroundStyle(color.opacity(0.45))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 5).allowsHitTesting(false)
                }
            }
    }
}

// MARK: - Bigger

/// Bigger (⌘\): the browser at the right edge of the window, drawn over what is to its left.
/// Its left edge is a handle: drag it to make Bigger as wide as you want, up to the whole window.
struct BigBrowserView: View {
    @ObservedObject var browser: SessionBrowser
    let changed: (CGFloat) -> Void
    let ended: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            EdgeHandle(name: "bigger", changed: changed, ended: ended)
            BrowserPaneView(browser: browser)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// The edge of the browser that you drag to set its width (at its normal width and in Bigger).
/// It is 12 points wide, so it is easy to hit. The resize pointer shows over all of it, and its line
/// gets wider and stronger under the pointer and while you drag (Calvin, 2026-11-30: "this needs to
/// be a very easy tap target to hit, don't make me work for it, make sure there's a clear mouse,
/// different mouse cursor over it").
struct EdgeHandle: View {
    static let width: CGFloat = 12
    let name: String
    let changed: (CGFloat) -> Void
    let ended: () -> Void

    var body: some View {
        EdgeHandleRep(name: name, changed: changed, ended: ended)
            .frame(width: Self.width)
            .frame(maxHeight: .infinity)
    }
}

private struct EdgeHandleRep: NSViewRepresentable {
    let name: String
    let changed: (CGFloat) -> Void
    let ended: () -> Void

    func makeNSView(context: Context) -> EdgeHandleView {
        let v = EdgeHandleView()
        updateNSView(v, context: context)
        return v
    }

    func updateNSView(_ v: EdgeHandleView, context: Context) {
        v.name = name
        v.changed = changed
        v.ended = ended
    }
}

/// An AppKit view, so the pointer is right also when the handle is over a terminal or a web page
/// (Bigger): a cursor rect, cursor updates, and the pointer set again after a page under it set its own.
final class EdgeHandleView: NSView {
    /// Every handle there is (for checks).
    static let all = NSHashTable<EdgeHandleView>.weakObjects()
    var name = ""
    var changed: (CGFloat) -> Void = { _ in }
    var ended: () -> Void = {}
    private(set) var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private(set) var dragging = false { didSet { if dragging != oldValue { needsDisplay = true } } }
    private var startX: CGFloat = 0
    private var area: NSTrackingArea?
    /// The line: 1 point at rest, 3 points under the pointer or while you drag.
    var lineWidth: CGFloat { hovering || dragging ? 3 : 1 }

    override init(frame: NSRect) {
        super.init(frame: frame)
        Self.all.add(self)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("Browser width. Drag to change it.")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let w = lineWidth
        (hovering || dragging ? NSColor.controlAccentColor : NSColor.separatorColor).setFill()
        NSRect(x: ((bounds.width - w) / 2).rounded(.down), y: 0, width: w, height: bounds.height).fill()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }

    private func showPointer() {
        NSCursor.resizeLeftRight.set()
        // A web page under the handle (Bigger, over the sidebar) sets its own pointer a moment
        // after the mouse moves: set ours again after it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.hovering || self.dragging else { return }
            NSCursor.resizeLeftRight.set()
        }
    }

    private func inside(_ event: NSEvent) -> Bool {
        bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
    override func mouseEntered(with event: NSEvent) { hovering = true; showPointer() }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseMoved(with event: NSEvent) {
        hovering = inside(event)
        if hovering { showPointer() }
    }

    override func mouseDown(with event: NSEvent) {
        dragging = true
        startX = event.locationInWindow.x
        NSCursor.resizeLeftRight.set()
    }

    override func mouseDragged(with event: NSEvent) {
        NSCursor.resizeLeftRight.set()
        changed(event.locationInWindow.x - startX)
    }

    override func mouseUp(with event: NSEvent) {
        dragging = false
        hovering = inside(event)
        ended()
    }

    /// For checks: where it is in its window, and how it looks now.
    var check: [String: Any] {
        let f = window.map { _ in convert(bounds, to: nil) } ?? .zero
        return ["name": name, "x": Double(f.minX), "width": Double(f.width), "height": Double(f.height),
                "hovering": hovering, "dragging": dragging, "line": Double(lineWidth), "in_window": window != nil,
                "pointer_is_resize": NSCursor.current == NSCursor.resizeLeftRight]
    }
}

// MARK: - The Review line of a link

/// When a session gives you a link, it writes one line under it that starts with "Review:":
/// what changed on that page and what to do there. That line becomes the note of the link's
/// tab. Read from the session's conversation (any agent, on this Mac or another machine).
enum SBReview {
    /// One reader per conversation, kept, so a second look reads only what is new.
    nonisolated(unsafe) private static var readers: [String: SBConversation.Reader] = [:]
    private static let queue = DispatchQueue(label: "switchboard.review")
    /// The conversations read last, newest at the end (on `queue`): only the newest 8 readers stay.
    nonisolated(unsafe) private static var used: [String] = []
    nonisolated private static func touch(_ id: String) {
        used.removeAll { $0 == id }
        used.append(id)
        while used.count > 8 { readers.removeValue(forKey: used.removeFirst()) }
    }

    /// A Review: its sentence (can be empty) and its bullets.
    struct Found: Equatable {
        let text: String
        let bullets: [String]
        /// Only a Review with 2 or more bullets makes a note.
        var makesNote: Bool { bullets.count >= 2 }
        /// The note's text: the sentence, then one "• " line per bullet.
        var note: String { ([text].filter { !$0.isEmpty } + bullets.map { "• " + $0 }).joined(separator: "\n") }
    }

    /// A list mark at the start of a line ("- ", "* ", "• ", "1. ", "1) "), also in a quote.
    private static let mark = try? NSRegularExpression(pattern: #"^\s*(?:>\s*)?(?:[-*•]|\d+[.)])\s+(.*\S)\s*$"#)

    /// The bullet text of a line with a list mark, else nil.
    static func bullet(_ line: String) -> String? {
        let ns = line as NSString
        guard let m = mark?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    /// switchboard-open --note: one line stays as it is; more lines are bullets ("• ").
    static func bulleted(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.count > 1 else { return lines.first ?? "" }
        return lines.map { "• " + (bullet($0) ?? $0) }.joined(separator: "\n")
    }

    /// The Review under this link in the session's last 10 agent messages, newest first.
    @MainActor static func review(for link: URL, entry e: SBEntry) async -> Found? {
        guard let sid = e.session_id else { return nil }
        let kind = e.agent.flatMap { SBConversation.kinds.contains($0) ? $0 : nil } ?? "claude"
        let machine = SBMachines.named(e.machine)
        let items: [SBConversation.Item] = await withCheckedContinuation { cont in
            queue.async {
                let id = kind + ":" + sid
                if let r = readers[id] {
                    touch(id)
                    _ = r.poll()
                    cont.resume(returning: r.items)
                    return
                }
                // Its file on its machine; a Claude conversation of another machine also here, when it was synced.
                var path: String?, on: SBMachines.Machine?
                if let m = machine, let p = SBConversation.remoteFile(m, kind: kind, sid: sid) { path = p; on = m }
                if path == nil, machine == nil || kind == "claude" { path = SBConversation.localFile(kind: kind, sid: sid) }
                guard let path else { cont.resume(returning: []); return }
                let r = SBConversation.Reader(path: path, kind: kind, machine: on)
                readers[id] = r
                touch(id)
                cont.resume(returning: r.start())
            }
        }
        let said = items.filter { $0.role == "ai" }.suffix(10).reversed().map(\.text)
        return find(link, in: Array(said))
    }

    /// The first message (newest first) with the link and a Review line under it. A link with
    /// the same address wins over one with the same page but another query.
    static func find(_ link: URL, in messages: [String]) -> Found? {
        let want = norm(link)
        for text in messages {
            var near: Found?
            let lines = text.components(separatedBy: "\n")
            for (i, line) in lines.enumerated() {
                for u in urls(in: line) {
                    let n = norm(u)
                    let same = n.full == want.full
                    guard same || n.page == want.page, let r = reviewLine(after: i, in: lines) else { continue }
                    if same { return r }
                    near = near ?? r
                }
            }
            if let near { return near }
        }
        return nil
    }

    /// The Review under the link: past the end of its code block and empty lines (at most 3).
    /// "Review: one sentence", or "Review:" and the bullets on the lines right under it (a
    /// sentence and then bullets too).
    private static func reviewLine(after i: Int, in lines: [String]) -> Found? {
        var j = i + 1, skipped = 0
        while j < lines.count, skipped < 3 {
            let t = lines[j].trimmingCharacters(in: .whitespaces)
            if !(t.isEmpty || t.hasPrefix("```")) { break }
            j += 1
            skipped += 1
        }
        guard j < lines.count else { return nil }
        // "Review: …", also written as "**Review:** …" or as a quote ("> Review: …").
        var t = lines[j].trimmingCharacters(in: .whitespaces)
        while let c = t.first, "*_>- ".contains(c) { t.removeFirst() }
        guard t.lowercased().hasPrefix("review:") else { return nil }
        t = String(t.dropFirst("review:".count))
        while let c = t.first, "*_ ".contains(c) { t.removeFirst() }
        let r = t.trimmingCharacters(in: .whitespaces)
        var bullets: [String] = []
        var k = j + 1
        while k < lines.count, let b = bullet(lines[k]) { bullets.append(b); k += 1 }
        return r.isEmpty && bullets.isEmpty ? nil : Found(text: r, bullets: bullets)
    }

    private static func urls(in line: String) -> [URL] {
        guard let re = try? NSRegularExpression(pattern: #"https?://[^\s<>"'`\])]+"#) else { return [] }
        let ns = line as NSString
        return re.matches(in: line, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            var s = ns.substring(with: m.range)
            while let c = s.last, ".,;:!?*".contains(c) { s.removeLast() }
            return URL(string: s)
        }
    }

    /// A link without autologin_user, sb (phoneMark) and a trailing slash: the whole address, and the page
    /// (host and path).
    static func norm(_ u: URL) -> (full: String, page: String) {
        var c = URLComponents(url: u, resolvingAgainstBaseURL: false) ?? URLComponents()
        c.fragment = nil
        c.scheme = c.scheme?.lowercased()
        c.host = c.host?.lowercased()
        while c.path.count > 1 && c.path.hasSuffix("/") { c.path.removeLast() }
        let q = (c.queryItems ?? []).filter { $0.name != "autologin_user" && $0.name != "sb" }.sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
        c.queryItems = q.isEmpty ? nil : q
        let page = (c.host ?? "") + (c.port.map { ":\($0)" } ?? "") + (c.path.isEmpty ? "/" : c.path)
        return (c.string ?? u.absoluteString, page)
    }
}
