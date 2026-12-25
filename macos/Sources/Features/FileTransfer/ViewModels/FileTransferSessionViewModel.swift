import Foundation
import AppKit
import Combine

enum FileSortKey: String, CaseIterable, Sendable {
    case name
    case size
    case modifiedAt
    case permissions
}

enum FileTransferConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(RemoteProtocol)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

enum FileTransferSheetRequest: Identifiable, Equatable {
    case newFolder(side: FilePaneSide)
    case newFile(side: FilePaneSide)
    case rename(side: FilePaneSide, currentName: String, fullPath: String)
    case chmod(side: FilePaneSide, targetPath: String, targetName: String, currentMode: UInt32)

    var id: String {
        switch self {
        case let .newFolder(side): return "newFolder-\(side.rawValue)"
        case let .newFile(side): return "newFile-\(side.rawValue)"
        case let .rename(side, _, path): return "rename-\(side.rawValue)-\(path)"
        case let .chmod(side, path, _, _): return "chmod-\(side.rawValue)-\(path)"
        }
    }
}

enum FileTransferDeleteTarget: Identifiable, Equatable {
    case local(entries: [LocalFileEntry])
    case remote(entries: [RemoteFileEntry])

    var id: String {
        switch self {
        case let .local(entries): return "local-\(entries.map(\.id).joined(separator: "|"))"
        case let .remote(entries): return "remote-\(entries.map(\.id).joined(separator: "|"))"
        }
    }

    var summaryText: String {
        switch self {
        case let .local(entries):
            if entries.count == 1 {
                return "确定要将本地项目「\(entries[0].name)」移到废纸篓吗？"
            }
            return "确定要将选中的 \(entries.count) 个本地项目移到废纸篓吗？"
        case let .remote(entries):
            if entries.count == 1 {
                let suffix = entries[0].isDirectory ? "（及其全部内容）" : ""
                return "确定要永久删除远程项目「\(entries[0].name)」\(suffix)吗？此操作无法撤销。"
            }
            return "确定要永久删除选中的 \(entries.count) 个远程项目吗？此操作无法撤销。"
        }
    }
}

@MainActor
final class FileTransferSessionViewModel: ObservableObject, Identifiable {
    let id: UUID
    let endpoint: SFTPEndpoint
    let hostKey: String

    @Published var connectionState: FileTransferConnectionState = .disconnected
    @Published private(set) var activeProtocol: RemoteProtocol = .sftp

    // Local pane state
    @Published var localPath: String
    @Published private(set) var localEntries: [LocalFileEntry] = [] {
        didSet { rebuildLocalRowItems() }
    }
    @Published var localSelectedIDs: Set<String> = []
    @Published var localSearchQuery: String = "" {
        didSet {
            if oldValue != localSearchQuery { rebuildLocalRowItems() }
        }
    }
    @Published var localSortKey: FileSortKey = .name {
        didSet {
            if oldValue != localSortKey { rebuildLocalRowItems() }
        }
    }
    @Published var localSortAscending: Bool = true {
        didSet {
            if oldValue != localSortAscending { rebuildLocalRowItems() }
        }
    }
    @Published var showLocalHiddenFiles: Bool {
        didSet {
            preferencesStore.setShowLocalHiddenFiles(showLocalHiddenFiles)
            if oldValue != showLocalHiddenFiles { rebuildLocalRowItems() }
        }
    }
    @Published private(set) var localRowItems: [FilePaneRowItem] = []
    @Published var localErrorMessage: String?

    // Remote pane state
    @Published var remotePath: String = "/"
    @Published private(set) var remoteEntries: [RemoteFileEntry] = [] {
        didSet { rebuildRemoteRowItems() }
    }
    @Published var remoteSelectedIDs: Set<String> = []
    @Published var remoteSearchQuery: String = "" {
        didSet {
            if oldValue != remoteSearchQuery { rebuildRemoteRowItems() }
        }
    }
    @Published var remoteSortKey: FileSortKey = .name {
        didSet {
            if oldValue != remoteSortKey { rebuildRemoteRowItems() }
        }
    }
    @Published var remoteSortAscending: Bool = true {
        didSet {
            if oldValue != remoteSortAscending { rebuildRemoteRowItems() }
        }
    }
    @Published var showRemoteHiddenFiles: Bool {
        didSet {
            preferencesStore.setShowRemoteHiddenFiles(showRemoteHiddenFiles)
            if oldValue != showRemoteHiddenFiles { rebuildRemoteRowItems() }
        }
    }
    @Published private(set) var remoteRowItems: [FilePaneRowItem] = []
    @Published var isLoadingRemote: Bool = false
    @Published var remoteErrorMessage: String?

