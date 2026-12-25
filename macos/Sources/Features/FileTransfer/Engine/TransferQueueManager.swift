import Foundation
import Combine

enum TransferDirection: String, Sendable, Equatable {
    case upload
    case download
}

enum TransferConflictResolution: Sendable, Equatable {
    case overwrite
    case skip
    case rename
    case resume
    case cancelBatch
}

struct TransferConflictPrompt: Identifiable, Sendable, Equatable {
    let id: UUID
    let batchID: UUID
    let direction: TransferDirection
    let fileName: String
    let sourceSize: UInt64
    let sourceModifiedAt: Date?
    let destinationSize: UInt64
    let destinationModifiedAt: Date?
    let canResume: Bool

    init(
        id: UUID = UUID(),
        batchID: UUID,
        direction: TransferDirection,
        fileName: String,
        sourceSize: UInt64,
        sourceModifiedAt: Date?,
        destinationSize: UInt64,
        destinationModifiedAt: Date?,
        canResume: Bool
    ) {
        self.id = id
        self.batchID = batchID
        self.direction = direction
        self.fileName = fileName
        self.sourceSize = sourceSize
        self.sourceModifiedAt = sourceModifiedAt
        self.destinationSize = destinationSize
        self.destinationModifiedAt = destinationModifiedAt
        self.canResume = canResume
    }
}

enum TransferItemStatus: Sendable, Equatable {
    case queued
    case running
    case paused
    case completed
    case skipped
    case cancelled
    case failed(String)

    var isFinished: Bool {
        switch self {
        case .completed, .skipped, .cancelled:
            return true
        default:
            return false
        }
    }

    var isActive: Bool {
        switch self {
        case .queued, .running:
            return true
        default:
            return false
        }
    }

    var displayText: String {
        switch self {
        case .queued: return "等待中"
        case .running: return "传输中"
        case .paused: return "已暂停"
        case .completed: return "已完成"
        case .skipped: return "已跳过"
        case .cancelled: return "已取消"
        case let .failed(message): return "失败：\(message)"
        }
    }
}

struct TransferSessionContext: Sendable {
    let sessionID: UUID
    let endpoint: SFTPEndpoint
    let protocolKind: RemoteProtocol
    let controlSocketPath: String?
    let browsingClient: (any RemoteFileSystemClient)?

    init(
        sessionID: UUID,
        endpoint: SFTPEndpoint,
        protocolKind: RemoteProtocol,
        controlSocketPath: String? = nil,
        browsingClient: (any RemoteFileSystemClient)? = nil
    ) {
        self.sessionID = sessionID
        self.endpoint = endpoint
        self.protocolKind = protocolKind
        self.controlSocketPath = controlSocketPath
        self.browsingClient = browsingClient
    }
}

struct TransferTaskItem: Identifiable, Sendable, Equatable {
    let id: UUID
    let batchID: UUID
    let sessionID: UUID
    let endpoint: SFTPEndpoint
    let protocolKind: RemoteProtocol
    let controlSocketPath: String?
    let direction: TransferDirection
    var localURL: URL
    var remotePath: String
    var totalBytes: UInt64
    var bytesTransferred: UInt64
    var bytesPerSecond: Double
    var status: TransferItemStatus
    var resumeOffset: UInt64
    var sourceModifiedAt: Date?
    var preservePermissions: UInt32?
    let createdAt: Date
}

struct DirectTransferSpec: Sendable {
    let direction: TransferDirection
    let localURL: URL
    let remotePath: String
    let totalBytes: UInt64
    let sourceModifiedAt: Date?
    let preservePermissions: UInt32?

    init(
        direction: TransferDirection,
        localURL: URL,
        remotePath: String,
        totalBytes: UInt64,
        sourceModifiedAt: Date? = nil,
        preservePermissions: UInt32? = nil
    ) {
        self.direction = direction
        self.localURL = localURL
        self.remotePath = remotePath
        self.totalBytes = totalBytes
        self.sourceModifiedAt = sourceModifiedAt
        self.preservePermissions = preservePermissions
    }
}

extension TransferTaskItem {

    var hostDisplayName: String { endpoint.displayName }

    var fileName: String {
        switch direction {
        case .upload: return localURL.lastPathComponent
        case .download: return RemotePath.lastComponent(of: remotePath)
        }
    }

