import SwiftUI
import AppKit

/// Stable reference wrapper so `NSOutlineView` preserves identity across SwiftUI updates.
final class SessionOutlineNode: NSObject {
    var sessionNode: SessionNode
    var children: [SessionOutlineNode]

    var id: UUID { sessionNode.id }
    var isFolder: Bool { sessionNode.isFolder }

    init(sessionNode: SessionNode, children: [SessionOutlineNode] = []) {
        self.sessionNode = sessionNode
        self.children = children
        super.init()
    }
}

/// High-performance AppKit `NSOutlineView` hosting the hierarchical session tree.
/// Supports live search filtering, drag-and-drop reordering/reparenting, double-click connect,
/// and native context menus.
struct SessionOutlineView: NSViewRepresentable {
    let nodes: [SessionNode]
    let structureVersion: UInt64
    let searchQuery: String
    let connectedHostIDs: Set<UUID>
    @Binding var expandedFolderIDs: Set<UUID>
    @Binding var selectedNodeID: UUID?

    let onConnect: (SessionNode, SessionOpenMode) -> Void
    let onConnectFolder: (UUID) -> Void
    let onOpenFileTransfer: (SessionNode) -> Void
    let onEditHost: (UUID) -> Void
    let onNewHost: (UUID?) -> Void
    let onNewFolder: (UUID?) -> Void
    let onRenameFolder: (UUID, String) -> Void
    let onDuplicateHost: (UUID) -> Void
    let onDeleteNode: (UUID) -> Void
    let onMoveNode: (UUID, UUID?, Int?) -> Void

    static let dragPasteboardType = NSPasteboard.PasteboardType("com.mitchellh.ghostty.session-node-id")

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let outlineView = SessionNativeOutlineView()
        outlineView.headerView = nil
        outlineView.backgroundColor = .clear
        outlineView.rowHeight = 24
        outlineView.indentationPerLevel = 14
        outlineView.floatsGroupRows = false
        outlineView.usesAlternatingRowBackgroundColors = false
        outlineView.allowsMultipleSelection = false
        outlineView.allowsEmptySelection = true
        outlineView.style = .sourceList

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SessionColumn"))
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column

