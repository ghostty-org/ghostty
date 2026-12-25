import Foundation
import OSLog

/// Persistent store for the Session Manager host tree and proxy profiles.
@MainActor
final class SessionStore: ObservableObject {
    static let shared = SessionStore(saveDebounceInterval: 0.6)

    nonisolated private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.mitchellh.ghostty",
        category: "SessionStore"
    )
    private static let ioQueue = DispatchQueue(label: "com.mitchellh.ghostty.session-store-io", qos: .utility)

    @Published private(set) var library: SessionLibrary {
        didSet {
            hostCount = Self.countHosts(in: library.root)
        }
    }
    @Published private(set) var hostCount: Int
    /// Incremented only on structural/display mutations (not `recordConnection` timestamp updates).
    @Published private(set) var displayStructureVersion: UInt64 = 0

    let fileURL: URL
    private let saveDebounceInterval: TimeInterval
    private var pendingSaveWorkItem: DispatchWorkItem?
    private var hasPendingSave = false

    static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("com.mitchellh.ghostty", isDirectory: true)
            .appendingPathComponent("sessions.json", isDirectory: false)
    }

    init(fileURL: URL? = nil, saveDebounceInterval: TimeInterval = 0) {
        self.fileURL = fileURL ?? Self.defaultFileURL
        self.saveDebounceInterval = max(0, saveDebounceInterval)
        let loaded = Self.loadLibrary(from: self.fileURL)
        self.library = loaded
        self.hostCount = Self.countHosts(in: loaded.root)
    }

    // MARK: - Persistence

    func reload() {
        pendingSaveWorkItem?.cancel()
        pendingSaveWorkItem = nil
        hasPendingSave = false
        library = Self.loadLibrary(from: fileURL)
        displayStructureVersion &+= 1
    }

    func save() {
        if saveDebounceInterval <= 0 {
            pendingSaveWorkItem?.cancel()
            pendingSaveWorkItem = nil
            hasPendingSave = false
            Self.writeLibrary(library, to: fileURL)
            return
        }

        hasPendingSave = true
        pendingSaveWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingSaveWorkItem = nil
            guard self.hasPendingSave else { return }
            self.hasPendingSave = false
            let snapshot = self.library
            let url = self.fileURL
            Self.ioQueue.async {
                Self.writeLibrary(snapshot, to: url)
            }
        }
        pendingSaveWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + saveDebounceInterval, execute: workItem)
    }

    /// Cancels any debounced save and writes pending changes synchronously (called on app exit).
    func flushPendingSaveSynchronously() {
        pendingSaveWorkItem?.cancel()
        pendingSaveWorkItem = nil
        guard hasPendingSave else { return }
        hasPendingSave = false
        let snapshot = library
        let url = fileURL
        Self.ioQueue.sync {
            Self.writeLibrary(snapshot, to: url)
        }
    }

    nonisolated private static func writeLibrary(_ library: SessionLibrary, to fileURL: URL) {
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(library)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("Failed to save sessions.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func countHosts(in nodes: [SessionNode]) -> Int {
        var total = 0
        for node in nodes {
            switch node.kind {
            case .host:
                total += 1
            case let .folder(children):
                total += countHosts(in: children)
            }
        }
        return total
    }

    private static func loadLibrary(from url: URL) -> SessionLibrary {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return SessionLibrary()
        }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(SessionLibrary.self, from: data)
        } catch {
            Self.logger.error("Failed to load sessions.json: \(error.localizedDescription, privacy: .public)")
            return SessionLibrary()
        }
    }

    // MARK: - Node Operations

    @discardableResult
    func addHost(name: String, config: HostConfig, inFolder folderID: UUID? = nil) -> SessionNode {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmed.isEmpty ? (config.hostname.isEmpty ? "New Host" : config.hostname) : trimmed
        let node = SessionNode(name: displayName, kind: .host(config))
        library.insert(node, intoFolder: folderID)
        displayStructureVersion &+= 1
        save()
        return node
    }

    @discardableResult
    func addFolder(name: String, inFolder folderID: UUID? = nil) -> SessionNode {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let node = SessionNode(name: trimmed.isEmpty ? "New Folder" : trimmed, kind: .folder(children: []))
        library.insert(node, intoFolder: folderID)
        displayStructureVersion &+= 1
        save()
        return node
    }

    @discardableResult
    func updateNode(_ node: SessionNode) -> Bool {
        guard library.update(node) else { return false }
        displayStructureVersion &+= 1
        save()
        return true
    }

    @discardableResult
    func renameNode(id: UUID, to newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var existing = library.node(id: id) else { return false }
        existing.name = trimmed
        guard library.update(existing) else { return false }
        displayStructureVersion &+= 1
        save()
        return true
    }

    @discardableResult
    func duplicateHost(id: UUID) -> SessionNode? {
        guard let original = library.node(id: id),
              case let .host(config) = original.kind else {
            return nil
        }
        let parentID = library.parentFolderID(of: id)
        var copyConfig = config
        copyConfig.lastConnectedAt = nil
        let duplicate = SessionNode(name: "\(original.name) (Copy)", kind: .host(copyConfig))
        library.insert(duplicate, intoFolder: parentID)
        displayStructureVersion &+= 1
        save()
        return duplicate
    }

    @discardableResult
    func deleteNode(id: UUID) -> SessionNode? {
        let removed = library.remove(id: id)
        if removed != nil {
            displayStructureVersion &+= 1
            save()
        }
        return removed
    }

    @discardableResult
    func moveNode(id: UUID, toFolder targetFolderID: UUID?, at index: Int? = nil) -> Bool {
        guard library.move(nodeID: id, toFolder: targetFolderID, at: index) else {
            return false
        }
        displayStructureVersion &+= 1
        save()
        return true
    }

    func recordConnection(hostID: UUID) {
        recordConnections(hostIDs: [hostID])
    }

    func recordConnections(hostIDs: [UUID]) {
        guard !hostIDs.isEmpty else { return }
        let now = Date()
        var updatedAny = false
        var uniqueIDs = Set(hostIDs)
        var draft = library

        for hostID in uniqueIDs {
            guard var node = draft.node(id: hostID),
                  case var .host(config) = node.kind else {
                continue
            }
            config.lastConnectedAt = now
            node.kind = .host(config)
            if draft.update(node) {
                updatedAny = true
            }
        }
        uniqueIDs.removeAll()

        if updatedAny {
            library = draft
            save()
        }
    }

    // MARK: - Proxy Operations

    func addProxy(_ proxy: ProxyProfile) {
        library.proxies.append(proxy)
        save()
    }

    func updateProxy(_ proxy: ProxyProfile) {
        guard let idx = library.proxies.firstIndex(where: { $0.id == proxy.id }) else { return }
        library.proxies[idx] = proxy
        save()
    }

    func deleteProxy(id: UUID) {
        library.proxies.removeAll { $0.id == id }
        save()
    }
}
