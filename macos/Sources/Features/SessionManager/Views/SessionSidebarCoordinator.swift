import Foundation
import AppKit

/// Describes a pending request to present the Host Editor sheet.
struct HostEditorRequest: Identifiable, Equatable {
    let id = UUID()
    let mode: Mode
    /// ObjectIdentifier of the preferred TerminalController window to host the sheet.
    let targetControllerID: ObjectIdentifier?

    enum Mode: Equatable {
        case create(inFolder: UUID?)
        case edit(nodeID: UUID)
    }
}

/// Shared UI coordinator synced across tabs in Ghostty's 1-Tab-per-NSWindow architecture.
/// Switching tabs keeps sidebar visibility, width, expanded folders, and search query seamless.
@MainActor
final class SessionSidebarCoordinator: ObservableObject {
    static let shared = SessionSidebarCoordinator()

    private enum DefaultsKey {
        static let sidebarVisible = "SessionManager.SidebarVisible"
        static let sidebarWidth = "SessionManager.SidebarWidth"
    }

    static let minSidebarWidth: CGFloat = 170
    static let maxSidebarWidth: CGFloat = 420
    static let defaultSidebarWidth: CGFloat = 240

    @Published var isSidebarVisible: Bool {
        didSet {
            UserDefaults.ghostty.set(isSidebarVisible, forKey: DefaultsKey.sidebarVisible)
        }
    }

    @Published var sidebarWidth: CGFloat {
        didSet {
            let clamped = Self.clampWidth(sidebarWidth)
            if clamped != sidebarWidth {
                sidebarWidth = clamped
                return
            }
            UserDefaults.ghostty.set(Double(clamped), forKey: DefaultsKey.sidebarWidth)
        }
    }

    /// Fine-grained observable state for the sidebar tree so search/selection/expansion
    /// updates do not invalidate `SessionWorkspaceView` or `TerminalView` across tabs.
    @MainActor
    final class SidebarTreeState: ObservableObject {
        @Published var expandedFolderIDs: Set<UUID> = []
        @Published var searchQuery: String = ""
        @Published var selectedNodeID: UUID?
        @Published var connectedHostIDs: Set<UUID> = []
    }

    /// Fine-grained observable state for modal sheet requests so presenting a sheet
    /// does not invalidate `TerminalView` across tabs.
    @MainActor
    final class SidebarSheetState: ObservableObject {
        @Published var editorRequest: HostEditorRequest?
        @Published var folderPromptRequest: FolderPromptRequest?
        @Published var importSheetRequest: ImportSheetRequest?
    }

    let treeState = SidebarTreeState()
    let sheetState = SidebarSheetState()

    var expandedFolderIDs: Set<UUID> {
        get { treeState.expandedFolderIDs }
        set { treeState.expandedFolderIDs = newValue }
    }
    var searchQuery: String {
        get { treeState.searchQuery }
        set { treeState.searchQuery = newValue }
    }
    var selectedNodeID: UUID? {
        get { treeState.selectedNodeID }
        set { treeState.selectedNodeID = newValue }
    }
    var connectedHostIDs: Set<UUID> {
        get { treeState.connectedHostIDs }
        set { treeState.connectedHostIDs = newValue }
    }

    /// Broadcast bar is hidden by default per user preference to avoid accidental input fan-out.
    @Published var isBroadcastBarVisible: Bool = false

    /// Quick button bar (wired in M3).
    @Published var isButtonBarVisible: Bool = false

    /// Active editor sheet request, presented on the target TerminalController's window.
    var editorRequest: HostEditorRequest? {
        get { sheetState.editorRequest }
        set { sheetState.editorRequest = newValue }
    }

    /// Pending folder prompt request (new folder or rename).
    var folderPromptRequest: FolderPromptRequest? {
        get { sheetState.folderPromptRequest }
        set { sheetState.folderPromptRequest = newValue }
    }

    /// Non-nil when the SecureCRT import wizard sheet should be presented on a target controller.
    var importSheetRequest: ImportSheetRequest? {
        get { sheetState.importSheetRequest }
        set { sheetState.importSheetRequest = newValue }
    }

