import Foundation
import AppKit
import GhosttyKit

enum BroadcastScope: String, CaseIterable, Identifiable, Sendable {
    case allTabs
    case sameFolder
    case currentTab

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .allTabs: return "当前窗口全部 Tab"
        case .sameFolder: return "同分组 Tab"
        case .currentTab: return "仅当前 Tab"
        }
    }
}

/// Dispatches text or control sequences to multiple Ghostty tabs in the same `NSWindowTabGroup`.
@MainActor
final class BroadcastController {
    static func targetControllers(
        scope: BroadcastScope,
        from controller: TerminalController?,
        store: SessionStore = .shared
    ) -> [TerminalController] {
        guard let controller else { return [] }

        switch scope {
        case .currentTab:
            return [controller]

        case .allTabs:
            if let windows = controller.window?.tabGroup?.windows, !windows.isEmpty {
                let controllers = windows.compactMap { $0.windowController as? TerminalController }
                return controllers.isEmpty ? [controller] : controllers
            }
            return [controller]

        case .sameFolder:
            let allInGroup = targetControllers(scope: .allTabs, from: controller, store: store)
            guard let hostID = controller.sessionHostID else { return [controller] }
            let targetFolder = store.library.parentFolderID(of: hostID)
            let filtered = allInGroup.filter { candidate in
                guard let candidateID = candidate.sessionHostID else { return false }
                return store.library.parentFolderID(of: candidateID) == targetFolder
            }
            return filtered.isEmpty ? [controller] : filtered
        }
    }

    @discardableResult
    static func send(
        text: String,
        appendNewline: Bool,
        scope: BroadcastScope,
        from controller: TerminalController?,
        store: SessionStore = .shared
    ) -> Int {
        let payload = appendNewline ? (text + "\r") : text
        let utf8Count = payload.utf8CString.count
        guard utf8Count > 1 else { return 0 }

        let targets = targetControllers(scope: scope, from: controller, store: store)
        var sentCount = 0

        for target in targets {
            guard let surface = target.focusedSurface?.surface else { continue }
            payload.withCString { ptr in
                ghostty_surface_text(surface, ptr, UInt(utf8Count - 1))
            }
            sentCount += 1
        }
        return sentCount
    }

    @discardableResult
    static func sendControlC(
        scope: BroadcastScope,
        from controller: TerminalController?,
        store: SessionStore = .shared
    ) -> Int {
        send(text: "\u{03}", appendNewline: false, scope: scope, from: controller, store: store)
    }
}