    var progressFraction: Double {
        if case .completed = status { return 1.0 }
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesTransferred) / Double(totalBytes)))
    }

    var etaSeconds: TimeInterval? {
        guard case .running = status, bytesPerSecond > 1, totalBytes > bytesTransferred else {
            return nil
        }
        return Double(totalBytes - bytesTransferred) / bytesPerSecond
    }
}

typealias TransferClientFactory = @Sendable (TransferTaskItem) async throws -> any RemoteFileSystemClient
typealias TransferConflictResolver = @MainActor (TransferConflictPrompt) async -> (TransferConflictResolution, Bool)

@MainActor
final class TransferQueueManager: ObservableObject {
    static let shared = TransferQueueManager()

    static let transferDidCompleteNotification = Notification.Name("GhosttyFileTransferDidComplete")

    @Published private(set) var items: [TransferTaskItem] = []
    @Published var activeConflictPrompt: TransferConflictPrompt?
    @Published var defaultConflictPolicy: TransferConflictPolicy {
        didSet {
            preferencesStore.setConflictPolicy(defaultConflictPolicy)
        }
    }
    @Published var maxConcurrentTransfers: Int {
        didSet {
            let clamped = max(1, min(maxConcurrentTransfers, 8))
            if clamped != maxConcurrentTransfers {
                maxConcurrentTransfers = clamped
                return
            }
            preferencesStore.setMaxConcurrentTransfers(clamped)
            scheduleIfNeeded()
        }
    }

    private let preferencesStore: FileTransferPreferencesStore
    private let clientFactory: TransferClientFactory
    private let customConflictResolver: TransferConflictResolver?
    private let workerIdleTimeout: TimeInterval
    private let progressFlushInterval: TimeInterval
    private let completionDebounceInterval: TimeInterval

    private struct WorkerPoolKey: Hashable {
        let sessionID: UUID
        let protocolKind: RemoteProtocol
    }

    private struct CompletionKey: Hashable {
        let sessionID: UUID
        let direction: TransferDirection
    }

    private var runningTasks: [UUID: Task<Void, Never>] = [:]
    private var batchOverrides: [UUID: TransferConflictResolution] = [:]
    private var cancelledBatches: Set<UUID> = []
    private var pendingConflictContinuation: CheckedContinuation<(TransferConflictResolution, Bool), Never>?
    private var waitingConflictResolvers: [CheckedContinuation<Void, Never>] = []
    private var isConflictDialogBusy = false

    /// SFTP worker connection pool so small-file batches reuse established SSH/SFTP sessions.
    private var idleWorkers: [WorkerPoolKey: [any RemoteFileSystemClient]] = [:]
    private var workerCleanupTasks: [WorkerPoolKey: Task<Void, Never>] = [:]

    /// Coalesced progress updates (4-5 Hz) to avoid flooding SwiftUI with per-packet publishes.
    private var pendingProgress: [UUID: TransferProgress] = [:]
    private var progressFlushWorkItem: DispatchWorkItem?

    /// Trailing-edge debounced completion notifications to avoid rapid remote directory re-listings.
    private var pendingCompletionWorkItems: [CompletionKey: DispatchWorkItem] = [:]

    init(
        preferencesStore: FileTransferPreferencesStore? = nil,
        clientFactory: TransferClientFactory? = nil,
        conflictResolver: TransferConflictResolver? = nil,
        workerIdleTimeout: TimeInterval = 8.0,
        progressFlushInterval: TimeInterval = 0.20,
        completionDebounceInterval: TimeInterval = 1.2
    ) {
        let resolvedStore = preferencesStore ?? .shared
        self.preferencesStore = resolvedStore
        self.defaultConflictPolicy = resolvedStore.data.defaultConflictPolicy
        self.maxConcurrentTransfers = resolvedStore.data.maxConcurrentTransfers
        self.clientFactory = clientFactory ?? Self.defaultClientFactory
        self.customConflictResolver = conflictResolver
        self.workerIdleTimeout = max(0, workerIdleTimeout)
        self.progressFlushInterval = max(0.05, progressFlushInterval)
        self.completionDebounceInterval = max(0, completionDebounceInterval)
    }

