import SwiftUI
import GhosttyKit

func sortedTerminalPaletteOptions(_ options: [CommandOption]) -> [CommandOption] {
    options.sorted { lhs, rhs in
        let lhsTitle = lhs.title.replacingOccurrences(of: ":", with: "\t")
        let rhsTitle = rhs.title.replacingOccurrences(of: ":", with: "\t")
        let comparison = lhsTitle.localizedCaseInsensitiveCompare(rhsTitle)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        if let lhsKey = lhs.sortKey, let rhsKey = rhs.sortKey {
            return lhsKey < rhsKey
        }
        return false
    }
}

struct TerminalCommandPaletteView: View {
    /// The surface that this command palette represents.
    let surfaceView: Ghostty.SurfaceView

    /// Set this to true to show the view, this will be set to false if any actions
    /// result in the view disappearing.
    @Binding var isPresented: Bool

    /// The configuration so we can lookup keyboard shortcuts.
    @ObservedObject var ghosttyConfig: Ghostty.Config

    /// The update view model for showing update commands.
    var updateViewModel: UpdateViewModel?

    /// The callback when an action is submitted.
    var onAction: ((String) -> Void)

    var body: some View {
        ZStack {
            if isPresented {
                GeometryReader { geometry in
                    VStack {
                        Spacer().frame(height: geometry.size.height * 0.05)

                        ResponderChainInjector(responder: surfaceView)
                            .frame(width: 0, height: 0)

                        CommandPaletteView(
                            isPresented: $isPresented,
                            backgroundColor: ghosttyConfig.backgroundColor,
                            options: commandOptions
                        )
                        .zIndex(1) // Ensure it's on top

                        Spacer()
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                }
            }
        }
        .onChange(of: isPresented) { newValue in
            // When the command palette disappears we need to send focus back to the
            // surface view we were overlaid on top of. There's probably a better way
            // to handle the first responder state here but I don't know it.
            if !newValue {
                // Has to be on queue because onChange happens on a user-interactive
                // thread and Xcode is mad about this call on that.
                DispatchQueue.main.async {
                    surfaceView.window?.makeFirstResponder(surfaceView)
                }
            }
        }
    }

    /// All commands available in the command palette, combining update and terminal options.
    private var commandOptions: [CommandOption] {
        var options: [CommandOption] = []
        // Updates always appear first
        options.append(contentsOf: updateOptions)

        // Sort the rest. We replace ":" with a character that sorts before space
        // so that "Foo:" sorts before "Foo Bar:". Use sortKey as a tie-breaker
        // for stable ordering when titles are equal.
        options.append(contentsOf: sortedTerminalPaletteOptions(jumpOptions + sessionOptions + terminalOptions))
        return options
    }

    /// Commands for installing or canceling available updates.
    private var updateOptions: [CommandOption] {
        var options: [CommandOption] = []

        guard let updateViewModel else {
            return options
        }

        if updateViewModel.state.isInstallable {
            // We override the update available one only because we want to properly
            // convey it'll go all the way through.
            let title: String
            if case .updateAvailable = updateViewModel.state {
                title = "Update Ghostty and Restart"
            } else {
                title = updateViewModel.text
            }

            options.append(CommandOption(
                title: title,
                description: updateViewModel.description,
                leadingIcon: updateViewModel.iconName ?? "shippingbox.fill",
                badge: updateViewModel.badge,
                emphasis: true
            ) {
                (NSApp.delegate as? AppDelegate)?.updateController.viewModel.state.confirm()
            })
        }

        if updateViewModel.state.isCancellable {
            options.append(CommandOption(
                title: "Cancel or Skip Update",
                description: "Dismiss the current update process"
            ) {
                updateViewModel.state.cancel()
            })
        }

        return options
    }

    /// Custom commands from the command-palette-entry configuration.
    private var terminalOptions: [CommandOption] {
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return [] }
        return appDelegate.ghostty.config.commandPaletteEntries
            .filter(\.isSupported)
            .map { c in
                let symbols = appDelegate.ghostty.config.keyboardShortcut(for: c.action)?.keyList
                return CommandOption(
                    title: c.title,
                    description: c.description,
                    symbols: symbols
                ) {
                    onAction(c.action)
                }
            }
    }

    /// Quick-connect options for Session Manager hosts, folders, and actions.
    private var sessionOptions: [CommandOption] {
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return [] }
        let store = SessionStore.shared
        let coordinator = SessionSidebarCoordinator.shared
        let controller = BaseTerminalController.controller(owning: surfaceView) as? TerminalController
        let ghostty = appDelegate.ghostty

        var options: [CommandOption] = []

