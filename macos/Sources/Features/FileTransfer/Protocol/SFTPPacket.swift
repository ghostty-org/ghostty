import Foundation

/// SFTP v3 packet type identifiers (`draft-ietf-secsh-filexfer-02`).
enum SFTPPacketType {
    static let initPacket: UInt8 = 1
    static let version: UInt8 = 2
    static let open: UInt8 = 3
    static let close: UInt8 = 4
    static let read: UInt8 = 5
    static let write: UInt8 = 6
    static let lstat: UInt8 = 7
    static let fstat: UInt8 = 8
    static let setstat: UInt8 = 9
    static let fsetstat: UInt8 = 10
    static let opendir: UInt8 = 11
    static let readdir: UInt8 = 12
    static let remove: UInt8 = 13
    static let mkdir: UInt8 = 14
    static let rmdir: UInt8 = 15
    static let realpath: UInt8 = 16
    static let stat: UInt8 = 17
    static let rename: UInt8 = 18
    static let readlink: UInt8 = 19
    static let symlink: UInt8 = 20

    static let status: UInt8 = 101
    static let handle: UInt8 = 102
    static let data: UInt8 = 103
    static let name: UInt8 = 104
    static let attrs: UInt8 = 105

    static let extended: UInt8 = 200
    static let extendedReply: UInt8 = 201
}

/// SFTP v3 status codes returned in `SSH_FXP_STATUS`.
enum SFTPStatusCode {
    static let ok: UInt32 = 0
    static let eof: UInt32 = 1
    static let noSuchFile: UInt32 = 2
    static let permissionDenied: UInt32 = 3
    static let failure: UInt32 = 4
    static let badMessage: UInt32 = 5
    static let noConnection: UInt32 = 6
    static let connectionLost: UInt32 = 7
    static let opUnsupported: UInt32 = 8
}

/// Flags for `SSH_FXP_OPEN`.
struct SFTPOpenFlags: OptionSet, Sendable, Equatable {
    let rawValue: UInt32

    static let read = SFTPOpenFlags(rawValue: 0x0000_0001)
    static let write = SFTPOpenFlags(rawValue: 0x0000_0002)
    static let append = SFTPOpenFlags(rawValue: 0x0000_0004)
    static let creat = SFTPOpenFlags(rawValue: 0x0000_0008)
    static let trunc = SFTPOpenFlags(rawValue: 0x0000_0010)
    static let excl = SFTPOpenFlags(rawValue: 0x0000_0020)
}

/// Attribute presence flags for SFTP v3 `ATTRS`.
struct SFTPAttrFlags: OptionSet, Sendable, Equatable {
    let rawValue: UInt32

    static let size = SFTPAttrFlags(rawValue: 0x0000_0001)
    static let uidgid = SFTPAttrFlags(rawValue: 0x0000_0002)
    static let permissions = SFTPAttrFlags(rawValue: 0x0000_0004)
    static let acmodtime = SFTPAttrFlags(rawValue: 0x0000_0008)
    static let extended = SFTPAttrFlags(rawValue: 0x8000_0000)
}

enum SFTPCodec {
    static let protocolVersion: UInt32 = 3
    static let maxPacketSize: Int = 16 * 1024 * 1024

    static func buildInitPacket(version: UInt32 = protocolVersion) -> Data {
        var writer = SFTPByteWriter()
        writer.writeUInt32(version)
        return writer.frame(type: SFTPPacketType.initPacket)
    }

    static func buildOpenPacket(
        requestID: UInt32,
        path: String,
        flags: SFTPOpenFlags,
        attributes: RemoteFileAttributes = RemoteFileAttributes()
    ) -> Data {
        var writer = SFTPByteWriter()
        writer.writeUInt32(requestID)
        writer.writeString(path)
        writer.writeUInt32(flags.rawValue)
        writer.writeAttributes(attributes)
        return writer.frame(type: SFTPPacketType.open)
    }

    static func buildClosePacket(requestID: UInt32, handle: Data) -> Data {
        var writer = SFTPByteWriter()
        writer.writeUInt32(requestID)
        writer.writeData(handle)
        return writer.frame(type: SFTPPacketType.close)
    }

