import Cocoa
import SwiftUI

/// Tabs for non-native fullscreen.
///
/// Native macOS tabs are drawn in the titlebar, and non-native fullscreen removes
/// the titlebar, so native tabs can't be shown in non-native fullscreen. Instead,
/// while in non-native fullscreen, every tab's window is made fullscreen on its own,
/// only the selected tab's window is ordered in, and `TerminalView` draws a simple
/// tab bar from this group. When fullscreen exits, the windows are put back into a
/// native tab group in the same order.
final class NonNativeFullscreenTabGroup: ObservableObject {
    /// The fullscreen mode that every window in this group uses.
    let mode: FullscreenMode

    /// The tab windows, in tab order.
    @Published private(set) var windows: [NSWindow] = []

    /// The window of the selected tab. Every other window in the group is ordered out.
    @Published private(set) var selectedWindow: NSWindow?

    private var titleObservers: [ObjectIdentifier: NSKeyValueObservation] = [:]

    private init(mode: FullscreenMode) {
        self.mode = mode
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Enter non-native fullscreen on `window` together with every tab in its native tab group.
    static func enter(mode: FullscreenMode, from window: NSWindow) {
        let tabs = window.tabGroup?.windows ?? [window]

        // Take the other tabs out of the native tab group first, so that each
        // window enters fullscreen the same way a window without tabs does.
        if let tabGroup = window.tabGroup {
            for tab in tabs where tab !== window {
                tabGroup.removeWindow(tab)
            }
        }

        enter(mode: mode, tabs: tabs, selected: window)
    }

    /// Enter non-native fullscreen on the given windows, as the tabs of one group in the
    /// given order, with `window` selected. The windows must not be in a native tab group.
    static func enter(mode: FullscreenMode, tabs: [NSWindow], selected window: NSWindow) {
        let tabs = tabs.filter { $0.windowController is TerminalController }
        guard tabs.contains(window) else { return }

        let group = NonNativeFullscreenTabGroup(mode: mode)
        for tab in tabs {
            group.insert(tab, at: group.windows.count)
        }

        // Enter the selected window last so that it ends up key and in front.
        for tab in tabs where tab !== window {
            (tab.windowController as? TerminalController)?.toggleFullscreenIgnoringTabs(mode: mode)
        }
        (window.windowController as? TerminalController)?.toggleFullscreenIgnoringTabs(mode: mode)

        // Non-native fullscreen sets the window frame on the next main loop
        // iteration, so we order out the other tabs after that.
        group.selectedWindow = window
        DispatchQueue.main.async {
            group.select(window)
        }
    }

    /// Add a window to the group at the given tab index. The caller is responsible for
    /// putting the window into fullscreen.
    func insert(_ window: NSWindow, at index: Int) {
        guard let controller = window.windowController as? TerminalController else { return }
        guard !windows.contains(window) else { return }

        windows.insert(window, at: min(max(index, 0), windows.count))
        controller.nonNativeTabGroup = self

        // Redraw the tab bar when a tab title changes.
        titleObservers[ObjectIdentifier(window)] = window.observe(\.title) { [weak self] _, _ in
            self?.objectWillChange.send()
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: window)

        syncRestoration()
    }

    /// Show the given tab and hide the others.
    func select(_ window: NSWindow) {
        guard windows.contains(window) else { return }
        selectedWindow = window

        // New tabs start transparent so they aren't seen before they are fullscreen.
        window.alphaValue = 1
        window.makeKeyAndOrderFront(nil)
        for other in windows where other !== window {
            other.orderOut(nil)
        }

        syncRestoration()
    }

    /// Move a tab left (negative) or right (positive) by the given amount.
    func move(_ window: NSWindow, by amount: Int) {
        guard let index = windows.firstIndex(of: window) else { return }
        let newIndex = min(max(index + amount, 0), windows.count - 1)
        guard newIndex != index else { return }
        windows.remove(at: index)
        windows.insert(window, at: newIndex)
        syncRestoration()
    }

    /// Exit fullscreen for every tab and put the windows back into a native tab group.
    func exit() {
        let tabs = windows
        guard let selected = selectedWindow ?? tabs.last else { return }

        // Stop tracking the windows first so nothing below reaches back into the group.
        for tab in tabs {
            remove(tab)
            tab.alphaValue = 1
        }

        // Exit the selected window last so that it ends up in front.
        for tab in tabs where tab !== selected {
            (tab.windowController as? BaseTerminalController)?.fullscreenStyle?.exit()
        }
        (selected.windowController as? BaseTerminalController)?.fullscreenStyle?.exit()

        // Rebuild the native tab group in our tab order.
        for (previous, tab) in zip(tabs, tabs.dropFirst()) {
            _ = previous.addTabbedWindowSafely(tab, ordered: .above)
        }

        selected.makeKeyAndOrderFront(nil)
    }

    private func remove(_ window: NSWindow) {
        windows.removeAll { $0 === window }
        if selectedWindow === window { selectedWindow = nil }
        titleObservers[ObjectIdentifier(window)] = nil
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.willCloseNotification,
            object: window)
        (window.windowController as? BaseTerminalController)?.nonNativeTabGroup = nil
        (window.windowController as? TerminalController)?.syncRestoration()
        syncRestoration()
    }