        outlineView.dataSource = context.coordinator
        outlineView.delegate = context.coordinator
        outlineView.target = context.coordinator
        outlineView.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
        outlineView.menuProvider = { [weak coordinator = context.coordinator] item in
            coordinator?.buildContextMenu(for: item as? SessionOutlineNode)
        }
        outlineView.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.updateObservedWindow(window)
        }

        outlineView.registerForDraggedTypes([Self.dragPasteboardType])
        outlineView.setDraggingSourceOperationMask(.move, forLocal: true)

        scrollView.documentView = outlineView
        context.coordinator.outlineView = outlineView
        context.coordinator.applySnapshot(from: self)
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.applySnapshot(from: self)
    }

    // MARK: - Native OutlineView Subclass for Contextual Menus

    final class SessionNativeOutlineView: NSOutlineView {
        var menuProvider: ((Any?) -> NSMenu?)?
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let point = convert(event.locationInWindow, from: nil)
            let row = self.row(at: point)
            if row >= 0 {
                selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                return menuProvider?(item(atRow: row))
            } else {
                return menuProvider?(nil)
            }
        }
    }

    // MARK: - Coordinator (DataSource + Delegate + Drag & Drop)

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var parent: SessionOutlineView
        weak var outlineView: NSOutlineView?

        private var rootItems: [SessionOutlineNode] = []
        private var nodeCache: [UUID: SessionOutlineNode] = [:]
        private var isSyncingSelection = false
        private var isSyncingExpansion = false

        private var lastStructureVersion: UInt64?
        private var lastQuery: String?
        private var lastConnectedHostIDs: Set<UUID> = []
        private var lastExpandedFolderIDs: Set<UUID> = []
        private var lastSelectedNodeID: UUID?
        private var needsDeferredApply = false
        private var occlusionObserver: NSObjectProtocol?
        private weak var observedWindow: NSWindow?

        init(_ parent: SessionOutlineView) {
            self.parent = parent
            super.init()
        }

        deinit {
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
            }
        }

        func updateObservedWindow(_ window: NSWindow?) {
            guard observedWindow !== window else { return }
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
                self.occlusionObserver = nil
            }
            observedWindow = window
            guard let window else { return }
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self,
                          self.needsDeferredApply,
                          let window,
                          window.occlusionState.contains(.visible) else {
                        return
                    }
                    self.needsDeferredApply = false
                    self.applySnapshot(from: self.parent)
                }
            }
            if needsDeferredApply && window.occlusionState.contains(.visible) {
                needsDeferredApply = false
                applySnapshot(from: parent)
            }
        }

        func applySnapshot(from view: SessionOutlineView) {
            guard let outlineView else { return }

            // Defer updates for occluded/background tabs until they become visible again.
            if let window = outlineView.window, !window.occlusionState.contains(.visible) {
                needsDeferredApply = true
                return
            }
            needsDeferredApply = false

            let query = view.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            let treeChanged = (lastStructureVersion != view.structureVersion) || (lastQuery != query)
            let connectedChanged = (lastConnectedHostIDs != view.connectedHostIDs)
            let expansionChanged = (lastExpandedFolderIDs != view.expandedFolderIDs)
            let selectionChanged = (lastSelectedNodeID != view.selectedNodeID)

            if !treeChanged && !connectedChanged && !expansionChanged && !selectionChanged {
                return
            }

            if treeChanged {
                let filtered = buildOutlineNodes(from: view.nodes, query: query)
                rootItems = filtered

                isSyncingExpansion = true
                isSyncingSelection = true
                outlineView.reloadData()

                // Restore expansion state top-down so parent folders expand before children.
                func applyExpansion(_ items: [SessionOutlineNode]) {
                    for item in items where item.isFolder {
                        let shouldExpand = !query.isEmpty || view.expandedFolderIDs.contains(item.id)
                        if shouldExpand {
                            outlineView.expandItem(item)
                            applyExpansion(item.children)
                        } else {
                            outlineView.collapseItem(item)
                        }
                    }
                }
                applyExpansion(rootItems)

                applySelection(view.selectedNodeID, on: outlineView)

                isSyncingSelection = false
                isSyncingExpansion = false
            } else {
                // Only targeted incremental updates when structure and query are unchanged.
                if connectedChanged {
                    let deltaIDs = lastConnectedHostIDs.symmetricDifference(view.connectedHostIDs)
                    var rowsToReload = IndexSet()
                    for id in deltaIDs {
                        if let item = nodeCache[id] {
                            let row = outlineView.row(forItem: item)
                            if row >= 0 {
                                rowsToReload.insert(row)
                            }
                        }
                    }
                    if !rowsToReload.isEmpty {
                        outlineView.reloadData(forRowIndexes: rowsToReload, columnIndexes: IndexSet(integer: 0))
                    }
                }

                if expansionChanged && query.isEmpty {
                    isSyncingExpansion = true
                    let removed = lastExpandedFolderIDs.subtracting(view.expandedFolderIDs)
                    let added = view.expandedFolderIDs.subtracting(lastExpandedFolderIDs)
                    for id in removed {
                        if let item = nodeCache[id], item.isFolder {
                            outlineView.collapseItem(item)
                        }
                    }
                    func expandChanged(_ items: [SessionOutlineNode]) {
                        for item in items where item.isFolder {
                            if added.contains(item.id) {
                                outlineView.expandItem(item)
                            }
                            if view.expandedFolderIDs.contains(item.id) {
                                expandChanged(item.children)
                            }
                        }
                    }
                    expandChanged(rootItems)
                    isSyncingExpansion = false
                }

                if selectionChanged {
                    isSyncingSelection = true
                    applySelection(view.selectedNodeID, on: outlineView)
                    isSyncingSelection = false
                }
            }

            lastStructureVersion = view.structureVersion
            lastQuery = query
            lastConnectedHostIDs = view.connectedHostIDs
            lastExpandedFolderIDs = view.expandedFolderIDs
            lastSelectedNodeID = view.selectedNodeID
        }

        private func applySelection(_ selectedID: UUID?, on outlineView: NSOutlineView) {
            if let selectedID,
               let item = nodeCache[selectedID] {
                let row = outlineView.row(forItem: item)
                if row >= 0 {
                    outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    return
                }
            }
            outlineView.deselectAll(nil)
        }

        private func buildOutlineNodes(from source: [SessionNode], query: String) -> [SessionOutlineNode] {
            var newCache: [UUID: SessionOutlineNode] = [:]

            func convert(_ nodes: [SessionNode], forceIncludeAll: Bool = false) -> [SessionOutlineNode] {
                var result: [SessionOutlineNode] = []
                for node in nodes {
                    switch node.kind {
                    case let .folder(children):
                        let folderMatches = forceIncludeAll || (!query.isEmpty && node.name.lowercased().contains(query))
                        let childItems = convert(children, forceIncludeAll: folderMatches)
                        let include = forceIncludeAll || query.isEmpty || folderMatches || !childItems.isEmpty
                        if include {
                            let wrapper = reuseOrCreate(for: node, children: childItems)
                            newCache[node.id] = wrapper
                            result.append(wrapper)
                        }

                    case let .host(host):
                        if forceIncludeAll || query.isEmpty || matches(node: node, host: host, query: query) {
                            let wrapper = reuseOrCreate(for: node, children: [])
                            newCache[node.id] = wrapper
                            result.append(wrapper)
                        }
                    }
                }
                return result
            }

            let items = convert(source)
            nodeCache = newCache
            return items
        }

        private func reuseOrCreate(for node: SessionNode, children: [SessionOutlineNode]) -> SessionOutlineNode {
            if let existing = nodeCache[node.id] {
                existing.sessionNode = node
                existing.children = children
                return existing
            }
            return SessionOutlineNode(sessionNode: node, children: children)
        }

        private func matches(node: SessionNode, host: HostConfig, query: String) -> Bool {
            if node.name.lowercased().contains(query) { return true }
            if host.hostname.lowercased().contains(query) { return true }
            if let user = host.username, user.lowercased().contains(query) { return true }
            if let notes = host.notes, notes.lowercased().contains(query) { return true }
            return false
        }

        // MARK: - NSOutlineViewDataSource

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            guard let node = item as? SessionOutlineNode else {
                return rootItems.count
            }
            return node.children.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            guard let node = item as? SessionOutlineNode else {
                return rootItems[index]
            }
            return node.children[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            (item as? SessionOutlineNode)?.isFolder ?? false
        }

        // MARK: - Drag & Drop

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
            guard let node = item as? SessionOutlineNode else { return nil }
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(node.id.uuidString, forType: SessionOutlineView.dragPasteboardType)
            return pasteboardItem
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            validateDrop info: any NSDraggingInfo,
            proposedItem item: Any?,
            proposedChildIndex index: Int
        ) -> NSDragOperation {
            guard parent.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return []
            }
            guard let raw = info.draggingPasteboard.string(forType: SessionOutlineView.dragPasteboardType),
                  let draggedID = UUID(uuidString: raw) else {
                return []
            }
            // Reject dropping a host as a container.
            if let target = item as? SessionOutlineNode, !target.isFolder {
                return []
            }
            // Reject dropping a folder into itself.
            if let target = item as? SessionOutlineNode, target.id == draggedID {
                return []
            }
            return .move
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            acceptDrop info: any NSDraggingInfo,
            item: Any?,
            childIndex index: Int
        ) -> Bool {
            guard let raw = info.draggingPasteboard.string(forType: SessionOutlineView.dragPasteboardType),
                  let draggedID = UUID(uuidString: raw) else {
                return false
            }
            let targetFolderID = (item as? SessionOutlineNode)?.id
            let targetIndex = index == NSOutlineViewDropOnItemIndex ? nil : index
            parent.onMoveNode(draggedID, targetFolderID, targetIndex)
            return true
        }

        // MARK: - NSOutlineViewDelegate

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? SessionOutlineNode else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("SessionCell")
            let cell: SessionTableCellView
            if let reused = outlineView.makeView(withIdentifier: identifier, owner: self) as? SessionTableCellView {
                cell = reused
            } else {
                cell = SessionTableCellView()
                cell.identifier = identifier
            }

            let isConnected = parent.connectedHostIDs.contains(node.id)
            cell.configure(with: node.sessionNode, isConnected: isConnected)
            return cell
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let outlineView else { return }
            let row = outlineView.selectedRow
            let selected = (row >= 0 ? outlineView.item(atRow: row) as? SessionOutlineNode : nil)?.id
            if parent.selectedNodeID != selected {
                parent.selectedNodeID = selected
            }
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            guard !isSyncingExpansion,
                  parent.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let item = notification.userInfo?["NSObject"] as? SessionOutlineNode else {
                return
            }
            parent.expandedFolderIDs.insert(item.id)
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            guard !isSyncingExpansion,
                  parent.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let item = notification.userInfo?["NSObject"] as? SessionOutlineNode else {
                return
            }
            parent.expandedFolderIDs.remove(item.id)
        }

        // MARK: - Double Click

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let outlineView else { return }
            let row = outlineView.clickedRow
            guard row >= 0, let item = outlineView.item(atRow: row) as? SessionOutlineNode else {
                return
            }
            if item.isFolder {
                if outlineView.isItemExpanded(item) {
                    outlineView.collapseItem(item)
                } else {
                    outlineView.expandItem(item)
                }
            } else {
                parent.onConnect(item.sessionNode, .newTab)
            }
        }

        // MARK: - Context Menu

        func buildContextMenu(for item: SessionOutlineNode?) -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false

            guard let item else {
                menu.addItem(makeItem("新建主机...", symbol: "desktopcomputer") { [weak self] in
                    self?.parent.onNewHost(nil)
                })
                menu.addItem(makeItem("新建分组...", symbol: "folder.badge.plus") { [weak self] in
                    self?.parent.onNewFolder(nil)
                })
                return menu
            }

            if item.isFolder {
                let folderID = item.id
                let folderName = item.sessionNode.name
                menu.addItem(makeItem("在多个 Tab 中连接全部主机", symbol: "bolt.fill") { [weak self] in
                    self?.parent.onConnectFolder(folderID)
                })
                menu.addItem(.separator())
                menu.addItem(makeItem("在此分组新建主机...", symbol: "plus.rectangle.on.rectangle") { [weak self] in
                    self?.parent.onNewHost(folderID)
                })
                menu.addItem(makeItem("新建子分组...", symbol: "folder.badge.plus") { [weak self] in
                    self?.parent.onNewFolder(folderID)
                })
                menu.addItem(.separator())
                menu.addItem(makeItem("重命名...", symbol: "pencil") { [weak self] in
                    self?.parent.onRenameFolder(folderID, folderName)
                })
                menu.addItem(makeItem("删除分组", symbol: "trash") { [weak self] in
                    self?.parent.onDeleteNode(folderID)
                })
            } else if case let .host(host) = item.sessionNode.kind {
                let node = item.sessionNode
                let hostID = node.id
                menu.addItem(makeItem("新 Tab 连接", symbol: "plus.square.on.square") { [weak self] in
                    self?.parent.onConnect(node, .newTab)
                })
                menu.addItem(makeItem("向右分屏连接", symbol: "rectangle.split.2x1") { [weak self] in
                    self?.parent.onConnect(node, .splitRight)
                })
                menu.addItem(makeItem("向下分屏连接", symbol: "rectangle.split.1x2") { [weak self] in
                    self?.parent.onConnect(node, .splitDown)
                })
                menu.addItem(makeItem("新窗口连接", symbol: "macwindow.badge.plus") { [weak self] in
                    self?.parent.onConnect(node, .newWindow)
                })
                if host.protocolType == .ssh2 || host.protocolType == .ssh1 {
                    menu.addItem(makeItem("打开文件传输 (SFTP)", symbol: "arrow.up.arrow.down.square") { [weak self] in
                        self?.parent.onOpenFileTransfer(node)
                    })
                }
                menu.addItem(.separator())
                menu.addItem(makeItem("编辑主机属性...", symbol: "slider.horizontal.3") { [weak self] in
                    self?.parent.onEditHost(hostID)
                })
                menu.addItem(makeItem("复制副本", symbol: "doc.on.doc") { [weak self] in
                    self?.parent.onDuplicateHost(hostID)
                })
                if host.protocolType == .localShell {
                    let dir = host.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let copyDirItem = makeItem("复制目录路径", symbol: "folder") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(dir, forType: .string)
                    }
                    copyDirItem.isEnabled = !dir.isEmpty
                    menu.addItem(copyDirItem)
                } else {
                    let copyIPItem = makeItem("复制主机 IP", symbol: "link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(host.hostname, forType: .string)
                    }
                    copyIPItem.isEnabled = !host.hostname.isEmpty
                    menu.addItem(copyIPItem)
                }
                menu.addItem(.separator())
                menu.addItem(makeItem("删除", symbol: "trash") { [weak self] in
                    self?.parent.onDeleteNode(hostID)
                })
            }

            return menu
        }

        private func makeItem(_ title: String, symbol: String, action: @escaping () -> Void) -> NSMenuItem {
            let item = ClosureMenuItem(title: title, action: action)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            return item
        }
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, action: @escaping () -> Void) {
        self.handler = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func invoke() {
        handler()
    }
}

