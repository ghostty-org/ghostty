import Foundation

/// Raw key-value pairs normalized from either a SecureCRT `.ini` file or an exported `.xml` node.
struct SecureCRTRawFields: Equatable, Sendable {
    var strings: [String: String] = [:]
    var dwords: [String: UInt32] = [:]
    var arrays: [String: [String]] = [:]

    func string(_ key: String, fallback: SecureCRTRawFields? = nil) -> String? {
        if let v = strings[key], !v.isEmpty { return v }
        if let v = fallback?.strings[key], !v.isEmpty { return v }
        return nil
    }

    func dword(_ key: String, fallback: SecureCRTRawFields? = nil) -> UInt32? {
        if let v = dwords[key] { return v }
        return fallback?.dwords[key]
    }

    func array(_ key: String, fallback: SecureCRTRawFields? = nil) -> [String]? {
        if let v = arrays[key], !v.isEmpty { return v }
        if let v = fallback?.arrays[key], !v.isEmpty { return v }
        return nil
    }
}

enum SecureCRTRawNode: Equatable, Sendable {
    case folder(name: String, relativePath: String, children: [SecureCRTRawNode])
    case session(name: String, relativePath: String, fields: SecureCRTRawFields)
}

/// Unified intermediate representation produced by both `.ini` directory and `.xml` parsers.
struct SecureCRTImportBundle: Equatable, Sendable {
    enum SourceKind: Equatable, Sendable {
        case iniDirectory(URL)
        case xmlFile(URL)
        case sshConfig(URL)
    }

    var sourceKind: SourceKind
    var rootEntries: [SecureCRTRawNode] = []
    var defaultFields: SecureCRTRawFields = SecureCRTRawFields()
    var firewalls: [String: SecureCRTRawFields] = [:]
}

enum ImportConflictStrategy: String, CaseIterable, Sendable {
    case skip
    case overwrite
    case keepCopy

    var displayName: String {
        switch self {
        case .skip: return "跳过已存在"
        case .overwrite: return "覆盖更新"
        case .keepCopy: return "保留副本"
        }
    }
}

struct SecureCRTImportOptions: Sendable {
    var importPasswords: Bool = true
    var passphrase: String = ""
    var importFirewalls: Bool = true
    var conflictStrategy: ImportConflictStrategy = .skip
    /// When non-nil, only sessions whose `relativePath` is included will be imported.
    var selectedRelativePaths: Set<String>? = nil
}

struct SecureCRTPreviewGroup: Identifiable, Equatable, Sendable {
    let id: String // Group path, e.g. "out/whu" or "" for root hosts
    let displayName: String
    let hostCount: Int
    let passwordCount: Int
    let sessionPaths: [String]
}

struct SecureCRTImportPreview: Equatable, Sendable {
    var folderCount: Int = 0
    var hostCount: Int = 0
    var decryptablePasswordCount: Int = 0
    var undecryptablePasswordCount: Int = 0
    var needsPassphrase: Bool = false
    var firewallCount: Int = 0
    var portForwardCount: Int = 0
    var warnings: [String] = []
    var groups: [SecureCRTPreviewGroup] = []
}

struct SecureCRTImportResult: Equatable, Sendable {
    var importedHosts: Int = 0
    var updatedHosts: Int = 0
    var skippedHosts: Int = 0
    var importedFolders: Int = 0
    var importedPasswords: Int = 0
    var importedProxies: Int = 0
    var warnings: [String] = []
}
