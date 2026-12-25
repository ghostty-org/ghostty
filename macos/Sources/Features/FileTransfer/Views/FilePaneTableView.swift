import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum FilePaneSide: String, Sendable, Equatable {
    case local
    case remote
}

struct FilePaneRowItem: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool
    let symlinkTarget: String?
    let isNavigableDirectory: Bool
    let size: UInt64
    let modifiedAt: Date?
    let permissions: RemoteFilePermissions
    let ownerDisplay: String?
    var diffStatus: FileDiffStatus?
}

enum FilePaneContextAction: Equatable {
    case openOrEdit(FilePaneRowItem)
    case editWithApp(FilePaneRowItem, URL?)
    case transfer([FilePaneRowItem])
    case newFolder
    case newFile
    case rename(FilePaneRowItem)
    case chmod(FilePaneRowItem)
    case copyPath(FilePaneRowItem)
    case revealInFinder(FilePaneRowItem)
    case delete([FilePaneRowItem])
    case refresh
}

struct FilePaneTableCallbacks {
    var onSelectionChange: (Set<String>) -> Void
    var onDoubleClick: (FilePaneRowItem) -> Void
    var onSortChange: (FileSortKey) -> Void
    var onDropLocalURLs: ([URL], String?) -> Void
    var onDropRemotePaths: ([String], String?) -> Void
    var onContextAction: (FilePaneContextAction) -> Void
    var onFulfillFilePromise: (String, URL) async throws -> Void
}

struct FilePaneTableView: NSViewRepresentable {
    let side: FilePaneSide
    let rows: [FilePaneRowItem]
    let selectedIDs: Set<String>
    let sortKey: FileSortKey
    let sortAscending: Bool
    let callbacks: FilePaneTableCallbacks

    static let localPathsPasteboardType = NSPasteboard.PasteboardType("com.mitchellh.ghostty.sftp.local-paths")
    static let remotePathsPasteboardType = NSPasteboard.PasteboardType("com.mitchellh.ghostty.sftp.remote-paths")

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .controlBackgroundColor

        let tableView = FilePaneNativeTableView()
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = true
        tableView.rowHeight = 22
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.intercellSpacing = NSSize(width: 6, height: 0)

        let columns: [(id: String, title: String, width: CGFloat, minWidth: CGFloat)] = {
            var list: [(String, String, CGFloat, CGFloat)] = [
                ("name", "名称", 260, 120),
                ("size", "大小", 82, 60),
                ("modifiedAt", "修改时间", 132, 95),
                ("permissions", "权限", 92, 76),
            ]
            if side == .remote {
                list.append(("owner", "所有者", 96, 60))
            }
            return list
        }()