    /// Only the selected tab's window is restorable, and it saves the state of the
    /// other tabs (see TerminalRestorableState). The hidden windows are not restorable
    /// so that they aren't restored a second time on their own. Call this whenever
    /// the tabs or the selected tab change.
    private func syncRestoration() {
        for window in windows {
            (window.windowController as? TerminalController)?.syncRestoration()
        }
        selectedWindow?.invalidateRestorableState()
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let index = windows.firstIndex(of: window) else { return }

        let wasSelected = selectedWindow === window
        remove(window)
        guard !windows.isEmpty else { return }

        // As it closes, non-native fullscreen restores the window's normal frame
        // and titlebar and orders it front. Make it transparent so that isn't seen.
        window.alphaValue = 0

        // If the selected tab closed, select the tab to its right (or the last tab).
        let next = wasSelected || selectedWindow == nil
            ? windows[min(index, windows.count - 1)]
            : selectedWindow!

        // Show the next tab now so the screen isn't empty during the close.
        next.alphaValue = 1
        next.orderFront(nil)

        // Select after the close finishes. Non-native fullscreen orders the closing
        // window front as it exits, so the key window must be set again even when
        // the closed tab wasn't the selected one.
        DispatchQueue.main.async { [weak self] in
            self?.select(next)
        }
    }
}

extension NSWindow {
    /// The number of tabs this window is part of: its non-native fullscreen tab group
    /// if it has one, otherwise its native tab group. Zero if it has neither.
    var terminalTabCount: Int {
        if let group = (windowController as? BaseTerminalController)?.nonNativeTabGroup {
            return group.windows.count
        }
        return tabGroup?.windows.count ?? 0
    }
}

/// The tab bar shown at the top of a window in a non-native fullscreen tab group.
struct NonNativeFullscreenTabBar: View {
    @ObservedObject var group: NonNativeFullscreenTabGroup

    var body: some View {
        if group.windows.count > 1 {
            VStack(spacing: 0) {
                HStack(spacing: 1) {
                    ForEach(Array(group.windows.enumerated()), id: \.offset) { index, window in
                        Button {
                            group.select(window)
                        } label: {
                            Text(window.title.isEmpty ? "Tab \(index + 1)" : window.title)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .frame(maxWidth: .infinity)
                                .background(window === group.selectedWindow
                                    ? Color.accentColor.opacity(0.35)
                                    : Color.clear)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .font(.system(size: 11))
                .background(Color(.windowBackgroundColor))

                Divider()
            }
        }
    }
}
