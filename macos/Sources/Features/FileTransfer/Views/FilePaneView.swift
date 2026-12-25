import SwiftUI

struct FilePaneView: View {
    let side: FilePaneSide
    @ObservedObject var session: FileTransferSessionViewModel

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    @State private var isEditingPath = false
    @State private var pathDraft = ""
    @FocusState private var isPathFieldFocused: Bool

    private var title: String {
        side == .local ? "本地" : session.endpoint.displayName
    }

    private var currentPath: String {
        side == .local ? session.localPath : session.remotePath
    }

    private var rows: [FilePaneRowItem] {
        side == .local ? session.localRowItems : session.remoteRowItems
    }

    private var selectedIDs: Set<String> {
        side == .local ? session.localSelectedIDs : session.remoteSelectedIDs
    }

    private var searchQueryBinding: Binding<String> {
        side == .local ? $session.localSearchQuery : $session.remoteSearchQuery
    }

    private var sortKey: FileSortKey {
        side == .local ? session.localSortKey : session.remoteSortKey
    }

    private var sortAscending: Bool {
        side == .local ? session.localSortAscending : session.remoteSortAscending
    }

    private var showHidden: Bool {
        side == .local ? session.showLocalHiddenFiles : session.showRemoteHiddenFiles
    }

    private var errorMessage: String? {
        side == .local ? session.localErrorMessage : session.remoteErrorMessage
    }

    private var canGoBack: Bool {
        side == .local ? session.canLocalGoBack : session.canRemoteGoBack
    }

    private var canGoForward: Bool {
        side == .local ? session.canLocalGoForward : session.canRemoteGoForward
    }

    var body: some View {
        VStack(spacing: 0) {
            paneHeader
            Divider()
            pathBar
            Divider()

            if let errorMessage {
                errorBanner(errorMessage)
            }

            ZStack {
                FilePaneTableView(
                    side: side,
                    rows: rows,
                    selectedIDs: selectedIDs,
                    sortKey: sortKey,
                    sortAscending: sortAscending,
                    callbacks: makeCallbacks()
                )

                if side == .remote && (session.connectionState == .connecting || session.isLoadingRemote) {
                    ProgressView(session.connectionState == .connecting ? "正在连接..." : "正在加载...")
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .shadow(radius: 2)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            paneFooter
        }
        .background(Color(NSColor.controlBackgroundColor))
    }

    private var paneHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: side == .local ? "internaldrive" : "server.rack")
                .font(.system(size: 11))
                .foregroundColor(side == .local ? .secondary : .accentColor)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)

            if side == .remote {
                protocolBadge
            }

            Spacer(minLength: 4)

            toolbarIcon("chevron.left", help: "后退", disabled: !canGoBack) {
                if side == .local { session.goLocalBack() } else { Task { await session.goRemoteBack() } }
            }
            toolbarIcon("chevron.right", help: "前进", disabled: !canGoForward) {
                if side == .local { session.goLocalForward() } else { Task { await session.goRemoteForward() } }
            }
            toolbarIcon("arrow.up", help: "上级目录") {
                if side == .local { session.goLocalUp() } else { Task { await session.goRemoteUp() } }
            }
            toolbarIcon("house", help: "主目录") {
                if side == .local { session.goLocalHome() } else { Task { await session.goRemoteHome() } }
            }
            toolbarIcon("arrow.clockwise", help: "刷新") {
                if side == .local { session.refreshLocal() } else { Task { await session.refreshRemote() } }
            }

            Divider().frame(height: 12)

            toolbarIcon(
                showHidden ? "eye" : "eye.slash",
                help: showHidden ? "隐藏点文件" : "显示隐藏文件",
                tint: showHidden ? .accentColor : .secondary
            ) {
                if side == .local {
                    session.showLocalHiddenFiles.toggle()
                } else {
                    session.showRemoteHiddenFiles.toggle()
                }
            }
            toolbarIcon("folder.badge.plus", help: "新建文件夹") {
                session.activeSheet = .newFolder(side: side)
            }
            toolbarIcon(
                side == .local ? "arrow.up.circle" : "arrow.down.circle",
                help: side == .local ? "上传选中项目" : "下载选中项目",
                disabled: selectedIDs.isEmpty || !session.connectionState.isConnected
            ) {
                if side == .local { session.uploadSelected() } else { session.downloadSelected() }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(Color(NSColor.windowBackgroundColor))
    }

