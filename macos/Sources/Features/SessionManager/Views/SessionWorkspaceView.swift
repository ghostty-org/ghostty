import SwiftUI
import AppKit

/// Wraps `TerminalView` inside `TerminalController` with the collapsible Session Manager sidebar,
/// drag-resizable divider, and modal sheets for host editing and folder management.
struct SessionWorkspaceView<Content: View>: View {
    weak var controller: TerminalController?
    @ObservedObject var ghostty: Ghostty.App
    @ObservedObject private var coordinator = SessionSidebarCoordinator.shared
    @ViewBuilder let content: () -> Content

    @State private var dragStartWidth: CGFloat?
    @State private var dragPreviewWidth: CGFloat?
    @State private var dismissedExitText: String?

    private var sidebarTopInset: CGFloat {
        ghostty.config.macosTitlebarStyle == .hidden ? 28 : 0
    }

    private var displayedSidebarWidth: CGFloat {
        dragPreviewWidth ?? coordinator.sidebarWidth
    }

    var body: some View {
        HStack(spacing: 0) {
            if coordinator.isSidebarVisible {
                SessionSidebarView(
                    store: SessionStore.shared,
                    coordinator: coordinator,
                    treeState: coordinator.treeState,
                    ghostty: ghostty,
                    controller: controller,
                    topInset: sidebarTopInset
                )
                .frame(width: displayedSidebarWidth)
                .frame(maxHeight: .infinity)

                SidebarResizeDivider(
                    committedWidth: $coordinator.sidebarWidth,
                    previewWidth: $dragPreviewWidth,
                    dragStartWidth: $dragStartWidth
                )
            }

            VStack(spacing: 0) {
                SessionControlStripView(
                    controller: controller,
                    coordinator: coordinator
                )

                if let exitMessage = activeDisconnectMessage {
                    disconnectBanner(exitMessage)
                }

                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if coordinator.isBroadcastBarVisible {
                    BroadcastBarView(
                        controller: controller,
                        store: SessionStore.shared,
                        coordinator: coordinator
                    )
                }

                if coordinator.isButtonBarVisible {
                    QuickButtonBarView(
                        controller: controller,
                        store: SessionStore.shared,
                        coordinator: coordinator,
                        buttonStore: ButtonBarStore.shared
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(SessionSheetsHostModifier(
            controller: controller,
            ghostty: ghostty,
            coordinator: coordinator,
            sheetState: coordinator.sheetState
        ))
    }

    private var activeDisconnectMessage: Ghostty.ChildExitedMessage? {
        guard let controller,
              controller.sessionHostID != nil,
              let msg = controller.focusedSurface?.childExitedMessage,
              msg.text != dismissedExitText else {
            return nil
        }
        return msg
    }

    private func disconnectBanner(_ message: Ghostty.ChildExitedMessage) -> some View {
        let attributedText = (try? AttributedString(markdown: message.text)) ?? AttributedString(message.text)
        return HStack(spacing: 8) {
            Circle()
                .fill(Color.orange)
                .frame(width: 7, height: 7)
            (Text("连接已断开：") + Text(attributedText))
                .font(.system(size: 11))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            Button("重新连接") {
                dismissedExitText = nil
                if let controller {
                    SessionLauncher.reconnect(controller: controller, ghostty: ghostty, store: SessionStore.shared)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button("关闭") {
                dismissedExitText = message.text
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.14))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }
}

private struct SessionControlStripView: View {
    weak var controller: TerminalController?
    @ObservedObject var coordinator: SessionSidebarCoordinator

    var body: some View {
        HStack(spacing: 6) {
            Button {
                coordinator.toggleSidebar()
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 11))
                    .foregroundColor(coordinator.isSidebarVisible ? .accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .help("显示/隐藏主机侧边栏 (⌘⌥S)")

            if let hostID = controller?.sessionHostID {
                SessionHostTitleLabel(hostID: hostID)
            }

            Spacer()

            // File Transfer (SFTP) pill
            Button {
                let store = SessionStore.shared
                let targetNode: SessionNode? = {
                    guard let hostID = controller?.sessionHostID,
                          let node = store.library.node(id: hostID),
                          let cfg = node.hostConfig,
                          cfg.protocolType == .ssh2 || cfg.protocolType == .ssh1 else {
                        return nil
                    }
                    return node
                }()
                FileTransferWorkspaceManager.shared.openWindow(for: targetNode, store: store)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up.arrow.down.square")
                        .font(.system(size: 10))
                    Text("SFTP")
                        .font(.system(size: 10, weight: .semibold))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.clear)
                .foregroundColor(.secondary)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(Color(NSColor.separatorColor), lineWidth: 0.6)
                )
            }
            .buttonStyle(.plain)
            .help("打开 SFTP 文件传输窗口 (⌘⌥F)")

            SessionLogPillButton(controller: controller)

            // Broadcast bar pill (hidden by default)
            Button {
                coordinator.toggleBroadcastBar()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 10))
                    Text("广播")
                        .font(.system(size: 10, weight: .medium))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(coordinator.isBroadcastBarVisible ? Color.orange.opacity(0.18) : Color.clear)
                .foregroundColor(coordinator.isBroadcastBarVisible ? .orange : .secondary)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(coordinator.isBroadcastBarVisible ? Color.orange.opacity(0.5) : Color(NSColor.separatorColor), lineWidth: 0.6)
                )
            }
            .buttonStyle(.plain)
            .help("显示/隐藏多 Tab 命令广播栏 (⌘⇧B)")

            // Quick button bar pill
            Button {
                coordinator.isButtonBarVisible.toggle()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "rectangle.grid.1x2")
                        .font(.system(size: 10))
                    Text("按钮栏")
                        .font(.system(size: 10, weight: .medium))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(coordinator.isButtonBarVisible ? Color.accentColor.opacity(0.16) : Color.clear)
                .foregroundColor(coordinator.isButtonBarVisible ? .accentColor : .secondary)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(coordinator.isButtonBarVisible ? Color.accentColor.opacity(0.5) : Color(NSColor.separatorColor), lineWidth: 0.6)
                )
            }
            .buttonStyle(.plain)
            .help("显示/隐藏快捷命令按钮栏 (⌘⌥B)")
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Color(NSColor.windowBackgroundColor))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }
}

