import Foundation
import AppKit

enum SessionOpenMode: Equatable, Sendable {
    case newTab
    case splitRight
    case splitDown
    case newWindow
}

@MainActor
final class SessionLauncher {
    /// Escapes a single argument safely for POSIX `/bin/sh -c` execution.
    static func shellEscape(_ arg: String) -> String {
        if arg.isEmpty { return "''" }
        let safe = arg.allSatisfy { char in
            char.isASCII && (char.isLetter || char.isNumber || "-_./:=@%+".contains(char))
        }
        if safe { return arg }
        return "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Builds the shell command string used to launch a host session inside Ghostty.
    /// Returns `nil` for `.localShell` or an empty `.custom` command so the user's default shell launches.
    static func buildCommand(
        for host: HostConfig,
        proxies: [ProxyProfile],
        ghosttyExecutablePath: String? = Bundle.main.executablePath
    ) -> String? {
        switch host.protocolType {
        case .localShell:
            return nil

        case .custom:
            let trimmed = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed

        case .telnet:
            let hostname = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hostname.isEmpty else { return nil }
            var args = ["telnet", hostname]
            if host.port > 0 && host.port != 23 {
                args.append(String(host.port))
            }
            return args.map(shellEscape).joined(separator: " ")

        case .ssh2, .ssh1:
            let hostname = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hostname.isEmpty else { return nil }

            var args: [String] = []
            if host.useGhosttySSHWrapper,
               let executable = ghosttyExecutablePath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !executable.isEmpty {
                args.append(contentsOf: [executable, "+ssh", "--"])
            } else {
                args.append("/usr/bin/ssh")
            }

            if host.protocolType == .ssh1 {
                args.append("-1")
            }

            if host.port > 0 && host.port != 22 {
                args.append(contentsOf: ["-p", String(host.port)])
            }

            if let rawIdentity = host.auth.identityFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawIdentity.isEmpty {
                let expanded = (rawIdentity as NSString).expandingTildeInPath
                args.append(contentsOf: ["-i", expanded])
            }

            if host.forwardAgent {
                args.append("-A")
            }

            if let keepAlive = host.keepAliveSeconds, keepAlive > 0 {
                args.append(contentsOf: ["-o", "ServerAliveInterval=\(keepAlive)"])
            }

            // Proxy / jump host handling
            if let customJump = host.customProxyJump?.trimmingCharacters(in: .whitespacesAndNewlines),
               !customJump.isEmpty {
                args.append(contentsOf: ["-J", customJump])
            } else if let proxyID = host.proxyID,
                      let proxy = proxies.first(where: { $0.id == proxyID }) {
                let proxyHost = proxy.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
                if !proxyHost.isEmpty {
                    switch proxy.kind {
                    case .sshJump:
                        guard SSHTransportBuilder.isSafeSSHHostToken(proxyHost) else { break }
                        var jumpSpec = proxyHost
                        if let user = proxy.username?.trimmingCharacters(in: .whitespacesAndNewlines), !user.isEmpty {
                            jumpSpec = "\(user)@\(jumpSpec)"
                        }
                        if proxy.port > 0 && proxy.port != 22 {
                            jumpSpec += ":\(proxy.port)"
                        }
                        args.append(contentsOf: ["-J", jumpSpec])
                    case .socks5:
                        guard let endpoint = SSHTransportBuilder.formatSafeProxyEndpoint(host: proxyHost, port: proxy.port) else { break }
                        args.append(contentsOf: ["-o", "ProxyCommand=nc -X 5 -x \(endpoint) %h %p"])
                    case .httpConnect:
                        guard let endpoint = SSHTransportBuilder.formatSafeProxyEndpoint(host: proxyHost, port: proxy.port) else { break }
                        args.append(contentsOf: ["-o", "ProxyCommand=nc -X connect -x \(endpoint) %h %p"])
                    }
                }
            }

            // Port forwards (-L / -R / -D)
            for forward in host.portForwards {
                let bind = forward.bindAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "127.0.0.1"
                    : forward.bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                switch forward.direction {
                case .local, .remote:
                    guard let destHost = forward.destHost?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !destHost.isEmpty,
                          let destPort = forward.destPort, destPort > 0 else {
                        continue
                    }
                    args.append(contentsOf: [forward.direction.flag, "\(bind):\(forward.bindPort):\(destHost):\(destPort)"])
                case .dynamic:
                    args.append(contentsOf: [forward.direction.flag, "\(bind):\(forward.bindPort)"])
                }
            }

            // Extra user-supplied SSH arguments
            for extra in host.extraArgs {
                let trimmed = extra.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    args.append(trimmed)
                }
            }

            // Destination
            if let user = host.username?.trimmingCharacters(in: .whitespacesAndNewlines), !user.isEmpty {
                args.append("\(user)@\(hostname)")
            } else {
                args.append(hostname)
            }

            return args.map(shellEscape).joined(separator: " ")
        }
    }

