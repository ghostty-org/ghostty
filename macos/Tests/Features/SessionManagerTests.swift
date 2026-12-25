import Foundation
import AppKit
import Testing
@testable import Ghostty

@Suite
@MainActor
struct SessionStoreTests {
    private func makeTempFileURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-session-tests-\(UUID().uuidString)", isDirectory: true)
        return dir.appendingPathComponent("sessions.json", isDirectory: false)
    }

    @Test func saveAndReloadRoundtripPreservesTreeAndDefaults() throws {
        let url = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = SessionStore(fileURL: url)
        #expect(store.library.defaultLogging.autoStart == true)

        let proxy = ProxyProfile(
            name: "bastion-prod",
            kind: .sshJump,
            hostname: "10.0.1.10",
            port: 2222,
            username: "ops"
        )
        store.addProxy(proxy)

        let outFolder = store.addFolder(name: "out")
        let whuFolder = store.addFolder(name: "whu", inFolder: outFolder.id)

        let hostConfig = HostConfig(
            protocolType: .ssh2,
            hostname: "180.184.55.18",
            port: 22,
            username: "root",
            auth: AuthConfig(method: .identityFile, identityFilePath: "~/.ssh/id_ed25519"),
            proxyID: proxy.id,
            portForwards: [
                PortForward(direction: .local, bindAddress: "127.0.0.1", bindPort: 13306, destHost: "10.10.2.8", destPort: 3306, comment: "MySQL"),
            ],
            keepAliveSeconds: 45,
            forwardAgent: true,
            useGhosttySSHWrapper: true,
            extraArgs: ["-o", "StrictHostKeyChecking=accept-new"],
            tabColor: .green,
            logonCommands: ["cd /data/app"],
            notes: "华商外部节点"
        )
        let host = store.addHost(name: "180.184.55.18-hs", config: hostConfig, inFolder: whuFolder.id)

        let reloaded = SessionStore(fileURL: url)
        #expect(reloaded.library.proxies.count == 1)
        #expect(reloaded.library.proxies.first == proxy)
        #expect(reloaded.library.defaultLogging.autoStart == true)

        let loadedHost = reloaded.library.node(id: host.id)
        #expect(loadedHost?.name == "180.184.55.18-hs")
        #expect(loadedHost?.hostConfig == hostConfig)
        #expect(reloaded.library.folderPath(of: host.id) == "Sessions / out / whu")
    }

    @Test func crudRenameDuplicateAndDelete() {
        let url = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = SessionStore(fileURL: url)
        let folder = store.addFolder(name: "UP")
        let host = store.addHost(
            name: "node-1",
            config: HostConfig(hostname: "10.0.0.1", username: "root"),
            inFolder: folder.id
        )

        #expect(store.renameNode(id: host.id, to: "node-1-prod"))
        #expect(store.library.node(id: host.id)?.name == "node-1-prod")

        let copy = store.duplicateHost(id: host.id)
        #expect(copy != nil)
        #expect(copy?.id != host.id)
        #expect(copy?.name == "node-1-prod (Copy)")
        #expect(store.library.parentFolderID(of: copy!.id) == folder.id)

        var updated = copy!
        if case var .host(cfg) = updated.kind {
            cfg.hostname = "10.0.0.2"
            updated.kind = .host(cfg)
        }
        #expect(store.updateNode(updated))
        #expect(store.library.node(id: copy!.id)?.hostConfig?.hostname == "10.0.0.2")

        store.deleteNode(id: host.id)
        #expect(store.library.node(id: host.id) == nil)
        #expect(store.library.allHosts().count == 1)
    }

    @Test func moveNodeAndPreventFolderCycles() {
        let url = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = SessionStore(fileURL: url)
        let parent = store.addFolder(name: "parent")
        let child = store.addFolder(name: "child", inFolder: parent.id)
        let grandchild = store.addFolder(name: "grandchild", inFolder: child.id)
        let host = store.addHost(name: "srv", config: HostConfig(hostname: "1.2.3.4"), inFolder: grandchild.id)

        // Cannot move a folder into itself or its descendants.
        #expect(!store.moveNode(id: parent.id, toFolder: parent.id))
        #expect(!store.moveNode(id: parent.id, toFolder: child.id))
        #expect(!store.moveNode(id: parent.id, toFolder: grandchild.id))

        // Tree must remain intact after rejected moves.
        #expect(store.library.parentFolderID(of: child.id) == parent.id)
        #expect(store.library.parentFolderID(of: grandchild.id) == child.id)

        // Valid move: host to root, child to root.
        #expect(store.moveNode(id: host.id, toFolder: nil))
        #expect(store.library.parentFolderID(of: host.id) == nil)
        #expect(store.moveNode(id: child.id, toFolder: nil))
        #expect(store.library.parentFolderID(of: child.id) == nil)
    }

    @Test func localShellWorkingDirectoryRoundtrip() {
        let url = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = SessionStore(fileURL: url)
        let localConfig = HostConfig(
            protocolType: .localShell,
            hostname: "",
            port: 0,
            workingDirectory: "~/Documents/projects/my-app"
        )
        let node = store.addHost(name: "My App Local", config: localConfig)

        let reloaded = SessionStore(fileURL: url)
        let loaded = reloaded.library.node(id: node.id)?.hostConfig
        #expect(loaded?.protocolType == .localShell)
        #expect(loaded?.workingDirectory == "~/Documents/projects/my-app")
    }

    @Test func debouncedSaveFlushHostCountAndAllHostsWithFolderPaths() {
        let url = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = SessionStore(fileURL: url, saveDebounceInterval: 2.0)
        #expect(store.hostCount == 0)

        let rootHost = store.addHost(name: "root-srv", config: HostConfig(hostname: "10.0.0.1"))
        let f1 = store.addFolder(name: "prod")
        let f2 = store.addFolder(name: "db", inFolder: f1.id)
        let nestedHost = store.addHost(name: "pg-1", config: HostConfig(hostname: "10.0.1.2"), inFolder: f2.id)

        #expect(store.hostCount == 2)
        // File should not exist yet because debounce window hasn't elapsed.
        #expect(!FileManager.default.fileExists(atPath: url.path))

        let pairs = store.library.allHostsWithFolderPaths()
        #expect(pairs.count == 2)
        #expect(pairs.first(where: { $0.node.id == rootHost.id })?.folderPath == "Sessions")
        #expect(pairs.first(where: { $0.node.id == nestedHost.id })?.folderPath == "Sessions / prod / db")

        // recordConnection must not bump displayStructureVersion.
        let versionBeforeConnect = store.displayStructureVersion
        store.recordConnection(hostID: nestedHost.id)
        #expect(store.displayStructureVersion == versionBeforeConnect)
        store.renameNode(id: nestedHost.id, to: "pg-1-primary")
        #expect(store.displayStructureVersion == versionBeforeConnect &+ 1)

        // Flush synchronously and verify roundtrip.
        store.flushPendingSaveSynchronously()
        let reloaded = SessionStore(fileURL: url)
        #expect(reloaded.hostCount == 2)
        #expect(reloaded.library.node(id: nestedHost.id)?.name == "pg-1-primary")
        #expect(reloaded.library.node(id: nestedHost.id)?.hostConfig?.hostname == "10.0.1.2")
    }
}

