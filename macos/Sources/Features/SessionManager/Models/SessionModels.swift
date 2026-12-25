import Foundation

/// Top-level persisted container for Ghostty's macOS Session Manager.
/// Sensitive credentials (passwords and passphrases) are never stored here;
/// only opaque `keychainAccountID` UUID references are persisted.
struct SessionLibrary: Codable, Equatable, Sendable {
    var version: Int = 1
    var root: [SessionNode] = []
    var proxies: [ProxyProfile] = []
    var defaultLogging: LoggingConfig = LoggingConfig()

    init(
        version: Int = 1,
        root: [SessionNode] = [],
        proxies: [ProxyProfile] = [],
        defaultLogging: LoggingConfig = LoggingConfig()
    ) {
        self.version = version
        self.root = root
        self.proxies = proxies
        self.defaultLogging = defaultLogging
    }
}

/// A tree entry representing either a folder grouping or a connectable host session.
struct SessionNode: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var kind: Kind

    enum Kind: Codable, Equatable, Sendable {
        case folder(children: [SessionNode])
        case host(HostConfig)
    }

    init(id: UUID = UUID(), name: String, kind: Kind) {
        self.id = id
        self.name = name
        self.kind = kind
    }

    var isFolder: Bool {
        if case .folder = kind { return true }
        return false
    }

    var hostConfig: HostConfig? {
        if case let .host(config) = kind { return config }
        return nil
    }

    var children: [SessionNode]? {
        if case let .folder(children) = kind { return children }
        return nil
    }
}

enum ProtocolType: String, CaseIterable, Codable, Equatable, Sendable {
    case ssh2
    case ssh1
    case telnet
    case localShell
    case custom

    var displayName: String {
        switch self {
        case .ssh2: return "SSH2"
        case .ssh1: return "SSH1"
        case .telnet: return "Telnet"
        case .localShell: return "本机 Shell (Local Shell)"
        case .custom: return "Custom Command"
        }
    }

    var defaultPort: Int {
        switch self {
        case .ssh2, .ssh1: return 22
        case .telnet: return 23
        case .localShell, .custom: return 0
        }
    }
}

struct AuthConfig: Codable, Equatable, Sendable {
    enum Method: String, CaseIterable, Codable, Equatable, Sendable {
        case password
        case identityFile
        case agent
        case interactive

        var displayName: String {
            switch self {
            case .password: return "密码 (Keychain)"
            case .identityFile: return "SSH 私钥"
            case .agent: return "SSH Agent"
            case .interactive: return "每次手动输入"
            }
        }
    }

    var method: Method
    var keychainAccountID: UUID?
    var identityFilePath: String?

    init(
        method: Method = .agent,
        keychainAccountID: UUID? = nil,
        identityFilePath: String? = nil
    ) {
        self.method = method
        self.keychainAccountID = keychainAccountID
        self.identityFilePath = identityFilePath
    }
}

struct ProxyProfile: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Codable, Equatable, Sendable {
        case sshJump
        case socks5
        case httpConnect

        var displayName: String {
            switch self {
            case .sshJump: return "SSH 跳板机"
            case .socks5: return "SOCKS5 代理"
            case .httpConnect: return "HTTP 代理"
            }
        }
    }

    var id: UUID
    var name: String
    var kind: Kind
    var hostname: String
    var port: Int
    var username: String?
    var keychainAccountID: UUID?

    init(
        id: UUID = UUID(),
        name: String,
        kind: Kind = .sshJump,
        hostname: String,
        port: Int = 22,
        username: String? = nil,
        keychainAccountID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.hostname = hostname
        self.port = port
        self.username = username
        self.keychainAccountID = keychainAccountID
    }
}

struct PortForward: Identifiable, Codable, Equatable, Sendable {
    enum Direction: String, CaseIterable, Codable, Equatable, Sendable {
        case local
        case remote
        case dynamic