    static let defaultClientFactory: TransferClientFactory = { item in
        let handler = await FileTransferInteractivePrompter.makeAskpassHandler(for: item.endpoint)
        let controlMode: ControlMasterMode = item.controlSocketPath.map { .worker(socketPath: $0) } ?? .none

        switch item.protocolKind {
        case .sftp:
            do {
                let client = try SFTPClient(
                    endpoint: item.endpoint,
                    controlMode: controlMode,
                    interactiveHandler: handler
                )
                try await client.connect()
                return client
            } catch {
                // Retry once without ControlMaster if socket disappeared or refused multiplexing.
                guard case .worker = controlMode else { throw error }
                let fallbackClient = try SFTPClient(
                    endpoint: item.endpoint,
                    controlMode: .none,
                    interactiveHandler: handler
                )
                try await fallbackClient.connect()
                return fallbackClient
            }

        case .scp:
            let client = SCPFallbackClient(
                endpoint: item.endpoint,
                controlMode: controlMode,
                interactiveHandler: handler
            )
            try await client.connect()
            return client
        }
    }

    // MARK: - Enqueue APIs

    func enqueueUpload(
        localURLs: [URL],
        remoteDir: String,
        context: TransferSessionContext
    ) async {
        guard !localURLs.isEmpty else { return }
        let prepared = await Task.detached(priority: .utility) { () -> [(entry: UploadEnumerationItem, modifiedAt: Date?)] in
            let enumerated = (try? LocalFileSystemService.enumerateForUpload(localURLs: localURLs)) ?? []
            return enumerated.map { entry in
                let mtime = entry.isDirectory ? nil : LocalFileSystemService.fileInfo(at: entry.localURL).modifiedAt
                return (entry: entry, modifiedAt: mtime)
            }
        }.value
        guard !prepared.isEmpty else { return }

        let batchID = UUID()
        let baseRemote = RemotePath.normalize(remoteDir)

        // Pre-create remote directories cleanly when a browsing client is available.
        if let browser = context.browsingClient {
            for item in prepared where item.entry.isDirectory {
                let targetDir = RemotePath.join(baseRemote, item.entry.relativePath)
                try? await browser.mkdirRecursive(targetDir)
            }
        }

        let newItems: [TransferTaskItem] = prepared.compactMap { item in
            let entry = item.entry
            guard !entry.isDirectory else { return nil }
            let targetPath = RemotePath.join(baseRemote, entry.relativePath)
            return TransferTaskItem(
                id: UUID(),
                batchID: batchID,
                sessionID: context.sessionID,
                endpoint: context.endpoint,
                protocolKind: context.protocolKind,
                controlSocketPath: context.controlSocketPath,
                direction: .upload,
                localURL: entry.localURL,
                remotePath: targetPath,
                totalBytes: entry.size,
                bytesTransferred: 0,
                bytesPerSecond: 0,
                status: .queued,
                resumeOffset: 0,
                sourceModifiedAt: item.modifiedAt,
                preservePermissions: entry.mode,
                createdAt: Date()
            )
        }

        items.append(contentsOf: newItems)
        scheduleIfNeeded()
    }

    func enqueueDownload(
        remoteEntries: [RemoteFileEntry],
        localDir: URL,
        context: TransferSessionContext
    ) async {
        guard !remoteEntries.isEmpty else { return }
        let batchID = UUID()

        var filesToQueue: [(remotePath: String, localURL: URL, meta: RemoteFileEntry)] = []
        var activeAncestors: Set<String> = []

        for entry in remoteEntries {
            await collectDownloadEntry(
                entry,
                localTarget: localDir.appendingPathComponent(entry.name),
                browsingClient: context.browsingClient,
                activeAncestors: &activeAncestors,
                into: &filesToQueue
            )
        }

        let newItems = filesToQueue.map { file in
            TransferTaskItem(
                id: UUID(),
                batchID: batchID,
                sessionID: context.sessionID,
                endpoint: context.endpoint,
                protocolKind: context.protocolKind,
                controlSocketPath: context.controlSocketPath,
                direction: .download,
                localURL: file.localURL,
                remotePath: file.remotePath,
                totalBytes: file.meta.size,
                bytesTransferred: 0,
                bytesPerSecond: 0,
                status: .queued,
                resumeOffset: 0,
                sourceModifiedAt: file.meta.modifiedAt,
                preservePermissions: file.meta.permissions.modeBits,
                createdAt: Date()
            )
        }

        items.append(contentsOf: newItems)
        scheduleIfNeeded()
    }