    /// True when the underlying SSH/SFTP connection was closed automatically while the window was hidden.
    @Published private(set) var isSuspendedForIdle: Bool = false

    // Modal state
    @Published var activeSheet: FileTransferSheetRequest?
    @Published var pendingDeleteTarget: FileTransferDeleteTarget?
    @Published var isSyncSheetPresented: Bool = false

    // M3: Synchronized browsing & diff highlight
    @Published var isSynchronizedBrowsingEnabled: Bool = false
    @Published var syncBrowseNotice: String?
    @Published var isCompareHighlightEnabled: Bool = false {
        didSet {
            if oldValue != isCompareHighlightEnabled {
                rebuildLocalRowItems()
                rebuildRemoteRowItems()
            }
        }
    }
    @Published private(set) var localDiffByID: [String: FileDiffStatus] = [:] {
        didSet {
            recomputeTotalDiffCount()
            if isCompareHighlightEnabled { rebuildLocalRowItems() }
        }
    }
    @Published private(set) var remoteDiffByID: [String: FileDiffStatus] = [:] {
        didSet {
            recomputeTotalDiffCount()
            if isCompareHighlightEnabled { rebuildRemoteRowItems() }
        }
    }
    @Published private(set) var totalDiffCount: Int = 0

    // Reserved hook (defaults to RemoteFileEditManager.shared)
    var onOpenRemoteFileForEdit: ((RemoteFileEntry) -> Void)?

    // Navigation history
    @Published private(set) var localBackStack: [String] = []
    @Published private(set) var localForwardStack: [String] = []
    @Published private(set) var remoteBackStack: [String] = []
    @Published private(set) var remoteForwardStack: [String] = []

    private(set) var client: (any RemoteFileSystemClient)?
    private(set) var controlSocketPath: String?

    private let preferencesStore: FileTransferPreferencesStore
    private let queueManager: TransferQueueManager
    private let sessionStore: SessionStore
    private let editManager: RemoteFileEditManager
    private var notificationCancellable: AnyCancellable?
    private var isSyncingNavigation = false

    init(
        id: UUID = UUID(),
        endpoint: SFTPEndpoint,
        preferencesStore: FileTransferPreferencesStore? = nil,
        queueManager: TransferQueueManager? = nil,
        sessionStore: SessionStore? = nil,
        editManager: RemoteFileEditManager? = nil
    ) {
        let resolvedPrefs = preferencesStore ?? .shared
        let resolvedQueue = queueManager ?? .shared
        let resolvedSessions = sessionStore ?? .shared
        let resolvedEdit = editManager ?? .shared

        self.id = id
        self.endpoint = endpoint
        self.preferencesStore = resolvedPrefs
        self.queueManager = resolvedQueue
        self.sessionStore = resolvedSessions
        self.editManager = resolvedEdit
        self.hostKey = resolvedPrefs.hostKey(for: endpoint)

        let saved = resolvedPrefs.state(for: self.hostKey)
        let homePath = NSHomeDirectory()
        if let savedLocal = saved.lastLocalPath,
           FileManager.default.fileExists(atPath: savedLocal) {
            self.localPath = savedLocal
        } else {
            self.localPath = homePath
        }

        self.showLocalHiddenFiles = resolvedPrefs.data.showLocalHiddenFiles
        self.showRemoteHiddenFiles = resolvedPrefs.data.showRemoteHiddenFiles

        refreshLocal()

        notificationCancellable = NotificationCenter.default
            .publisher(for: TransferQueueManager.transferDidCompleteNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self,
                      let noteSessionID = note.userInfo?["sessionID"] as? UUID,
                      noteSessionID == self.id,
                      let directionRaw = note.userInfo?["direction"] as? String else {
                    return
                }
                if directionRaw == TransferDirection.upload.rawValue {
                    Task { await self.refreshRemote() }
                } else if directionRaw == TransferDirection.download.rawValue {
                    self.refreshLocal()
                }
            }
    }

    var canLocalGoBack: Bool { !localBackStack.isEmpty }
    var canLocalGoForward: Bool { !localForwardStack.isEmpty }
    var canRemoteGoBack: Bool { !remoteBackStack.isEmpty }
    var canRemoteGoForward: Bool { !remoteForwardStack.isEmpty }

