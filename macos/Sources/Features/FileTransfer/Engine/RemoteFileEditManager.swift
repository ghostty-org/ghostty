import Foundation
import AppKit
import CryptoKit
import Darwin

struct TrackedRemoteEdit: Identifiable, Sendable, Equatable {
    let id: UUID
    let sessionID: UUID
    let remotePath: String
    let fileName: String
    let localTempDir: URL
    let localFileURL: URL
    var lastUploadedSHA256: Data
    var lastKnownRemoteMtime: Date?
    var lastUploadedAt: Date?
    var isUploading: Bool
    var lastError: String?

    init(
        id: UUID = UUID(),
        sessionID: UUID,
        remotePath: String,
        fileName: String,
        localTempDir: URL,
        localFileURL: URL,
        lastUploadedSHA256: Data,
        lastKnownRemoteMtime: Date? = nil,
        lastUploadedAt: Date? = nil,
        isUploading: Bool = false,
        lastError: String? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.remotePath = remotePath
        self.fileName = fileName
        self.localTempDir = localTempDir
        self.localFileURL = localFileURL
        self.lastUploadedSHA256 = lastUploadedSHA256
        self.lastKnownRemoteMtime = lastKnownRemoteMtime
        self.lastUploadedAt = lastUploadedAt
        self.isUploading = isUploading
        self.lastError = lastError
    }
}

typealias RemoteEditConflictConfirm = @MainActor (_ fileName: String, _ remoteMtime: Date?, _ expectedMtime: Date?) -> Bool
typealias RemoteEditClientProvider = @MainActor (UUID) -> (any RemoteFileSystemClient)?

@MainActor
final class RemoteFileEditManager: ObservableObject {
    static let shared = RemoteFileEditManager()

    @Published private(set) var trackedEdits: [TrackedRemoteEdit] = []

    let tempRootURL: URL
    private let debounceInterval: TimeInterval
    private let preferencesStore: FileTransferPreferencesStore
    private let conflictConfirm: RemoteEditConflictConfirm
    private var clientProvider: RemoteEditClientProvider?

    private struct LocalFileStat: Equatable {
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let inode: UInt64
    }

    private var watchers: [UUID: DispatchSourceFileSystemObject] = [:]
    private var fileWatchers: [UUID: DispatchSourceFileSystemObject] = [:]
    private var debounceWorkItems: [UUID: DispatchWorkItem] = [:]
    private var fallbackClients: [UUID: any RemoteFileSystemClient] = [:]
    private var lastLocalStats: [UUID: LocalFileStat] = [:]

    init(
        tempRootURL: URL? = nil,
        debounceInterval: TimeInterval = 0.35,
        preferencesStore: FileTransferPreferencesStore? = nil,
        conflictConfirm: RemoteEditConflictConfirm? = nil,
        clientProvider: RemoteEditClientProvider? = nil
    ) {
        self.tempRootURL = tempRootURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-sftp-edit", isDirectory: true)
        self.debounceInterval = debounceInterval
        self.preferencesStore = preferencesStore ?? .shared
        self.conflictConfirm = conflictConfirm ?? Self.defaultConflictConfirm
        self.clientProvider = clientProvider
    }

    func setClientProvider(_ provider: @escaping RemoteEditClientProvider) {
        self.clientProvider = provider
    }

    func trackedEdits(for sessionID: UUID) -> [TrackedRemoteEdit] {
        trackedEdits.filter { $0.sessionID == sessionID }
    }

