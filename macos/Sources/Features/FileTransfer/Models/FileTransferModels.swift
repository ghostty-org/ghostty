import Foundation

enum RemoteProtocol: String, Codable, Sendable, Equatable {
    case sftp
    case scp
}

/// POSIX file mode bits returned by SFTP v3 (`st_mode`).
struct RemoteFilePermissions: OptionSet, Codable, Sendable, Equatable, Hashable {
    let rawValue: UInt32

    static let fileTypeMask: UInt32 = 0o170000
    static let fifoType: UInt32 = 0o010000
    static let charDeviceType: UInt32 = 0o020000
    static let directoryType: UInt32 = 0o040000
    static let blockDeviceType: UInt32 = 0o060000
    static let regularFileType: UInt32 = 0o100000
    static let symlinkType: UInt32 = 0o120000
    static let socketType: UInt32 = 0o140000

    static let setUID = RemoteFilePermissions(rawValue: 0o4000)
    static let setGID = RemoteFilePermissions(rawValue: 0o2000)
    static let sticky = RemoteFilePermissions(rawValue: 0o1000)

    static let ownerRead = RemoteFilePermissions(rawValue: 0o0400)
    static let ownerWrite = RemoteFilePermissions(rawValue: 0o0200)
    static let ownerExecute = RemoteFilePermissions(rawValue: 0o0100)

    static let groupRead = RemoteFilePermissions(rawValue: 0o0040)
    static let groupWrite = RemoteFilePermissions(rawValue: 0o0020)
    static let groupExecute = RemoteFilePermissions(rawValue: 0o0010)

    static let otherRead = RemoteFilePermissions(rawValue: 0o0004)
    static let otherWrite = RemoteFilePermissions(rawValue: 0o0002)
    static let otherExecute = RemoteFilePermissions(rawValue: 0o0001)

    init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    var fileType: UInt32 {
        rawValue & Self.fileTypeMask
    }

    var modeBits: UInt32 {
        rawValue & 0o7777
    }

    var isDirectory: Bool {
        fileType == Self.directoryType
    }

    var isSymlink: Bool {
        fileType == Self.symlinkType
    }

    var isRegularFile: Bool {
        fileType == Self.regularFileType || fileType == 0
    }

    var octalString: String {
        String(format: "%04o", modeBits)
    }

    var symbolicString: String {
        let typeChar: Character
        switch fileType {
        case Self.directoryType: typeChar = "d"
        case Self.symlinkType: typeChar = "l"
        case Self.fifoType: typeChar = "p"
        case Self.socketType: typeChar = "s"
        case Self.charDeviceType: typeChar = "c"
        case Self.blockDeviceType: typeChar = "b"
        default: typeChar = "-"
        }

        let rwx: [(RemoteFilePermissions, String)] = [
            (.ownerRead, "r"), (.ownerWrite, "w"), (.ownerExecute, "x"),
            (.groupRead, "r"), (.groupWrite, "w"), (.groupExecute, "x"),
            (.otherRead, "r"), (.otherWrite, "w"), (.otherExecute, "x"),
        ]

        var chars: [Character] = [typeChar]
        chars.reserveCapacity(10)
        for (index, pair) in rwx.enumerated() {
            let isSet = contains(pair.0)
            if index == 2 && contains(.setUID) {
                chars.append(isSet ? "s" : "S")
            } else if index == 5 && contains(.setGID) {
                chars.append(isSet ? "s" : "S")
            } else if index == 8 && contains(.sticky) {
                chars.append(isSet ? "t" : "T")
            } else {
                chars.append(isSet ? Character(pair.1) : "-")
            }
        }
        return String(chars)
    }
}

struct RemoteFileAttributes: Sendable, Equatable, Hashable {
    var size: UInt64?
    var uid: UInt32?
    var gid: UInt32?
    var permissions: RemoteFilePermissions?
    var accessedAt: Date?
    var modifiedAt: Date?