    var transferContext: TransferSessionContext {
        TransferSessionContext(
            sessionID: id,
            endpoint: endpoint,
            protocolKind: activeProtocol,
            controlSocketPath: controlSocketPath,
            browsingClient: client
        )
    }

    // MARK: - Cached Filtered & Sorted Row Items

    private func rebuildLocalRowItems() {
        let query = localSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = localEntries.filter { entry in
            if !showLocalHiddenFiles && entry.name.hasPrefix(".") {
                return false
            }
            if !query.isEmpty && !entry.name.lowercased().contains(query) {
                return false
            }
            return true
        }
        let sorted = sortEntries(
            filtered,
            key: localSortKey,
            ascending: localSortAscending,
            isDir: { $0.isNavigableDirectory },
            name: { $0.name },
            size: { $0.size },
            modifiedAt: { $0.modifiedAt },
            mode: { $0.permissions.modeBits }
        )
        localRowItems = sorted.map {
            FilePaneRowItem(
                id: $0.id,
                name: $0.name,
                path: $0.url.path,
                isDirectory: $0.isDirectory,
                isSymlink: $0.isSymlink,
                symlinkTarget: $0.symlinkTarget,
                isNavigableDirectory: $0.isNavigableDirectory,
                size: $0.size,
                modifiedAt: $0.modifiedAt,
                permissions: $0.permissions,
                ownerDisplay: nil,
                diffStatus: isCompareHighlightEnabled ? localDiffByID[$0.id] : nil
            )
        }
    }

    private func rebuildRemoteRowItems() {
        let query = remoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = remoteEntries.filter { entry in
            if !showRemoteHiddenFiles && entry.name.hasPrefix(".") {
                return false
            }
            if !query.isEmpty && !entry.name.lowercased().contains(query) {
                return false
            }
            return true
        }
        let sorted = sortEntries(
            filtered,
            key: remoteSortKey,
            ascending: remoteSortAscending,
            isDir: { $0.isNavigableDirectory },
            name: { $0.name },
            size: { $0.size },
            modifiedAt: { $0.modifiedAt },
            mode: { $0.permissions.modeBits }
        )
        remoteRowItems = sorted.map {
            let ownerParts = [$0.ownerName, $0.groupName].compactMap { $0 }.filter { !$0.isEmpty }
            let ownerDisplay: String?
            if !ownerParts.isEmpty {
                ownerDisplay = ownerParts.joined(separator: ":")
            } else if let uid = $0.uid, let gid = $0.gid {
                ownerDisplay = "\(uid):\(gid)"
            } else {
                ownerDisplay = nil
            }
            return FilePaneRowItem(
                id: $0.id,
                name: $0.name,
                path: $0.path,
                isDirectory: $0.isDirectory,
                isSymlink: $0.isSymlink,
                symlinkTarget: $0.symlinkTarget,
                isNavigableDirectory: $0.isNavigableDirectory,
                size: $0.size,
                modifiedAt: $0.modifiedAt,
                permissions: $0.permissions,
                ownerDisplay: ownerDisplay,
                diffStatus: isCompareHighlightEnabled ? remoteDiffByID[$0.id] : nil
            )
        }
    }

    private func recomputeTotalDiffCount() {
        totalDiffCount = localDiffByID.values.filter(\.isDifferent).count
            + remoteDiffByID.values.filter(\.isDifferent).count
    }

    // MARK: - Connection Lifecycle

    func connect() async {
        guard connectionState != .connecting else { return }
        connectionState = .connecting
        remoteErrorMessage = nil

        let handler = FileTransferInteractivePrompter.makeAskpassHandler(for: endpoint, store: sessionStore)

        do {
            let result = try await RemoteSessionConnector.connectSFTP(
                endpoint: endpoint,
                useControlMaster: true,
                interactiveHandler: handler
            )
            self.client = result.client
            self.controlSocketPath = result.controlSocketPath
            self.activeProtocol = .sftp
            self.connectionState = .connected(.sftp)
            await navigateInitialRemoteDirectory()
        } catch let error as FileTransferError {
            if case let .sftpSubsystemUnavailable(reason) = error {
                let shouldFallback = FileTransferInteractivePrompter.confirmSCPFallback(for: endpoint, reason: reason)
                if shouldFallback {
                    await connectWithSCPFallback(handler: handler)
                } else {
                    connectionState = .disconnected
                    remoteErrorMessage = "已取消连接（目标主机不支持 SFTP）。"
                }
            } else {
                connectionState = .failed(error.localizedDescription)
                remoteErrorMessage = error.localizedDescription
            }
        } catch {
            connectionState = .failed(error.localizedDescription)
            remoteErrorMessage = error.localizedDescription
        }
    }