private struct SessionHostTitleLabel: View {
    let hostID: UUID
    @ObservedObject private var store = SessionStore.shared

    var body: some View {
        if let node = store.library.node(id: hostID) {
            Text(node.name)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }
}

private struct SessionLogPillButton: View {
    weak var controller: TerminalController?
    @ObservedObject private var logManager = SessionLogManager.shared

    var body: some View {
        let isLogging = logManager.isLogging(controller?.focusedSurface)
        let logInfo = logManager.logInfo(for: controller?.focusedSurface)
        Button {
            if let controller {
                logManager.toggleLogging(for: controller, store: SessionStore.shared)
            }
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(isLogging ? Color.red : Color.secondary.opacity(0.6))
                    .frame(width: 6, height: 6)
                Text(isLogging ? "REC" : "LOG")
                    .font(.system(size: 10, weight: .semibold))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(isLogging ? Color.red.opacity(0.15) : Color.clear)
            .foregroundColor(isLogging ? .red : .secondary)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(isLogging ? Color.red.opacity(0.45) : Color(NSColor.separatorColor), lineWidth: 0.6)
            )
        }
        .buttonStyle(.plain)
        .help(logInfo.map { "正在录制：\($0.fileURL.path)（点击停止，⌘⇧L）" } ?? "开启会话日志录制 (⌘⇧L)")
    }
}

private struct SessionSheetsHostModifier: ViewModifier {
    weak var controller: TerminalController?
    let ghostty: Ghostty.App
    let coordinator: SessionSidebarCoordinator
    @ObservedObject var sheetState: SessionSidebarCoordinator.SidebarSheetState

    private var isTargetController: Bool {
        guard let controller else { return false }
        let myID = ObjectIdentifier(controller)
        if let targetID = sheetState.editorRequest?.targetControllerID {
            return myID == targetID
        }
        return controller.window?.isKeyWindow == true || TerminalController.preferredParent === controller
    }

    private var isFolderPromptTarget: Bool {
        guard let controller else { return false }
        let myID = ObjectIdentifier(controller)
        if let targetID = sheetState.folderPromptRequest?.targetControllerID {
            return myID == targetID
        }
        return controller.window?.isKeyWindow == true || TerminalController.preferredParent === controller
    }