    init(
        size: UInt64? = nil,
        uid: UInt32? = nil,
        gid: UInt32? = nil,
        permissions: RemoteFilePermissions? = nil,
        accessedAt: Date? = nil,
        modifiedAt: Date? = nil
    ) {
        self.size = size
        self.uid = uid
        self.gid = gid
        self.permissions = permissions
        self.accessedAt = accessedAt
        self.modifiedAt = modifiedAt
    }
}

struct RemoteFileEntry: Identifiable, Sendable, Equatable, Hashable {
    var id: String { path }
    let name: String
    let path: String
    let size: UInt64
    let permissions: RemoteFilePermissions
    let uid: UInt32?
    let gid: UInt32?
    let ownerName: String?
    let groupName: String?
    let modifiedAt: Date?
    let accessedAt: Date?
    let symlinkTarget: String?
    let symlinkTargetIsDirectory: Bool

    var isDirectory: Bool { permissions.isDirectory }
    var isSymlink: Bool { permissions.isSymlink }
    var isNavigableDirectory: Bool { isDirectory || (isSymlink && symlinkTargetIsDirectory) }
}

struct SFTPEndpoint: Sendable, Equatable {
    let hostID: UUID?
    let displayName: String
    let host: HostConfig
    let proxies: [ProxyProfile]

    init(
        hostID: UUID? = nil,
        displayName: String,
        host: HostConfig,
        proxies: [ProxyProfile] = []
    ) {
        self.hostID = hostID
        self.displayName = displayName
        self.host = host
        self.proxies = proxies
    }
}

struct TransferProgress: Sendable, Equatable {
    let bytesTransferred: UInt64
    let totalBytes: UInt64
    let bytesPerSecond: Double
}

struct TransferOptions: Sendable, Equatable {
    var resumeFromOffset: UInt64
    var preservePermissions: UInt32?
    var chunkSize: Int
    var maxInFlight: Int

    init(
        resumeFromOffset: UInt64 = 0,
        preservePermissions: UInt32? = nil,
        chunkSize: Int = 65_536,
        maxInFlight: Int = 16
    ) {
        self.resumeFromOffset = resumeFromOffset
        self.preservePermissions = preservePermissions
        self.chunkSize = max(1024, chunkSize)
        self.maxInFlight = max(1, maxInFlight)
    }
}

enum FileTransferError: Error, LocalizedError, Sendable, Equatable {
    case invalidEndpoint(String)
    case processLaunchFailed(String)
    case connectionFailed(String)
    case sftpSubsystemUnavailable(String)
    case protocolError(String)
    case unexpectedEOF
    case cancelled
    case sftpStatus(code: UInt32, message: String)
    case localIOError(String)
    case scpFailed(exitCode: Int32, stderr: String)

    var isEOF: Bool {
        if case let .sftpStatus(code, _) = self {
            return code == SFTPStatusCode.eof
        }
        return false
    }

    var isNoSuchFile: Bool {
        if case let .sftpStatus(code, _) = self {
            return code == SFTPStatusCode.noSuchFile
        }
        return false
    }

    var isPermissionDenied: Bool {
        if case let .sftpStatus(code, _) = self {
            return code == SFTPStatusCode.permissionDenied
        }
        return false
    }

    var isUnsupported: Bool {
        if case let .sftpStatus(code, _) = self {
            return code == SFTPStatusCode.opUnsupported
        }
        return false
    }

    var errorDescription: String? {
        switch self {
        case let .invalidEndpoint(msg):
            return "Invalid endpoint: \(msg)"
        case let .processLaunchFailed(msg):
            return "Failed to launch SSH/SFTP process: \(msg)"
        case let .connectionFailed(msg):
            return msg.isEmpty ? "Connection failed." : msg
        case let .sftpSubsystemUnavailable(msg):
            return msg.isEmpty ? "Remote server does not support the SFTP subsystem." : msg
        case let .protocolError(msg):
            return "SFTP protocol error: \(msg)"
        case .unexpectedEOF:
            return "Connection closed unexpectedly."
        case .cancelled:
            return "Operation cancelled."
        case let .sftpStatus(code, message):
            return message.isEmpty ? "SFTP error (code \(code))." : "\(message) (SFTP code \(code))"
        case let .localIOError(msg):
            return "Local file error: \(msg)"
        case let .scpFailed(exitCode, stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "SCP failed (exit code \(exitCode))." : trimmed
        }
    }
}

enum RemotePath {
    static func normalize(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "." }