@Suite
@MainActor
struct SessionLauncherCommandTests {
    @Test func defaultSSH2UsesGhosttyWrapper() {
        let host = HostConfig(
            protocolType: .ssh2,
            hostname: "180.184.55.18",
            port: 22,
            username: "root",
            keepAliveSeconds: 30,
            useGhosttySSHWrapper: true
        )
        let cmd = SessionLauncher.buildCommand(
            for: host,
            proxies: [],
            ghosttyExecutablePath: "/Applications/Ghostty.app/Contents/MacOS/ghostty"
        )
        #expect(cmd == "/Applications/Ghostty.app/Contents/MacOS/ghostty +ssh -- -o ServerAliveInterval=30 root@180.184.55.18")
    }

    @Test func fallbackToSystemSSHAndEscapesSpaces() {
        let host = HostConfig(
            protocolType: .ssh2,
            hostname: "example.com",
            port: 2222,
            username: "admin",
            auth: AuthConfig(method: .identityFile, identityFilePath: "/Users/test user/my key/id_ed25519"),
            keepAliveSeconds: nil,
            forwardAgent: true,
            useGhosttySSHWrapper: false
        )
        let cmd = SessionLauncher.buildCommand(for: host, proxies: [], ghosttyExecutablePath: nil)
        #expect(cmd == "/usr/bin/ssh -p 2222 -i '/Users/test user/my key/id_ed25519' -A admin@example.com")
    }