    /// Resolves a host's optional default working directory, expanding a leading `~`.
    static func resolvedWorkingDirectory(for host: HostConfig) -> String? {
        guard let raw = host.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return (raw as NSString).expandingTildeInPath
    }

    private static func makeSurfaceConfiguration(
        for host: HostConfig,
        store: SessionStore,
        credentials: CredentialStoring
    ) -> Ghostty.SurfaceConfiguration {
        var surfaceConfig = Ghostty.SurfaceConfiguration()
        surfaceConfig.command = buildCommand(for: host, proxies: store.library.proxies)
        surfaceConfig.workingDirectory = resolvedWorkingDirectory(for: host)
        surfaceConfig.waitAfterCommand = host.protocolType != .localShell

        // Attach zero-plaintext SSH_ASKPASS socket bridge when credentials exist in Keychain.
        if host.protocolType == .ssh2 || host.protocolType == .ssh1 {
            var askpassEntries: [AskpassEntry] = []

            // Jump host password (matched first when OpenSSH prompts for bastion).
            if let proxy = store.library.proxy(id: host.proxyID),
               proxy.kind == .sshJump,
               let proxyAccountID = proxy.keychainAccountID,
               let proxyPassword = credentials.loadPassword(for: proxyAccountID) {
                var hints = [proxy.hostname]
                if let user = proxy.username, !user.isEmpty {
                    hints.insert("\(user)@\(proxy.hostname)", at: 0)
                }
                askpassEntries.append(AskpassEntry(matchHints: hints, password: proxyPassword))
            }

            // Target host password.
            if let hostAccountID = host.auth.keychainAccountID,
               let hostPassword = credentials.loadPassword(for: hostAccountID) {
                var hints = [host.hostname]
                if let user = host.username, !user.isEmpty {
                    hints.insert("\(user)@\(host.hostname)", at: 0)
                }
                askpassEntries.append(AskpassEntry(matchHints: hints, password: hostPassword))
            }

            if !askpassEntries.isEmpty,
               let session = try? AskpassBridge.shared.prepareSession(entries: askpassEntries) {
                for (key, value) in session.environmentVariables() {
                    surfaceConfig.environmentVariables[key] = value
                }
            }
        }

        let logonLines = host.logonCommands
            .map { $0.trimmingCharacters(in: .newlines) }
            .filter { !$0.isEmpty }
        if !logonLines.isEmpty {
            surfaceConfig.initialInput = logonLines.joined(separator: "\n") + "\n"
        }

        return surfaceConfig
    }

    @discardableResult
    static func connect(
        node: SessionNode,
        mode: SessionOpenMode = .newTab,
        from controller: TerminalController?,
        ghostty: Ghostty.App,
        store: SessionStore = .shared,
        credentials: CredentialStoring = KeychainCredentialStore.shared,
        deferPostConnectBookkeeping: Bool = false
    ) -> TerminalController? {
        guard case let .host(host) = node.kind else { return nil }

        let surfaceConfig = makeSurfaceConfiguration(for: host, store: store, credentials: credentials)

        let targetController: TerminalController?
        let targetSurfaceView: Ghostty.SurfaceView?
        switch mode {
        case .newTab:
            targetController = TerminalController.newTab(
                ghostty,
                from: controller?.window,
                withBaseConfig: surfaceConfig
            )
            targetSurfaceView = targetController?.focusedSurface

        case .newWindow:
            targetController = TerminalController.newWindow(
                ghostty,
                withBaseConfig: surfaceConfig,
                withParent: controller?.window
            )
            targetSurfaceView = targetController?.focusedSurface

        case .splitRight, .splitDown:
            if let controller,
               let focused = controller.focusedSurface {
                let direction: SplitTree<Ghostty.SurfaceView>.NewDirection = mode == .splitRight ? .right : .down
                targetSurfaceView = controller.newSplit(at: focused, direction: direction, baseConfig: surfaceConfig)
                targetController = controller
            } else {
                targetController = TerminalController.newTab(
                    ghostty,
                    from: controller?.window,
                    withBaseConfig: surfaceConfig
                )
                targetSurfaceView = targetController?.focusedSurface
            }
        }

        if let target = targetController, mode == .newTab || mode == .newWindow {
            target.titleOverride = node.name
            target.sessionHostID = node.id
            if host.tabColor != .none {
                (target.window as? TerminalWindow)?.tabColor = host.tabColor
            }
        } else if let target = targetController, target.sessionHostID == nil {
            target.sessionHostID = node.id
        }

        // Auto-start session logging when enabled (enabled by default per user preference).
        let effectiveLogging = host.logging ?? store.library.defaultLogging
        if effectiveLogging.autoStart, let surfaceView = targetSurfaceView ?? targetController?.focusedSurface {
            scheduleAutoStartLogging(
                on: surfaceView,
                sessionName: node.name,
                hostname: host.protocolType == .localShell ? "local" : (host.hostname.isEmpty ? node.name : host.hostname),
                config: effectiveLogging
            )
        }

        if !deferPostConnectBookkeeping {
            store.recordConnection(hostID: node.id)
        }
        return targetController
    }