        let isAbsolute = trimmed.hasPrefix("/")
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        var resolved: [Substring] = []
        for part in parts {
            if part == "." {
                continue
            } else if part == ".." {
                if let last = resolved.last, last != ".." {
                    resolved.removeLast()
                } else if !isAbsolute {
                    resolved.append(part)
                }
            } else {
                resolved.append(part)
            }
        }

        if isAbsolute {
            return resolved.isEmpty ? "/" : "/" + resolved.joined(separator: "/")
        }
        return resolved.isEmpty ? "." : resolved.joined(separator: "/")
    }

    static func join(_ base: String, _ name: String) -> String {
        if name.hasPrefix("/") {
            return normalize(name)
        }
        if base.isEmpty || base == "." {
            return normalize(name)
        }
        if base == "/" {
            return normalize("/\(name)")
        }
        return normalize("\(base)/\(name)")
    }

    static func parent(of path: String) -> String {
        let normalized = normalize(path)
        if normalized == "/" { return "/" }
        if normalized == "." { return "." }

        guard let slashIndex = normalized.lastIndex(of: "/") else {
            return "."
        }
        if slashIndex == normalized.startIndex {
            return "/"
        }
        return String(normalized[..<slashIndex])
    }

    static func lastComponent(of path: String) -> String {
        let normalized = normalize(path)
        if normalized == "/" { return "/" }
        guard let slashIndex = normalized.lastIndex(of: "/") else {
            return normalized
        }
        return String(normalized[normalized.index(after: slashIndex)...])
    }

    static func breadcrumbs(for path: String) -> [(name: String, path: String)] {
        let normalized = normalize(path)
        if normalized == "/" {
            return [(name: "/", path: "/")]
        }

        let isAbsolute = normalized.hasPrefix("/")
        var result: [(name: String, path: String)] = []
        var current = ""

        if isAbsolute {
            result.append((name: "/", path: "/"))
            current = ""
        }

        for part in normalized.split(separator: "/", omittingEmptySubsequences: true) {
            let component = String(part)
            if isAbsolute {
                current = current.isEmpty ? "/\(component)" : "\(current)/\(component)"
            } else {
                current = current.isEmpty ? component : "\(current)/\(component)"
            }
            result.append((name: component, path: current))
        }

        return result.isEmpty ? [(name: ".", path: ".")] : result
    }
}

protocol RemoteFileSystemClient: Sendable {
    var protocolKind: RemoteProtocol { get }
    func connect() async throws
    func disconnect() async
    func realpath(_ path: String) async throws -> String
    func listDirectory(at path: String, resolveSymlinks: Bool) async throws -> [RemoteFileEntry]
    func stat(_ path: String) async throws -> RemoteFileAttributes
    func lstat(_ path: String) async throws -> RemoteFileAttributes
    func readlink(_ path: String) async throws -> String
    func mkdir(_ path: String, permissions: UInt32?) async throws
    func mkdirRecursive(_ path: String) async throws
    func removeFile(_ path: String) async throws
    func removeDirectory(_ path: String) async throws
    func removeRecursive(_ path: String) async throws
    func rename(from oldPath: String, to newPath: String, overwrite: Bool) async throws
    func setPermissions(_ path: String, mode: UInt32) async throws
    func setAttributes(_ path: String, attributes: RemoteFileAttributes) async throws
    func downloadFile(
        remotePath: String,
        localURL: URL,
        options: TransferOptions,
        onProgress: (@Sendable (TransferProgress) -> Void)?
    ) async throws
    func uploadFile(
        localURL: URL,
        remotePath: String,
        options: TransferOptions,
        onProgress: (@Sendable (TransferProgress) -> Void)?
    ) async throws
}