    private func connectWithSCPFallback(handler: @escaping AskpassInteractiveHandler) async {
        do {
            let result = try await RemoteSessionConnector.connectSCPFallback(
                endpoint: endpoint,
                controlSocketPath: nil,
                interactiveHandler: handler
            )
            self.client = result.client
            self.controlSocketPath = result.controlSocketPath
            self.activeProtocol = .scp
            self.connectionState = .connected(.scp)
            await navigateInitialRemoteDirectory()
        } catch {
            connectionState = .failed(error.localizedDescription)
            remoteErrorMessage = error.localizedDescription
        }
    }

    func disconnect() async {
        isSuspendedForIdle = false
        queueManager.invalidateWorkers(for: id)
        editManager.cleanupSession(sessionID: id)
        if let existingClient = client {
            await existingClient.disconnect()
        }
        client = nil
        if let socketPath = controlSocketPath {
            unlink(socketPath)
            controlSocketPath = nil
        }
        connectionState = .disconnected
    }

    /// Drops the idle SSH/SFTP process while preserving current paths, history, and tab state.
    func suspendForIdle() async {
        guard connectionState.isConnected || client != nil || controlSocketPath != nil else { return }
        queueManager.invalidateWorkers(for: id)
        if let existingClient = client {
            await existingClient.disconnect()
        }
        client = nil
        if let socketPath = controlSocketPath {
            unlink(socketPath)
            controlSocketPath = nil
        }
        connectionState = .disconnected
        isSuspendedForIdle = true
    }

    /// Transparently reconnects a session that was suspended while the SFTP window was closed.
    func resumeFromIdleIfNeeded() async {
        guard isSuspendedForIdle, connectionState == .disconnected else { return }
        isSuspendedForIdle = false
        await connect()
    }

    func reconnect() async {
        await disconnect()
        await connect()
    }

    private func navigateInitialRemoteDirectory() async {
        guard let client else { return }
        let savedRemote = preferencesStore.state(for: hostKey).lastRemotePath

        if let savedRemote, !savedRemote.isEmpty {
            do {
                let entries = try await client.listDirectory(at: savedRemote, resolveSymlinks: true)
                self.remotePath = RemotePath.normalize(savedRemote)
                self.remoteEntries = entries
                self.remoteSelectedIDs.removeAll()
                return
            } catch {
                // Fall back to remote home directory when remembered path no longer exists.
            }
        }

        let home = (try? await client.realpath(".")) ?? "/"
        await navigateRemote(to: home, recordHistory: false)
    }

    // MARK: - Local Navigation

    func navigateLocal(to rawPath: String, recordHistory: Bool = true) {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            localErrorMessage = "本地路径不存在：\(url.path)"
            return
        }

