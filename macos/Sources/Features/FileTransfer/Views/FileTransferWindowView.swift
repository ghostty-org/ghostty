import SwiftUI

struct FileTransferWindowView: View {
    @ObservedObject var workspace: FileTransferWorkspaceManager
    let queueManager: TransferQueueManager
    @ObservedObject var sessionStore: SessionStore

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()

            if let activeSession = workspace.activeSession {
                ActiveDualPaneContainer(session: activeSession)
                    .id(activeSession.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyWorkspaceView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            TransferQueueView(queueManager: queueManager)
        }
        .frame(minWidth: 920, minHeight: 560)
        .sheet(isPresented: $workspace.isQuickConnectPresented) {
            QuickConnectSheet(
                sessionStore: sessionStore,
                onConnectNode: { node in
                    workspace.isQuickConnectPresented = false
                    workspace.openWindow(for: node, store: sessionStore)
                },
                onQuickConnect: { endpoint in
                    workspace.isQuickConnectPresented = false
                    workspace.openQuickConnect(endpoint: endpoint)
                },
                onCancel: {
                    workspace.isQuickConnectPresented = false
                }
            )
        }
        .background(TransferConflictSheetHost(queueManager: queueManager))
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(workspace.sessions) { session in
                        FileTransferTabPill(
                            session: session,
                            isActive: session.id == workspace.activeSession?.id,
                            onSelect: { workspace.activeSessionID = session.id },
                            onClose: { workspace.closeSession(id: session.id) }
                        )
                    }
                }
                .padding(.horizontal, 8)
            }

            Spacer(minLength: 8)

            Button {
                workspace.isQuickConnectPresented = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text("新建连接")
                        .font(.system(size: 11, weight: .medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.trailing, 10)
        }
        .frame(height: 36)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var emptyWorkspaceView: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.up.arrow.down.square")
                .font(.system(size: 40))
                .foregroundColor(.secondary.opacity(0.6))
            Text("打开一台 SSH 主机开始文件传输")
                .font(.system(size: 16, weight: .semibold))
            Text("支持 SFTP 双栏拖拽、多 Tab 会话、断点续传，以及不支持 SFTP 时的 SCP 回退。")
                .font(.system(size: 12))
                .foregroundColor(.secondary)

            HStack(spacing: 10) {
                Button("选择主机或快速连接...") {
                    workspace.isQuickConnectPresented = true
                }
                .buttonStyle(.borderedProminent)
            }

            let sshHosts = sessionStore.library.allHosts().filter {
                guard let cfg = $0.hostConfig else { return false }
                return cfg.protocolType == .ssh2 || cfg.protocolType == .ssh1
            }.prefix(6)

            if !sshHosts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("常用 SSH 主机")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 8)], spacing: 8) {
                        ForEach(Array(sshHosts)) { node in
                            Button {
                                workspace.openWindow(for: node, store: sessionStore)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "desktopcomputer")
                                        .foregroundColor(.accentColor)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(node.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .lineLimit(1)
                                        if let host = node.hostConfig {
                                            Text("\(host.hostname):\(host.port)")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(8)
                                .background(Color(NSColor.controlBackgroundColor))
                                .cornerRadius(6)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(Color(NSColor.separatorColor), lineWidth: 0.75)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxWidth: 620)
                .padding(.top, 8)
            }
        }
        .padding(32)
        .background(Color(NSColor.textBackgroundColor).opacity(0.4))
    }
}

private struct TransferConflictSheetHost: View {
    @ObservedObject var queueManager: TransferQueueManager

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .sheet(item: $queueManager.activeConflictPrompt) { prompt in
                TransferConflictSheet(prompt: prompt) { resolution, applyToBatch in
                    queueManager.resolveActiveConflict(resolution, applyToBatch: applyToBatch)
                }
            }
    }
}

private struct FileTransferTabPill: View {
    @ObservedObject var session: FileTransferSessionViewModel
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(session.endpoint.displayName)
                .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                .lineLimit(1)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(isActive ? Color.accentColor.opacity(0.16) : Color(NSColor.controlBackgroundColor))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isActive ? Color.accentColor.opacity(0.55) : Color(NSColor.separatorColor), lineWidth: 0.75)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }

    private var statusColor: Color {
        switch session.connectionState {
        case .connected(.sftp): return .green
        case .connected(.scp): return .orange
        case .connecting: return .yellow
        case .failed: return .red
        case .disconnected: return .secondary
        }
    }
}

private struct ActiveDualPaneContainer: View {
    @ObservedObject var session: FileTransferSessionViewModel
    @ObservedObject private var editManager = RemoteFileEditManager.shared
    @ObservedObject private var preferencesStore = FileTransferPreferencesStore.shared

    @State private var isBookmarksPopoverPresented = false
    @State private var isEditsPopoverPresented = false
    @State private var newBookmarkName = ""