    private var isImportSheetTarget: Bool {
        guard let controller else { return false }
        let myID = ObjectIdentifier(controller)
        if let targetID = sheetState.importSheetRequest?.targetControllerID {
            return myID == targetID
        }
        return controller.window?.isKeyWindow == true || TerminalController.preferredParent === controller
    }

    private var editorBinding: Binding<HostEditorRequest?> {
        Binding(
            get: { isTargetController ? sheetState.editorRequest : nil },
            set: { newValue in
                if newValue == nil {
                    sheetState.editorRequest = nil
                }
            }
        )
    }

    private var folderPromptBinding: Binding<SessionSidebarCoordinator.FolderPromptRequest?> {
        Binding(
            get: { isFolderPromptTarget ? sheetState.folderPromptRequest : nil },
            set: { newValue in
                if newValue == nil {
                    sheetState.folderPromptRequest = nil
                }
            }
        )
    }

    private var importSheetBinding: Binding<SessionSidebarCoordinator.ImportSheetRequest?> {
        Binding(
            get: { isImportSheetTarget ? sheetState.importSheetRequest : nil },
            set: { newValue in
                if newValue == nil {
                    sheetState.importSheetRequest = nil
                }
            }
        )
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: editorBinding) { request in
                HostEditorSheet(
                    store: SessionStore.shared,
                    ghostty: ghostty,
                    controller: controller,
                    mode: request.mode,
                    onDismiss: { sheetState.editorRequest = nil }
                )
            }
            .sheet(item: folderPromptBinding) { request in
                FolderNameSheet(
                    mode: request.mode,
                    initialName: {
                        if case let .rename(_, currentName) = request.mode {
                            return currentName
                        }
                        return ""
                    }(),
                    onCancel: { sheetState.folderPromptRequest = nil },
                    onConfirm: { name in
                        let store = SessionStore.shared
                        switch request.mode {
                        case let .create(inFolder):
                            let folder = store.addFolder(name: name, inFolder: inFolder)
                            if let inFolder {
                                coordinator.expandFolder(inFolder)
                            }
                            coordinator.expandFolder(folder.id)
                            coordinator.selectedNodeID = folder.id
                        case let .rename(folderID, _):
                            store.renameNode(id: folderID, to: name)
                        }
                        sheetState.folderPromptRequest = nil
                    }
                )
            }
            .sheet(item: importSheetBinding) { _ in
                SecureCRTImportSheet(
                    store: SessionStore.shared,
                    coordinator: coordinator,
                    onDismiss: { sheetState.importSheetRequest = nil }
                )
            }
    }
}

private struct SidebarResizeDivider: View {
    @Binding var committedWidth: CGFloat
    @Binding var previewWidth: CGFloat?
    @Binding var dragStartWidth: CGFloat?
    @State private var isHovered = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isHovered ? Color.accentColor : Color(NSColor.separatorColor))
                .frame(width: 1)
        }
        .frame(width: 6)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartWidth == nil {
                        dragStartWidth = committedWidth
                    }
                    let proposed = (dragStartWidth ?? committedWidth) + value.translation.width
                    previewWidth = SessionSidebarCoordinator.clampWidth(proposed)
                }
                .onEnded { value in
                    let base = dragStartWidth ?? committedWidth
                    let finalWidth = SessionSidebarCoordinator.clampWidth(base + value.translation.width)
                    dragStartWidth = nil
                    previewWidth = nil
                    if committedWidth != finalWidth {
                        committedWidth = finalWidth
                    }
                }
        )
    }
}

private struct FolderNameSheet: View {
    let mode: SessionSidebarCoordinator.FolderPromptRequest.Mode
    @State private var name: String
    let onCancel: () -> Void
    let onConfirm: (String) -> Void

    init(
        mode: SessionSidebarCoordinator.FolderPromptRequest.Mode,
        initialName: String,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping (String) -> Void
    ) {
        self.mode = mode
        self._name = State(initialValue: initialName)
        self.onCancel = onCancel
        self.onConfirm = onConfirm
    }

    private var title: String {
        switch mode {
        case .create: return "新建分组"
        case .rename: return "重命名分组"
        }
    }

    private var canConfirm: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)

            TextField("分组名称（例如：out、whu、UP-ALY）", text: $name)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("确定") {
                    onConfirm(name.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canConfirm)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
    }
}