    static func buildReadPacket(
        requestID: UInt32,
        handle: Data,
        offset: UInt64,
        length: UInt32
    ) -> Data {
        var writer = SFTPByteWriter()
        writer.writeUInt32(requestID)
        writer.writeData(handle)
        writer.writeUInt64(offset)
        writer.writeUInt32(length)
        return writer.frame(type: SFTPPacketType.read)
    }

    static func buildWritePacket(
        requestID: UInt32,
        handle: Data,
        offset: UInt64,
        data: Data
    ) -> Data {
        var writer = SFTPByteWriter(capacity: 24 + handle.count + data.count)
        writer.writeUInt32(requestID)
        writer.writeData(handle)
        writer.writeUInt64(offset)
        writer.writeData(data)
        return writer.frame(type: SFTPPacketType.write)
    }

    static func buildPathRequest(type: UInt8, requestID: UInt32, path: String) -> Data {
        var writer = SFTPByteWriter()
        writer.writeUInt32(requestID)
        writer.writeString(path)
        return writer.frame(type: type)
    }

    static func buildHandleRequest(type: UInt8, requestID: UInt32, handle: Data) -> Data {
        var writer = SFTPByteWriter()
        writer.writeUInt32(requestID)
        writer.writeData(handle)
        return writer.frame(type: type)
    }

    static func buildMkdirPacket(
        requestID: UInt32,
        path: String,
        permissions: UInt32? = nil
    ) -> Data {
        var writer = SFTPByteWriter()
        writer.writeUInt32(requestID)
        writer.writeString(path)
        let attrs = RemoteFileAttributes(permissions: permissions.map(RemoteFilePermissions.init(rawValue:)))
        writer.writeAttributes(attrs)
        return writer.frame(type: SFTPPacketType.mkdir)
    }

    static func buildSetStatPacket(
        requestID: UInt32,
        path: String,
        attributes: RemoteFileAttributes
    ) -> Data {
        var writer = SFTPByteWriter()
        writer.writeUInt32(requestID)
        writer.writeString(path)
        writer.writeAttributes(attributes)
        return writer.frame(type: SFTPPacketType.setstat)
    }

    static func buildFSetStatPacket(
        requestID: UInt32,
        handle: Data,
        attributes: RemoteFileAttributes
    ) -> Data {
        var writer = SFTPByteWriter()
        writer.writeUInt32(requestID)
        writer.writeData(handle)
        writer.writeAttributes(attributes)
        return writer.frame(type: SFTPPacketType.fsetstat)
    }

    static func buildRenamePacket(
        requestID: UInt32,
        oldPath: String,
        newPath: String
    ) -> Data {
        var writer = SFTPByteWriter()
        writer.writeUInt32(requestID)
        writer.writeString(oldPath)
        writer.writeString(newPath)
        return writer.frame(type: SFTPPacketType.rename)
    }

    static func buildPosixRenamePacket(
        requestID: UInt32,
        oldPath: String,
        newPath: String
    ) -> Data {
        var writer = SFTPByteWriter()
        writer.writeUInt32(requestID)
        writer.writeString("posix-rename@openssh.com")
        writer.writeString(oldPath)
        writer.writeString(newPath)
        return writer.frame(type: SFTPPacketType.extended)
    }