    func enqueueDirectBatch(
        _ specs: [DirectTransferSpec],
        context: TransferSessionContext,
        conflictOverride: TransferConflictResolution? = nil
    ) {
        guard !specs.isEmpty else { return }
        let batchID = UUID()
        if let conflictOverride {
            batchOverrides[batchID] = conflictOverride
        }

        let newItems = specs.map { spec in
            TransferTaskItem(
                id: UUID(),
                batchID: batchID,
                sessionID: context.sessionID,
                endpoint: context.endpoint,
                protocolKind: context.protocolKind,
                controlSocketPath: context.controlSocketPath,
                direction: spec.direction,
                localURL: spec.localURL,
                remotePath: spec.remotePath,
                totalBytes: spec.totalBytes,
                bytesTransferred: 0,
                bytesPerSecond: 0,
                status: .queued,
                resumeOffset: 0,
                sourceModifiedAt: spec.sourceModifiedAt,
                preservePermissions: spec.preservePermissions,
                createdAt: Date()
            )
        }

        items.append(contentsOf: newItems)
        scheduleIfNeeded()
    }

    // MARK: - Controls

    func pause(id: UUID) {
        guard let idx = indexOfItem(id: id) else { return }
        switch items[idx].status {
        case .queued:
            items[idx].status = .paused
        case .running:
            items[idx].status = .paused
            items[idx].bytesPerSecond = 0
            items[idx].resumeOffset = items[idx].bytesTransferred
            runningTasks[id]?.cancel()
            runningTasks.removeValue(forKey: id)
            scheduleIfNeeded()
        default:
            break
        }
    }

    func resume(id: UUID) {
        guard let idx = indexOfItem(id: id) else { return }
        switch items[idx].status {
        case .paused:
            if items[idx].protocolKind == .sftp {
                items[idx].resumeOffset = max(items[idx].resumeOffset, items[idx].bytesTransferred)
            } else {
                items[idx].resumeOffset = 0
                items[idx].bytesTransferred = 0
            }
            items[idx].status = .queued
            scheduleIfNeeded()
        default:
            break
        }
    }

    func retry(id: UUID) {
        guard let idx = indexOfItem(id: id) else { return }
        switch items[idx].status {
        case .failed, .cancelled:
            if items[idx].protocolKind == .sftp && items[idx].bytesTransferred > 0 && items[idx].bytesTransferred < items[idx].totalBytes {
                items[idx].resumeOffset = items[idx].bytesTransferred
            } else {
                items[idx].resumeOffset = 0
                items[idx].bytesTransferred = 0
            }
            items[idx].bytesPerSecond = 0
            items[idx].status = .queued
            scheduleIfNeeded()
        default:
            break
        }
    }

    func retryAllFailed() {
        for idx in items.indices {
            if case .failed = items[idx].status {
                items[idx].status = .queued
                items[idx].bytesPerSecond = 0
            }
        }
        scheduleIfNeeded()
    }

    func cancel(id: UUID) {
        guard let idx = indexOfItem(id: id) else { return }
        if case .completed = items[idx].status { return }
        items[idx].status = .cancelled
        items[idx].bytesPerSecond = 0
        runningTasks[id]?.cancel()
        runningTasks.removeValue(forKey: id)
        scheduleIfNeeded()
    }

    func cancelAll() {
        for idx in items.indices where items[idx].status.isActive || items[idx].status == .paused {
            items[idx].status = .cancelled
            items[idx].bytesPerSecond = 0
            let id = items[idx].id
            pendingProgress.removeValue(forKey: id)
            runningTasks[id]?.cancel()
            runningTasks.removeValue(forKey: id)
        }
        flushPendingProgressIfNeeded()
        shutdownAllWorkers()
    }

    func hasActiveTransfers(for sessionID: UUID) -> Bool {
        items.contains { $0.sessionID == sessionID && $0.status.isActive }
    }

    func invalidateWorkers(for sessionID: UUID) {
        let matchingKeys = idleWorkers.keys.filter { $0.sessionID == sessionID }
        for key in matchingKeys {
            workerCleanupTasks[key]?.cancel()
            workerCleanupTasks.removeValue(forKey: key)
            let clients = idleWorkers.removeValue(forKey: key) ?? []
            for client in clients {
                Task { await client.disconnect() }
            }
        }
    }

