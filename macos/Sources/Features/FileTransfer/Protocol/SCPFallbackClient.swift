import Foundation

/// Fallback remote file system client using `/usr/bin/ssh` for directory/metadata operations
/// and `/usr/bin/scp -O` (legacy SCP protocol) for file transfers when a server lacks `sftp-server`.
actor SCPFallbackClient: RemoteFileSystemClient {
    let protocolKind: RemoteProtocol = .scp

    private let endpoint: SFTPEndpoint
    private let controlMode: ControlMasterMode
    private let credentials: CredentialStoring
    private let interactiveHandler: AskpassInteractiveHandler?

    init(
        endpoint: SFTPEndpoint,
        controlMode: ControlMasterMode = .none,
        credentials: CredentialStoring = KeychainCredentialStore.shared,
        interactiveHandler: AskpassInteractiveHandler? = nil
    ) {
        self.endpoint = endpoint
        self.controlMode = controlMode
        self.credentials = credentials
        self.interactiveHandler = interactiveHandler
    }

    func connect() async throws {
        // Verify connectivity with a lightweight remote command.
        _ = try await runSSH("pwd")
    }

    func disconnect() async {
        // Each SCP/SSH invocation is short-lived; ControlMaster teardown is managed by caller.
    }

    func realpath(_ path: String) async throws -> String {
        let target = path.isEmpty ? "." : path
        let escaped = SSHTransportBuilder.shellEscape(target)
        let output = try await runSSH("cd \(escaped) 2>/dev/null && pwd || readlink -f \(escaped) 2>/dev/null || echo \(escaped)")
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? target : trimmed
    }

    func listDirectory(at path: String, resolveSymlinks: Bool = true) async throws -> [RemoteFileEntry] {
        let normalized = path.isEmpty ? "." : RemotePath.normalize(path)
        let escaped = SSHTransportBuilder.shellEscape(normalized)
        let output = try await runSSH("LC_ALL=C ls -la -- \(escaped) 2>/dev/null || LC_ALL=C ls -la \(escaped)")
        var entries: [RemoteFileEntry] = []

        for line in output.split(whereSeparator: \.isNewline) {
            guard let parsed = Self.parseUnixLsLine(String(line), baseDir: normalized) else { continue }
            guard parsed.name != "." && parsed.name != ".." else { continue }

            var targetIsDir = false
            if resolveSymlinks && parsed.isSymlink {
                let targetPath = SSHTransportBuilder.shellEscape(parsed.path)
                if let probe = try? await runSSH("test -d \(targetPath) && echo d || echo f") {
                    targetIsDir = probe.trimmingCharacters(in: .whitespacesAndNewlines) == "d"
                }
            }

            entries.append(RemoteFileEntry(
                name: parsed.name,
                path: parsed.path,
                size: parsed.size,
                permissions: parsed.permissions,
                uid: parsed.uid,
                gid: parsed.gid,
                ownerName: parsed.ownerName,
                groupName: parsed.groupName,
                modifiedAt: parsed.modifiedAt,
                accessedAt: parsed.accessedAt,
                symlinkTarget: parsed.symlinkTarget,
                symlinkTargetIsDirectory: targetIsDir
            ))
        }

        return entries
    }

    func stat(_ path: String) async throws -> RemoteFileAttributes {
        try await fetchAttributes(path: path, followSymlinks: true)
    }

    func lstat(_ path: String) async throws -> RemoteFileAttributes {
        try await fetchAttributes(path: path, followSymlinks: false)
    }

    func readlink(_ path: String) async throws -> String {
        let escaped = SSHTransportBuilder.shellEscape(path)
        let output = try await runSSH("readlink \(escaped)")
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func mkdir(_ path: String, permissions: UInt32? = nil) async throws {
        let escaped = SSHTransportBuilder.shellEscape(path)
        var cmd = "mkdir \(escaped)"
        if let permissions {
            let octal = String(format: "%04o", permissions & 0o7777)
            cmd += " && chmod \(octal) \(escaped)"
        }
        _ = try await runSSH(cmd)
    }

    func mkdirRecursive(_ path: String) async throws {
        let escaped = SSHTransportBuilder.shellEscape(path)
        _ = try await runSSH("mkdir -p \(escaped)")
    }

    func removeFile(_ path: String) async throws {
        let escaped = SSHTransportBuilder.shellEscape(path)
        _ = try await runSSH("rm -f \(escaped)")
    }

    func removeDirectory(_ path: String) async throws {
        let escaped = SSHTransportBuilder.shellEscape(path)
        _ = try await runSSH("rmdir \(escaped)")
    }

    func removeRecursive(_ path: String) async throws {
        let normalized = RemotePath.normalize(path)
        guard normalized != "/" && normalized != "." else {
            throw FileTransferError.sftpStatus(code: SFTPStatusCode.permissionDenied, message: "Refusing to delete root or current directory.")
        }
        let escaped = SSHTransportBuilder.shellEscape(normalized)
        _ = try await runSSH("rm -rf \(escaped)")
    }

    func rename(from oldPath: String, to newPath: String, overwrite: Bool = false) async throws {
        let oldEscaped = SSHTransportBuilder.shellEscape(oldPath)
        let newEscaped = SSHTransportBuilder.shellEscape(newPath)
        let flag = overwrite ? "-f" : "-n"
        _ = try await runSSH("mv \(flag) \(oldEscaped) \(newEscaped)")
    }

    func setPermissions(_ path: String, mode: UInt32) async throws {
        let escaped = SSHTransportBuilder.shellEscape(path)
        let octal = String(format: "%04o", mode & 0o7777)
        _ = try await runSSH("chmod \(octal) \(escaped)")
    }

    func setAttributes(_ path: String, attributes: RemoteFileAttributes) async throws {
        if let permissions = attributes.permissions {
            try await setPermissions(path, mode: permissions.modeBits)
        }
    }

    func downloadFile(
        remotePath: String,
        localURL: URL,
        options: TransferOptions = TransferOptions(),
        onProgress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let totalBytes = (try? await stat(remotePath).size) ?? 0
        onProgress?(TransferProgress(bytesTransferred: 0, totalBytes: totalBytes, bytesPerSecond: 0))

        let destination = SSHTransportBuilder.destinationString(for: endpoint.host)
        let remoteSpec = "\(destination):\(remotePath)"
        let args = try SSHTransportBuilder.buildSCPArguments(
            for: endpoint,
            sources: [remoteSpec],
            destination: localURL.path,
            recursive: false,
            controlMode: controlMode
        )

        let askpass = try makeAskpassSession()
        let result = try await ProcessCommandRunner.run(
            executablePath: SSHTransportBuilder.scpExecutablePath,
            arguments: args,
            askpassSession: askpass
        )
        guard result.exitCode == 0 else {
            throw FileTransferError.scpFailed(exitCode: result.exitCode, stderr: result.stderr)
        }

        let finalSize = (try? fm.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.uint64Value ?? totalBytes
        onProgress?(TransferProgress(bytesTransferred: finalSize, totalBytes: max(finalSize, totalBytes), bytesPerSecond: 0))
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
        let totalBytes = (try? fm.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
        onProgress?(TransferProgress(bytesTransferred: 0, totalBytes: totalBytes, bytesPerSecond: 0))

        let destination = SSHTransportBuilder.destinationString(for: endpoint.host)
        let remoteSpec = "\(destination):\(remotePath)"
        let args = try SSHTransportBuilder.buildSCPArguments(
            for: endpoint,
            sources: [localURL.path],
            destination: remoteSpec,
            recursive: false,
            controlMode: controlMode
        )

        let askpass = try makeAskpassSession()
        let result = try await ProcessCommandRunner.run(
            executablePath: SSHTransportBuilder.scpExecutablePath,
            arguments: args,
            askpassSession: askpass
        )
        guard result.exitCode == 0 else {
            throw FileTransferError.scpFailed(exitCode: result.exitCode, stderr: result.stderr)
        }

        if let mode = options.preservePermissions {
            try? await setPermissions(remotePath, mode: mode)
        }

        onProgress?(TransferProgress(bytesTransferred: totalBytes, totalBytes: totalBytes, bytesPerSecond: 0))
    }

    // MARK: - Unix `ls -la` Parser (Testable)

    static func parseUnixLsLine(_ line: String, baseDir: String) -> RemoteFileEntry? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("total ") else { return nil }

        // Require at least 10 characters of mode string (e.g., drwxr-xr-x)
        guard trimmed.count >= 10 else { return nil }
        let modeChars = Array(trimmed.prefix(10))
        guard "-dlpscb".contains(modeChars[0]) else { return nil }

        let permissions = parsePermissionString(modeChars)

        // Split into 8 whitespace-separated header columns plus the remainder as filename
        // (preserving spaces in filenames and ` -> ` in symlinks).
        var index = trimmed.startIndex
        var columns: [String] = []
        for _ in 0..<8 {
            while index < trimmed.endIndex && trimmed[index].isWhitespace {
                index = trimmed.index(after: index)
            }
            guard index < trimmed.endIndex else { return nil }
            let start = index
            while index < trimmed.endIndex && !trimmed[index].isWhitespace {
                index = trimmed.index(after: index)
            }
            columns.append(String(trimmed[start..<index]))
        }

        while index < trimmed.endIndex && trimmed[index].isWhitespace {
            index = trimmed.index(after: index)
        }
        guard index < trimmed.endIndex else { return nil }

        var rawName = String(trimmed[index...])
        var symlinkTarget: String?
        if permissions.isSymlink, let arrowRange = rawName.range(of: " -> ") {
            symlinkTarget = String(rawName[arrowRange.upperBound...])
            rawName = String(rawName[..<arrowRange.lowerBound])
        }

        let ownerName = columns[2]
        let groupName = columns[3]
        let size = UInt64(columns[4]) ?? 0
        let fullPath = RemotePath.join(baseDir, rawName)

        return RemoteFileEntry(
            name: rawName,
            path: fullPath,
            size: size,
            permissions: permissions,
            uid: nil,
            gid: nil,
            ownerName: ownerName,
            groupName: groupName,
            modifiedAt: nil,
            accessedAt: nil,
            symlinkTarget: symlinkTarget,
            symlinkTargetIsDirectory: false
        )
    }

    static func parsePermissionString(_ chars: [Character]) -> RemoteFilePermissions {
        var raw: UInt32 = 0
        switch chars[0] {
        case "d": raw |= RemoteFilePermissions.directoryType
        case "l": raw |= RemoteFilePermissions.symlinkType
        case "p": raw |= RemoteFilePermissions.fifoType
        case "s": raw |= RemoteFilePermissions.socketType
        case "c": raw |= RemoteFilePermissions.charDeviceType
        case "b": raw |= RemoteFilePermissions.blockDeviceType
        default: raw |= RemoteFilePermissions.regularFileType
        }

        if chars[1] == "r" { raw |= RemoteFilePermissions.ownerRead.rawValue }
        if chars[2] == "w" { raw |= RemoteFilePermissions.ownerWrite.rawValue }
        switch chars[3] {
        case "x": raw |= RemoteFilePermissions.ownerExecute.rawValue
        case "s": raw |= RemoteFilePermissions.ownerExecute.rawValue | RemoteFilePermissions.setUID.rawValue
        case "S": raw |= RemoteFilePermissions.setUID.rawValue
        default: break
        }

        if chars[4] == "r" { raw |= RemoteFilePermissions.groupRead.rawValue }
        if chars[5] == "w" { raw |= RemoteFilePermissions.groupWrite.rawValue }
        switch chars[6] {
        case "x": raw |= RemoteFilePermissions.groupExecute.rawValue
        case "s": raw |= RemoteFilePermissions.groupExecute.rawValue | RemoteFilePermissions.setGID.rawValue
        case "S": raw |= RemoteFilePermissions.setGID.rawValue
        default: break
        }

        if chars[7] == "r" { raw |= RemoteFilePermissions.otherRead.rawValue }
        if chars[8] == "w" { raw |= RemoteFilePermissions.otherWrite.rawValue }
        switch chars[9] {
        case "x": raw |= RemoteFilePermissions.otherExecute.rawValue
        case "t": raw |= RemoteFilePermissions.otherExecute.rawValue | RemoteFilePermissions.sticky.rawValue
        case "T": raw |= RemoteFilePermissions.sticky.rawValue
        default: break
        }

        return RemoteFilePermissions(rawValue: raw)
    }

    // MARK: - Private Helpers

    private func fetchAttributes(path: String, followSymlinks: Bool) async throws -> RemoteFileAttributes {
        let escaped = SSHTransportBuilder.shellEscape(path)
        let lsFlag = followSymlinks ? "-ldL" : "-ld"
        let output = try await runSSH("LC_ALL=C ls \(lsFlag) \(escaped)")
        let firstLine = output.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard let entry = Self.parseUnixLsLine(firstLine, baseDir: RemotePath.parent(of: path)) else {
            throw FileTransferError.sftpStatus(code: SFTPStatusCode.noSuchFile, message: "Cannot stat \(path)")
        }
        return RemoteFileAttributes(
            size: entry.size,
            uid: nil,
            gid: nil,
            permissions: entry.permissions,
            accessedAt: nil,
            modifiedAt: nil
        )
    }

    private func runSSH(_ remoteCommand: String) async throws -> String {
        let args = try SSHTransportBuilder.buildSSHCommandArguments(
            for: endpoint,
            remoteCommand: remoteCommand,
            controlMode: controlMode
        )
        let askpass = try makeAskpassSession()
        let result = try await ProcessCommandRunner.run(
            executablePath: SSHTransportBuilder.sshExecutablePath,
            arguments: args,
            askpassSession: askpass
        )
        guard result.exitCode == 0 else {
            let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw FileTransferError.connectionFailed(stderr.isEmpty ? "SSH exited with code \(result.exitCode)." : stderr)
        }
        return String(decoding: result.stdout, as: UTF8.self)
    }

    private func makeAskpassSession() throws -> AskpassSession? {
        let entries = SSHTransportBuilder.buildAskpassEntries(for: endpoint, credentials: credentials)
        guard !entries.isEmpty || interactiveHandler != nil else { return nil }
        return try AskpassBridge.shared.prepareSession(
            entries: entries,
            timeout: 120,
            interactiveHandler: interactiveHandler
        )
    }
}

/// Connects to a remote endpoint preferring SFTP v3, and explicitly surfacing
/// `FileTransferError.sftpSubsystemUnavailable` when the caller may fall back to SCP.
struct RemoteSessionConnector: Sendable {
    struct ConnectionResult: Sendable {
        let client: any RemoteFileSystemClient
        let controlSocketPath: String?
    }

    static func connectSFTP(
        endpoint: SFTPEndpoint,
        useControlMaster: Bool = true,
        credentials: CredentialStoring = KeychainCredentialStore.shared,
        interactiveHandler: AskpassInteractiveHandler? = nil
    ) async throws -> ConnectionResult {
        let socketPath = useControlMaster ? SSHTransportBuilder.makeControlSocketPath() : nil
        let controlMode: ControlMasterMode = socketPath.map { .primary(socketPath: $0) } ?? .none

        let client = try SFTPClient(
            endpoint: endpoint,
            controlMode: controlMode,
            credentials: credentials,
            interactiveHandler: interactiveHandler
        )
        try await client.connect()
        return ConnectionResult(client: client, controlSocketPath: socketPath)
    }

    static func connectSCPFallback(
        endpoint: SFTPEndpoint,
        controlSocketPath: String? = nil,
        credentials: CredentialStoring = KeychainCredentialStore.shared,
        interactiveHandler: AskpassInteractiveHandler? = nil
    ) async throws -> ConnectionResult {
        let controlMode: ControlMasterMode = controlSocketPath.map { .worker(socketPath: $0) } ?? .none
        let client = SCPFallbackClient(
            endpoint: endpoint,
            controlMode: controlMode,
            credentials: credentials,
            interactiveHandler: interactiveHandler
        )
        try await client.connect()
        return ConnectionResult(client: client, controlSocketPath: controlSocketPath)
    }
}