    struct ImportSheetRequest: Identifiable, Equatable {
        let id = UUID()
        let targetControllerID: ObjectIdentifier?
    }

    struct FolderPromptRequest: Identifiable, Equatable {
        let id = UUID()
        let mode: Mode
        let targetControllerID: ObjectIdentifier?

        enum Mode: Equatable {
            case create(inFolder: UUID?)
            case rename(folderID: UUID, currentName: String)
        }
    }

    private init() {
        let defaults = UserDefaults.ghostty
        if defaults.object(forKey: DefaultsKey.sidebarVisible) == nil {
            self.isSidebarVisible = true
        } else {
            self.isSidebarVisible = defaults.bool(forKey: DefaultsKey.sidebarVisible)
        }

        let storedWidth = defaults.double(forKey: DefaultsKey.sidebarWidth)
        if storedWidth > 0 {
            self.sidebarWidth = Self.clampWidth(CGFloat(storedWidth))
        } else {
            self.sidebarWidth = Self.defaultSidebarWidth
        }
    }

    static func clampWidth(_ width: CGFloat) -> CGFloat {
        min(max(width, minSidebarWidth), maxSidebarWidth)
    }

    func toggleSidebar() {
        isSidebarVisible.toggle()
    }

    func toggleBroadcastBar() {
        isBroadcastBarVisible.toggle()
    }

    func collapseAllFolders() {
        expandedFolderIDs.removeAll()
    }

    func expandFolder(_ id: UUID) {
        expandedFolderIDs.insert(id)
    }

    func setFolder(_ id: UUID, expanded: Bool) {
        if expanded {
            expandedFolderIDs.insert(id)
        } else {
            expandedFolderIDs.remove(id)
        }
    }

    func refreshConnectedHosts() {
        let newSet = Set(TerminalController.all.compactMap(\.sessionHostID))
        if treeState.connectedHostIDs != newSet {
            treeState.connectedHostIDs = newSet
        }
    }

    func presentNewHost(inFolder folderID: UUID? = nil, on controller: TerminalController? = TerminalController.preferredParent) {
        if !isSidebarVisible {
            isSidebarVisible = true
        }
        _ = controller?.focusedSurface?.resignFirstResponder()
        editorRequest = HostEditorRequest(
            mode: .create(inFolder: folderID),
            targetControllerID: controller.map(ObjectIdentifier.init)
        )
    }

    func presentEditHost(nodeID: UUID, on controller: TerminalController? = TerminalController.preferredParent) {
        _ = controller?.focusedSurface?.resignFirstResponder()
        editorRequest = HostEditorRequest(
            mode: .edit(nodeID: nodeID),
            targetControllerID: controller.map(ObjectIdentifier.init)
        )
    }

    func presentNewFolder(inFolder folderID: UUID? = nil, on controller: TerminalController? = TerminalController.preferredParent) {
        if !isSidebarVisible {
            isSidebarVisible = true
        }
        _ = controller?.focusedSurface?.resignFirstResponder()
        folderPromptRequest = FolderPromptRequest(
            mode: .create(inFolder: folderID),
            targetControllerID: controller.map(ObjectIdentifier.init)
        )
    }

    func presentRenameFolder(folderID: UUID, currentName: String, on controller: TerminalController? = TerminalController.preferredParent) {
        _ = controller?.focusedSurface?.resignFirstResponder()
        folderPromptRequest = FolderPromptRequest(
            mode: .rename(folderID: folderID, currentName: currentName),
            targetControllerID: controller.map(ObjectIdentifier.init)
        )
    }

    func presentSecureCRTImport(on controller: TerminalController? = TerminalController.preferredParent) {
        if !isSidebarVisible {
            isSidebarVisible = true
        }
        _ = controller?.focusedSurface?.resignFirstResponder()
        importSheetRequest = ImportSheetRequest(
            targetControllerID: controller.map(ObjectIdentifier.init)
        )
    }
}