    static func decodeServerPacket(from payload: Data) throws -> SFTPServerPacket {
        var reader = SFTPByteReader(data: payload)
        let type = try reader.readUInt8()

        switch type {
        case SFTPPacketType.version:
            let version = try reader.readUInt32()
            var extensions: [String: String] = [:]
            while reader.remainingCount > 0 {
                let name = try reader.readString()
                let value = try reader.readString()
                extensions[name] = value
            }
            return .version(version: version, extensions: extensions)

        case SFTPPacketType.status:
            let requestID = try reader.readUInt32()
            let code = try reader.readUInt32()
            let message = reader.remainingCount >= 4 ? (try reader.readString()) : ""
            return .status(requestID: requestID, code: code, message: message)

        case SFTPPacketType.handle:
            let requestID = try reader.readUInt32()
            let handle = try reader.readData()
            return .handle(requestID: requestID, handle: handle)

        case SFTPPacketType.data:
            let requestID = try reader.readUInt32()
            let data = try reader.readData()
            return .data(requestID: requestID, payload: data)

        case SFTPPacketType.name:
            let requestID = try reader.readUInt32()
            let count = try reader.readUInt32()
            guard count <= 1_000_000 else {
                throw FileTransferError.protocolError("Unreasonable SSH_FXP_NAME entry count: \(count)")
            }
            var entries: [SFTPNameEntry] = []
            entries.reserveCapacity(Int(min(count, 4096)))
            for _ in 0..<count {
                let filename = try reader.readString()
                let longname = try reader.readString()
                let attributes = try reader.readAttributes()
                entries.append(SFTPNameEntry(filename: filename, longname: longname, attributes: attributes))
            }
            return .name(requestID: requestID, entries: entries)

        case SFTPPacketType.attrs:
            let requestID = try reader.readUInt32()
            let attributes = try reader.readAttributes()
            return .attrs(requestID: requestID, attributes: attributes)

        case SFTPPacketType.extendedReply:
            let requestID = try reader.readUInt32()
            let rest = reader.readRemainingData()
            return .extendedReply(requestID: requestID, payload: rest)

        default:
            throw FileTransferError.protocolError("Unexpected SFTP packet type: \(type)")
        }
    }
}

struct SFTPNameEntry: Sendable, Equatable {
    let filename: String
    let longname: String
    let attributes: RemoteFileAttributes

    /// Parses owner and group columns from an `ls -l`-formatted SFTP `longname`.
    static func parseOwnerGroup(from longname: String) -> (owner: String?, group: String?) {
        let tokens = longname.split(whereSeparator: { $0 == " " || $0 == "\t" })
        // Standard format: <perms> <links> <owner> <group> <size> <month> <day> <time/year> <name>
        guard tokens.count >= 4 else { return (nil, nil) }
        return (String(tokens[2]), String(tokens[3]))
    }
}

enum SFTPServerPacket: Sendable, Equatable {
    case version(version: UInt32, extensions: [String: String])
    case status(requestID: UInt32, code: UInt32, message: String)
    case handle(requestID: UInt32, handle: Data)
    case data(requestID: UInt32, payload: Data)
    case name(requestID: UInt32, entries: [SFTPNameEntry])
    case attrs(requestID: UInt32, attributes: RemoteFileAttributes)
    case extendedReply(requestID: UInt32, payload: Data)

    var requestID: UInt32? {
        switch self {
        case .version:
            return nil
        case let .status(id, _, _),
             let .handle(id, _),
             let .data(id, _),
             let .name(id, _),
             let .attrs(id, _),
             let .extendedReply(id, _):
            return id
        }
    }
}

struct SFTPByteWriter {
    private(set) var bytes: Data

    init(capacity: Int = 64) {
        self.bytes = Data(capacity: 5 + capacity)
        // Reserve 4-byte length prefix + 1-byte packet type for in-place framing.
        self.bytes.append(contentsOf: [0, 0, 0, 0, 0])
    }

    mutating func writeUInt8(_ value: UInt8) {
        bytes.append(value)
    }

    mutating func writeUInt32(_ value: UInt32) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { bytes.append(contentsOf: $0) }
    }

    mutating func writeUInt64(_ value: UInt64) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { bytes.append(contentsOf: $0) }
    }

    mutating func writeData(_ data: Data) {
        writeUInt32(UInt32(data.count))
        bytes.append(data)
    }

    mutating func writeString(_ string: String) {
        let utf8 = string.utf8
        writeUInt32(UInt32(utf8.count))
        bytes.append(contentsOf: utf8)
    }

    mutating func writeAttributes(_ attributes: RemoteFileAttributes) {
        var flags = SFTPAttrFlags()
        if attributes.size != nil { flags.insert(.size) }
        if attributes.uid != nil && attributes.gid != nil { flags.insert(.uidgid) }
        if attributes.permissions != nil { flags.insert(.permissions) }
        if attributes.accessedAt != nil || attributes.modifiedAt != nil { flags.insert(.acmodtime) }

        writeUInt32(flags.rawValue)
        if let size = attributes.size {
            writeUInt64(size)
        }
        if let uid = attributes.uid, let gid = attributes.gid {
            writeUInt32(uid)
            writeUInt32(gid)
        }
        if let permissions = attributes.permissions {
            writeUInt32(permissions.rawValue)
        }
        if flags.contains(.acmodtime) {
            let atime = Self.unixTimestamp(from: attributes.accessedAt ?? attributes.modifiedAt)
            let mtime = Self.unixTimestamp(from: attributes.modifiedAt ?? attributes.accessedAt)
            writeUInt32(atime)
            writeUInt32(mtime)
        }
    }

    mutating func frame(type: UInt8) -> Data {
        let packetLength = UInt32(bytes.count - 4)
        bytes.withUnsafeMutableBytes { raw in
            guard raw.count >= 5 else { return }
            raw[0] = UInt8((packetLength >> 24) & 0xff)
            raw[1] = UInt8((packetLength >> 16) & 0xff)
            raw[2] = UInt8((packetLength >> 8) & 0xff)
            raw[3] = UInt8(packetLength & 0xff)
            raw[4] = type
        }
        return bytes
    }

    private static func unixTimestamp(from date: Date?) -> UInt32 {
        guard let date else { return 0 }
        let seconds = date.timeIntervalSince1970
        if seconds <= 0 { return 0 }
        if seconds >= Double(UInt32.max) { return UInt32.max }
        return UInt32(seconds)
    }
}

