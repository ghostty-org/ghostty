import Foundation
import OSLog

enum TransferConflictPolicy: String, CaseIterable, Codable, Sendable {
    case ask
    case overwrite
    case skip
    case rename
    case overwriteIfNewer

    var displayName: String {
        switch self {
        case .ask: return "询问"
        case .overwrite: return "覆盖"
        case .skip: return "跳过"
        case .rename: return "自动重命名"
        case .overwriteIfNewer: return "仅覆盖较旧文件"
        }
    }
}

struct DirectoryBookmark: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var localPath: String?
    var remotePath: String?

    init(
        id: UUID = UUID(),
        name: String,
        localPath: String? = nil,
        remotePath: String? = nil
    ) {
        self.id = id
        self.name = name
        self.localPath = localPath
        self.remotePath = remotePath
    }
}

struct HostDirectoryState: Codable, Equatable, Sendable {
    var lastLocalPath: String?
    var lastRemotePath: String?
    var bookmarks: [DirectoryBookmark]

    init(
        lastLocalPath: String? = nil,
        lastRemotePath: String? = nil,
        bookmarks: [DirectoryBookmark] = []
    ) {
        self.lastLocalPath = lastLocalPath
        self.lastRemotePath = lastRemotePath
        self.bookmarks = bookmarks
    }
}

struct FileTransferStateData: Codable, Equatable, Sendable {
    var hostStates: [String: HostDirectoryState]
    var defaultConflictPolicy: TransferConflictPolicy
    var maxConcurrentTransfers: Int
    var showLocalHiddenFiles: Bool
    var showRemoteHiddenFiles: Bool
    var preferredEditorPath: String?

    init(
        hostStates: [String: HostDirectoryState] = [:],
        defaultConflictPolicy: TransferConflictPolicy = .ask,
        maxConcurrentTransfers: Int = 3,
        showLocalHiddenFiles: Bool = false,
        showRemoteHiddenFiles: Bool = true,
        preferredEditorPath: String? = nil
    ) {
        self.hostStates = hostStates
        self.defaultConflictPolicy = defaultConflictPolicy
        self.maxConcurrentTransfers = max(1, min(maxConcurrentTransfers, 8))
        self.showLocalHiddenFiles = showLocalHiddenFiles
        self.showRemoteHiddenFiles = showRemoteHiddenFiles
        self.preferredEditorPath = preferredEditorPath
    }
}

@MainActor
final class FileTransferPreferencesStore: ObservableObject {
    static let shared = FileTransferPreferencesStore(saveDebounceInterval: 0.6)