    @ViewBuilder
    private var protocolBadge: some View {
        switch session.connectionState {
        case let .connected(proto):
            Text(proto.rawValue.uppercased())
                .font(.system(size: 9, weight: .bold))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(proto == .sftp ? Color.green.opacity(0.18) : Color.orange.opacity(0.18))
                .foregroundColor(proto == .sftp ? .green : .orange)
                .clipShape(Capsule())
        case .connecting:
            Text("连接中")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.secondary)
        case .failed:
            Text("断开")
                .font(.system(size: 9, weight: .bold))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.red.opacity(0.16))
                .foregroundColor(.red)
                .clipShape(Capsule())
        case .disconnected:
            Text("未连接")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.secondary)
        }
    }

    private var pathBar: some View {
        HStack(spacing: 6) {
            if isEditingPath {
                TextField("输入路径并回车...", text: $pathDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                    .focused($isPathFieldFocused)
                    .onSubmit {
                        isEditingPath = false
                        navigateTo(pathDraft)
                    }
                    .onExitCommand {
                        isEditingPath = false
                    }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        let crumbs = RemotePath.breadcrumbs(for: currentPath)
                        ForEach(Array(crumbs.enumerated()), id: \.offset) { index, crumb in
                            if index > 0 && crumb.name != "/" {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 8))
                                    .foregroundColor(.secondary.opacity(0.7))
                            }
                            Button(crumb.name) {
                                navigateTo(crumb.path)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(index == crumbs.count - 1 ? .primary : .secondary)
                            .padding(.horizontal, 3)
                            .padding(.vertical, 1)
                            .contentShape(Rectangle())
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    pathDraft = currentPath
                    isEditingPath = true
                    isPathFieldFocused = true
                }
            }

            Spacer(minLength: 4)

            if !isEditingPath {
                Button {
                    pathDraft = currentPath
                    isEditingPath = true
                    isPathFieldFocused = true
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("编辑路径")
            }

            Divider().frame(height: 12)

            HStack(spacing: 3) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                TextField("过滤...", text: searchQueryBinding)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .frame(width: 90)
                if !searchQueryBinding.wrappedValue.isEmpty {
                    Button {
                        searchQueryBinding.wrappedValue = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(Color(NSColor.controlBackgroundColor))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.system(size: 11))
            Text(message)
                .font(.system(size: 11))
                .lineLimit(2)
            Spacer()
            if side == .remote && !session.connectionState.isConnected {
                Button("重新连接") {
                    Task { await session.reconnect() }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            } else {
                Button("关闭") {
                    if side == .local {
                        session.localErrorMessage = nil
                    } else {
                        session.remoteErrorMessage = nil
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.orange.opacity(0.14))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var paneFooter: some View {
        let selectedItems = rows.filter { selectedIDs.contains($0.id) }
        let totalSelectedBytes = selectedItems.reduce(UInt64(0)) { $0 + ($1.isDirectory ? 0 : $1.size) }
        return HStack {
            Text("\(rows.count) 项")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            if !selectedItems.isEmpty {
                let sizeText = Self.byteFormatter.string(fromByteCount: Int64(bitPattern: min(totalSelectedBytes, UInt64(Int64.max))))
                Text("· 已选 \(selectedItems.count) 项（\(sizeText)）")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .frame(height: 20)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private func toolbarIcon(
        _ symbol: String,
        help: String,
        disabled: Bool = false,
        tint: Color = .secondary,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundColor(disabled ? .secondary.opacity(0.35) : tint)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    private func navigateTo(_ path: String) {
        if side == .local {
            session.navigateLocal(to: path)
        } else {
            Task { await session.navigateRemote(to: path) }
        }
    }

    private func makeCallbacks() -> FilePaneTableCallbacks {
        FilePaneTableCallbacks(
            onSelectionChange: { ids in
                if side == .local {
                    session.localSelectedIDs = ids
                } else {
                    session.remoteSelectedIDs = ids
                }
            },
            onDoubleClick: { item in
                session.handleDoubleClick(item: item, side: side)
            },
            onSortChange: { key in
                if side == .local {
                    session.updateLocalSort(key)
                } else {
                    session.updateRemoteSort(key)
                }
            },
            onDropLocalURLs: { urls, targetDir in
                if side == .remote {
                    session.uploadLocalURLs(urls, toRemoteDir: targetDir ?? session.remotePath)
                } else {
                    let dirURL = URL(fileURLWithPath: targetDir ?? session.localPath, isDirectory: true)
                    session.copyLocalItems(urls, into: dirURL)
                }
            },
            onDropRemotePaths: { paths, targetDir in
                if side == .local {
                    let dirURL = URL(fileURLWithPath: targetDir ?? session.localPath, isDirectory: true)
                    session.downloadRemotePaths(paths, toLocalDir: dirURL)
                }
            },
            onContextAction: handleContextAction,
            onFulfillFilePromise: { remotePath, destinationURL in
                try await session.downloadForFilePromise(remotePath: remotePath, destinationURL: destinationURL)
            }
        )
    }

    private func handleContextAction(_ action: FilePaneContextAction) {
        switch action {
        case let .openOrEdit(item):
            session.handleDoubleClick(item: item, side: side)

        case let .editWithApp(item, appURL):
            guard side == .remote,
                  let entry = session.remoteEntries.first(where: { $0.id == item.id }) else {
                return
            }
            if let appURL {
                session.openRemoteFileForEdit(entry, editorAppURL: appURL)
            } else {
                let panel = NSOpenPanel()
                panel.canChooseFiles = true
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
                panel.prompt = "选择编辑器"
                if panel.runModal() == .OK, let chosenURL = panel.url {
                    session.openRemoteFileForEdit(entry, editorAppURL: chosenURL)
                }
            }

        case let .transfer(items):
            if side == .local {
                session.uploadLocalURLs(items.map { URL(fileURLWithPath: $0.path) })
            } else {
                let ids = Set(items.map(\.id))
                let entries = session.remoteEntries.filter { ids.contains($0.id) }
                session.downloadRemoteEntries(entries)
            }

        case .newFolder:
            session.activeSheet = .newFolder(side: side)

        case .newFile:
            session.activeSheet = .newFile(side: side)

        case let .rename(item):
            session.activeSheet = .rename(side: side, currentName: item.name, fullPath: item.path)

        case let .chmod(item):
            session.activeSheet = .chmod(
                side: side,
                targetPath: item.path,
                targetName: item.name,
                currentMode: item.permissions.modeBits
            )

        case let .copyPath(item):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.path, forType: .string)

        case let .revealInFinder(item):
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])

        case let .delete(items):
            if side == .local {
                session.localSelectedIDs = Set(items.map(\.id))
            } else {
                session.remoteSelectedIDs = Set(items.map(\.id))
            }
            session.pendingDeleteTarget = nil
            session.requestDeleteSelected(side: side)

        case .refresh:
            if side == .local {
                session.refreshLocal()
            } else {
                Task { await session.refreshRemote() }
            }
        }
    }
}