        var displayName: String {
            switch self {
            case .local: return "Local (-L)"
            case .remote: return "Remote (-R)"
            case .dynamic: return "Dynamic (-D)"
            }
        }

        var flag: String {
            switch self {
            case .local: return "-L"
            case .remote: return "-R"
            case .dynamic: return "-D"
            }
        }
    }

    var id: UUID
    var direction: Direction
    var bindAddress: String
    var bindPort: Int
    var destHost: String?
    var destPort: Int?
    var comment: String?

    init(
        id: UUID = UUID(),
        direction: Direction = .local,
        bindAddress: String = "127.0.0.1",
        bindPort: Int,
        destHost: String? = nil,
        destPort: Int? = nil,
        comment: String? = nil
    ) {
        self.id = id
        self.direction = direction
        self.bindAddress = bindAddress
        self.bindPort = bindPort
        self.destHost = destHost
        self.destPort = destPort
        self.comment = comment
    }
}

struct LoggingConfig: Codable, Equatable, Sendable {
    /// Enabled by default per user preference (auto-start logging upon connect).
    var autoStart: Bool = true
    var pathTemplate: String = "~/Logs/ghostty/%Y-%M-%D_%S.log"
    var stripANSI: Bool = true
    var prependTimestamp: Bool = false
    var timestampFormat: String = "[%H:%M:%S] "

    init(
        autoStart: Bool = true,
        pathTemplate: String = "~/Logs/ghostty/%Y-%M-%D_%S.log",
        stripANSI: Bool = true,
        prependTimestamp: Bool = false,
        timestampFormat: String = "[%H:%M:%S] "
    ) {
        self.autoStart = autoStart
        self.pathTemplate = pathTemplate
        self.stripANSI = stripANSI
        self.prependTimestamp = prependTimestamp
        self.timestampFormat = timestampFormat
    }
}

struct ImportOrigin: Codable, Equatable, Sendable {
    var source: String
    var relativePath: String

    init(source: String, relativePath: String) {
        self.source = source
        self.relativePath = relativePath
    }
}

struct HostConfig: Codable, Equatable, Sendable {
    var protocolType: ProtocolType
    var hostname: String
    var port: Int
    var username: String?
    var auth: AuthConfig
    var proxyID: UUID?
    var customProxyJump: String?
    var portForwards: [PortForward]
    var keepAliveSeconds: Int?
    var forwardAgent: Bool
    var useGhosttySSHWrapper: Bool
    var extraArgs: [String]
    var tabColor: TerminalTabColor
    var logging: LoggingConfig?
    var logonCommands: [String]
    var notes: String?
    var workingDirectory: String?
    var lastConnectedAt: Date?
    var importOrigin: ImportOrigin?

    init(
        protocolType: ProtocolType = .ssh2,
        hostname: String = "",
        port: Int = 22,
        username: String? = nil,
        auth: AuthConfig = AuthConfig(),
        proxyID: UUID? = nil,
        customProxyJump: String? = nil,
        portForwards: [PortForward] = [],
        keepAliveSeconds: Int? = 60,
        forwardAgent: Bool = false,
        useGhosttySSHWrapper: Bool = true,
        extraArgs: [String] = [],
        tabColor: TerminalTabColor = .none,
        logging: LoggingConfig? = nil,
        logonCommands: [String] = [],
        notes: String? = nil,
        workingDirectory: String? = nil,
        lastConnectedAt: Date? = nil,
        importOrigin: ImportOrigin? = nil
    ) {
        self.protocolType = protocolType
        self.hostname = hostname
        self.port = port
        self.username = username
        self.auth = auth
        self.proxyID = proxyID
        self.customProxyJump = customProxyJump
        self.portForwards = portForwards
        self.keepAliveSeconds = keepAliveSeconds
        self.forwardAgent = forwardAgent
        self.useGhosttySSHWrapper = useGhosttySSHWrapper
        self.extraArgs = extraArgs
        self.tabColor = tabColor
        self.logging = logging
        self.logonCommands = logonCommands
        self.notes = notes
        self.workingDirectory = workingDirectory
        self.lastConnectedAt = lastConnectedAt
        self.importOrigin = importOrigin
    }