    nonisolated private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.mitchellh.ghostty",
        category: "FileTransferPreferencesStore"
    )
    private static let ioQueue = DispatchQueue(label: "com.mitchellh.ghostty.file-transfer-prefs-io", qos: .utility)

    @Published var data: FileTransferStateData

    let fileURL: URL
    private let saveDebounceInterval: TimeInterval
    private var pendingSaveWorkItem: DispatchWorkItem?
    private var hasPendingSave = false

    static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("com.mitchellh.ghostty", isDirectory: true)
            .appendingPathComponent("file_transfer_state.json", isDirectory: false)
    }

    init(fileURL: URL? = nil, saveDebounceInterval: TimeInterval = 0) {
        self.fileURL = fileURL ?? Self.defaultFileURL
        self.saveDebounceInterval = max(0, saveDebounceInterval)
        self.data = Self.load(from: self.fileURL)
    }

    func hostKey(for endpoint: SFTPEndpoint) -> String {
        if let id = endpoint.hostID {
            return id.uuidString
        }
        let user = endpoint.host.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let host = endpoint.host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = endpoint.host.port
        return user.isEmpty ? "\(host):\(port)" : "\(user)@\(host):\(port)"
    }

    func state(for hostKey: String) -> HostDirectoryState {
        data.hostStates[hostKey] ?? HostDirectoryState()
    }

    func updateLastLocalPath(_ path: String, for hostKey: String) {
        var hostState = data.hostStates[hostKey] ?? HostDirectoryState()
        guard hostState.lastLocalPath != path else { return }
        hostState.lastLocalPath = path
        data.hostStates[hostKey] = hostState
        save()
    }

    func updateLastRemotePath(_ path: String, for hostKey: String) {
        var hostState = data.hostStates[hostKey] ?? HostDirectoryState()
        guard hostState.lastRemotePath != path else { return }
        hostState.lastRemotePath = path
        data.hostStates[hostKey] = hostState
        save()
    }

    func setConflictPolicy(_ policy: TransferConflictPolicy) {
        guard data.defaultConflictPolicy != policy else { return }
        data.defaultConflictPolicy = policy
        save()
    }

    func setMaxConcurrentTransfers(_ count: Int) {
        let clamped = max(1, min(count, 8))
        guard data.maxConcurrentTransfers != clamped else { return }
        data.maxConcurrentTransfers = clamped
        save()
    }

    func setShowLocalHiddenFiles(_ show: Bool) {
        guard data.showLocalHiddenFiles != show else { return }
        data.showLocalHiddenFiles = show
        save()
    }

    func setShowRemoteHiddenFiles(_ show: Bool) {
        guard data.showRemoteHiddenFiles != show else { return }
        data.showRemoteHiddenFiles = show
        save()
    }

    func bookmarks(for hostKey: String) -> [DirectoryBookmark] {
        data.hostStates[hostKey]?.bookmarks ?? []
    }

    func addBookmark(_ bookmark: DirectoryBookmark, for hostKey: String) {
        var hostState = data.hostStates[hostKey] ?? HostDirectoryState()
        hostState.bookmarks.append(bookmark)
        data.hostStates[hostKey] = hostState
        save()
    }

    func removeBookmark(id: UUID, for hostKey: String) {
        guard var hostState = data.hostStates[hostKey] else { return }
        hostState.bookmarks.removeAll { $0.id == id }
        data.hostStates[hostKey] = hostState
        save()
    }

    func setPreferredEditorPath(_ path: String?) {
        let normalized = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalValue = (normalized?.isEmpty == false) ? normalized : nil
        guard data.preferredEditorPath != finalValue else { return }
        data.preferredEditorPath = finalValue
        save()
    }

    func save() {
        if saveDebounceInterval <= 0 {
            pendingSaveWorkItem?.cancel()
            pendingSaveWorkItem = nil
            hasPendingSave = false
            Self.writeData(data, to: fileURL)
            return
        }

        hasPendingSave = true
        pendingSaveWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingSaveWorkItem = nil
            guard self.hasPendingSave else { return }
            self.hasPendingSave = false
            let snapshot = self.data
            let url = self.fileURL
            Self.ioQueue.async {
                Self.writeData(snapshot, to: url)
            }
        }
        pendingSaveWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + saveDebounceInterval, execute: workItem)
    }

    /// Cancels any debounced save and writes pending preferences synchronously (called on app exit).
    func flushPendingSaveSynchronously() {
        pendingSaveWorkItem?.cancel()
        pendingSaveWorkItem = nil
        guard hasPendingSave else { return }
        hasPendingSave = false
        let snapshot = data
        let url = fileURL
        Self.ioQueue.sync {
            Self.writeData(snapshot, to: url)
        }
    }

    nonisolated private static func writeData(_ data: FileTransferStateData, to fileURL: URL) {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let encoded = try encoder.encode(data)
            try encoded.write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("Failed to save file_transfer_state.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func load(from url: URL) -> FileTransferStateData {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return FileTransferStateData()
        }
        do {
            let raw = try Data(contentsOf: url)
            return try JSONDecoder().decode(FileTransferStateData.self, from: raw)
        } catch {
            Self.logger.error("Failed to load file_transfer_state.json: \(error.localizedDescription, privacy: .public)")
            return FileTransferStateData()
        }
    }
}