        if recordHistory && url.path != localPath {
            localBackStack.append(localPath)
            localForwardStack.removeAll()
        }
        localPath = url.path
        localSelectedIDs.removeAll()
        preferencesStore.updateLastLocalPath(localPath, for: hostKey)
        refreshLocal()
    }

    func refreshLocal() {
        localErrorMessage = nil
        do {
            localEntries = try LocalFileSystemService.listDirectory(at: URL(fileURLWithPath: localPath, isDirectory: true))
        } catch {
            localErrorMessage = error.localizedDescription
            localEntries = []
        }
        recomputeCompareDiffIfNeeded()
    }

    func goLocalBack() {
        guard let previous = localBackStack.popLast() else { return }
        localForwardStack.append(localPath)
        navigateLocal(to: previous, recordHistory: false)
    }

    func goLocalForward() {
        guard let next = localForwardStack.popLast() else { return }
        localBackStack.append(localPath)
        navigateLocal(to: next, recordHistory: false)
    }

    func goLocalUp() {
        let parent = URL(fileURLWithPath: localPath).deletingLastPathComponent().path
        if parent != localPath {
            navigateLocal(to: parent)
            if isSynchronizedBrowsingEnabled && !isSyncingNavigation && connectionState.isConnected {
                isSyncingNavigation = true
                Task {
                    defer { isSyncingNavigation = false }
                    await goRemoteUp()
                }
            }
        }
    }

    func goLocalHome() {
        navigateLocal(to: NSHomeDirectory())
    }

    func updateLocalSort(_ key: FileSortKey) {
        if localSortKey == key {
            localSortAscending.toggle()
        } else {
            localSortKey = key
            localSortAscending = true
        }
    }

    // MARK: - Remote Navigation

    func navigateRemote(to rawPath: String, recordHistory: Bool = true) async {
        if client == nil && isSuspendedForIdle {
            await resumeFromIdleIfNeeded()
        }
        guard let client else { return }
        let target = RemotePath.normalize(rawPath)
        isLoadingRemote = true
        remoteErrorMessage = nil

        do {
            let entries = try await client.listDirectory(at: target, resolveSymlinks: true)
            if recordHistory && target != remotePath {
                remoteBackStack.append(remotePath)
                remoteForwardStack.removeAll()
            }
            remotePath = target
            remoteEntries = entries
            remoteSelectedIDs.removeAll()
            preferencesStore.updateLastRemotePath(target, for: hostKey)
            recomputeCompareDiffIfNeeded()
        } catch {
            remoteErrorMessage = error.localizedDescription
        }
        isLoadingRemote = false
    }

    func refreshRemote() async {
        await navigateRemote(to: remotePath, recordHistory: false)
    }

    func goRemoteBack() async {
        guard let previous = remoteBackStack.popLast() else { return }
        remoteForwardStack.append(remotePath)
        await navigateRemote(to: previous, recordHistory: false)
    }

    func goRemoteForward() async {
        guard let next = remoteForwardStack.popLast() else { return }
        remoteBackStack.append(remotePath)
        await navigateRemote(to: next, recordHistory: false)
    }

    func goRemoteUp() async {
        let parent = RemotePath.parent(of: remotePath)
        if parent != remotePath {
            await navigateRemote(to: parent)
            if isSynchronizedBrowsingEnabled && !isSyncingNavigation {
                isSyncingNavigation = true
                defer { isSyncingNavigation = false }
                goLocalUp()
            }
        }
    }

    func goRemoteHome() async {
        guard let client else { return }
        let home = (try? await client.realpath(".")) ?? "/"
        await navigateRemote(to: home)
    }

    func updateRemoteSort(_ key: FileSortKey) {
        if remoteSortKey == key {
            remoteSortAscending.toggle()
        } else {
            remoteSortKey = key
            remoteSortAscending = true
        }
    }

    // MARK: - File Management Actions

    func handleDoubleClick(item: FilePaneRowItem, side: FilePaneSide) {
        switch side {
        case .local:
            if item.isNavigableDirectory {
                let folderName = item.name
                navigateLocal(to: item.path)
                if isSynchronizedBrowsingEnabled && !isSyncingNavigation && connectionState.isConnected {
                    if let match = remoteEntries.first(where: { $0.name == folderName && $0.isNavigableDirectory }) {
                        syncBrowseNotice = nil
                        isSyncingNavigation = true
                        Task {
                            defer { isSyncingNavigation = false }
                            await navigateRemote(to: match.path)
                        }
                    } else {
                        syncBrowseNotice = "远程目录中不存在子文件夹「\(folderName)」，已仅切换本地目录"
                    }
                }
            } else {
                NSWorkspace.shared.open(URL(fileURLWithPath: item.path))
            }
        case .remote:
            if item.isNavigableDirectory {
                let folderName = item.name
                Task {
                    await navigateRemote(to: item.path)
                    if isSynchronizedBrowsingEnabled && !isSyncingNavigation {
                        if let match = localEntries.first(where: { $0.name == folderName && $0.isNavigableDirectory }) {
                            syncBrowseNotice = nil
                            isSyncingNavigation = true
                            defer { isSyncingNavigation = false }
                            navigateLocal(to: match.url.path)
                        } else {
                            syncBrowseNotice = "本地目录中不存在子文件夹「\(folderName)」，已仅切换远程目录"
                        }
                    }
                }
            } else if let entry = remoteEntries.first(where: { $0.id == item.id }) {
                if let onOpenRemoteFileForEdit {
                    onOpenRemoteFileForEdit(entry)
                } else {
                    openRemoteFileForEdit(entry)
                }
            }
        }
    }

    // MARK: - M3: Live Remote Editing

    func openRemoteFileForEdit(_ entry: RemoteFileEntry, editorAppURL: URL? = nil) {
        guard let client else {
            remoteErrorMessage = "未连接到远程主机，无法编辑文件。"
            return
        }
        Task {
            do {
                _ = try await editManager.openForEditing(
                    entry: entry,
                    sessionID: id,
                    client: client,
                    editorAppURL: editorAppURL
                )
            } catch {
                remoteErrorMessage = "打开远程文件编辑失败：\(error.localizedDescription)"
            }
        }
    }

    func activeTrackedEdits() -> [TrackedRemoteEdit] {
        editManager.trackedEdits(for: id)
    }

    // MARK: - M3: Directory Bookmarks

    var bookmarks: [DirectoryBookmark] {
        preferencesStore.bookmarks(for: hostKey)
    }

    func addCurrentBookmark(name: String, includeLocal: Bool = true, includeRemote: Bool = true) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let bookmark = DirectoryBookmark(
            name: trimmed,
            localPath: includeLocal ? localPath : nil,
            remotePath: includeRemote ? remotePath : nil
        )
        preferencesStore.addBookmark(bookmark, for: hostKey)
        objectWillChange.send()
    }

    func removeBookmark(id: UUID) {
        preferencesStore.removeBookmark(id: id, for: hostKey)
        objectWillChange.send()
    }

    func applyBookmark(_ bookmark: DirectoryBookmark) async {
        if let savedLocal = bookmark.localPath, !savedLocal.isEmpty {
            navigateLocal(to: savedLocal)
        }
        if let savedRemote = bookmark.remotePath, !savedRemote.isEmpty, connectionState.isConnected {
            await navigateRemote(to: savedRemote)
        }
    }

    // MARK: - M3: Directory Compare & Incremental Sync

    func toggleCompareHighlight() {
        isCompareHighlightEnabled.toggle()
        recomputeCompareDiffIfNeeded()
    }

    func recomputeCompareDiffIfNeeded() {
        guard isCompareHighlightEnabled else {
            if !localDiffByID.isEmpty || !remoteDiffByID.isEmpty {
                localDiffByID = [:]
                remoteDiffByID = [:]
            }
            return
        }
        let result = DirectorySyncEngine.compareFlatDirectory(
            localEntries: localEntries,
            remoteEntries: remoteEntries
        )
        localDiffByID = result.localStatusByID
        remoteDiffByID = result.remoteStatusByID
    }

    func selectDifferentItems(side: FilePaneSide) {
        guard isCompareHighlightEnabled else { return }
        switch side {
        case .local:
            localSelectedIDs = Set(localDiffByID.filter { $0.value.isDifferent }.keys)
        case .remote:
            remoteSelectedIDs = Set(remoteDiffByID.filter { $0.value.isDifferent }.keys)
        }
    }

    func executeSyncPlan(_ selectedItems: [SyncPlanItem]) async {
        guard !selectedItems.isEmpty, let client else { return }

        var directSpecs: [DirectTransferSpec] = []
        var didDeleteLocal = false
        var didDeleteRemote = false

        for item in selectedItems {
            switch item.action {
            case .uploadNew, .uploadUpdate:
                directSpecs.append(DirectTransferSpec(
                    direction: .upload,
                    localURL: item.localURL,
                    remotePath: item.remotePath,
                    totalBytes: item.localSize ?? 0,
                    sourceModifiedAt: item.localModifiedAt
                ))
            case .downloadNew, .downloadUpdate:
                try? FileManager.default.createDirectory(
                    at: item.localURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                directSpecs.append(DirectTransferSpec(
                    direction: .download,
                    localURL: item.localURL,
                    remotePath: item.remotePath,
                    totalBytes: item.remoteSize ?? 0,
                    sourceModifiedAt: item.remoteModifiedAt
                ))
            case .deleteLocal:
                do {
                    try LocalFileSystemService.trashOrRemove(at: item.localURL)
                    didDeleteLocal = true
                } catch {
                    localErrorMessage = error.localizedDescription
                }
            case .deleteRemote:
                do {
                    try await client.removeRecursive(item.remotePath)
                    didDeleteRemote = true
                } catch {
                    remoteErrorMessage = error.localizedDescription
                }
            }
        }

        if !directSpecs.isEmpty {
            queueManager.enqueueDirectBatch(
                directSpecs,
                context: transferContext,
                conflictOverride: .overwrite
            )
        }
        if didDeleteLocal {
            refreshLocal()
        }
        if didDeleteRemote {
            await refreshRemote()
        }
    }

    func createFolder(name: String, side: FilePaneSide) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch side {
        case .local:
            let url = URL(fileURLWithPath: localPath).appendingPathComponent(trimmed)
            do {
                try LocalFileSystemService.createDirectory(at: url)
                refreshLocal()
            } catch {
                localErrorMessage = error.localizedDescription
            }
        case .remote:
            guard let client else { return }
            let target = RemotePath.join(remotePath, trimmed)
            do {
                try await client.mkdir(target, permissions: 0o755)
                await refreshRemote()
            } catch {
                remoteErrorMessage = error.localizedDescription
            }
        }
    }

    func createEmptyFile(name: String, side: FilePaneSide) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch side {
        case .local:
            let url = URL(fileURLWithPath: localPath).appendingPathComponent(trimmed)
            do {
                try LocalFileSystemService.createEmptyFile(at: url)
                refreshLocal()
            } catch {
                localErrorMessage = error.localizedDescription
            }
        case .remote:
            guard let client else { return }
            let target = RemotePath.join(remotePath, trimmed)
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ghostty-empty-\(UUID().uuidString)")
            do {
                try Data().write(to: tempURL)
                defer { try? FileManager.default.removeItem(at: tempURL) }
                try await client.uploadFile(localURL: tempURL, remotePath: target, options: TransferOptions(), onProgress: nil)
                await refreshRemote()
            } catch {
                remoteErrorMessage = error.localizedDescription
            }
        }
    }

    func renameItem(side: FilePaneSide, fullPath: String, newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch side {
        case .local:
            let oldURL = URL(fileURLWithPath: fullPath)
            let newURL = oldURL.deletingLastPathComponent().appendingPathComponent(trimmed)
            do {
                try LocalFileSystemService.rename(from: oldURL, to: newURL)
                refreshLocal()
            } catch {
                localErrorMessage = error.localizedDescription
            }
        case .remote:
            guard let client else { return }
            let newPath = RemotePath.join(RemotePath.parent(of: fullPath), trimmed)
            do {
                try await client.rename(from: fullPath, to: newPath, overwrite: false)
                await refreshRemote()
            } catch {
                remoteErrorMessage = error.localizedDescription
            }
        }
    }

    func applyPermissions(side: FilePaneSide, targetPath: String, mode: UInt32) async {
        switch side {
        case .local:
            do {
                try LocalFileSystemService.setPermissions(at: URL(fileURLWithPath: targetPath), mode: mode)
                refreshLocal()
            } catch {
                localErrorMessage = error.localizedDescription
            }
        case .remote:
            guard let client else { return }
            do {
                try await client.setPermissions(targetPath, mode: mode)
                await refreshRemote()
            } catch {
                remoteErrorMessage = error.localizedDescription
            }
        }
    }

    func requestDeleteSelected(side: FilePaneSide) {
        switch side {
        case .local:
            let selected = localEntries.filter { localSelectedIDs.contains($0.id) }
            guard !selected.isEmpty else { return }
            pendingDeleteTarget = .local(entries: selected)
        case .remote:
            let selected = remoteEntries.filter { remoteSelectedIDs.contains($0.id) }
            guard !selected.isEmpty else { return }
            pendingDeleteTarget = .remote(entries: selected)
        }
    }

    func confirmPendingDelete() async {
        guard let target = pendingDeleteTarget else { return }
        pendingDeleteTarget = nil

        switch target {
        case let .local(entries):
            for entry in entries {
                do {
                    try LocalFileSystemService.trashOrRemove(at: entry.url)
                } catch {
                    localErrorMessage = error.localizedDescription
                }
            }
            localSelectedIDs.removeAll()
            refreshLocal()

        case let .remote(entries):
            guard let client else { return }
            for entry in entries {
                do {
                    try await client.removeRecursive(entry.path)
                } catch {
                    remoteErrorMessage = error.localizedDescription
                }
            }
            remoteSelectedIDs.removeAll()
            await refreshRemote()
        }
    }

    // MARK: - Transfers

    func uploadSelected() {
        let urls = localEntries.filter { localSelectedIDs.contains($0.id) }.map(\.url)
        uploadLocalURLs(urls, toRemoteDir: remotePath)
    }

    func uploadLocalURLs(_ urls: [URL], toRemoteDir targetDir: String? = nil) {
        guard !urls.isEmpty, connectionState.isConnected else { return }
        let destDir = targetDir ?? remotePath
        let context = transferContext
        Task {
            await queueManager.enqueueUpload(localURLs: urls, remoteDir: destDir, context: context)
        }
    }

    func downloadSelected() {
        let selected = remoteEntries.filter { remoteSelectedIDs.contains($0.id) }
        downloadRemoteEntries(selected, toLocalDir: URL(fileURLWithPath: localPath, isDirectory: true))
    }

    func downloadRemoteEntries(_ entries: [RemoteFileEntry], toLocalDir targetDir: URL? = nil) {
        guard !entries.isEmpty, connectionState.isConnected else { return }
        let destDir = targetDir ?? URL(fileURLWithPath: localPath, isDirectory: true)
        let context = transferContext
        Task {
            await queueManager.enqueueDownload(remoteEntries: entries, localDir: destDir, context: context)
        }
    }

    func downloadRemotePaths(_ paths: [String], toLocalDir targetDir: URL) {
        let matched = remoteEntries.filter { paths.contains($0.path) }
        if !matched.isEmpty {
            downloadRemoteEntries(matched, toLocalDir: targetDir)
        }
    }

    func copyLocalItems(_ urls: [URL], into targetDir: URL) {
        for source in urls {
            let dest = targetDir.appendingPathComponent(source.lastPathComponent)
            if source.standardizedFileURL.path == dest.standardizedFileURL.path {
                continue
            }
            do {
                try LocalFileSystemService.copyItem(from: source, to: dest)
            } catch {
                localErrorMessage = error.localizedDescription
            }
        }
        refreshLocal()
    }

    /// Downloads a single remote item directly to a Finder promise destination URL.
    func downloadForFilePromise(remotePath: String, destinationURL: URL) async throws {
        guard let client else {
            throw FileTransferError.connectionFailed("Not connected.")
        }
        let attrs = try await client.stat(remotePath)
        if attrs.permissions?.isDirectory == true {
            var activeAncestors: Set<String> = []
            try await downloadDirectoryRecursiveForPromise(
                remoteDir: remotePath,
                localDir: destinationURL,
                client: client,
                activeAncestors: &activeAncestors
            )
        } else {
            try await client.downloadFile(remotePath: remotePath, localURL: destinationURL, options: TransferOptions(), onProgress: nil)
        }
    }

    private func downloadDirectoryRecursiveForPromise(
        remoteDir: String,
        localDir: URL,
        client: any RemoteFileSystemClient,
        activeAncestors: inout Set<String>
    ) async throws {
        let canonical = (try? await client.realpath(remoteDir)) ?? remoteDir
        guard !activeAncestors.contains(canonical) else { return }
        activeAncestors.insert(canonical)
        defer { activeAncestors.remove(canonical) }

        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        let children = try await client.listDirectory(at: remoteDir, resolveSymlinks: true)
        for child in children {
            let childLocal = localDir.appendingPathComponent(child.name)
            if child.isNavigableDirectory {
                try await downloadDirectoryRecursiveForPromise(
                    remoteDir: child.path,
                    localDir: childLocal,
                    client: client,
                    activeAncestors: &activeAncestors
                )
            } else {
                try await client.downloadFile(remotePath: child.path, localURL: childLocal, options: TransferOptions(), onProgress: nil)
            }
        }
    }

    // MARK: - Sorting Helper

    private func sortEntries<T>(
        _ entries: [T],
        key: FileSortKey,
        ascending: Bool,
        isDir: (T) -> Bool,
        name: (T) -> String,
        size: (T) -> UInt64,
        modifiedAt: (T) -> Date?,
        mode: (T) -> UInt32
    ) -> [T] {
        entries.sorted { lhs, rhs in
            let lDir = isDir(lhs)
            let rDir = isDir(rhs)
            if lDir != rDir {
                // Keep directories grouped at the top like WinSCP/Xftp.
                return lDir
            }

            let comparison: ComparisonResult
            switch key {
            case .name:
                comparison = name(lhs).localizedStandardCompare(name(rhs))
            case .size:
                if size(lhs) == size(rhs) {
                    comparison = name(lhs).localizedStandardCompare(name(rhs))
                } else {
                    comparison = size(lhs) < size(rhs) ? .orderedAscending : .orderedDescending
                }
            case .modifiedAt:
                let lt = modifiedAt(lhs) ?? .distantPast
                let rt = modifiedAt(rhs) ?? .distantPast
                if lt == rt {
                    comparison = name(lhs).localizedStandardCompare(name(rhs))
                } else {
                    comparison = lt < rt ? .orderedAscending : .orderedDescending
                }
            case .permissions:
                if mode(lhs) == mode(rhs) {
                    comparison = name(lhs).localizedStandardCompare(name(rhs))
                } else {
                    comparison = mode(lhs) < mode(rhs) ? .orderedAscending : .orderedDescending
                }
            }

            return ascending ? (comparison == .orderedAscending) : (comparison == .orderedDescending)
        }
    }
}