        for colDef in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(colDef.id))
            column.title = colDef.title
            column.width = colDef.width
            column.minWidth = colDef.minWidth
            if colDef.id == "size" {
                column.headerCell.alignment = .right
            }
            if let key = Self.sortKey(for: colDef.id) {
                column.sortDescriptorPrototype = NSSortDescriptor(key: key.rawValue, ascending: true)
            }
            tableView.addTableColumn(column)
        }

        tableView.dataSource = context.coordinator
        tableView.delegate = context.coordinator
        tableView.target = context.coordinator
        tableView.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
        tableView.menuProvider = { [weak coordinator = context.coordinator] row in
            coordinator?.buildContextMenu(clickedRow: row)
        }

        var acceptedTypes: [NSPasteboard.PasteboardType] = [.fileURL, Self.localPathsPasteboardType]
        if side == .local {
            acceptedTypes.append(Self.remotePathsPasteboardType)
        }
        tableView.registerForDraggedTypes(acceptedTypes)
        tableView.setDraggingSourceOperationMask([.copy], forLocal: false)
        tableView.setDraggingSourceOperationMask([.copy], forLocal: true)

        scrollView.documentView = tableView
        context.coordinator.tableView = tableView
        context.coordinator.applySnapshot(self)
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.applySnapshot(self)
    }

    static func sortKey(for columnID: String) -> FileSortKey? {
        switch columnID {
        case "name": return .name
        case "size": return .size
        case "modifiedAt": return .modifiedAt
        case "permissions": return .permissions
        default: return nil
        }
    }

    // MARK: - Subclass for Context Menu

    final class FilePaneNativeTableView: NSTableView {
        var menuProvider: ((Int) -> NSMenu?)?

        override func menu(for event: NSEvent) -> NSMenu? {
            let point = convert(event.locationInWindow, from: nil)
            let row = self.row(at: point)
            if row >= 0 && !selectedRowIndexes.contains(row) {
                selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            return menuProvider?(row)
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSFilePromiseProviderDelegate {
        var parent: FilePaneTableView
        weak var tableView: NSTableView?

        private var items: [FilePaneRowItem] = []
        private var isSyncingSelection = false
        private let promiseQueue: OperationQueue = {
            let q = OperationQueue()
            q.name = "com.mitchellh.ghostty.sftp.filepromise"
            q.maxConcurrentOperationCount = 2
            return q
        }()

        private static let dateFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            return formatter
        }()

        private static let sizeFormatter: ByteCountFormatter = {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
            return formatter
        }()

        init(_ parent: FilePaneTableView) {
            self.parent = parent
        }

        func applySnapshot(_ view: FilePaneTableView) {
            guard let tableView else { return }
            let dataChanged = items != view.rows
            items = view.rows

            // Update sort indicator arrow
            let descriptor = NSSortDescriptor(key: view.sortKey.rawValue, ascending: view.sortAscending)
            if tableView.sortDescriptors != [descriptor] {
                tableView.sortDescriptors = [descriptor]
            }

            if dataChanged {
                isSyncingSelection = true
                tableView.reloadData()
                restoreSelection(view.selectedIDs, on: tableView)
                isSyncingSelection = false
            } else {
                let currentIDs = Set(tableView.selectedRowIndexes.compactMap { row in
                    row >= 0 && row < items.count ? items[row].id : nil
                })
                if currentIDs != view.selectedIDs {
                    isSyncingSelection = true
                    restoreSelection(view.selectedIDs, on: tableView)
                    isSyncingSelection = false
                }
            }
        }

        private func restoreSelection(_ selectedIDs: Set<String>, on tableView: NSTableView) {
            var indexes = IndexSet()
            for (index, item) in items.enumerated() where selectedIDs.contains(item.id) {
                indexes.insert(index)
            }
            if indexes.isEmpty {
                tableView.deselectAll(nil)
            } else {
                tableView.selectRowIndexes(indexes, byExtendingSelection: false)
            }
        }

        // MARK: - NSTableViewDataSource

        func numberOfRows(in tableView: NSTableView) -> Int {
            items.count
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let first = tableView.sortDescriptors.first,
                  let keyStr = first.key,
                  let sortKey = FileSortKey(rawValue: keyStr) else {
                return
            }
            if sortKey != parent.sortKey || first.ascending != parent.sortAscending {
                parent.callbacks.onSortChange(sortKey)
            }
        }

        // MARK: - Drag Source

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard row >= 0 && row < items.count else { return nil }
            let item = items[row]

            switch parent.side {
            case .local:
                let pasteboardItem = NSPasteboardItem()
                let url = URL(fileURLWithPath: item.path)
                pasteboardItem.setString(url.absoluteString, forType: .fileURL)
                pasteboardItem.setString(item.path, forType: FilePaneTableView.localPathsPasteboardType)
                return pasteboardItem

            case .remote:
                let utType: UTType = item.isDirectory ? .folder : .data
                let provider = NSFilePromiseProvider(fileType: utType.identifier, delegate: self)
                provider.userInfo = [
                    "remotePath": item.path,
                    "name": item.name,
                ]
                return provider
            }
        }

        func tableView(
            _ tableView: NSTableView,
            draggingSession session: NSDraggingSession,
            willBeginAt screenPoint: NSPoint,
            forRowIndexes rowIndexes: IndexSet
        ) {
            let paths = rowIndexes.compactMap { row -> String? in
                guard row >= 0 && row < items.count else { return nil }
                return items[row].path
            }
            guard !paths.isEmpty else { return }

            let encoded = try? JSONEncoder().encode(paths)
            if let encoded {
                let type = parent.side == .local
                    ? FilePaneTableView.localPathsPasteboardType
                    : FilePaneTableView.remotePathsPasteboardType
                session.draggingPasteboard.setData(encoded, forType: type)
            }
        }

        // MARK: - NSFilePromiseProviderDelegate (Drag Remote -> Finder)

        nonisolated func filePromiseProvider(
            _ filePromiseProvider: NSFilePromiseProvider,
            fileNameForType fileType: String
        ) -> String {
            let info = filePromiseProvider.userInfo as? [String: String]
            return info?["name"] ?? "download"
        }

        nonisolated func filePromiseProvider(
            _ filePromiseProvider: NSFilePromiseProvider,
            writePromiseTo url: URL,
            completionHandler: @escaping (Error?) -> Void
        ) {
            guard let info = filePromiseProvider.userInfo as? [String: String],
                  let remotePath = info["remotePath"] else {
                completionHandler(FileTransferError.protocolError("Missing remote path for promised file."))
                return
            }

            Task { @MainActor [weak self] in
                guard let self else {
                    completionHandler(FileTransferError.cancelled)
                    return
                }
                do {
                    try await self.parent.callbacks.onFulfillFilePromise(remotePath, url)
                    completionHandler(nil)
                } catch {
                    completionHandler(error)
                }
            }
        }

        nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
            MainActor.assumeIsolated {
                self.promiseQueue
            }
        }

        // MARK: - Drop Target

        func tableView(
            _ tableView: NSTableView,
            validateDrop info: NSDraggingInfo,
            proposedRow row: Int,
            proposedDropOperation dropOperation: NSTableView.DropOperation
        ) -> NSDragOperation {
            let pb = info.draggingPasteboard
            let hasLocal = pb.types?.contains(FilePaneTableView.localPathsPasteboardType) == true
                || pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            let hasRemote = pb.types?.contains(FilePaneTableView.remotePathsPasteboardType) == true

            switch parent.side {
            case .remote:
                guard hasLocal && !hasRemote else { return [] }
            case .local:
                guard hasRemote || hasLocal else { return [] }
            }

            if row >= 0 && row < items.count && items[row].isNavigableDirectory {
                tableView.setDropRow(row, dropOperation: .on)
            } else {
                tableView.setDropRow(-1, dropOperation: .on)
            }
            return .copy
        }

        func tableView(
            _ tableView: NSTableView,
            acceptDrop info: NSDraggingInfo,
            row: Int,
            dropOperation: NSTableView.DropOperation
        ) -> Bool {
            let targetDirPath: String? = (row >= 0 && row < items.count && items[row].isNavigableDirectory)
                ? items[row].path
                : nil

            let pb = info.draggingPasteboard

            if parent.side == .local,
               let remoteData = pb.data(forType: FilePaneTableView.remotePathsPasteboardType),
               let remotePaths = try? JSONDecoder().decode([String].self, from: remoteData),
               !remotePaths.isEmpty {
                parent.callbacks.onDropRemotePaths(remotePaths, targetDirPath)
                return true
            }

            var urls: [URL] = []
            if let localData = pb.data(forType: FilePaneTableView.localPathsPasteboardType),
               let localPaths = try? JSONDecoder().decode([String].self, from: localData) {
                urls.append(contentsOf: localPaths.map { URL(fileURLWithPath: $0) })
            }
            if urls.isEmpty,
               let droppedURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
                urls.append(contentsOf: droppedURLs)
            }

            guard !urls.isEmpty else { return false }
            parent.callbacks.onDropLocalURLs(urls, targetDirPath)
            return true
        }

        // MARK: - NSTableViewDelegate

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let tableView else { return }
            let selected = Set(tableView.selectedRowIndexes.compactMap { row -> String? in
                guard row >= 0 && row < items.count else { return nil }
                return items[row].id
            })
            parent.callbacks.onSelectionChange(selected)
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let colID = tableColumn?.identifier.rawValue,
                  row >= 0 && row < items.count else {
                return nil
            }
            let item = items[row]

            switch colID {
            case "name":
                let identifier = NSUserInterfaceItemIdentifier("FileNameCell")
                let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? FileNameCellView)
                    ?? FileNameCellView(identifier: identifier)
                cell.configure(with: item)
                return cell

            case "size":
                let text = item.isDirectory ? "—" : Self.sizeFormatter.string(fromByteCount: Int64(bitPattern: min(item.size, UInt64(Int64.max))))
                return makeTextCell(tableView, id: "FileSizeCell", text: text, alignment: .right, monospaced: true, color: .secondaryLabelColor)

            case "modifiedAt":
                let text = item.modifiedAt.map { Self.dateFormatter.string(from: $0) } ?? "—"
                return makeTextCell(tableView, id: "FileDateCell", text: text, alignment: .left, monospaced: true, color: .secondaryLabelColor)

            case "permissions":
                return makeTextCell(tableView, id: "FilePermCell", text: item.permissions.symbolicString, alignment: .left, monospaced: true, color: .secondaryLabelColor)

            case "owner":
                return makeTextCell(tableView, id: "FileOwnerCell", text: item.ownerDisplay ?? "—", alignment: .left, monospaced: false, color: .secondaryLabelColor)

            default:
                return nil
            }
        }

        private func makeTextCell(
            _ tableView: NSTableView,
            id: String,
            text: String,
            alignment: NSTextAlignment,
            monospaced: Bool,
            color: NSColor
        ) -> NSTableCellView {
            let identifier = NSUserInterfaceItemIdentifier(id)
            let cell: NSTableCellView
            if let existing = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
                cell = existing
            } else {
                cell = NSTableCellView()
                cell.identifier = identifier
                let field = NSTextField(labelWithString: "")
                field.lineBreakMode = .byTruncatingTail
                field.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(field)
                NSLayoutConstraint.activate([
                    field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                    field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
                cell.textField = field
            }
            cell.textField?.stringValue = text
            cell.textField?.alignment = alignment
            cell.textField?.textColor = color
            cell.textField?.font = monospaced
                ? .monospacedSystemFont(ofSize: 11, weight: .regular)
                : .systemFont(ofSize: 11)
            return cell
        }

        // MARK: - Double Click & Context Menu

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let tableView else { return }
            let row = tableView.clickedRow
            guard row >= 0 && row < items.count else { return }
            parent.callbacks.onDoubleClick(items[row])
        }

        func buildContextMenu(clickedRow: Int) -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false

            let selectedItems: [FilePaneRowItem] = {
                guard let tableView else { return [] }
                return tableView.selectedRowIndexes.compactMap { row in
                    row >= 0 && row < items.count ? items[row] : nil
                }
            }()

            if clickedRow >= 0 && clickedRow < items.count && !selectedItems.isEmpty {
                let primary = selectedItems.first ?? items[clickedRow]

                if selectedItems.count == 1 {
                    let openTitle = primary.isNavigableDirectory ? "打开目录" : (parent.side == .remote ? "编辑" : "打开")
                    let openSymbol = primary.isNavigableDirectory ? "folder" : (parent.side == .remote ? "pencil.and.outline" : "arrow.up.forward.app")
                    menu.addItem(makeMenuItem(openTitle, symbol: openSymbol) { [weak self] in
                        self?.parent.callbacks.onContextAction(.openOrEdit(primary))
                    })

                    if parent.side == .remote && !primary.isNavigableDirectory {
                        let openWithMenu = NSMenu()
                        let dummyURL = FileManager.default.temporaryDirectory
                            .appendingPathComponent(primary.name.isEmpty ? "file.txt" : primary.name)
                        let candidates = RemoteFileEditManager.candidateEditors(for: dummyURL).prefix(6)
                        for appURL in candidates {
                            let appName = appURL.deletingPathExtension().lastPathComponent
                            let item = makeMenuItem(appName, symbol: "app") { [weak self] in
                                self?.parent.callbacks.onContextAction(.editWithApp(primary, appURL))
                            }
                            item.image = NSWorkspace.shared.icon(forFile: appURL.path)
                            item.image?.size = NSSize(width: 14, height: 14)
                            openWithMenu.addItem(item)
                        }
                        if !candidates.isEmpty {
                            openWithMenu.addItem(.separator())
                        }
                        openWithMenu.addItem(makeMenuItem("选择其他应用...", symbol: "ellipsis.circle") { [weak self] in
                            self?.parent.callbacks.onContextAction(.editWithApp(primary, nil))
                        })
                        let openWithItem = NSMenuItem(title: "打开方式", action: nil, keyEquivalent: "")
                        openWithItem.submenu = openWithMenu
                        openWithItem.image = NSImage(systemSymbolName: "arrow.up.forward.app", accessibilityDescription: "打开方式")
                        menu.addItem(openWithItem)
                    }
                }

                let transferTitle = parent.side == .local ? "上传到远程" : "下载到本地"
                let transferSymbol = parent.side == .local ? "arrow.right.circle" : "arrow.left.circle"
                menu.addItem(makeMenuItem(transferTitle, symbol: transferSymbol) { [weak self] in
                    self?.parent.callbacks.onContextAction(.transfer(selectedItems))
                })

                menu.addItem(.separator())

                if selectedItems.count == 1 {
                    menu.addItem(makeMenuItem("重命名...", symbol: "pencil") { [weak self] in
                        self?.parent.callbacks.onContextAction(.rename(primary))
                    })
                    menu.addItem(makeMenuItem("修改权限 (chmod)...", symbol: "lock.shield") { [weak self] in
                        self?.parent.callbacks.onContextAction(.chmod(primary))
                    })
                    menu.addItem(makeMenuItem("复制路径", symbol: "doc.on.doc") { [weak self] in
                        self?.parent.callbacks.onContextAction(.copyPath(primary))
                    })
                    if parent.side == .local {
                        menu.addItem(makeMenuItem("在 Finder 中显示", symbol: "magnifyingglass") { [weak self] in
                            self?.parent.callbacks.onContextAction(.revealInFinder(primary))
                        })
                    }
                    menu.addItem(.separator())
                }

                menu.addItem(makeMenuItem(parent.side == .local ? "移到废纸篓" : "删除", symbol: "trash") { [weak self] in
                    self?.parent.callbacks.onContextAction(.delete(selectedItems))
                })

                menu.addItem(.separator())
            }

            menu.addItem(makeMenuItem("新建文件夹...", symbol: "folder.badge.plus") { [weak self] in
                self?.parent.callbacks.onContextAction(.newFolder)
            })
            menu.addItem(makeMenuItem("新建空文件...", symbol: "doc.badge.plus") { [weak self] in
                self?.parent.callbacks.onContextAction(.newFile)
            })
            menu.addItem(makeMenuItem("刷新", symbol: "arrow.clockwise") { [weak self] in
                self?.parent.callbacks.onContextAction(.refresh)
            })

            return menu
        }

        private func makeMenuItem(_ title: String, symbol: String, action: @escaping () -> Void) -> NSMenuItem {
            let item = FilePaneClosureMenuItem(title: title, action: action)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            return item
        }
    }
}