    var hasProxy: Bool {
        if proxyID != nil { return true }
        if let customProxyJump, !customProxyJump.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }
}

// MARK: - Tree Query & Mutation Helpers

extension SessionLibrary {
    func node(id: UUID) -> SessionNode? {
        Self.findNode(id: id, in: root)
    }

    func parentFolderID(of nodeID: UUID) -> UUID? {
        Self.findParentFolderID(of: nodeID, in: root, currentParent: nil)
    }

    func folderPath(of nodeID: UUID) -> String {
        guard let segments = Self.findPathSegments(to: nodeID, in: root, prefix: []) else {
            return "Sessions"
        }
        // Drop the node's own name when returning its containing folder path.
        let folderSegments = segments.dropLast()
        if folderSegments.isEmpty { return "Sessions" }
        return (["Sessions"] + folderSegments).joined(separator: " / ")
    }

    func allHosts() -> [SessionNode] {
        var result: [SessionNode] = []
        Self.collectHosts(in: root, into: &result)
        return result
    }

    /// Returns all hosts paired with their containing folder path in a single O(N) DFS pass.
    func allHostsWithFolderPaths() -> [(node: SessionNode, folderPath: String)] {
        var result: [(node: SessionNode, folderPath: String)] = []
        Self.collectHostsWithFolderPaths(in: root, folderPath: "Sessions", into: &result)
        return result
    }

    func allFolders() -> [(id: UUID, path: String)] {
        var result: [(id: UUID, path: String)] = []
        Self.collectFolders(in: root, prefix: ["Sessions"], into: &result)
        return result
    }

    func containsDescendant(folderID: UUID, targetID: UUID) -> Bool {
        if folderID == targetID { return true }
        guard let folderNode = node(id: folderID),
              case let .folder(children) = folderNode.kind else {
            return false
        }
        return Self.findNode(id: targetID, in: children) != nil
    }

    func proxy(id: UUID?) -> ProxyProfile? {
        guard let id else { return nil }
        return proxies.first { $0.id == id }
    }

    mutating func insert(_ node: SessionNode, intoFolder folderID: UUID?, at index: Int? = nil) {
        if let folderID, Self.insertNode(node, intoFolder: folderID, at: index, in: &root) {
            return
        }
        if let index, index >= 0, index <= root.count {
            root.insert(node, at: index)
        } else {
            root.append(node)
        }
    }

    @discardableResult
    mutating func update(_ node: SessionNode) -> Bool {
        Self.updateNode(node, in: &root)
    }

    @discardableResult
    mutating func remove(id: UUID) -> SessionNode? {
        Self.removeNode(id: id, in: &root)
    }

    @discardableResult
    mutating func move(nodeID: UUID, toFolder targetFolderID: UUID?, at index: Int? = nil) -> Bool {
        // Prevent moving a folder into itself or any of its descendants.
        if let targetFolderID, containsDescendant(folderID: nodeID, targetID: targetFolderID) {
            return false
        }
        // Validate that target folder exists when non-nil.
        if let targetFolderID, node(id: targetFolderID)?.isFolder != true {
            return false
        }

        // Adjust target index when reordering within the same parent.
        var adjustedIndex = index
        if let targetIndex = index,
           parentFolderID(of: nodeID) == targetFolderID {
            let siblings: [SessionNode]
            if let targetFolderID, case let .folder(children) = node(id: targetFolderID)?.kind {
                siblings = children
            } else {
                siblings = root
            }
            if let currentIndex = siblings.firstIndex(where: { $0.id == nodeID }),
               currentIndex < targetIndex {
                adjustedIndex = targetIndex - 1
            }
        }

        guard let removed = remove(id: nodeID) else { return false }
        insert(removed, intoFolder: targetFolderID, at: adjustedIndex)
        return true
    }

