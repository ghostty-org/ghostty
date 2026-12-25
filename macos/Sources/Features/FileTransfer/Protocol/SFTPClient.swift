import Foundation

/// Pipelined asynchronous SFTP v3 client communicating over an `SFTPByteStream`
/// (in production `/usr/bin/ssh -s sftp`, in tests `/usr/libexec/sftp-server`).
actor SFTPClient: RemoteFileSystemClient {
    let protocolKind: RemoteProtocol = .sftp

    private let stream: SFTPByteStream
    private var nextRequestID: UInt32 = 1
    private var pending: [UInt32: CheckedContinuation<SFTPServerPacket, Error>] = [:]
    private var readerTask: Task<Void, Never>?
    private var isConnected = false
    private var isClosed = false

    private(set) var serverVersion: UInt32 = 0
    private(set) var serverExtensions: [String: String] = [:]

    var supportsPosixRename: Bool {
        serverExtensions["posix-rename@openssh.com"] != nil
    }

    init(stream: SFTPByteStream) {
        self.stream = stream
    }

    /// Convenience initializer targeting an SSH host via `/usr/bin/ssh -s sftp`.
    init(
        endpoint: SFTPEndpoint,
        controlMode: ControlMasterMode = .none,
        credentials: CredentialStoring = KeychainCredentialStore.shared,
        interactiveHandler: AskpassInteractiveHandler? = nil
    ) throws {
        let args = try SSHTransportBuilder.buildSFTPArguments(for: endpoint, controlMode: controlMode)
        let entries = SSHTransportBuilder.buildAskpassEntries(for: endpoint, credentials: credentials)
        let askpassSession: AskpassSession?
        if !entries.isEmpty || interactiveHandler != nil {
            askpassSession = try AskpassBridge.shared.prepareSession(
                entries: entries,
                timeout: 120,
                interactiveHandler: interactiveHandler
            )
        } else {
            askpassSession = nil
        }
        self.stream = ProcessSFTPTransport(
            executablePath: SSHTransportBuilder.sshExecutablePath,
            arguments: args,
            askpassSession: askpassSession
        )
    }

    // MARK: - Lifecycle

    func connect() async throws {
        guard !isConnected else { return }
        guard !isClosed else { throw FileTransferError.cancelled }

        try stream.start()

        let initPacket = SFTPCodec.buildInitPacket(version: SFTPCodec.protocolVersion)
        do {
            try await stream.write(initPacket)
            let packet = try await readNextPacket()
            guard case let .version(version, extensions) = packet else {
                throw FileTransferError.protocolError("Expected SSH_FXP_VERSION reply from server.")
            }
            self.serverVersion = version
            self.serverExtensions = extensions
            self.isConnected = true
            startReaderLoop()
        } catch {
            let stderr = stream.stderrSnapshot
            stream.close()
            isClosed = true

            if let transferError = error as? FileTransferError,
               case .protocolError = transferError {
                throw transferError
            }
            if SSHTransportBuilder.isSFTPSubsystemUnavailable(stderr: stderr) {
                throw FileTransferError.sftpSubsystemUnavailable(stderr)
            }
            throw FileTransferError.connectionFailed(stderr.isEmpty ? error.localizedDescription : stderr)
        }
    }

    func disconnect() async {
        guard !isClosed else { return }
        isClosed = true
        isConnected = false
        readerTask?.cancel()
        readerTask = nil
        stream.close()
        failAllPending(with: FileTransferError.unexpectedEOF)
    }

    /// Synchronously closes pipes and terminates the child SSH/SFTP process (used on app exit).
    nonisolated func forceCloseTransport() {
        stream.close()
    }

    // MARK: - Path & Metadata Operations

    func realpath(_ path: String) async throws -> String {
        let reply = try await sendPacket { id in
            SFTPCodec.buildPathRequest(type: SFTPPacketType.realpath, requestID: id, path: path)
        }
        switch reply {
        case let .name(_, entries):
            guard let first = entries.first else {
                throw FileTransferError.protocolError("Empty SSH_FXP_NAME reply for realpath(\(path)).")
            }
            return first.filename
        case let .status(_, code, message):
            throw FileTransferError.sftpStatus(code: code, message: message)
        default:
            throw FileTransferError.protocolError("Unexpected reply to realpath.")
        }
    }

    func stat(_ path: String) async throws -> RemoteFileAttributes {
        try await requestAttributes(type: SFTPPacketType.stat, path: path)
    }

    func lstat(_ path: String) async throws -> RemoteFileAttributes {
        try await requestAttributes(type: SFTPPacketType.lstat, path: path)
    }

    func readlink(_ path: String) async throws -> String {
        let reply = try await sendPacket { id in
            SFTPCodec.buildPathRequest(type: SFTPPacketType.readlink, requestID: id, path: path)
        }
        switch reply {
        case let .name(_, entries):
            guard let first = entries.first else {
                throw FileTransferError.protocolError("Empty SSH_FXP_NAME reply for readlink(\(path)).")
            }
            return first.filename
        case let .status(_, code, message):
            throw FileTransferError.sftpStatus(code: code, message: message)
        default:
            throw FileTransferError.protocolError("Unexpected reply to readlink.")
        }
    }

    func listDirectory(at path: String, resolveSymlinks: Bool = true) async throws -> [RemoteFileEntry] {
        let normalizedDir = path.isEmpty ? "." : RemotePath.normalize(path)
        let handle = try await openDirectory(at: normalizedDir)
        var rawEntries: [SFTPNameEntry] = []

        do {
            while true {
                try Task.checkCancellation()
                let reply = try await sendPacket { id in
                    SFTPCodec.buildHandleRequest(type: SFTPPacketType.readdir, requestID: id, handle: handle)
                }
                switch reply {
                case let .name(_, entries):
                    if entries.isEmpty {
                        break
                    }
                    rawEntries.append(contentsOf: entries)
                case let .status(_, code, message):
                    if code == SFTPStatusCode.eof {
                        try? await closeHandle(handle)
                        return await buildDirectoryEntries(
                            rawEntries,
                            baseDir: normalizedDir,
                            resolveSymlinks: resolveSymlinks
                        )
                    }
                    throw FileTransferError.sftpStatus(code: code, message: message)
                default:
                    throw FileTransferError.protocolError("Unexpected reply to readdir.")
                }
            }
        } catch {
            try? await closeHandle(handle)
            if error is CancellationError {
                throw FileTransferError.cancelled
            }
            throw error
        }
    }

    func mkdir(_ path: String, permissions: UInt32? = nil) async throws {
        let reply = try await sendPacket { id in
            SFTPCodec.buildMkdirPacket(requestID: id, path: path, permissions: permissions)
        }
        try expectOK(reply)
    }

    func mkdirRecursive(_ path: String) async throws {
        let normalized = RemotePath.normalize(path)
        guard normalized != "/" && normalized != "." else { return }

        let parts = normalized.split(separator: "/", omittingEmptySubsequences: true)
        var current = normalized.hasPrefix("/") ? "" : ""
        let isAbsolute = normalized.hasPrefix("/")

        for part in parts {
            if isAbsolute {
                current += "/\(part)"
            } else {
                current = current.isEmpty ? String(part) : "\(current)/\(part)"
            }
            do {
                let attrs = try await stat(current)
                if let perms = attrs.permissions, !perms.isDirectory {
                    throw FileTransferError.sftpStatus(
                        code: SFTPStatusCode.failure,
                        message: "\(current) exists and is not a directory."
                    )
                }
            } catch let error as FileTransferError where error.isNoSuchFile {
                try await mkdir(current, permissions: 0o755)
            }
        }
    }

    func removeFile(_ path: String) async throws {
        let reply = try await sendPacket { id in
            SFTPCodec.buildPathRequest(type: SFTPPacketType.remove, requestID: id, path: path)
        }
        try expectOK(reply)
    }

    func removeDirectory(_ path: String) async throws {
        let reply = try await sendPacket { id in
            SFTPCodec.buildPathRequest(type: SFTPPacketType.rmdir, requestID: id, path: path)
        }
        try expectOK(reply)
    }

    /// Recursively removes a directory or file without ever following symlinks.
    func removeRecursive(_ path: String) async throws {
        let normalized = RemotePath.normalize(path)
        guard normalized != "/" && normalized != "." else {
            throw FileTransferError.sftpStatus(code: SFTPStatusCode.permissionDenied, message: "Refusing to delete root or current directory.")
        }

        let attrs = try await lstat(normalized)
        guard let permissions = attrs.permissions, permissions.isDirectory else {
            try await removeFile(normalized)
            return
        }

        let children = try await listDirectory(at: normalized, resolveSymlinks: false)
        for child in children {
            try Task.checkCancellation()
            if child.isDirectory && !child.isSymlink {
                try await removeRecursive(child.path)
            } else {
                try await removeFile(child.path)
            }
        }
        try await removeDirectory(normalized)
    }

    func rename(from oldPath: String, to newPath: String, overwrite: Bool = false) async throws {
        if overwrite && supportsPosixRename {
            let reply = try await sendPacket { id in
                SFTPCodec.buildPosixRenamePacket(requestID: id, oldPath: oldPath, newPath: newPath)
            }
            if case let .status(_, code, _) = reply, code == SFTPStatusCode.ok {
                return
            }
            // Fall through to standard rename if server returned unsupported.
            if case let .status(_, code, message) = reply, code != SFTPStatusCode.opUnsupported {
                throw FileTransferError.sftpStatus(code: code, message: message)
            }
        }

        if overwrite {
            // Standard SFTP v3 RENAME fails if target already exists.
            do {
                let targetAttrs = try await lstat(newPath)
                if targetAttrs.permissions?.isDirectory != true {
                    try await removeFile(newPath)
                }
            } catch let error as FileTransferError where error.isNoSuchFile {
                // Target does not exist, proceed directly.
            }
        }

        let reply = try await sendPacket { id in
            SFTPCodec.buildRenamePacket(requestID: id, oldPath: oldPath, newPath: newPath)
        }
        try expectOK(reply)
    }

    func setPermissions(_ path: String, mode: UInt32) async throws {
        let attrs = RemoteFileAttributes(permissions: RemoteFilePermissions(rawValue: mode & 0o7777))
        try await setAttributes(path, attributes: attrs)
    }

    func setAttributes(_ path: String, attributes: RemoteFileAttributes) async throws {
        let reply = try await sendPacket { id in
            SFTPCodec.buildSetStatPacket(requestID: id, path: path, attributes: attributes)
        }
        try expectOK(reply)
    }

    // MARK: - Pipelined File Transfers

    func downloadFile(
        remotePath: String,
        localURL: URL,
        options: TransferOptions = TransferOptions(),
        onProgress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws {
        let handle = try await openFile(path: remotePath, flags: [.read])

        let totalBytes: UInt64
        if let fstatSize = try? await fstat(handle: handle).size {
            totalBytes = fstatSize
        } else {
            totalBytes = (try? await stat(remotePath).size) ?? 0
        }

        let fm = FileManager.default
        let parentDir = localURL.deletingLastPathComponent()
        let startOffset = options.resumeFromOffset
        let localFileHandle: FileHandle
        do {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

            if startOffset > 0, fm.fileExists(atPath: localURL.path) {
                guard let existing = FileHandle(forWritingAtPath: localURL.path) else {
                    throw FileTransferError.localIOError("Cannot open \(localURL.path) for resume write.")
                }
                try existing.seek(toOffset: startOffset)
                localFileHandle = existing
            } else {
                guard fm.createFile(atPath: localURL.path, contents: nil) else {
                    throw FileTransferError.localIOError("Cannot create \(localURL.path).")
                }
                guard let created = FileHandle(forWritingAtPath: localURL.path) else {
                    throw FileTransferError.localIOError("Cannot open \(localURL.path) for writing.")
                }
                localFileHandle = created
            }
        } catch {
            try? await closeHandle(handle)
            throw error
        }
        defer {
            try? localFileHandle.close()
        }

        // If already complete on resume, emit final progress and return.
        if totalBytes > 0 && startOffset >= totalBytes {
            try? await closeHandle(handle)
            onProgress?(TransferProgress(bytesTransferred: startOffset, totalBytes: totalBytes, bytesPerSecond: 0))
            return
        }

        let chunkSize = options.chunkSize
        let maxInFlight = options.maxInFlight
        let startTime = Date()
        var lastReportTime = Date.distantPast

        var nextRequestOffset = startOffset
        var writeOffset = startOffset
        var reachedEOF = false

        struct InFlightRead {
            let offset: UInt64
            let requestedLength: Int
            let requestID: UInt32
        }
        var inFlight: [InFlightRead] = []

        func reportProgress(force: Bool = false) {
            guard let onProgress else { return }
            let now = Date()
            if !force && now.timeIntervalSince(lastReportTime) < 0.18 {
                return
            }
            lastReportTime = now
            let elapsed = max(now.timeIntervalSince(startTime), 0.001)
            let sessionBytes = writeOffset >= startOffset ? (writeOffset - startOffset) : 0
            let rate = Double(sessionBytes) / elapsed
            onProgress(TransferProgress(
                bytesTransferred: writeOffset,
                totalBytes: max(totalBytes, writeOffset),
                bytesPerSecond: rate
            ))
        }

        func fillWindow() async throws {
            while !reachedEOF && inFlight.count < maxInFlight {
                if totalBytes > 0 && nextRequestOffset >= totalBytes {
                    break
                }
                let remaining = totalBytes > 0 ? min(UInt64(chunkSize), totalBytes - nextRequestOffset) : UInt64(chunkSize)
                let reqLen = Int(max(1, remaining))
                let reqOffset = nextRequestOffset
                let reqID = try await enqueuePacket { id in
                    SFTPCodec.buildReadPacket(requestID: id, handle: handle, offset: reqOffset, length: UInt32(reqLen))
                }
                inFlight.append(InFlightRead(offset: reqOffset, requestedLength: reqLen, requestID: reqID))
                nextRequestOffset += UInt64(reqLen)
            }
        }

        reportProgress(force: true)

        do {
            try await fillWindow()

            while let head = inFlight.first {
                try Task.checkCancellation()
                inFlight.removeFirst()

                let reply = try await awaitResponse(for: head.requestID)
                switch reply {
                case let .data(_, payload):
                    if payload.isEmpty {
                        reachedEOF = true
                        // Cancel/discard any remaining speculative reads.
                        for extra in inFlight {
                            discardPending(requestID: extra.requestID)
                        }
                        inFlight.removeAll()
                        break
                    }

                    try localFileHandle.write(contentsOf: payload)
                    writeOffset += UInt64(payload.count)
                    reportProgress()

                    // Handle legal SFTP short reads safely without offset corruption.
                    if payload.count < head.requestedLength && (totalBytes == 0 || writeOffset < totalBytes) {
                        for extra in inFlight {
                            discardPending(requestID: extra.requestID)
                        }
                        inFlight.removeAll()
                        nextRequestOffset = writeOffset
                    }

                    try await fillWindow()

                case let .status(_, code, message):
                    if code == SFTPStatusCode.eof {
                        reachedEOF = true
                        for extra in inFlight {
                            discardPending(requestID: extra.requestID)
                        }
                        inFlight.removeAll()
                    } else {
                        throw FileTransferError.sftpStatus(code: code, message: message)
                    }

                default:
                    throw FileTransferError.protocolError("Unexpected reply to SSH_FXP_READ.")
                }
            }
        } catch {
            for extra in inFlight {
                discardPending(requestID: extra.requestID)
            }
            try? await closeHandle(handle)
            if error is CancellationError {
                throw FileTransferError.cancelled
            }
            throw error
        }

        try? await closeHandle(handle)
        reportProgress(force: true)
    }

    func uploadFile(
        localURL: URL,
        remotePath: String,
        options: TransferOptions = TransferOptions(),
        onProgress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: localURL.path) else {
            throw FileTransferError.localIOError("Local file not found: \(localURL.path)")
        }
        let localAttrs = try fm.attributesOfItem(atPath: localURL.path)
        let totalBytes = (localAttrs[.size] as? NSNumber)?.uint64Value ?? 0

        guard let localFileHandle = FileHandle(forReadingAtPath: localURL.path) else {
            throw FileTransferError.localIOError("Cannot open \(localURL.path) for reading.")
        }
        defer {
            try? localFileHandle.close()
        }

        let startOffset = min(options.resumeFromOffset, totalBytes)
        if startOffset > 0 {
            try localFileHandle.seek(toOffset: startOffset)
        }

        // Critical: never pass .trunc or .append when resuming from a byte offset.
        let openFlags: SFTPOpenFlags = startOffset > 0
            ? [.write, .creat]
            : [.write, .creat, .trunc]

        let openAttrs = RemoteFileAttributes(
            permissions: options.preservePermissions.map { RemoteFilePermissions(rawValue: $0 & 0o7777) }
        )
        let handle = try await openFile(path: remotePath, flags: openFlags, attributes: openAttrs)

        let chunkSize = options.chunkSize
        let maxInFlight = options.maxInFlight
        let startTime = Date()
        var lastReportTime = Date.distantPast

        var currentOffset = startOffset
        var acknowledgedBytes = startOffset

        struct InFlightWrite {
            let requestID: UInt32
            let byteCount: Int
        }
        var inFlight: [InFlightWrite] = []

        func reportProgress(force: Bool = false) {
            guard let onProgress else { return }
            let now = Date()
            if !force && now.timeIntervalSince(lastReportTime) < 0.18 {
                return
            }
            lastReportTime = now
            let elapsed = max(now.timeIntervalSince(startTime), 0.001)
            let sessionBytes = acknowledgedBytes >= startOffset ? (acknowledgedBytes - startOffset) : 0
            let rate = Double(sessionBytes) / elapsed
            onProgress(TransferProgress(
                bytesTransferred: acknowledgedBytes,
                totalBytes: totalBytes,
                bytesPerSecond: rate
            ))
        }

        func drainOne() async throws {
            guard !inFlight.isEmpty else { return }
            let head = inFlight.removeFirst()
            let reply = try await awaitResponse(for: head.requestID)
            try expectOK(reply)
            acknowledgedBytes += UInt64(head.byteCount)
            reportProgress()
        }

        reportProgress(force: true)

        do {
            while currentOffset < totalBytes {
                try Task.checkCancellation()
                while inFlight.count >= maxInFlight {
                    try await drainOne()
                }

                let toRead = Int(min(UInt64(chunkSize), totalBytes - currentOffset))
                guard let chunk = try localFileHandle.read(upToCount: toRead), !chunk.isEmpty else {
                    break
                }

                let writeOffset = currentOffset
                let reqID = try await enqueuePacket { id in
                    SFTPCodec.buildWritePacket(requestID: id, handle: handle, offset: writeOffset, data: chunk)
                }
                inFlight.append(InFlightWrite(requestID: reqID, byteCount: chunk.count))
                currentOffset += UInt64(chunk.count)
            }

            while !inFlight.isEmpty {
                try Task.checkCancellation()
                try await drainOne()
            }

            if let mode = options.preservePermissions {
                let attrs = RemoteFileAttributes(permissions: RemoteFilePermissions(rawValue: mode & 0o7777))
                if let fsetReply = try? await sendPacket({ id in
                    SFTPCodec.buildFSetStatPacket(requestID: id, handle: handle, attributes: attrs)
                }), case let .status(_, code, _) = fsetReply, code == SFTPStatusCode.ok {
                    // Applied via fsetstat.
                } else {
                    try? await setPermissions(remotePath, mode: mode)
                }
            }
        } catch {
            for extra in inFlight {
                discardPending(requestID: extra.requestID)
            }
            try? await closeHandle(handle)
            if error is CancellationError {
                throw FileTransferError.cancelled
            }
            throw error
        }

        try? await closeHandle(handle)
        reportProgress(force: true)
    }

    // MARK: - Private Handle & Protocol Helpers

    private func openDirectory(at path: String) async throws -> Data {
        let reply = try await sendPacket { id in
            SFTPCodec.buildPathRequest(type: SFTPPacketType.opendir, requestID: id, path: path)
        }
        return try expectHandle(reply)
    }

    private func openFile(
        path: String,
        flags: SFTPOpenFlags,
        attributes: RemoteFileAttributes = RemoteFileAttributes()
    ) async throws -> Data {
        let reply = try await sendPacket { id in
            SFTPCodec.buildOpenPacket(requestID: id, path: path, flags: flags, attributes: attributes)
        }
        return try expectHandle(reply)
    }

    private func closeHandle(_ handle: Data) async throws {
        let reply = try await sendPacket { id in
            SFTPCodec.buildClosePacket(requestID: id, handle: handle)
        }
        try expectOK(reply)
    }

    private func fstat(handle: Data) async throws -> RemoteFileAttributes {
        let reply = try await sendPacket { id in
            SFTPCodec.buildHandleRequest(type: SFTPPacketType.fstat, requestID: id, handle: handle)
        }
        switch reply {
        case let .attrs(_, attrs):
            return attrs
        case let .status(_, code, message):
            throw FileTransferError.sftpStatus(code: code, message: message)
        default:
            throw FileTransferError.protocolError("Unexpected reply to fstat.")
        }
    }

    private func requestAttributes(type: UInt8, path: String) async throws -> RemoteFileAttributes {
        let reply = try await sendPacket { id in
            SFTPCodec.buildPathRequest(type: type, requestID: id, path: path)
        }
        switch reply {
        case let .attrs(_, attrs):
            return attrs
        case let .status(_, code, message):
            throw FileTransferError.sftpStatus(code: code, message: message)
        default:
            throw FileTransferError.protocolError("Unexpected reply to stat/lstat.")
        }
    }

    private func buildDirectoryEntries(
        _ rawEntries: [SFTPNameEntry],
        baseDir: String,
        resolveSymlinks: Bool
    ) async -> [RemoteFileEntry] {
        struct PreparedEntry {
            let name: String
            let fullPath: String
            let raw: SFTPNameEntry
            let perms: RemoteFilePermissions
            let ownerName: String?
            let groupName: String?
            var symlinkTarget: String?
            var symlinkTargetIsDir: Bool = false
        }

        var prepared: [PreparedEntry] = []
        prepared.reserveCapacity(rawEntries.count)
        var symlinkIndices: [Int] = []

        for raw in rawEntries {
            guard raw.filename != "." && raw.filename != ".." else { continue }
            let fullPath = RemotePath.join(baseDir, raw.filename)
            let perms = raw.attributes.permissions ?? RemoteFilePermissions(rawValue: 0)
            let (ownerName, groupName) = SFTPNameEntry.parseOwnerGroup(from: raw.longname)
            if resolveSymlinks && perms.isSymlink {
                symlinkIndices.append(prepared.count)
            }
            prepared.append(PreparedEntry(
                name: raw.filename,
                fullPath: fullPath,
                raw: raw,
                perms: perms,
                ownerName: ownerName,
                groupName: groupName
            ))
        }

        // Pipeline symlink readlink + stat requests in bounded batches to cut RTTs on dense dirs.
        if !symlinkIndices.isEmpty {
            let batchSize = 16
            var batchStart = 0
            while batchStart < symlinkIndices.count {
                let batchEnd = min(batchStart + batchSize, symlinkIndices.count)
                var inFlight: [(entryIndex: Int, readlinkID: UInt32?, statID: UInt32?)] = []
                inFlight.reserveCapacity(batchEnd - batchStart)

                for i in batchStart..<batchEnd {
                    let idx = symlinkIndices[i]
                    let path = prepared[idx].fullPath
                    let rlID = try? await enqueuePacket { id in
                        SFTPCodec.buildPathRequest(type: SFTPPacketType.readlink, requestID: id, path: path)
                    }
                    let stID = try? await enqueuePacket { id in
                        SFTPCodec.buildPathRequest(type: SFTPPacketType.stat, requestID: id, path: path)
                    }
                    inFlight.append((entryIndex: idx, readlinkID: rlID, statID: stID))
                }

                for item in inFlight {
                    if let rlID = item.readlinkID,
                       let reply = try? await awaitResponse(for: rlID),
                       case let .name(_, entries) = reply,
                       let first = entries.first {
                        prepared[item.entryIndex].symlinkTarget = first.filename
                    }
                    if let stID = item.statID,
                       let reply = try? await awaitResponse(for: stID),
                       case let .attrs(_, attrs) = reply {
                        prepared[item.entryIndex].symlinkTargetIsDir = attrs.permissions?.isDirectory ?? false
                    }
                }

                batchStart = batchEnd
            }
        }

        return prepared.map { item in
            RemoteFileEntry(
                name: item.name,
                path: item.fullPath,
                size: item.raw.attributes.size ?? 0,
                permissions: item.perms,
                uid: item.raw.attributes.uid,
                gid: item.raw.attributes.gid,
                ownerName: item.ownerName,
                groupName: item.groupName,
                modifiedAt: item.raw.attributes.modifiedAt,
                accessedAt: item.raw.attributes.accessedAt,
                symlinkTarget: item.symlinkTarget,
                symlinkTargetIsDirectory: item.symlinkTargetIsDir
            )
        }
    }

    private func expectHandle(_ packet: SFTPServerPacket) throws -> Data {
        switch packet {
        case let .handle(_, handle):
            return handle
        case let .status(_, code, message):
            throw FileTransferError.sftpStatus(code: code, message: message)
        default:
            throw FileTransferError.protocolError("Expected SSH_FXP_HANDLE reply.")
        }
    }

    private func expectOK(_ packet: SFTPServerPacket) throws {
        switch packet {
        case let .status(_, code, message):
            guard code == SFTPStatusCode.ok else {
                throw FileTransferError.sftpStatus(code: code, message: message)
            }
        default:
            throw FileTransferError.protocolError("Expected SSH_FXP_STATUS reply.")
        }
    }

    // MARK: - Framing & Multiplexing

    private var discardedRequestIDs: Set<UInt32> = []
    private var bufferedResponses: [UInt32: SFTPServerPacket] = [:]

    private func allocateRequestID() -> UInt32 {
        let id = nextRequestID
        nextRequestID = nextRequestID &+ 1
        if nextRequestID == 0 {
            nextRequestID = 1
        }
        return id
    }

    private func sendPacket(_ builder: (UInt32) -> Data) async throws -> SFTPServerPacket {
        let requestID = try await enqueuePacket(builder)
        return try await awaitResponse(for: requestID)
    }

    private func enqueuePacket(_ builder: (UInt32) -> Data) async throws -> UInt32 {
        guard isConnected, !isClosed else {
            throw FileTransferError.unexpectedEOF
        }
        let requestID = allocateRequestID()
        let packet = builder(requestID)
        try await stream.write(packet)
        return requestID
    }

    private func awaitResponse(for requestID: UInt32) async throws -> SFTPServerPacket {
        if let alreadyArrived = bufferedResponses.removeValue(forKey: requestID) {
            return alreadyArrived
        }
        guard !isClosed else {
            throw FileTransferError.unexpectedEOF
        }
        return try await withCheckedThrowingContinuation { continuation in
            pending[requestID] = continuation
        }
    }

    private func discardPending(requestID: UInt32) {
        bufferedResponses.removeValue(forKey: requestID)
        if let cont = pending.removeValue(forKey: requestID) {
            cont.resume(throwing: FileTransferError.cancelled)
        } else {
            discardedRequestIDs.insert(requestID)
        }
    }

    private func startReaderLoop() {
        readerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                do {
                    let packet = try await self.readNextPacket()
                    await self.dispatch(packet)
                } catch {
                    await self.handleReaderFailure(error)
                    break
                }
            }
        }
    }

    private func readNextPacket() async throws -> SFTPServerPacket {
        let payload = try await stream.readFramedPacket(maxPacketSize: SFTPCodec.maxPacketSize)
        return try SFTPCodec.decodeServerPacket(from: payload)
    }

    private func dispatch(_ packet: SFTPServerPacket) {
        guard let requestID = packet.requestID else { return }
        if discardedRequestIDs.remove(requestID) != nil {
            return
        }
        if let continuation = pending.removeValue(forKey: requestID) {
            continuation.resume(returning: packet)
        } else {
            // Response arrived before `awaitResponse(for:)` registered its continuation.
            bufferedResponses[requestID] = packet
        }
    }

    private func handleReaderFailure(_ error: Error) {
        isConnected = false
        failAllPending(with: error)
    }

    private func failAllPending(with error: Error) {
        let continuations = pending.values
        pending.removeAll()
        bufferedResponses.removeAll()
        discardedRequestIDs.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: error)
        }
    }
}