// MARK: - Cell View

private final class SessionTableCellView: NSTableCellView {
    private static let folderIcon = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "Folder")
    private static let localShellIcon = NSImage(systemSymbolName: "apple.terminal", accessibilityDescription: "Local Shell")
        ?? NSImage(systemSymbolName: "terminal", accessibilityDescription: "Local Shell")
    private static let hostIcon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: "Host")

    private let statusDot = NSView()
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let badgeField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3
        statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleField.lineBreakMode = .byTruncatingTail
        titleField.font = .systemFont(ofSize: 12)
        titleField.textColor = .labelColor
        titleField.translatesAutoresizingMaskIntoConstraints = false

        badgeField.font = .systemFont(ofSize: 10, weight: .medium)
        badgeField.textColor = .secondaryLabelColor
        badgeField.alignment = .center
        badgeField.wantsLayer = true
        badgeField.layer?.cornerRadius = 3
        badgeField.layer?.borderWidth = 0.5
        badgeField.layer?.borderColor = NSColor.separatorColor.cgColor
        badgeField.translatesAutoresizingMaskIntoConstraints = false
        badgeField.setContentHuggingPriority(.required, for: .horizontal)
        badgeField.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView(views: [statusDot, iconView, titleField, badgeField])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 6),
            statusDot.heightAnchor.constraint(equalToConstant: 6),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),
            badgeField.widthAnchor.constraint(greaterThanOrEqualToConstant: 18),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        self.textField = titleField
        self.imageView = iconView
    }

    func configure(with node: SessionNode, isConnected: Bool) {
        titleField.stringValue = node.name

        switch node.kind {
        case let .folder(children):
            statusDot.isHidden = true
            iconView.image = Self.folderIcon
            iconView.contentTintColor = .systemBlue
            titleField.font = .systemFont(ofSize: 12, weight: .medium)
            badgeField.isHidden = children.isEmpty
            badgeField.stringValue = "\(children.count)"
            toolTip = "\(node.name) (\(children.count))"

        case let .host(host):
            statusDot.isHidden = !isConnected
            if host.protocolType == .localShell {
                iconView.image = Self.localShellIcon
            } else {
                iconView.image = Self.hostIcon
            }
            iconView.contentTintColor = host.tabColor.displayColor ?? .systemBlue
            titleField.font = .systemFont(ofSize: 12, weight: .regular)

            let badgeText: String?
            if host.protocolType == .localShell {
                badgeText = "Local"
            } else if host.hasProxy {
                badgeText = "跳"
            } else if host.protocolType == .telnet {
                badgeText = "Tel"
            } else if host.auth.method == .identityFile {
                badgeText = "Key"
            } else {
                badgeText = nil
            }

            if let badgeText {
                badgeField.isHidden = false
                badgeField.stringValue = " \(badgeText) "
            } else {
                badgeField.isHidden = true
                badgeField.stringValue = ""
            }

            let userPrefix = (host.username?.isEmpty == false) ? "\(host.username!)@" : ""
            if host.protocolType == .localShell {
                if let dir = host.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
                    toolTip = "Local Shell · \(dir)"
                } else {
                    toolTip = "Local Shell"
                }
            } else {
                toolTip = "\(userPrefix)\(host.hostname):\(host.port)"
            }
        }
    }
}