    // MARK: Private Recursive Helpers

    private static func findNode(id: UUID, in nodes: [SessionNode]) -> SessionNode? {
        for node in nodes {
            if node.id == id { return node }
            if case let .folder(children) = node.kind,
               let found = findNode(id: id, in: children) {
                return found
            }
        }
        return nil
    }

    private static func findParentFolderID(
        of targetID: UUID,
        in nodes: [SessionNode],
        currentParent: UUID?
    ) -> UUID? {
        for node in nodes {
            if node.id == targetID { return currentParent }
            if case let .folder(children) = node.kind,
               let found = findParentFolderID(of: targetID, in: children, currentParent: node.id) {
                return found
            }
        }
        return nil
    }

    private static func findPathSegments(
        to targetID: UUID,
        in nodes: [SessionNode],
        prefix: [String]
    ) -> [String]? {
        for node in nodes {
            let nextPrefix = prefix + [node.name]
            if node.id == targetID { return nextPrefix }
            if case let .folder(children) = node.kind,
               let found = findPathSegments(to: targetID, in: children, prefix: nextPrefix) {
                return found
            }
        }
        return nil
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

    private static func collectHostsWithFolderPaths(
        in nodes: [SessionNode],
        folderPath: String,
        into result: inout [(node: SessionNode, folderPath: String)]
    ) {
        for node in nodes {
            switch node.kind {
            case .host:
                result.append((node: node, folderPath: folderPath))
            case let .folder(children):
                collectHostsWithFolderPaths(
                    in: children,
                    folderPath: "\(folderPath) / \(node.name)",
                    into: &result
                )
            }
        }
    }

    private static func collectFolders(
        in nodes: [SessionNode],
        prefix: [String],
        into result: inout [(id: UUID, path: String)]
    ) {
        for node in nodes {
            if case let .folder(children) = node.kind {
                let nextPrefix = prefix + [node.name]
                result.append((id: node.id, path: nextPrefix.joined(separator: " / ")))
                collectFolders(in: children, prefix: nextPrefix, into: &result)
            }
        }
    }

    private static func insertNode(
        _ newNode: SessionNode,
        intoFolder folderID: UUID,
        at index: Int?,
        in nodes: inout [SessionNode]
    ) -> Bool {
        for i in nodes.indices {
            if nodes[i].id == folderID, case var .folder(children) = nodes[i].kind {
                if let index, index >= 0, index <= children.count {
                    children.insert(newNode, at: index)
                } else {
                    children.append(newNode)
                }
                nodes[i].kind = .folder(children: children)
                return true
            }
            if case var .folder(children) = nodes[i].kind,
               insertNode(newNode, intoFolder: folderID, at: index, in: &children) {
                nodes[i].kind = .folder(children: children)
                return true
            }
        }
        return false
    }

    private static func updateNode(_ updated: SessionNode, in nodes: inout [SessionNode]) -> Bool {
        for i in nodes.indices {
            if nodes[i].id == updated.id {
                nodes[i] = updated
                return true
            }
            if case var .folder(children) = nodes[i].kind,
               updateNode(updated, in: &children) {
                nodes[i].kind = .folder(children: children)
                return true
            }
        }
        return false
    }

    private static func removeNode(id: UUID, in nodes: inout [SessionNode]) -> SessionNode? {
        if let idx = nodes.firstIndex(where: { $0.id == id }) {
            return nodes.remove(at: idx)
        }
        for i in nodes.indices {
            if case var .folder(children) = nodes[i].kind,
               let removed = removeNode(id: id, in: &children) {
                nodes[i].kind = .folder(children: children)
                return removed
            }
        }
        return nil
    }
}
