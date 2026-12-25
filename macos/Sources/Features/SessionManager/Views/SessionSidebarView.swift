import SwiftUI

struct SessionSidebarView: View {
    @ObservedObject var store: SessionStore
    let coordinator: SessionSidebarCoordinator
    @ObservedObject var treeState: SessionSidebarCoordinator.SidebarTreeState
    @ObservedObject var ghostty: Ghostty.App
    weak var controller: TerminalController?

    var topInset: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            if topInset > 0 {
                Spacer().frame(height: topInset)
            }

            // Header Toolbar
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("SESSIONS")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    sidebarIconButton(
                        symbol: "plus.rectangle.on.rectangle",
                        help: "新建主机 (⌘⇧H)"
                    ) {
                        let parentFolder = selectedFolderID()
                        coordinator.presentNewHost(inFolder: parentFolder, on: controller)
                    }

                    sidebarIconButton(
                        symbol: "folder.badge.plus",
                        help: "新建分组"
                    ) {
                        let parentFolder = selectedFolderID()
                        coordinator.presentNewFolder(inFolder: parentFolder, on: controller)
                    }

                    sidebarIconButton(
                        symbol: "square.and.arrow.down",
                        help: "导入 SecureCRT (.ini / .xml) (⌘⇧I)"
                    ) {
                        coordinator.presentSecureCRTImport(on: controller)
                    }

                    sidebarIconButton(
                        symbol: "arrow.down.right.and.arrow.up.left",
                        help: "折叠全部分组"
                    ) {
                        coordinator.collapseAllFolders()
                    }
                }

                // Live Search Input
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)

                    TextField("搜索主机名 / IP / 分组...", text: $treeState.searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))

                    if !treeState.searchQuery.isEmpty {
                        Button {
                            treeState.searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("清除搜索")
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 0.75)
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)

            Divider()

            // Session Tree or Empty State
            if store.library.root.isEmpty {
                emptyStateView
            } else {
                SessionOutlineView(
                    nodes: store.library.root,
                    structureVersion: store.displayStructureVersion,
                    searchQuery: treeState.searchQuery,
                    connectedHostIDs: treeState.connectedHostIDs,
                    expandedFolderIDs: $treeState.expandedFolderIDs,
                    selectedNodeID: $treeState.selectedNodeID,
                    onConnect: { node, mode in
                        SessionLauncher.connect(
                            node: node,
                            mode: mode,
                            from: controller,
                            ghostty: ghostty,
                            store: store
                        )
                    },
                    onConnectFolder: { folderID in
                        SessionLauncher.connectFolder(
                            folderID: folderID,
                            from: controller,
                            ghostty: ghostty,
                            store: store
                        )
                    },
                    onOpenFileTransfer: { node in
                        FileTransferWorkspaceManager.shared.openWindow(for: node, store: store)
                    },
                    onEditHost: { nodeID in
                        coordinator.presentEditHost(nodeID: nodeID, on: controller)
                    },
                    onNewHost: { folderID in
                        coordinator.presentNewHost(inFolder: folderID, on: controller)
                    },
                    onNewFolder: { folderID in
                        coordinator.presentNewFolder(inFolder: folderID, on: controller)
                    },
                    onRenameFolder: { folderID, currentName in
                        coordinator.presentRenameFolder(
                            folderID: folderID,
                            currentName: currentName,
                            on: controller
                        )
                    },
                    onDuplicateHost: { nodeID in
                        store.duplicateHost(id: nodeID)
                    },
                    onDeleteNode: { nodeID in
                        store.deleteNode(id: nodeID)
                        if treeState.selectedNodeID == nodeID {
                            treeState.selectedNodeID = nil
                        }
                    },
                    onMoveNode: { draggedID, targetFolderID, index in
                        store.moveNode(id: draggedID, toFolder: targetFolderID, at: index)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            // Footer Stats
            HStack {
                let hostCount = store.hostCount
                let connectedCount = treeState.connectedHostIDs.count
                Text("\(hostCount) 主机 · \(connectedCount) 已连接")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                Spacer()

                Text("双击新 Tab 连接")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary.opacity(0.8))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(Color(NSColor.controlBackgroundColor).opacity(0.55))
    }

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "server.rack")
                .font(.system(size: 28))
                .foregroundColor(.secondary.opacity(0.6))
            Text("暂无主机会话")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.secondary)
            Text("点击上方 + 新建主机或分组，\n双击即可在新 Tab 中连接。")
                .font(.system(size: 11))
                .foregroundColor(.secondary.opacity(0.85))
                .multilineTextAlignment(.center)
            Button("新建主机...") {
                coordinator.presentNewHost(inFolder: nil, on: controller)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sidebarIconButton(symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func selectedFolderID() -> UUID? {
        guard let selectedID = treeState.selectedNodeID,
              let node = store.library.node(id: selectedID) else {
            return nil
        }
        if node.isFolder {
            return node.id
        }
        return store.library.parentFolderID(of: selectedID)
    }
}