    func shutdownAllWorkers() {
        for (_, task) in workerCleanupTasks {
            task.cancel()
        }
        workerCleanupTasks.removeAll()
        let allClients = idleWorkers.values.flatMap { $0 }
        idleWorkers.removeAll()
        for client in allClients {
            (client as? SFTPClient)?.forceCloseTransport()
            Task { await client.disconnect() }
        }
    }

    func clearFinished() {
        items.removeAll { $0.status.isFinished }
    }

    func resolveActiveConflict(_ resolution: TransferConflictResolution, applyToBatch: Bool) {
        activeConflictPrompt = nil
        let continuation = pendingConflictContinuation
        pendingConflictContinuation = nil
        continuation?.resume(returning: (resolution, applyToBatch))
    }

    var activeCount: Int {
        items.filter { $0.status.isActive }.count
    }

    var failedCount: Int {
        items.filter {
            if case .failed = $0.status { return true }
            return false
        }.count
    }

    // MARK: - Scheduling & Worker Execution

    private func scheduleIfNeeded() {
        while runningTasks.count < maxConcurrentTransfers {
            guard let nextIndex = items.firstIndex(where: { $0.status == .queued }) else {
                break
            }
            let item = items[nextIndex]
            if cancelledBatches.contains(item.batchID) {
                items[nextIndex].status = .cancelled
                continue
            }

            items[nextIndex].status = .running
            let taskID = item.id
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.executeTransfer(taskID: taskID)
            }
            runningTasks[taskID] = task
        }
    }

    private func executeTransfer(taskID: UUID) async {
        defer {
            pendingProgress.removeValue(forKey: taskID)
            runningTasks.removeValue(forKey: taskID)
            scheduleIfNeeded()
            if activeCount == 0 {
                FileTransferWorkspaceManager.shared.notifyBackgroundActivityChanged()
            }
        }

        guard let initialSnapshot = itemSnapshot(id: taskID) else { return }
        let poolKey = WorkerPoolKey(sessionID: initialSnapshot.sessionID, protocolKind: initialSnapshot.protocolKind)

        var workerClient: (any RemoteFileSystemClient)?
        var usedPooledWorker = false
        var shouldRecycleWorker = false

        func acquireWorker(forceFresh: Bool) async throws -> any RemoteFileSystemClient {
            if !forceFresh && initialSnapshot.protocolKind == .sftp,
               var pool = idleWorkers[poolKey], !pool.isEmpty {
                let reused = pool.removeLast()
                idleWorkers[poolKey] = pool.isEmpty ? nil : pool
                if pool.isEmpty {
                    workerCleanupTasks[poolKey]?.cancel()
                    workerCleanupTasks.removeValue(forKey: poolKey)
                }
                usedPooledWorker = true
                return reused
            }
            usedPooledWorker = false
            return try await clientFactory(initialSnapshot)
        }

        func releaseWorker() {
            guard let client = workerClient else { return }
            workerClient = nil
            if shouldRecycleWorker && initialSnapshot.protocolKind == .sftp && workerIdleTimeout > 0 {
                var pool = idleWorkers[poolKey] ?? []
                if pool.count < maxConcurrentTransfers {
                    pool.append(client)
                    idleWorkers[poolKey] = pool
                    scheduleWorkerCleanup(for: poolKey)
                    return
                }
            }
            Task { await client.disconnect() }
        }

        defer {
            releaseWorker()
        }

        do {
            workerClient = try await acquireWorker(forceFresh: false)
        } catch {
            markFailed(id: taskID, error: error)
            return
        }

        // If a pooled SFTP worker went stale while idle, retry transparently once with a fresh connection.
        for attempt in 0..<2 {
            guard let client = workerClient else { return }
            guard let preparedItem = await resolveConflictAndPrepare(for: initialSnapshot, client: client) else {
                // Skipped or cancelled batch; connection itself remained healthy unless cancelled.
                if let idx = indexOfItem(id: taskID), items[idx].status == .skipped {
                    shouldRecycleWorker = true
                }
                return
            }

            let options = TransferOptions(
                resumeFromOffset: preparedItem.resumeOffset,
                preservePermissions: preparedItem.preservePermissions
            )

            do {
                switch preparedItem.direction {
                case .upload:
                    let parentDir = RemotePath.parent(of: preparedItem.remotePath)
                    if parentDir != "/" && parentDir != "." {
                        try? await client.mkdirRecursive(parentDir)
                    }
                    try await client.uploadFile(
                        localURL: preparedItem.localURL,
                        remotePath: preparedItem.remotePath,
                        options: options
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.enqueueProgress(id: taskID, progress: progress)
                        }
                    }

                case .download:
                    try await client.downloadFile(
                        remotePath: preparedItem.remotePath,
                        localURL: preparedItem.localURL,
                        options: options
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.enqueueProgress(id: taskID, progress: progress)
                        }
                    }
                }

                pendingProgress.removeValue(forKey: taskID)
                guard let idx = indexOfItem(id: taskID) else { return }
                if items[idx].status == .running {
                    items[idx].bytesTransferred = max(items[idx].bytesTransferred, items[idx].totalBytes)
                    items[idx].bytesPerSecond = 0
                    items[idx].status = .completed
                    shouldRecycleWorker = true
                    notifyCompletion(sessionID: items[idx].sessionID, direction: items[idx].direction)
                }
                return
            } catch {
                pendingProgress.removeValue(forKey: taskID)
                guard let idx = indexOfItem(id: taskID) else { return }
                // Preserve paused/cancelled status set externally before cancellation unwound.
                if items[idx].status == .paused || items[idx].status == .cancelled {
                    return
                }
                if error is CancellationError || (error as? FileTransferError) == .cancelled {
                    items[idx].status = .cancelled
                    items[idx].bytesPerSecond = 0
                    return
                }

                let isStalePooledError = attempt == 0 && usedPooledWorker && Self.isReconnectableError(error)
                if isStalePooledError {
                    let stale = client
                    workerClient = nil
                    Task { await stale.disconnect() }
                    do {
                        workerClient = try await acquireWorker(forceFresh: true)
                        continue
                    } catch {
                        markFailed(id: taskID, error: error)
                        return
                    }
                }

                markFailed(id: taskID, error: error)
                return
            }
        }
    }

    private func scheduleWorkerCleanup(for key: WorkerPoolKey) {
        workerCleanupTasks[key]?.cancel()
        let timeout = workerIdleTimeout
        workerCleanupTasks[key] = Task { [weak self] in
            let ns = UInt64((timeout * 1_000_000_000).rounded())
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.workerCleanupTasks.removeValue(forKey: key)
                guard let staleClients = self.idleWorkers.removeValue(forKey: key) else { return }
                for client in staleClients {
                    Task { await client.disconnect() }
                }
            }
        }
    }

    private static func isReconnectableError(_ error: Error) -> Bool {
        if let transferError = error as? FileTransferError {
            switch transferError {
            case .unexpectedEOF, .connectionFailed:
                return true
            default:
                return false
            }
        }
        return false
    }

    private func resolveConflictAndPrepare(
        for snapshot: TransferTaskItem,
        client: any RemoteFileSystemClient
    ) async -> TransferTaskItem? {
        var working = snapshot

        // Explicit resume offset (e.g., user clicked Resume/Retry) skips conflict prompt.
        if working.resumeOffset > 0 {
            return working
        }

        switch working.direction {
        case .upload:
            guard let existingAttrs = try? await client.stat(working.remotePath) else {
                return working
            }
            let destSize = existingAttrs.size ?? 0
            let destMtime = existingAttrs.modifiedAt
            let canResume = working.protocolKind == .sftp && destSize > 0 && destSize < working.totalBytes
            let prompt = TransferConflictPrompt(
                batchID: working.batchID,
                direction: .upload,
                fileName: working.fileName,
                sourceSize: working.totalBytes,
                sourceModifiedAt: working.sourceModifiedAt,
                destinationSize: destSize,
                destinationModifiedAt: destMtime,
                canResume: canResume
            )

            let resolution = await obtainResolution(for: prompt)
            switch resolution {
            case .overwrite:
                return working
            case .skip:
                markSkipped(id: working.id)
                return nil
            case .rename:
                let parentDir = RemotePath.parent(of: working.remotePath)
                let existingEntries = (try? await client.listDirectory(at: parentDir, resolveSymlinks: false)) ?? []
                let existingNames = Set(existingEntries.map(\.name))
                let uniquePath = LocalFileSystemService.resolveUniqueRemotePath(working.remotePath, existingNames: existingNames)
                working.remotePath = uniquePath
                updateRemotePath(id: working.id, path: uniquePath)
                return working
            case .resume:
                if canResume {
                    working.resumeOffset = destSize
                    updateResumeOffset(id: working.id, offset: destSize)
                }
                return working
            case .cancelBatch:
                cancelBatch(working.batchID)
                return nil
            }

        case .download:
            let localInfo = LocalFileSystemService.fileInfo(at: working.localURL)
            guard localInfo.exists else {
                return working
            }
            let canResume = working.protocolKind == .sftp && localInfo.size > 0 && localInfo.size < working.totalBytes
            let prompt = TransferConflictPrompt(
                batchID: working.batchID,
                direction: .download,
                fileName: working.fileName,
                sourceSize: working.totalBytes,
                sourceModifiedAt: working.sourceModifiedAt,
                destinationSize: localInfo.size,
                destinationModifiedAt: localInfo.modifiedAt,
                canResume: canResume
            )

            let resolution = await obtainResolution(for: prompt)
            switch resolution {
            case .overwrite:
                return working
            case .skip:
                markSkipped(id: working.id)
                return nil
            case .rename:
                let uniqueURL = LocalFileSystemService.resolveUniqueURL(for: working.localURL)
                working.localURL = uniqueURL
                updateLocalURL(id: working.id, url: uniqueURL)
                return working
            case .resume:
                if canResume {
                    working.resumeOffset = localInfo.size
                    updateResumeOffset(id: working.id, offset: localInfo.size)
                }
                return working
            case .cancelBatch:
                cancelBatch(working.batchID)
                return nil
            }
        }
    }

    private func obtainResolution(for prompt: TransferConflictPrompt) async -> TransferConflictResolution {
        if cancelledBatches.contains(prompt.batchID) {
            return .cancelBatch
        }
        if let batchRule = batchOverrides[prompt.batchID] {
            return batchRule
        }

        switch defaultConflictPolicy {
        case .overwrite:
            return .overwrite
        case .skip:
            return .skip
        case .rename:
            return .rename
        case .overwriteIfNewer:
            if let srcTime = prompt.sourceModifiedAt, let dstTime = prompt.destinationModifiedAt {
                return srcTime > dstTime ? .overwrite : .skip
            }
            return .overwrite
        case .ask:
            break
        }

        // Serialize conflict prompts so concurrent workers present one modal at a time.
        if isConflictDialogBusy {
            await withCheckedContinuation { continuation in
                waitingConflictResolvers.append(continuation)
            }
        }
        isConflictDialogBusy = true
        defer {
            isConflictDialogBusy = false
            if !waitingConflictResolvers.isEmpty {
                let next = waitingConflictResolvers.removeFirst()
                next.resume()
            }
        }

        // Re-check batch override in case the previous dialog answered "Apply to all".
        if cancelledBatches.contains(prompt.batchID) {
            return .cancelBatch
        }
        if let batchRule = batchOverrides[prompt.batchID] {
            return batchRule
        }

        let (resolution, applyToBatch): (TransferConflictResolution, Bool)
        if let customConflictResolver {
            (resolution, applyToBatch) = await customConflictResolver(prompt)
        } else {
            (resolution, applyToBatch) = await withCheckedContinuation { continuation in
                self.pendingConflictContinuation = continuation
                self.activeConflictPrompt = prompt
            }
        }

        if resolution == .cancelBatch {
            cancelledBatches.insert(prompt.batchID)
            return .cancelBatch
        }
        if applyToBatch {
            batchOverrides[prompt.batchID] = resolution
        }
        return resolution
    }

    private func collectDownloadEntry(
        _ entry: RemoteFileEntry,
        localTarget: URL,
        browsingClient: (any RemoteFileSystemClient)?,
        activeAncestors: inout Set<String>,
        into result: inout [(remotePath: String, localURL: URL, meta: RemoteFileEntry)]
    ) async {
        if entry.isNavigableDirectory {
            guard let browsingClient else { return }
            let canonical = (try? await browsingClient.realpath(entry.path)) ?? entry.path
            if activeAncestors.contains(canonical) {
                return
            }

            try? FileManager.default.createDirectory(at: localTarget, withIntermediateDirectories: true)
            activeAncestors.insert(canonical)
            defer { activeAncestors.remove(canonical) }

            let children = (try? await browsingClient.listDirectory(at: entry.path, resolveSymlinks: true)) ?? []
            for child in children {
                await collectDownloadEntry(
                    child,
                    localTarget: localTarget.appendingPathComponent(child.name),
                    browsingClient: browsingClient,
                    activeAncestors: &activeAncestors,
                    into: &result
                )
            }
        } else {
            result.append((remotePath: entry.path, localURL: localTarget, meta: entry))
        }
    }

    private func cancelBatch(_ batchID: UUID) {
        cancelledBatches.insert(batchID)
        for idx in items.indices where items[idx].batchID == batchID && items[idx].status.isActive {
            items[idx].status = .cancelled
            items[idx].bytesPerSecond = 0
            let id = items[idx].id
            runningTasks[id]?.cancel()
            runningTasks.removeValue(forKey: id)
        }
    }

    private func enqueueProgress(id: UUID, progress: TransferProgress) {
        pendingProgress[id] = progress
        guard progressFlushWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.progressFlushWorkItem = nil
            self.flushPendingProgressIfNeeded()
        }
        progressFlushWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + progressFlushInterval, execute: workItem)
    }

    private func flushPendingProgressIfNeeded() {
        guard !pendingProgress.isEmpty else { return }
        let batch = pendingProgress
        pendingProgress.removeAll(keepingCapacity: true)

        // Mutate a local copy and assign once so SwiftUI receives a single @Published event.
        var updated = items
        var didChange = false
        for (id, progress) in batch {
            guard let idx = updated.firstIndex(where: { $0.id == id }),
                  updated[idx].status == .running else {
                continue
            }
            updated[idx].bytesTransferred = progress.bytesTransferred
            updated[idx].totalBytes = max(updated[idx].totalBytes, progress.totalBytes)
            updated[idx].bytesPerSecond = progress.bytesPerSecond
            didChange = true
        }
        if didChange {
            items = updated
        }
    }

    private func updateRemotePath(id: UUID, path: String) {
        guard let idx = indexOfItem(id: id) else { return }
        items[idx].remotePath = path
    }

    private func updateLocalURL(id: UUID, url: URL) {
        guard let idx = indexOfItem(id: id) else { return }
        items[idx].localURL = url
    }

    private func updateResumeOffset(id: UUID, offset: UInt64) {
        guard let idx = indexOfItem(id: id) else { return }
        items[idx].resumeOffset = offset
        items[idx].bytesTransferred = offset
    }

    private func markSkipped(id: UUID) {
        guard let idx = indexOfItem(id: id) else { return }
        items[idx].status = .skipped
        items[idx].bytesPerSecond = 0
    }

    private func markFailed(id: UUID, error: Error) {
        guard let idx = indexOfItem(id: id) else { return }
        items[idx].status = .failed(error.localizedDescription)
        items[idx].bytesPerSecond = 0
    }

    private func notifyCompletion(sessionID: UUID, direction: TransferDirection) {
        let key = CompletionKey(sessionID: sessionID, direction: direction)
        pendingCompletionWorkItems[key]?.cancel()
        pendingCompletionWorkItems.removeValue(forKey: key)

        // If the session's queue is completely drained, refresh immediately so the pane stays crisp.
        if !hasActiveTransfers(for: sessionID) || completionDebounceInterval <= 0 {
            postCompletionNotification(sessionID: sessionID, direction: direction)
            return
        }

        // Otherwise coalesce bursts of small-file completions via trailing-edge debounce.
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingCompletionWorkItems.removeValue(forKey: key)
            self.postCompletionNotification(sessionID: sessionID, direction: direction)
        }
        pendingCompletionWorkItems[key] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + completionDebounceInterval, execute: workItem)
    }

    private func postCompletionNotification(sessionID: UUID, direction: TransferDirection) {
        NotificationCenter.default.post(
            name: Self.transferDidCompleteNotification,
            object: nil,
            userInfo: [
                "sessionID": sessionID,
                "direction": direction.rawValue,
            ]
        )
    }

    private func indexOfItem(id: UUID) -> Int? {
        items.firstIndex { $0.id == id }
    }

    private func itemSnapshot(id: UUID) -> TransferTaskItem? {
        guard let idx = indexOfItem(id: id) else { return nil }
        return items[idx]
    }
}