struct SFTPByteReader {
    private let data: Data
    private var cursor: Int

    var remainingCount: Int {
        data.endIndex - cursor
    }

    init(data: Data) {
        self.data = data
        self.cursor = data.startIndex
    }

    mutating func readUInt8() throws -> UInt8 {
        guard remainingCount >= 1 else {
            throw FileTransferError.protocolError("Truncated uint8 field in SFTP packet.")
        }
        let value = data[cursor]
        cursor += 1
        return value
    }

    mutating func readUInt32() throws -> UInt32 {
        guard remainingCount >= 4 else {
            throw FileTransferError.protocolError("Truncated uint32 field in SFTP packet.")
        }
        let b0 = UInt32(data[cursor])
        let b1 = UInt32(data[cursor + 1])
        let b2 = UInt32(data[cursor + 2])
        let b3 = UInt32(data[cursor + 3])
        cursor += 4
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    mutating func readUInt64() throws -> UInt64 {
        guard remainingCount >= 8 else {
            throw FileTransferError.protocolError("Truncated uint64 field in SFTP packet.")
        }
        let high = UInt64(try readUInt32())
        let low = UInt64(try readUInt32())
        return (high << 32) | low
    }

    mutating func readData() throws -> Data {
        let length = Int(try readUInt32())
        guard length >= 0, length <= SFTPCodec.maxPacketSize, remainingCount >= length else {
            throw FileTransferError.protocolError("Invalid or truncated length-prefixed data (\(length) bytes).")
        }
        let end = cursor + length
        let slice = data[cursor..<end]
        cursor = end
        return Data(slice)
    }

    mutating func readString() throws -> String {
        let slice = try readData()
        return String(decoding: slice, as: UTF8.self)
    }

    mutating func readRemainingData() -> Data {
        let slice = data[cursor..<data.endIndex]
        cursor = data.endIndex
        return Data(slice)
    }

    mutating func readAttributes() throws -> RemoteFileAttributes {
        let flags = SFTPAttrFlags(rawValue: try readUInt32())
        var attributes = RemoteFileAttributes()

        if flags.contains(.size) {
            attributes.size = try readUInt64()
        }
        if flags.contains(.uidgid) {
            attributes.uid = try readUInt32()
            attributes.gid = try readUInt32()
        }
        if flags.contains(.permissions) {
            attributes.permissions = RemoteFilePermissions(rawValue: try readUInt32())
        }
        if flags.contains(.acmodtime) {
            let atime = try readUInt32()
            let mtime = try readUInt32()
            attributes.accessedAt = Date(timeIntervalSince1970: TimeInterval(atime))
            attributes.modifiedAt = Date(timeIntervalSince1970: TimeInterval(mtime))
        }
        if flags.contains(.extended) {
            let count = try readUInt32()
            guard count <= 1024 else {
                throw FileTransferError.protocolError("Unreasonable extended attribute count: \(count)")
            }
            for _ in 0..<count {
                _ = try readData() // extended_type
                _ = try readData() // extended_data
            }
        }

        return attributes
    }
}