        for (hostNode, folderPath) in store.library.allHostsWithFolderPaths() {
            guard case let .host(host) = hostNode.kind else { continue }
            let userPrefix = (host.username?.isEmpty == false) ? "\(host.username!)@" : ""
            let subtitle: String
            let leadingIcon: String
            if host.protocolType == .localShell {
                leadingIcon = "apple.terminal"
                if let dir = host.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
                    subtitle = "\(dir) · \(folderPath)"
                } else {
                    subtitle = folderPath
                }
            } else {
                leadingIcon = "desktopcomputer"
                subtitle = "\(userPrefix)\(host.hostname):\(host.port) · \(folderPath)"
            }
            options.append(CommandOption(
                title: "Connect: \(hostNode.name)",
                subtitle: subtitle,
                leadingIcon: leadingIcon,
                leadingColor: host.tabColor.displayColor.map { Color($0) }
            ) {
                SessionLauncher.connect(
                    node: hostNode,
                    mode: .newTab,
                    from: controller,
                    ghostty: ghostty,
                    store: store
                )
            })
            if host.protocolType == .ssh2 || host.protocolType == .ssh1 {
                options.append(CommandOption(
                    title: "SFTP: \(hostNode.name)",
                    subtitle: "打开文件传输 · \(subtitle)",
                    leadingIcon: "arrow.up.arrow.down.square",
                    leadingColor: host.tabColor.displayColor.map { Color($0) }
                ) {
                    FileTransferWorkspaceManager.shared.openWindow(for: hostNode, store: store)
                })
            }
        }

        for folder in store.library.allFolders() {
            guard let folderNode = store.library.node(id: folder.id),
                  case let .folder(children) = folderNode.kind,
                  children.contains(where: { !$0.isFolder || !($0.children ?? []).isEmpty }) else {
                continue
            }
            options.append(CommandOption(
                title: "Connect Folder: \(folder.path)",
                subtitle: "批量在多个 Tab 中连接分组内全部主机",
                leadingIcon: "folder.fill"
            ) {
                SessionLauncher.connectFolder(
                    folderID: folder.id,
                    from: controller,
                    ghostty: ghostty,
                    store: store
                )
            })
        }

        options.append(CommandOption(
            title: "Sessions: Toggle Session Manager",
            description: "显示或隐藏左侧主机树侧边栏 (⌘⌥S)",
            leadingIcon: "sidebar.left"
        ) {
            coordinator.toggleSidebar()
        })
        options.append(CommandOption(
            title: "Sessions: Toggle Broadcast Bar",
            description: "显示或隐藏多 Tab 命令广播栏 (⌘⇧B)",
            leadingIcon: "dot.radiowaves.left.and.right"
        ) {
            coordinator.toggleBroadcastBar()
        })
        options.append(CommandOption(
            title: "Sessions: Toggle Quick Button Bar",
            description: "显示或隐藏底部快捷命令按钮栏 (⌘⌥B)",
            leadingIcon: "rectangle.grid.1x2"
        ) {
            coordinator.isButtonBarVisible.toggle()
        })
        options.append(CommandOption(
            title: "Sessions: Toggle Session Logging",
            description: "开启或停止当前终端实时日志录制 (⌘⇧L)",
            leadingIcon: "record.circle"
        ) {
            if let controller {
                SessionLogManager.shared.toggleLogging(for: controller, store: store)
            }
        })
        options.append(CommandOption(
            title: "Sessions: Import SecureCRT Sessions...",
            description: "从 SecureCRT (.ini / .xml) 或 ~/.ssh/config 导入",
            leadingIcon: "square.and.arrow.down"
        ) {
            coordinator.presentSecureCRTImport(on: controller)
        })
        options.append(CommandOption(
            title: "Sessions: Open File Transfer (SFTP)...",
            description: "打开独立双栏 SFTP 文件传输窗口 (⌘⌥F)",
            leadingIcon: "arrow.up.arrow.down.square"
        ) {
            let targetNode: SessionNode? = {
                guard let hostID = controller?.sessionHostID,
                      let node = store.library.node(id: hostID),
                      let cfg = node.hostConfig,
                      cfg.protocolType == .ssh2 || cfg.protocolType == .ssh1 else {
                    return nil
                }
                return node
            }()
            FileTransferWorkspaceManager.shared.openWindow(for: targetNode, store: store)
        })

        return options
    }

    /// Commands for jumping to other terminal surfaces.
    private var jumpOptions: [CommandOption] {
        TerminalController.all.flatMap { controller -> [CommandOption] in
            guard let window = controller.window else { return [] }

            let color = (window as? TerminalWindow)?.tabColor
            let displayColor = color != TerminalTabColor.none ? color : nil

            return controller.surfaceTree.map { surface in
                let terminalTitle = surface.title.isEmpty ? window.title : surface.title
                let displayTitle: String
                if let override = controller.titleOverride, !override.isEmpty {
                    displayTitle = override
                } else if !terminalTitle.isEmpty {
                    displayTitle = terminalTitle
                } else {
                    displayTitle = "Untitled"
                }
                let pwd = surface.pwd?.abbreviatedPath
                let subtitle: String? = if let pwd, !displayTitle.contains(pwd) {
                    pwd
                } else {
                    nil
                }

                return CommandOption(
                    title: "Focus: \(displayTitle)",
                    subtitle: subtitle,
                    leadingIcon: "rectangle.on.rectangle",
                    leadingColor: displayColor?.displayColor.map { Color($0) },
                    sortKey: ObjectIdentifier(surface)
                ) {
                    NotificationCenter.default.post(
                        name: Ghostty.Notification.ghosttyPresentTerminal,
                        object: surface
                    )
                }
            }
        }
    }

}

/// This is done to ensure that the given view is in the responder chain.
private struct ResponderChainInjector: NSViewRepresentable {
    let responder: NSResponder

    func makeNSView(context: Context) -> NSView {
        let dummy = NSView()
        DispatchQueue.main.async {
            dummy.nextResponder = responder
        }
        return dummy
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
