import AppKit

extension TerminalRestorableState {
    /// Internal State we use to perform unit tests
    ///
    /// Since we can't really change the type of `TerminalRestorableState`
    /// due to `CodableBridge<TerminalRestorableState>` supporting secure coding,
    /// we use an internal type to perform migration and tests
    struct InternalState<ViewType: NSView & Codable & Identifiable>: Codable {
        // MARK: - Version 5 (1.2.3)
        let focusedSurface: String?
        let surfaceTree: SplitTree<ViewType>

        // MARK: - Version 7 (1.3.0)
        let effectiveFullscreenMode: FullscreenMode?
        let tabColor: TerminalTabColor?
        let titleOverride: String?

        // MARK: - Version 8
        /// Set on the selected tab of a non-native fullscreen tab group: the state of
        /// the group's other tabs, in tab order. Their windows are hidden and not
        /// restorable, so this tab restores them.
        let nonNativeFullscreenOtherTabs: [InternalState<ViewType>]?
        /// The index of this tab in its non-native fullscreen tab group.
        let nonNativeFullscreenTabIndex: Int?
    }
}

extension TerminalRestorableState.InternalState where ViewType == Ghostty.SurfaceView {
    init(from controller: TerminalController) {
        // The selected tab of a non-native fullscreen tab group also saves the
        // group's other tabs.
        var otherTabs: [Self]?
        var tabIndex: Int?
        if let group = controller.nonNativeTabGroup,
           let window = controller.window,
           group.selectedWindow === window,
           let index = group.windows.firstIndex(of: window) {
            otherTabs = group.windows
                .filter { $0 !== window }
                .compactMap { $0.windowController as? TerminalController }
                .map { Self(from: $0, otherTabs: nil, tabIndex: nil) }
            tabIndex = index
        }

        self.init(from: controller, otherTabs: otherTabs, tabIndex: tabIndex)
    }

    private init(from controller: TerminalController, otherTabs: [Self]?, tabIndex: Int?) {
        self.init(
            focusedSurface: controller.focusedSurface?.id.uuidString,
            surfaceTree: controller.surfaceTree,
            effectiveFullscreenMode: controller.fullscreenStyle?.fullscreenMode,
            tabColor: (controller.window as? TerminalWindow)?.tabColor,
            titleOverride: controller.titleOverride,
            nonNativeFullscreenOtherTabs: otherTabs,
            nonNativeFullscreenTabIndex: tabIndex,
        )
    }
}