    private var sessionEdits: [TrackedRemoteEdit] {
        editManager.trackedEdits(for: session.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            m3FeatureToolbar
            Divider()

            if let notice = session.syncBrowseNotice {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.accentColor)
                    Text(notice)
                        .font(.system(size: 11))
                    Spacer()
                    Button("关闭") {
                        session.syncBrowseNotice = nil
                    }
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.1))
                .overlay(alignment: .bottom) { Divider() }
            }

            HSplitView {
                FilePaneView(side: .local, session: session)
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)

                HStack(spacing: 0) {
                    centerTransferStrip
                    FilePaneView(side: .remote, session: session)
                        .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .sheet(item: $session.activeSheet) { request in
            sheetView(for: request)
        }
        .sheet(isPresented: $session.isSyncSheetPresented) {
            DirectorySyncSheet(session: session) {
                session.isSyncSheetPresented = false
            }
        }
        .alert(
            "确认删除",
            isPresented: Binding(
                get: { session.pendingDeleteTarget != nil },
                set: { if !$0 { session.pendingDeleteTarget = nil } }
            ),
            presenting: session.pendingDeleteTarget
        ) { _ in
            Button("取消", role: .cancel) {
                session.pendingDeleteTarget = nil
            }
            Button("删除", role: .destructive) {
                Task { await session.confirmPendingDelete() }
            }
        } message: { target in
            Text(target.summaryText)
        }
    }

    private var m3FeatureToolbar: some View {
        HStack(spacing: 8) {
            // Bookmarks Popover
            Button {
                isBookmarksPopoverPresented.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "bookmark")
                        .font(.system(size: 10))
                    Text("书签")
                        .font(.system(size: 11, weight: .medium))
                    if !session.bookmarks.isEmpty {
                        Text("\(session.bookmarks.count)")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 4)
                            .background(Color.secondary.opacity(0.18))
                            .clipShape(Capsule())
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .popover(isPresented: $isBookmarksPopoverPresented, arrowEdge: .bottom) {
                bookmarksPopoverContent
            }

            // Synchronized Browsing Toggle
            Button {
                session.isSynchronizedBrowsingEnabled.toggle()
                session.syncBrowseNotice = nil
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "link")
                        .font(.system(size: 10))
                    Text("同步浏览")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundColor(session.isSynchronizedBrowsingEnabled ? .accentColor : .primary)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(session.isSynchronizedBrowsingEnabled ? .accentColor : nil)
            .help("开启后，进入同名子目录或返回上级时双栏同步跳转")

            // Compare Highlight Toggle
            Button {
                session.toggleCompareHighlight()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.split.2x1")
                        .font(.system(size: 10))
                    Text(session.isCompareHighlightEnabled ? "差异 (\(session.totalDiffCount))" : "对比差异")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundColor(session.isCompareHighlightEnabled ? .orange : .primary)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(session.isCompareHighlightEnabled ? .orange : nil)

            if session.isCompareHighlightEnabled && session.totalDiffCount > 0 {
                Menu("选中差异") {
                    Button("选中本地差异项") { session.selectDifferentItems(side: .local) }
                    Button("选中远程差异项") { session.selectDifferentItems(side: .remote) }
                }
                .controlSize(.small)
                .frame(width: 84)
            }

            // Incremental Sync Wizard
            Button {
                session.isSyncSheetPresented = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.2.circlepath.doc.on.clipboard")
                        .font(.system(size: 10))
                    Text("增量同步...")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!session.connectionState.isConnected)

            Spacer()

            // Default External Editor Picker & Active Edits Popover
            Button {
                isEditsPopoverPresented.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: sessionEdits.isEmpty ? "pencil.and.outline" : "pencil.circle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(sessionEdits.isEmpty ? .secondary : .green)
                    Text(sessionEdits.isEmpty ? "编辑器设置" : "正在编辑 \(sessionEdits.count)")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .popover(isPresented: $isEditsPopoverPresented, arrowEdge: .bottom) {
                editsPopoverContent
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var bookmarksPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("目录书签 — \(session.endpoint.displayName)")
                .font(.system(size: 12, weight: .semibold))

            HStack(spacing: 6) {
                TextField("书签名称（如：日志目录）", text: $newBookmarkName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                Button("收藏当前") {
                    session.addCurrentBookmark(name: newBookmarkName)
                    newBookmarkName = ""
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(newBookmarkName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if session.bookmarks.isEmpty {
                Text("暂无书签。可收藏当前本地 + 远程路径组合。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 8)
            } else {
                Divider()
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(session.bookmarks) { bm in
                            HStack(spacing: 6) {
                                Button {
                                    isBookmarksPopoverPresented = false
                                    Task { await session.applyBookmark(bm) }
                                } label: {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(bm.name)
                                            .font(.system(size: 11, weight: .medium))
                                        if let r = bm.remotePath {
                                            Text("远: \(r)")
                                                .font(.system(size: 9, design: .monospaced))
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }
                                        if let l = bm.localPath {
                                            Text("本: \(l)")
                                                .font(.system(size: 9, design: .monospaced))
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    session.removeBookmark(id: bm.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 10))
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 3)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(12)
        .frame(width: 300)
    }

    private var editsPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("远程文件编辑与自动回传")
                .font(.system(size: 12, weight: .semibold))

            HStack {
                let currentEditor = preferencesStore.data.preferredEditorPath
                    .map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
                    ?? "系统默认应用"
                Text("默认编辑器：\(currentEditor)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
                Button("选择...") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true
                    panel.canChooseDirectories = false
                    panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
                    if panel.runModal() == .OK, let url = panel.url {
                        preferencesStore.setPreferredEditorPath(url.path)
                    }
                }
                .controlSize(.mini)
                if preferencesStore.data.preferredEditorPath != nil {
                    Button("重置") {
                        preferencesStore.setPreferredEditorPath(nil)
                    }
                    .controlSize(.mini)
                }
            }

            Divider()

            if sessionEdits.isEmpty {
                Text("双击右侧远程文件即可下载到临时目录并自动监控保存回传。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            } else {
                ForEach(sessionEdits) { edit in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(edit.fileName)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                            if let err = edit.lastError {
                                Text(err)
                                    .font(.system(size: 9))
                                    .foregroundColor(.red)
                                    .lineLimit(2)
                            } else if edit.isUploading {
                                Text("正在回传...")
                                    .font(.system(size: 9))
                                    .foregroundColor(.accentColor)
                            } else if let uploaded = edit.lastUploadedAt {
                                Text("上次自动回传：\(uploaded.formatted(date: .omitted, time: .standard))")
                                    .font(.system(size: 9))
                                    .foregroundColor(.green)
                            } else {
                                Text("监控中（保存即自动上传）")
                                    .font(.system(size: 9))
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        Button("立即回传") {
                            Task { await editManager.forceUploadNow(id: edit.id) }
                        }
                        .controlSize(.mini)
                        Button {
                            editManager.stopTracking(id: edit.id)
                        } label: {
                            Image(systemName: "xmark.circle")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("停止监控并清理临时文件")
                    }
                    Divider()
                }
            }
        }
        .padding(12)
        .frame(width: 340)
    }

    private var centerTransferStrip: some View {
        VStack(spacing: 10) {
            Spacer()
            Button {
                session.uploadSelected()
            } label: {
                Image(systemName: "arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(session.localSelectedIDs.isEmpty || !session.connectionState.isConnected)
            .help("上传选中项目到远程")

            Button {
                session.downloadSelected()
            } label: {
                Image(systemName: "arrow.left")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(session.remoteSelectedIDs.isEmpty || !session.connectionState.isConnected)
            .help("下载选中项目到本地")
            Spacer()
        }
        .padding(.horizontal, 4)
        .frame(width: 36)
        .background(Color(NSColor.windowBackgroundColor))
        .overlay(alignment: .trailing) { Divider() }
    }

    @ViewBuilder
    private func sheetView(for request: FileTransferSheetRequest) -> some View {
        switch request {
        case let .newFolder(side):
            FileNamePromptSheet(
                title: side == .local ? "新建本地文件夹" : "新建远程文件夹",
                placeholder: "文件夹名称",
                onCancel: { session.activeSheet = nil },
                onConfirm: { name in
                    session.activeSheet = nil
                    Task { await session.createFolder(name: name, side: side) }
                }
            )

        case let .newFile(side):
            FileNamePromptSheet(
                title: side == .local ? "新建本地空文件" : "新建远程空文件",
                placeholder: "文件名",
                onCancel: { session.activeSheet = nil },
                onConfirm: { name in
                    session.activeSheet = nil
                    Task { await session.createEmptyFile(name: name, side: side) }
                }
            )

        case let .rename(side, currentName, fullPath):
            FileNamePromptSheet(
                title: "重命名",
                placeholder: "新名称",
                initialName: currentName,
                onCancel: { session.activeSheet = nil },
                onConfirm: { newName in
                    session.activeSheet = nil
                    Task { await session.renameItem(side: side, fullPath: fullPath, newName: newName) }
                }
            )

        case let .chmod(side, targetPath, targetName, currentMode):
            ChmodSheet(
                targetName: targetName,
                currentMode: currentMode,
                onCancel: { session.activeSheet = nil },
                onConfirm: { mode in
                    session.activeSheet = nil
                    Task { await session.applyPermissions(side: side, targetPath: targetPath, mode: mode) }
                }
            )
        }
    }
}
