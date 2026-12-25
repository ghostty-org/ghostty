import Foundation
import AppKit
import SwiftUI

@MainActor
final class FileTransferWorkspaceManager: ObservableObject {
    static let shared = FileTransferWorkspaceManager()

    /// Disconnect idle background SFTP connections after the window has been closed for this duration.
    var backgroundIdleTimeout: TimeInterval = 180

    @Published private(set) var sessions: [FileTransferSessionViewModel] = []
    @Published var activeSessionID: UUID? {
        didSet {
            guard isWindowOpen,
                  let active = activeSession,
                  active.isSuspendedForIdle else {
                return
            }
            Task { await active.resumeFromIdleIfNeeded() }
        }
    }
    @Published var isQuickConnectPresented: Bool = false

    private var isWindowOpen = false
    private var idleSuspendTask: Task<Void, Never>?

    var activeSession: FileTransferSessionViewModel? {
        guard let activeSessionID else { return sessions.first }
        return sessions.first { $0.id == activeSessionID } ?? sessions.first
    }

    func openWindow(for node: SessionNode? = nil, store: SessionStore? = nil) {
        let resolvedStore = store ?? .shared
        if let node, case let .host(host) = node.kind,
           (host.protocolType == .ssh2 || host.protocolType == .ssh1) {
            if let existing = sessions.first(where: { $0.endpoint.hostID == node.id }) {
                activeSessionID = existing.id
            } else {
                let endpoint = SFTPEndpoint(
                    hostID: node.id,
                    displayName: node.name,
                    host: host,
                    proxies: resolvedStore.library.proxies
                )
                addAndConnect(endpoint: endpoint)
            }
        } else if sessions.isEmpty {
            isQuickConnectPresented = true
        }

        FileTransferWindowController.shared.showWindowAndFocus()
    }

    func openQuickConnect(endpoint: SFTPEndpoint) {
        addAndConnect(endpoint: endpoint)
        FileTransferWindowController.shared.showWindowAndFocus()
    }

    func addAndConnect(endpoint: SFTPEndpoint) {
        let vm = FileTransferSessionViewModel(endpoint: endpoint)
        sessions.append(vm)
        activeSessionID = vm.id
        Task {
            await vm.connect()
        }
    }

    func closeSession(id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let removed = sessions.remove(at: idx)
        if activeSessionID == id {
            if sessions.isEmpty {
                activeSessionID = nil
            } else {
                activeSessionID = sessions[min(idx, sessions.count - 1)].id
            }
        }
        Task {
            await removed.disconnect()
        }
    }

    func handleWindowOpened() {
        isWindowOpen = true
        idleSuspendTask?.cancel()
        idleSuspendTask = nil
        if let active = activeSession, active.isSuspendedForIdle {
            Task { await active.resumeFromIdleIfNeeded() }
        }
    }

    func handleWindowClosed() {
        isWindowOpen = false
        scheduleIdleSuspendIfNeeded()
    }

    /// Re-checks idle sleep timer after background transfers drain while the SFTP window is closed.
    func notifyBackgroundActivityChanged() {
        guard !isWindowOpen else { return }
        scheduleIdleSuspendIfNeeded()
    }

    private func scheduleIdleSuspendIfNeeded() {
        guard !isWindowOpen else { return }
        guard sessions.contains(where: { $0.connectionState.isConnected }) else { return }
        guard idleSuspendTask == nil else { return }

        let delay = max(1, backgroundIdleTimeout)
        idleSuspendTask = Task { [weak self] in
            let ns = UInt64((delay * 1_000_000_000).rounded())
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.idleSuspendTask = nil
                guard !self.isWindowOpen else { return }
                for session in self.sessions where session.connectionState.isConnected {
                    let hasTransfers = TransferQueueManager.shared.hasActiveTransfers(for: session.id)
                    let hasTrackedEdits = !RemoteFileEditManager.shared.trackedEdits(for: session.id).isEmpty
                    if !hasTransfers && !hasTrackedEdits {
                        Task { await session.suspendForIdle() }
                    }
                }
            }
        }
    }

    /// Synchronously unlinks ControlPath sockets, cleans tracked edit directories, and initiates teardown on exit.
    func shutdownAllSessionsSynchronously() {
        idleSuspendTask?.cancel()
        idleSuspendTask = nil
        let allSessions = sessions
        for session in allSessions {
            if let socketPath = session.controlSocketPath {
                unlink(socketPath)
            }
            RemoteFileEditManager.shared.cleanupSession(sessionID: session.id)
            TransferQueueManager.shared.invalidateWorkers(for: session.id)
            if let client = session.client {
                (client as? SFTPClient)?.forceCloseTransport()
                Task { await client.disconnect() }
            }
        }
    }
}

@MainActor
final class FileTransferWindowController: NSWindowController, NSWindowDelegate {
    static let shared = FileTransferWindowController()

    private init() {
        let contentView = FileTransferWindowView(
            workspace: FileTransferWorkspaceManager.shared,
            queueManager: TransferQueueManager.shared,
            sessionStore: SessionStore.shared
        )
        let hostingController = NSHostingController(rootView: contentView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1220, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Ghostty — 文件传输 (SFTP)"
        window.contentViewController = hostingController
        window.minSize = NSSize(width: 920, height: 560)
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("GhosttyFileTransferWindow")

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showWindowAndFocus() {
        FileTransferWorkspaceManager.shared.handleWindowOpened()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        FileTransferWorkspaceManager.shared.handleWindowClosed()
    }
}