    @Test func proxyProfilesAndCustomJump() {
        let jump = ProxyProfile(name: "j", kind: .sshJump, hostname: "10.0.1.10", port: 2200, username: "ops")
        let socks = ProxyProfile(name: "s", kind: .socks5, hostname: "127.0.0.1", port: 1080)
        let http = ProxyProfile(name: "h", kind: .httpConnect, hostname: "proxy.corp", port: 8080)

        let jumpHost = HostConfig(hostname: "10.0.2.5", username: "root", proxyID: jump.id, keepAliveSeconds: nil, useGhosttySSHWrapper: false)
        #expect(SessionLauncher.buildCommand(for: jumpHost, proxies: [jump], ghosttyExecutablePath: nil)
            == "/usr/bin/ssh -J ops@10.0.1.10:2200 root@10.0.2.5")

        let socksHost = HostConfig(hostname: "10.0.2.5", proxyID: socks.id, keepAliveSeconds: nil, useGhosttySSHWrapper: false)
        #expect(SessionLauncher.buildCommand(for: socksHost, proxies: [socks], ghosttyExecutablePath: nil)
            == "/usr/bin/ssh -o 'ProxyCommand=nc -X 5 -x 127.0.0.1:1080 %h %p' 10.0.2.5")

        let httpHost = HostConfig(hostname: "10.0.2.5", proxyID: http.id, keepAliveSeconds: nil, useGhosttySSHWrapper: false)
        #expect(SessionLauncher.buildCommand(for: httpHost, proxies: [http], ghosttyExecutablePath: nil)
            == "/usr/bin/ssh -o 'ProxyCommand=nc -X connect -x proxy.corp:8080 %h %p' 10.0.2.5")

        let overrideHost = HostConfig(hostname: "10.0.2.5", proxyID: socks.id, customProxyJump: "bastion@1.1.1.1", keepAliveSeconds: nil, useGhosttySSHWrapper: false)
        #expect(SessionLauncher.buildCommand(for: overrideHost, proxies: [socks], ghosttyExecutablePath: nil)
            == "/usr/bin/ssh -J bastion@1.1.1.1 10.0.2.5")

        let ipv6Socks = ProxyProfile(name: "s6", kind: .socks5, hostname: "::1", port: 1080)
        let ipv6Host = HostConfig(hostname: "10.0.2.5", proxyID: ipv6Socks.id, keepAliveSeconds: nil, useGhosttySSHWrapper: false)
        #expect(SessionLauncher.buildCommand(for: ipv6Host, proxies: [ipv6Socks], ghosttyExecutablePath: nil)
            == "/usr/bin/ssh -o 'ProxyCommand=nc -X 5 -x [::1]:1080 %h %p' 10.0.2.5")

        let injectedSocks = ProxyProfile(name: "bad", kind: .socks5, hostname: "127.0.0.1; touch /tmp/pwn", port: 1080)
        let injectedHost = HostConfig(hostname: "10.0.2.5", proxyID: injectedSocks.id, keepAliveSeconds: nil, useGhosttySSHWrapper: false)
        let injectedCmd = SessionLauncher.buildCommand(for: injectedHost, proxies: [injectedSocks], ghosttyExecutablePath: nil)
        #expect(injectedCmd == "/usr/bin/ssh 10.0.2.5")

        let flagSocks = ProxyProfile(name: "flag", kind: .httpConnect, hostname: "-e /bin/sh", port: 8080)
        let flagHost = HostConfig(hostname: "10.0.2.5", proxyID: flagSocks.id, keepAliveSeconds: nil, useGhosttySSHWrapper: false)
        #expect(SessionLauncher.buildCommand(for: flagHost, proxies: [flagSocks], ghosttyExecutablePath: nil)
            == "/usr/bin/ssh 10.0.2.5")

        let injectedJump = ProxyProfile(name: "jbad", kind: .sshJump, hostname: "-oProxyCommand=id", port: 22)
        let injectedJumpHost = HostConfig(hostname: "10.0.2.5", proxyID: injectedJump.id, keepAliveSeconds: nil, useGhosttySSHWrapper: false)
        #expect(SessionLauncher.buildCommand(for: injectedJumpHost, proxies: [injectedJump], ghosttyExecutablePath: nil)
            == "/usr/bin/ssh 10.0.2.5")
    }

    @Test func portForwardsLocalRemoteDynamic() {
        let host = HostConfig(
            hostname: "db-gateway",
            portForwards: [
                PortForward(direction: .local, bindAddress: "127.0.0.1", bindPort: 13306, destHost: "10.0.0.9", destPort: 3306),
                PortForward(direction: .remote, bindAddress: "0.0.0.0", bindPort: 18080, destHost: "127.0.0.1", destPort: 8080),
                PortForward(direction: .dynamic, bindAddress: "127.0.0.1", bindPort: 10808),
            ],
            keepAliveSeconds: nil,
            useGhosttySSHWrapper: false
        )
        let cmd = SessionLauncher.buildCommand(for: host, proxies: [], ghosttyExecutablePath: nil)
        #expect(cmd == "/usr/bin/ssh -L 127.0.0.1:13306:10.0.0.9:3306 -R 0.0.0.0:18080:127.0.0.1:8080 -D 127.0.0.1:10808 db-gateway")
    }

    @Test func telnetLocalShellAndCustomModes() {
        let telnetDefault = HostConfig(protocolType: .telnet, hostname: "10.99.0.1", port: 23)
        #expect(SessionLauncher.buildCommand(for: telnetDefault, proxies: [], ghosttyExecutablePath: nil) == "telnet 10.99.0.1")

        let telnetCustomPort = HostConfig(protocolType: .telnet, hostname: "10.99.0.1", port: 2323)
        #expect(SessionLauncher.buildCommand(for: telnetCustomPort, proxies: [], ghosttyExecutablePath: nil) == "telnet 10.99.0.1 2323")

        let local = HostConfig(protocolType: .localShell, hostname: "")
        #expect(SessionLauncher.buildCommand(for: local, proxies: [], ghosttyExecutablePath: nil) == nil)

        let custom = HostConfig(protocolType: .custom, hostname: "mosh root@example.com")
        #expect(SessionLauncher.buildCommand(for: custom, proxies: [], ghosttyExecutablePath: nil) == "mosh root@example.com")
    }

    @Test func resolvedWorkingDirectoryExpandsTildeAndIgnoresEmpty() {
        let tildeHost = HostConfig(protocolType: .localShell, workingDirectory: "~/Documents")
        let resolved = SessionLauncher.resolvedWorkingDirectory(for: tildeHost)
        #expect(resolved == "\(NSHomeDirectory())/Documents")

        let emptyHost = HostConfig(protocolType: .localShell, workingDirectory: "   ")
        #expect(SessionLauncher.resolvedWorkingDirectory(for: emptyHost) == nil)

        let nilHost = HostConfig(protocolType: .localShell, workingDirectory: nil)
        #expect(SessionLauncher.resolvedWorkingDirectory(for: nilHost) == nil)
    }

    @Test func standardTextEditActionMapping() {
        #expect(AppDelegate.standardTextEditAction(key: "v", modifiers: .command) == #selector(NSText.paste(_:)))
        #expect(AppDelegate.standardTextEditAction(key: "V", modifiers: .command) == #selector(NSText.paste(_:)))
        #expect(AppDelegate.standardTextEditAction(key: "c", modifiers: .command) == #selector(NSText.copy(_:)))
        #expect(AppDelegate.standardTextEditAction(key: "x", modifiers: .command) == #selector(NSText.cut(_:)))
        #expect(AppDelegate.standardTextEditAction(key: "a", modifiers: .command) == #selector(NSText.selectAll(_:)))
        #expect(AppDelegate.standardTextEditAction(key: "z", modifiers: .command) == Selector(("undo:")))
        #expect(AppDelegate.standardTextEditAction(key: "z", modifiers: [.command, .shift]) == Selector(("redo:")))

        #expect(AppDelegate.standardTextEditAction(key: "v", modifiers: [.command, .option]) == nil)
        #expect(AppDelegate.standardTextEditAction(key: "v", modifiers: []) == nil)
        #expect(AppDelegate.standardTextEditAction(key: "v", modifiers: .control) == nil)
    }
}