private final class FilePaneClosureMenuItem: NSMenuItem {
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

private final class FileNameCellView: NSTableCellView {
    private static let folderIcon = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "Folder")
    private static let symlinkFolderIcon = NSImage(systemSymbolName: "folder.badge.gearshape", accessibilityDescription: "Folder")
    private static let symlinkIcon = NSImage(systemSymbolName: "link", accessibilityDescription: "Symlink")
    private static let genericDocIcon = NSImage(systemSymbolName: "doc", accessibilityDescription: "File")
    private static var extensionIconCache: [String: NSImage] = [:]
    private static let maxCachedIcons = 256

    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let diffBadge = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleField.font = .systemFont(ofSize: 12)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        diffBadge.font = .systemFont(ofSize: 9, weight: .semibold)
        diffBadge.alignment = .center
        diffBadge.wantsLayer = true
        diffBadge.layer?.cornerRadius = 3
        diffBadge.isHidden = true
        diffBadge.translatesAutoresizingMaskIntoConstraints = false
        diffBadge.setContentHuggingPriority(.required, for: .horizontal)
        diffBadge.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(iconView)
        addSubview(titleField)
        addSubview(diffBadge)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),
            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: diffBadge.leadingAnchor, constant: -4),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            diffBadge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            diffBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        self.imageView = iconView
        self.textField = titleField
    }

    func configure(with item: FilePaneRowItem) {
        if item.isSymlink {
            titleField.stringValue = "\(item.name) ↗"
            toolTip = item.symlinkTarget.map { "\(item.name) -> \($0)" } ?? item.path
        } else {
            titleField.stringValue = item.name
            toolTip = item.path
        }

        if let status = item.diffStatus, status.isDifferent {
            diffBadge.isHidden = false
            diffBadge.stringValue = " \(status.badgeText) "
            let tint: NSColor
            switch status {
            case .onlyLocal, .localNewer: tint = .systemBlue
            case .onlyRemote, .remoteNewer: tint = .systemGreen
            case .sizeDiffers: tint = .systemOrange
            case .same: tint = .secondaryLabelColor
            }
            diffBadge.textColor = tint
            diffBadge.layer?.backgroundColor = tint.withAlphaComponent(0.14).cgColor
        } else {
            diffBadge.isHidden = true
            diffBadge.stringValue = ""
        }

        if item.isNavigableDirectory {
            iconView.image = item.isSymlink ? Self.symlinkFolderIcon : Self.folderIcon
            iconView.contentTintColor = .systemBlue
            titleField.font = .systemFont(ofSize: 12, weight: .medium)
        } else if item.isSymlink {
            iconView.image = Self.symlinkIcon
            iconView.contentTintColor = .systemTeal
            titleField.font = .systemFont(ofSize: 12, weight: .regular)
        } else {
            let ext = (item.name as NSString).pathExtension.lowercased()
            if !ext.isEmpty, let cached = Self.extensionIconCache[ext] {
                iconView.image = cached
                iconView.contentTintColor = nil
            } else if !ext.isEmpty, let utType = UTType(filenameExtension: ext) {
                let icon = NSWorkspace.shared.icon(for: utType)
                if Self.extensionIconCache.count < Self.maxCachedIcons {
                    Self.extensionIconCache[ext] = icon
                }
                iconView.image = icon
                iconView.contentTintColor = nil
            } else {
                iconView.image = Self.genericDocIcon
                iconView.contentTintColor = .secondaryLabelColor
            }
            titleField.font = .systemFont(ofSize: 12, weight: .regular)
        }
    }
}
