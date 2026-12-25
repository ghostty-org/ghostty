import Foundation
import OSLog

/// Persistent store for the bottom quick command button bar groups (`button_bars.json`).
@MainActor
final class ButtonBarStore: ObservableObject {
    static let shared = ButtonBarStore(saveDebounceInterval: 0.6)

    nonisolated private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.mitchellh.ghostty",
        category: "ButtonBarStore"
    )
    private static let ioQueue = DispatchQueue(label: "com.mitchellh.ghostty.button-bar-store-io", qos: .utility)

    @Published private(set) var library: ButtonBarLibrary
    @Published var selectedGroupID: UUID?

    let fileURL: URL
    private let saveDebounceInterval: TimeInterval
    private var pendingSaveWorkItem: DispatchWorkItem?
    private var hasPendingSave = false

    static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("com.mitchellh.ghostty", isDirectory: true)
            .appendingPathComponent("button_bars.json", isDirectory: false)
    }

    init(fileURL: URL? = nil, saveDebounceInterval: TimeInterval = 0) {
        self.fileURL = fileURL ?? Self.defaultFileURL
        self.saveDebounceInterval = max(0, saveDebounceInterval)
        let loaded = Self.load(from: self.fileURL)
        self.library = loaded
        self.selectedGroupID = loaded.groups.first?.id
    }

    var selectedGroup: ButtonBarGroup? {
        if let selectedGroupID,
           let match = library.groups.first(where: { $0.id == selectedGroupID }) {
            return match
        }
        return library.groups.first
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

    nonisolated private static func writeLibrary(_ library: ButtonBarLibrary, to fileURL: URL) {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(library)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("Failed to save button_bars.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    @discardableResult
    func addGroup(name: String) -> ButtonBarGroup {
        let group = ButtonBarGroup(name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "新分组" : name)
        library.groups.append(group)
        selectedGroupID = group.id
        save()
        return group
    }

    func deleteGroup(id: UUID) {
        library.groups.removeAll { $0.id == id }
        if selectedGroupID == id {
            selectedGroupID = library.groups.first?.id
        }
        save()
    }

    func addButton(_ button: QuickCommandButton, toGroup groupID: UUID) {
        guard let idx = library.groups.firstIndex(where: { $0.id == groupID }) else { return }
        library.groups[idx].buttons.append(button)
        save()
    }

    func updateButton(_ button: QuickCommandButton, inGroup groupID: UUID) {
        guard let gIdx = library.groups.firstIndex(where: { $0.id == groupID }),
              let bIdx = library.groups[gIdx].buttons.firstIndex(where: { $0.id == button.id }) else {
            return
        }
        library.groups[gIdx].buttons[bIdx] = button
        save()
    }

    func deleteButton(id: UUID, inGroup groupID: UUID) {
        guard let gIdx = library.groups.firstIndex(where: { $0.id == groupID }) else { return }
        library.groups[gIdx].buttons.removeAll { $0.id == id }
        save()
    }

    private static func load(from url: URL) -> ButtonBarLibrary {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ButtonBarLibrary.self, from: data),
              !decoded.groups.isEmpty else {
            return ButtonBarLibrary()
        }
        return decoded
    }
}