    /// Batch-connects every host inside a folder (recursively) into separate tabs.
    /// Prompts for confirmation when connecting more than 10 hosts at once.
    static func connectFolder(
        folderID: UUID,
        from controller: TerminalController?,
        ghostty: Ghostty.App,
        store: SessionStore = .shared,
        credentials: CredentialStoring = KeychainCredentialStore.shared
    ) {
        guard let folderNode = store.library.node(id: folderID),
              case let .folder(children) = folderNode.kind else {
            return
        }

        var hosts: [SessionNode] = []
        collectHosts(in: children, into: &hosts)
        guard !hosts.isEmpty else { return }

        if hosts.count > 10 {
            let alert = NSAlert()
            alert.messageText = "批量连接 \(hosts.count) 台主机？"
            alert.informativeText = "分组「\(folderNode.name)」包含 \(hosts.count) 台主机，将在多个 Tab 中同时建立连接。"
            alert.addButton(withTitle: "全部连接")
            alert.addButton(withTitle: "取消")
            alert.alertStyle = .informational
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        var anchor = controller
        var connectedIDs: [UUID] = []
        for host in hosts {
            if let opened = connect(
                node: host,
                mode: .newTab,
                from: anchor,
                ghostty: ghostty,
                store: store,
                credentials: credentials,
                deferPostConnectBookkeeping: true
            ) {
                anchor = opened
                connectedIDs.append(host.id)
            }
        }
        if !connectedIDs.isEmpty {
            store.recordConnections(hostIDs: connectedIDs)
            SessionSidebarCoordinator.shared.refreshConnectedHosts()
        }
    }

    /// Reconnects the host session attached to the given controller by replacing its focused surface.
    static func reconnect(
        controller: TerminalController,
        ghostty: Ghostty.App,
        store: SessionStore = .shared,
        credentials: CredentialStoring = KeychainCredentialStore.shared
    ) {
        guard let hostID = controller.sessionHostID,
              let node = store.library.node(id: hostID),
              case let .host(host) = node.kind,
              let ghosttyApp = ghostty.app else {
            return
        }

        if let oldSurface = controller.focusedSurface {
            SessionLogManager.shared.stopLogging(surfaceView: oldSurface)
        }

        let surfaceConfig = makeSurfaceConfiguration(for: host, store: store, credentials: credentials)

        let newSurface = Ghostty.SurfaceView(ghosttyApp, baseConfig: surfaceConfig)
        controller.replaceSurfaceTree(.init(view: newSurface), moveFocusTo: newSurface)
        controller.titleOverride = node.name

        let effectiveLogging = host.logging ?? store.library.defaultLogging
        if effectiveLogging.autoStart {
            scheduleAutoStartLogging(
                on: newSurface,
                sessionName: node.name,
                hostname: host.protocolType == .localShell ? "local" : (host.hostname.isEmpty ? node.name : host.hostname),
                config: effectiveLogging
            )
        }

        store.recordConnection(hostID: node.id)
    }

    private static func collectHosts(in nodes: [SessionNode], into result: inout [SessionNode]) {
        for node in nodes {
            switch node.kind {
            case .host:
                result.append(node)
            case let .folder(children):
                collectHosts(in: children, into: &result)
            }
        }
    }

    private static func scheduleAutoStartLogging(
        on surfaceView: Ghostty.SurfaceView,
        sessionName: String,
        hostname: String,
        config: LoggingConfig,
        attemptsRemaining: Int = 5
    ) {
        if surfaceView.surface != nil {
            _ = try? SessionLogManager.shared.startLogging(
                surfaceView: surfaceView,
                sessionName: sessionName,
                hostname: hostname,
                config: config
            )
            return
        }
        guard attemptsRemaining > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak surfaceView] in
            guard let surfaceView else { return }
            scheduleAutoStartLogging(
                on: surfaceView,
                sessionName: sessionName,
                hostname: hostname,
                config: config,
                attemptsRemaining: attemptsRemaining - 1
            )
        }
    }
}