    /// Strips path separators and null bytes and prevents `.` / `..` traversal for temp filenames.
    static func sanitizedLocalFileName(_ rawName: String) -> String {
        let cleaned = rawName
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\\", with: "/")
        let leaf = cleaned
            .split(separator: "/")
            .last
            .map(String.init) ?? ""
        let trimmed = leaf.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." || trimmed == ".." {
            return "remote-file"
        }
        return trimmed
    }

    @discardableResult
    func openForEditing(
        entry: RemoteFileEntry,
        sessionID: UUID,
        client: any RemoteFileSystemClient,
        editorAppURL: URL? = nil,
        openWithWorkspace: Bool = true
    ) async throws -> TrackedRemoteEdit {
        fallbackClients[sessionID] = client

        if let existing = trackedEdits.first(where: { $0.sessionID == sessionID && $0.remotePath == entry.path }) {
            if openWithWorkspace {
                openLocalFile(existing.localFileURL, preferredAppURL: editorAppURL)
            }
            return existing
        }

        let editID = UUID()
        let tempDir = tempRootURL
            .appendingPathComponent(sessionID.uuidString, isDirectory: true)
            .appendingPathComponent(editID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let safeName = Self.sanitizedLocalFileName(entry.name)
        let localFileURL = tempDir.appendingPathComponent(safeName, isDirectory: false)
        try await client.downloadFile(
            remotePath: entry.path,
            localURL: localFileURL,
            options: TransferOptions(),
            onProgress: nil
        )

        let initialStat = Self.statLocalFile(at: localFileURL)
        let initialHash = try await Task.detached(priority: .utility) {
            try Self.streamingSHA256(at: localFileURL)
        }.value
        let currentStat = try? await client.stat(entry.path)
        let remoteMtime = currentStat?.modifiedAt ?? entry.modifiedAt

        let tracked = TrackedRemoteEdit(
            id: editID,
            sessionID: sessionID,
            remotePath: entry.path,
            fileName: entry.name,
            localTempDir: tempDir,
            localFileURL: localFileURL,
            lastUploadedSHA256: initialHash,
            lastKnownRemoteMtime: remoteMtime
        )

        lastLocalStats[editID] = initialStat
        trackedEdits.append(tracked)
        startDirectoryWatcher(for: tracked)
        startFileWatcher(for: editID, fileURL: localFileURL)

        if openWithWorkspace {
            openLocalFile(localFileURL, preferredAppURL: editorAppURL)
        }

        return tracked
    }

    func forceUploadNow(id: UUID) async {
        await uploadIfChanged(id: id, force: true)
    }

    func stopTracking(id: UUID) {
        debounceWorkItems[id]?.cancel()
        debounceWorkItems.removeValue(forKey: id)

        if let source = watchers.removeValue(forKey: id) {
            source.cancel()
        }
        if let fileSource = fileWatchers.removeValue(forKey: id) {
            fileSource.cancel()
        }
        lastLocalStats.removeValue(forKey: id)

        if let idx = trackedEdits.firstIndex(where: { $0.id == id }) {
            let dir = trackedEdits[idx].localTempDir
            trackedEdits.remove(at: idx)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    func cleanupSession(sessionID: UUID) {
        let matchingIDs = trackedEdits.filter { $0.sessionID == sessionID }.map(\.id)
        for id in matchingIDs {
            stopTracking(id: id)
        }
        fallbackClients.removeValue(forKey: sessionID)
        let sessionDir = tempRootURL.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: sessionDir)
    }

    static func candidateEditors(for fileURL: URL) -> [URL] {
        NSWorkspace.shared.urlsForApplications(toOpen: fileURL)
    }

    // MARK: - Watcher & Upload Logic

    private func startDirectoryWatcher(for tracked: TrackedRemoteEdit) {
        let fd = open(tracked.localTempDir.path, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .delete],
            queue: .global(qos: .utility)
        )
        let editID = tracked.id
        let fileURL = tracked.localFileURL

        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.trackedEdits.contains(where: { $0.id == editID }) {
                    self.startFileWatcher(for: editID, fileURL: fileURL)
                }
                self.scheduleDebouncedUploadCheck(for: editID)
            }
        }
        source.setCancelHandler {
            close(fd)
        }

        watchers[editID] = source
        source.resume()
    }

    private func startFileWatcher(for editID: UUID, fileURL: URL) {
        if let previous = fileWatchers.removeValue(forKey: editID) {
            previous.cancel()
        }

        let fd = open(fileURL.path, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .rename, .delete],
            queue: .global(qos: .utility)
        )

        source.setEventHandler { [weak self, weak source] in
            let flags = source?.data ?? []
            Task { @MainActor [weak self] in
                guard let self else { return }
                if flags.contains(.rename) || flags.contains(.delete) {
                    if self.trackedEdits.contains(where: { $0.id == editID }) {
                        self.startFileWatcher(for: editID, fileURL: fileURL)
                    }
                }
                self.scheduleDebouncedUploadCheck(for: editID)
            }
        }
        source.setCancelHandler {
            close(fd)
        }

        fileWatchers[editID] = source
        source.resume()
    }

    private func scheduleDebouncedUploadCheck(for editID: UUID) {
        debounceWorkItems[editID]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                await self?.uploadIfChanged(id: editID, force: false)
            }
        }
        debounceWorkItems[editID] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + debounceInterval, execute: item)
    }

    private func uploadIfChanged(id: UUID, force: Bool) async {
        guard let idx = trackedEdits.firstIndex(where: { $0.id == id }) else { return }
        let edit = trackedEdits[idx]
        guard !edit.isUploading else { return }

        guard let currentStat = Self.statLocalFile(at: edit.localFileURL) else {
            return
        }
        if !force, let previousStat = lastLocalStats[id], previousStat == currentStat {
            return
        }

        let fileURL = edit.localFileURL
        guard let currentHash = try? await Task.detached(priority: .utility, operation: {
            try Self.streamingSHA256(at: fileURL)
        }).value else {
            return
        }

        // Re-check tracking state after awaiting background hash.
        guard let refreshedIdx = trackedEdits.firstIndex(where: { $0.id == id }) else { return }
        if !force && currentHash == trackedEdits[refreshedIdx].lastUploadedSHA256 {
            lastLocalStats[id] = currentStat
            return
        }

        guard let client = clientProvider?(edit.sessionID) ?? fallbackClients[edit.sessionID] else {
            trackedEdits[refreshedIdx].lastError = "会话已断开，无法自动回传。"
            return
        }

        trackedEdits[refreshedIdx].isUploading = true
        trackedEdits[refreshedIdx].lastError = nil

        defer {
            if let doneIdx = trackedEdits.firstIndex(where: { $0.id == id }) {
                trackedEdits[doneIdx].isUploading = false
            }
        }

        // Check for concurrent remote edits before overwriting.
        if let expectedMtime = edit.lastKnownRemoteMtime,
           let currentRemoteAttrs = try? await client.stat(edit.remotePath),
           let remoteMtime = currentRemoteAttrs.modifiedAt,
           abs(remoteMtime.timeIntervalSince(expectedMtime)) > 2.0 {
            let shouldOverwrite = conflictConfirm(edit.fileName, remoteMtime, expectedMtime)
            guard shouldOverwrite else {
                if let cancelIdx = trackedEdits.firstIndex(where: { $0.id == id }) {
                    trackedEdits[cancelIdx].lastError = "检测到远程文件已被修改，已取消自动回传。"
                }
                return
            }
        }

        do {
            try await client.uploadFile(
                localURL: edit.localFileURL,
                remotePath: edit.remotePath,
                options: TransferOptions(),
                onProgress: nil
            )
            let updatedMtime = (try? await client.stat(edit.remotePath))?.modifiedAt
            if let updatedIdx = trackedEdits.firstIndex(where: { $0.id == id }) {
                trackedEdits[updatedIdx].lastUploadedSHA256 = currentHash
                trackedEdits[updatedIdx].lastKnownRemoteMtime = updatedMtime
                trackedEdits[updatedIdx].lastUploadedAt = Date()
                trackedEdits[updatedIdx].lastError = nil
                lastLocalStats[id] = currentStat
            }
            NotificationCenter.default.post(
                name: TransferQueueManager.transferDidCompleteNotification,
                object: nil,
                userInfo: [
                    "sessionID": edit.sessionID,
                    "direction": TransferDirection.upload.rawValue,
                ]
            )
        } catch {
            if let errIdx = trackedEdits.firstIndex(where: { $0.id == id }) {
                trackedEdits[errIdx].lastError = error.localizedDescription
            }
        }
    }

    private func openLocalFile(_ localFileURL: URL, preferredAppURL: URL?) {
        let appURL: URL?
        if let preferredAppURL {
            appURL = preferredAppURL
        } else if let savedEditor = preferencesStore.data.preferredEditorPath,
                  FileManager.default.fileExists(atPath: savedEditor) {
            appURL = URL(fileURLWithPath: savedEditor)
        } else {
            appURL = nil
        }

        if let appURL {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([localFileURL], withApplicationAt: appURL, configuration: config)
        } else {
            NSWorkspace.shared.open(localFileURL)
        }
    }

    private static let defaultConflictConfirm: RemoteEditConflictConfirm = { fileName, remoteMtime, expectedMtime in
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "远程文件已被修改"
        let expectedStr = expectedMtime.map { formatter.string(from: $0) } ?? "未知"
        let remoteStr = remoteMtime.map { formatter.string(from: $0) } ?? "未知"
        alert.informativeText = """
        文件「\(fileName)」在你编辑期间已被其他人或进程修改。

        上次下载/上传时间：\(expectedStr)
        当前远程修改时间：\(remoteStr)

        是否仍用本地修改覆盖远程文件？
        """
        alert.addButton(withTitle: "仍覆盖远程文件")
        alert.addButton(withTitle: "取消本次上传")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func statLocalFile(at url: URL) -> LocalFileStat? {
        var st = Darwin.stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return LocalFileStat(
            size: Int64(st.st_size),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            inode: UInt64(st.st_ino)
        )
    }

    nonisolated private static func streamingSHA256(at url: URL) throws -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw FileTransferError.localIOError("Cannot open \(url.path) for hashing.")
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize())
    }
}
