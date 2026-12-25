import Foundation
import Darwin
import Testing
@testable import Ghostty

private final class LockedArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        items.append(element)
        lock.unlock()
    }

    func snapshot() -> [Element] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

@Suite
struct RemotePathTests {
    @Test func normalizeAndJoinAndParent() {
        #expect(RemotePath.normalize("/a//b/./c/../d/") == "/a/b/d")
        #expect(RemotePath.normalize("/") == "/")
        #expect(RemotePath.normalize("/../..") == "/")
        #expect(RemotePath.normalize("") == ".")
        #expect(RemotePath.normalize("a/b/../c") == "a/c")

        #expect(RemotePath.join("/var/log", "nginx") == "/var/log/nginx")
        #expect(RemotePath.join("/", "etc") == "/etc")
        #expect(RemotePath.join("/var/log", "/tmp/x") == "/tmp/x")
        #expect(RemotePath.join("/data/app", "my file (1).tar.gz") == "/data/app/my file (1).tar.gz")
        #expect(RemotePath.join("/data", "中文目录") == "/data/中文目录")

        #expect(RemotePath.parent(of: "/a/b/c") == "/a/b")
        #expect(RemotePath.parent(of: "/a") == "/")
        #expect(RemotePath.parent(of: "/") == "/")
        #expect(RemotePath.parent(of: "file.txt") == ".")

        #expect(RemotePath.lastComponent(of: "/a/b/file.txt") == "file.txt")
        #expect(RemotePath.lastComponent(of: "/") == "/")
    }

    @Test func breadcrumbs() {
        let crumbs = RemotePath.breadcrumbs(for: "/var/log/nginx")
        #expect(crumbs.count == 4)
        #expect(crumbs[0].name == "/" && crumbs[0].path == "/")
        #expect(crumbs[1].name == "var" && crumbs[1].path == "/var")
        #expect(crumbs[2].name == "log" && crumbs[2].path == "/var/log")
        #expect(crumbs[3].name == "nginx" && crumbs[3].path == "/var/log/nginx")

        let rootCrumbs = RemotePath.breadcrumbs(for: "/")
        #expect(rootCrumbs.count == 1)
        #expect(rootCrumbs[0].path == "/")
    }
}

@Suite
struct SFTPPacketTests {
    @Test func permissionsOctalAndSymbolic() {
        let dir = RemoteFilePermissions(rawValue: 0o040755)
        #expect(dir.isDirectory)
        #expect(!dir.isSymlink)
        #expect(dir.octalString == "0755")
        #expect(dir.symbolicString == "drwxr-xr-x")

        let file = RemoteFilePermissions(rawValue: 0o100640)
        #expect(file.isRegularFile)
        #expect(file.octalString == "0640")
        #expect(file.symbolicString == "-rw-r-----")

        let link = RemoteFilePermissions(rawValue: 0o120777)
        #expect(link.isSymlink)
        #expect(link.symbolicString == "lrwxrwxrwx")

        let setuid = RemoteFilePermissions(rawValue: 0o104755)
        #expect(setuid.symbolicString == "-rwsr-xr-x")

        let sticky = RemoteFilePermissions(rawValue: 0o041777)
        #expect(sticky.symbolicString == "drwxrwxrwt")
    }

    @Test func versionAndNameWithExtendedAttributesDecode() throws {
        var verWriter = SFTPByteWriter()
        verWriter.writeUInt32(3)
        verWriter.writeString("posix-rename@openssh.com")
        verWriter.writeString("1")
        let verFrame = verWriter.frame(type: SFTPPacketType.version)
        let verPacket = try SFTPCodec.decodeServerPacket(from: verFrame.dropFirst(4))
        guard case let .version(version, extensions) = verPacket else {
            Issue.record("Expected version packet")
            return
        }
        #expect(version == 3)
        #expect(extensions["posix-rename@openssh.com"] == "1")

        // Name packet with extended attrs (SSH_FILEXFER_ATTR_EXTENDED) to ensure proper skipping.
        var nameWriter = SFTPByteWriter()
        nameWriter.writeUInt32(42)
        nameWriter.writeUInt32(1)
        nameWriter.writeString("report 2026.txt")
        nameWriter.writeString("-rw-r--r-- 1 ops staff 1234 Dec 25 12:00 report 2026.txt")
        nameWriter.writeUInt32(
            SFTPAttrFlags.size.rawValue
                | SFTPAttrFlags.permissions.rawValue
                | SFTPAttrFlags.extended.rawValue
        )
        nameWriter.writeUInt64(1234)
        nameWriter.writeUInt32(0o100644)
        nameWriter.writeUInt32(1)
        nameWriter.writeString("test-ext@example.com")
        nameWriter.writeString("value")

        let nameFrame = nameWriter.frame(type: SFTPPacketType.name)
        let namePacket = try SFTPCodec.decodeServerPacket(from: nameFrame.dropFirst(4))
        guard case let .name(reqID, entries) = namePacket else {
            Issue.record("Expected name packet")
            return
        }
        #expect(reqID == 42)
        #expect(entries.count == 1)
        #expect(entries[0].filename == "report 2026.txt")
        #expect(entries[0].attributes.size == 1234)
        #expect(entries[0].attributes.permissions?.rawValue == 0o100644)

        let (owner, group) = SFTPNameEntry.parseOwnerGroup(from: entries[0].longname)
        #expect(owner == "ops")
        #expect(group == "staff")
    }

    @Test func oversizedLengthPrefixRejected() {
        var writer = SFTPByteWriter()
        writer.writeUInt32(1)
        writer.writeUInt32(UInt32(SFTPCodec.maxPacketSize + 10))
        let frame = writer.frame(type: SFTPPacketType.data)
        #expect(throws: FileTransferError.self) {
            _ = try SFTPCodec.decodeServerPacket(from: frame.dropFirst(4))
        }
    }

    @Test func inPlaceFramingLengthAndWritePacketHeader() throws {
        let payload = Data("hello-zero-copy".utf8)
        let handle = Data([0x01, 0x02, 0x03, 0x04])
        let packet = SFTPCodec.buildWritePacket(requestID: 7, handle: handle, offset: 128, data: payload)
        let expectedBodyLen = 1 + 4 + (4 + handle.count) + 8 + (4 + payload.count)
        #expect(packet.count == 4 + expectedBodyLen)
        let decodedLen = (UInt32(packet[0]) << 24)
            | (UInt32(packet[1]) << 16)
            | (UInt32(packet[2]) << 8)
            | UInt32(packet[3])
        #expect(Int(decodedLen) == expectedBodyLen)
        #expect(packet[4] == SFTPPacketType.write)
    }
}

@Suite
struct SSHTransportBuilderTests {
    @Test func buildSFTPArgumentsHandlesProxiesAndStripsTTYFlags() throws {
        let proxy = ProxyProfile(
            name: "bastion",
            kind: .sshJump,
            hostname: "jump.example.com",
            port: 2222,
            username: "jumpuser"
        )
        let host = HostConfig(
            protocolType: .ssh2,
            hostname: "10.0.1.5",
            port: 2022,
            username: "root",
            auth: AuthConfig(method: .identityFile, identityFilePath: "~/.ssh/id_ed25519"),
            proxyID: proxy.id,
            portForwards: [
                PortForward(direction: .local, bindPort: 13306, destHost: "127.0.0.1", destPort: 3306),
            ],
            keepAliveSeconds: 30,
            forwardAgent: true,
            extraArgs: ["-t", "-tt", "-o", "Compression=yes"]
        )
        let endpoint = SFTPEndpoint(displayName: "prod", host: host, proxies: [proxy])
        let socketPath = SSHTransportBuilder.makeControlSocketPath()
        #expect(socketPath.utf8.count < 100)

        let args = try SSHTransportBuilder.buildSFTPArguments(
            for: endpoint,
            controlMode: .primary(socketPath: socketPath)
        )
        #expect(args.contains("-p"))
        #expect(args.contains("2022"))
        #expect(args.contains("-J"))
        #expect(args.contains("jumpuser@jump.example.com:2222"))
        #expect(args.contains("ClearAllForwardings=yes"))
        #expect(args.contains("ControlMaster=auto"))
        #expect(args.contains("ControlPath=\(socketPath)"))
        #expect(!args.contains("-L"))
        #expect(!args.contains("-t"))
        #expect(!args.contains("-tt"))
        #expect(args.contains("Compression=yes"))
        #expect(args.suffix(3) == ["root@10.0.1.5", "-s", "sftp"])
    }

    @Test func buildSCPArgumentsUsesLegacyFlagAndCapitalPort() throws {
        let proxy = ProxyProfile(
            name: "socks",
            kind: .socks5,
            hostname: "127.0.0.1",
            port: 1080
        )
        let host = HostConfig(
            protocolType: .ssh2,
            hostname: "server.local",
            port: 2200,
            username: "admin",
            proxyID: proxy.id
        )
        let endpoint = SFTPEndpoint(displayName: "srv", host: host, proxies: [proxy])
        let args = try SSHTransportBuilder.buildSCPArguments(
            for: endpoint,
            sources: ["/tmp/a.txt"],
            destination: "admin@server.local:/tmp/a.txt",
            controlMode: .worker(socketPath: "/tmp/gsftp-test.ctl")
        )
        #expect(args.first == "-O")
        #expect(args.contains("-P"))
        #expect(args.contains("2200"))
        #expect(args.contains("ProxyCommand=nc -X 5 -x 127.0.0.1:1080 %h %p"))
        #expect(args.contains("ControlMaster=no"))
    }

    @Test func detectsSFTPSubsystemUnavailable() {
        #expect(SSHTransportBuilder.isSFTPSubsystemUnavailable(stderr: "subsystem request failed on channel 0"))
        #expect(SSHTransportBuilder.isSFTPSubsystemUnavailable(stderr: "sh: /usr/libexec/sftp-server: not found"))
        #expect(!SSHTransportBuilder.isSFTPSubsystemUnavailable(stderr: "Permission denied (publickey,password)."))
    }

    @Test func validatesProxyEndpointAndFormatsIPv6() throws {
        #expect(SSHTransportBuilder.formatSafeProxyEndpoint(host: "127.0.0.1", port: 1080) == "127.0.0.1:1080")
        #expect(SSHTransportBuilder.formatSafeProxyEndpoint(host: "::1", port: 1080) == "[::1]:1080")
        #expect(SSHTransportBuilder.formatSafeProxyEndpoint(host: "[fe80::1]", port: 1080) == "[fe80::1]:1080")
        #expect(SSHTransportBuilder.formatSafeProxyEndpoint(host: "127.0.0.1; touch /tmp/pwn", port: 1080) == nil)
        #expect(SSHTransportBuilder.formatSafeProxyEndpoint(host: "-e /bin/sh", port: 1080) == nil)
        #expect(SSHTransportBuilder.formatSafeProxyEndpoint(host: "proxy.corp", port: 0) == nil)
        #expect(SSHTransportBuilder.formatSafeProxyEndpoint(host: "proxy.corp", port: 70_000) == nil)

        let badProxy = ProxyProfile(name: "bad", kind: .socks5, hostname: "127.0.0.1; id", port: 1080)
        let host = HostConfig(protocolType: .ssh2, hostname: "server.local", proxyID: badProxy.id)
        let endpoint = SFTPEndpoint(displayName: "srv", host: host, proxies: [badProxy])
        #expect(throws: FileTransferError.self) {
            _ = try SSHTransportBuilder.buildSFTPArguments(for: endpoint)
        }
        #expect(throws: FileTransferError.self) {
            _ = try SSHTransportBuilder.buildSCPArguments(
                for: endpoint,
                sources: ["/tmp/a.txt"],
                destination: "server.local:/tmp/a.txt"
            )
        }

        let ipv6Proxy = ProxyProfile(name: "v6", kind: .socks5, hostname: "::1", port: 1080)
        let v6Endpoint = SFTPEndpoint(
            displayName: "srv",
            host: HostConfig(protocolType: .ssh2, hostname: "server.local", proxyID: ipv6Proxy.id),
            proxies: [ipv6Proxy]
        )
        let v6Args = try SSHTransportBuilder.buildSFTPArguments(for: v6Endpoint)
        #expect(v6Args.contains("ProxyCommand=nc -X 5 -x [::1]:1080 %h %p"))
    }
}

@Suite
struct AskpassInteractiveTests {
    private actor Recorder {
        var requests: [AskpassPromptRequest] = []
        func append(_ request: AskpassPromptRequest) {
            requests.append(request)
        }
    }

    private func sendPrompt(socketPath: String, token: String, prompt: String) throws -> String {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw FileTransferError.connectionFailed("socket() failed")
        }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        socketPath.withCString { cPath in
            withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
                _ = strlcpy(dst, cPath, MemoryLayout.size(ofValue: sockaddr_un().sun_path))
            }
        }
        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                connect(fd, sockAddr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRes == 0 else {
            throw FileTransferError.connectionFailed("connect() failed")
        }

        let payload = Array("\(token)\t\(prompt)\n".utf8)
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = write(fd, base, raw.count)
        }

        var buffer = [UInt8](repeating: 0, count: 1024)
        let bytesRead = read(fd, &buffer, buffer.count)
        guard bytesRead > 0 else { return "" }
        return String(decoding: buffer[0..<bytesRead], as: UTF8.self)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
    }

    @Test func classifyPrompts() {
        #expect(AskpassSession.classifyPrompt("Are you sure you want to continue connecting (yes/no/[fingerprint])?") == .hostKeyVerification)
        #expect(AskpassSession.classifyPrompt("The authenticity of host 'example.com' can't be established.") == .hostKeyVerification)
        #expect(AskpassSession.classifyPrompt("root@10.0.0.1's password:") == .password)
        #expect(AskpassSession.classifyPrompt("Verification code:") == .password)
    }

    @Test func hostKeyThenStaticThenInteractiveFallback() throws {
        let helperURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-askpass-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: helperURL) }

        let captured = LockedArray<AskpassPromptRequest>()

        let session = try AskpassBridge.shared.prepareSession(
            entries: [AskpassEntry(matchHints: ["10.0.0.9"], password: "saved-password")],
            timeout: 10,
            helperScriptURL: helperURL,
            interactiveHandler: { request in
                captured.append(request)
                switch request.kind {
                case .hostKeyVerification:
                    return "yes"
                case .password:
                    return "otp-654321"
                }
            }
        )
        defer { session.invalidate() }

        // 1. Host key verification must go to interactiveHandler and must NOT consume saved password.
        let hostKeyReply = try sendPrompt(
            socketPath: session.socketURL.path,
            token: session.token,
            prompt: "The authenticity of host '10.0.0.9' can't be established. Are you sure you want to continue connecting (yes/no)?"
        )
        #expect(hostKeyReply == "yes")

        // 2. First password prompt uses the static Keychain entry.
        let firstPasswordReply = try sendPrompt(
            socketPath: session.socketURL.path,
            token: session.token,
            prompt: "root@10.0.0.9's password:"
        )
        #expect(firstPasswordReply == "saved-password")

        // 3. Second prompt (e.g., retry or 2FA) falls back to interactiveHandler.
        let secondReply = try sendPrompt(
            socketPath: session.socketURL.path,
            token: session.token,
            prompt: "Verification code:"
        )
        #expect(secondReply == "otp-654321")

        let recorded = captured.snapshot()
        #expect(recorded.count == 2)
        #expect(recorded[0].kind == .hostKeyVerification)
        #expect(recorded[1].kind == .password)
    }
}

@Suite
struct SCPLsParserTests {
    @Test func parsesDirectorySpacesAndSymlink() {
        let dirLine = "drwxr-xr-x@  5 root  wheel   160 Dec 25 10:00 my folder"
        let dirEntry = SCPFallbackClient.parseUnixLsLine(dirLine, baseDir: "/tmp")
        #expect(dirEntry?.name == "my folder")
        #expect(dirEntry?.path == "/tmp/my folder")
        #expect(dirEntry?.isDirectory == true)
        #expect(dirEntry?.ownerName == "root")
        #expect(dirEntry?.groupName == "wheel")
        #expect(dirEntry?.size == 160)

        let fileLine = "-rw-r--r-- 1 ops staff 4096 Dec 25 10:00 hello world.txt"
        let fileEntry = SCPFallbackClient.parseUnixLsLine(fileLine, baseDir: "/data")
        #expect(fileEntry?.name == "hello world.txt")
        #expect(fileEntry?.size == 4096)
        #expect(fileEntry?.isDirectory == false)

        let linkLine = "lrwxrwxrwx 1 ops staff 12 Dec 25 10:00 current -> release v2"
        let linkEntry = SCPFallbackClient.parseUnixLsLine(linkLine, baseDir: "/data")
        #expect(linkEntry?.name == "current")
        #expect(linkEntry?.isSymlink == true)
        #expect(linkEntry?.symlinkTarget == "release v2")

        #expect(SCPFallbackClient.parseUnixLsLine("total 32", baseDir: "/") == nil)
    }
}

@Suite
struct SFTPClientLiveServerTests {
    private let sftpServerPath = "/usr/libexec/sftp-server"

    private func makeLiveClient(rootDir: URL) async throws -> SFTPClient {
        let transport = ProcessSFTPTransport(
            executablePath: sftpServerPath,
            arguments: ["-d", rootDir.path]
        )
        let client = SFTPClient(stream: transport)
        try await client.connect()
        return client
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-sftp-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func directoryOperationsSpecialNamesAndSymlinkSafeRecursiveDelete() async throws {
        let root = try makeTempDir()
        let external = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: external)
        }

        let sentinel = external.appendingPathComponent("keep.txt")
        try Data("do-not-delete".utf8).write(to: sentinel)

        let client = try await makeLiveClient(rootDir: root)
        defer { Task { await client.disconnect() } }

        let version = await client.serverVersion
        #expect(version >= 3)

        let resolvedRoot = try await client.realpath(".")
        #expect(!resolvedRoot.isEmpty)

        // Nested mkdir
        let nestedDir = root.appendingPathComponent("a/b/中文 folder").path
        try await client.mkdirRecursive(nestedDir)

        // File with spaces & quotes
        let specialFile = root.appendingPathComponent("a/b/中文 folder/hello 'world'.txt").path
        let localSrc = external.appendingPathComponent("src.txt")
        try Data("hello sftp".utf8).write(to: localSrc)
        try await client.uploadFile(localURL: localSrc, remotePath: specialFile)

        // Symlink pointing outside the deleted subtree
        let symlinkPath = root.appendingPathComponent("a/external-link").path
        try FileManager.default.createSymbolicLink(atPath: symlinkPath, withDestinationPath: external.path)

        let listingA = try await client.listDirectory(at: root.appendingPathComponent("a").path)
        let linkEntry = listingA.first { $0.name == "external-link" }
        #expect(linkEntry?.isSymlink == true)
        #expect(linkEntry?.symlinkTargetIsDirectory == true)
        #expect(linkEntry?.symlinkTarget == external.path)

        // Permissions
        try await client.setPermissions(specialFile, mode: 0o600)
        let st = try await client.stat(specialFile)
        #expect(st.permissions?.modeBits == 0o600)

        // Rename overwrite
        let renamedFile = root.appendingPathComponent("a/b/中文 folder/renamed.txt").path
        try await client.rename(from: specialFile, to: renamedFile, overwrite: true)
        let entries = try await client.listDirectory(at: root.appendingPathComponent("a/b/中文 folder").path)
        #expect(entries.contains { $0.name == "renamed.txt" })
        #expect(!entries.contains { $0.name == "hello 'world'.txt" })

        // Recursive delete MUST NOT follow symlink to external directory!
        try await client.removeRecursive(root.appendingPathComponent("a").path)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("a").path))
        #expect(FileManager.default.fileExists(atPath: sentinel.path))
    }

    @Test func pipelinedLargeTransferAndResumeUploadDownload() async throws {
        let root = try makeTempDir()
        let localDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: localDir)
        }

        // Generate 1.6 MB deterministic payload (> 50 chunks at 32 KB).
        let payloadSize = 1_600_000
        var bytes = [UInt8](repeating: 0, count: payloadSize)
        for i in 0..<payloadSize {
            bytes[i] = UInt8((i * 31 + 17) & 0xFF)
        }
        let payload = Data(bytes)

        let sourceURL = localDir.appendingPathComponent("big.bin")
        try payload.write(to: sourceURL)

        let remotePath = root.appendingPathComponent("big.bin").path
        let downloadURL = localDir.appendingPathComponent("big-downloaded.bin")

        let client = try await makeLiveClient(rootDir: root)
        defer { Task { await client.disconnect() } }

        let uploadUpdates = LockedArray<TransferProgress>()
        try await client.uploadFile(
            localURL: sourceURL,
            remotePath: remotePath,
            options: TransferOptions(chunkSize: 32_768, maxInFlight: 8)
        ) { progress in
            uploadUpdates.append(progress)
        }

        let recordedUploads = uploadUpdates.snapshot()
        #expect(!recordedUploads.isEmpty)
        #expect(recordedUploads.last?.bytesTransferred == UInt64(payloadSize))

        let downloadUpdates = LockedArray<TransferProgress>()
        try await client.downloadFile(
            remotePath: remotePath,
            localURL: downloadURL,
            options: TransferOptions(chunkSize: 32_768, maxInFlight: 8)
        ) { progress in
            downloadUpdates.append(progress)
        }
        #expect(downloadUpdates.snapshot().last?.bytesTransferred == UInt64(payloadSize))
        #expect(try Data(contentsOf: downloadURL) == payload)

        // Resume Upload test: truncate remote file to 400 KB, resume from offset.
        let resumeOffset = 400_000
        let resumedRemotePath = root.appendingPathComponent("resumed-up.bin").path
        try payload.prefix(resumeOffset).write(to: URL(fileURLWithPath: resumedRemotePath))
        try await client.uploadFile(
            localURL: sourceURL,
            remotePath: resumedRemotePath,
            options: TransferOptions(resumeFromOffset: UInt64(resumeOffset), chunkSize: 32_768, maxInFlight: 8)
        )
        #expect(try Data(contentsOf: URL(fileURLWithPath: resumedRemotePath)) == payload)

        // Resume Download test: seed local file with first 512 KB, resume from offset.
        let dlResumeOffset = 512_000
        let resumedLocalURL = localDir.appendingPathComponent("resumed-down.bin")
        try payload.prefix(dlResumeOffset).write(to: resumedLocalURL)
        try await client.downloadFile(
            remotePath: remotePath,
            localURL: resumedLocalURL,
            options: TransferOptions(resumeFromOffset: UInt64(dlResumeOffset), chunkSize: 32_768, maxInFlight: 8)
        )
        #expect(try Data(contentsOf: resumedLocalURL) == payload)
    }

    @Test func transferCancellation() async throws {
        let root = try makeTempDir()
        let localDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: localDir)
        }

        let sourceURL = localDir.appendingPathComponent("cancel.bin")
        try Data(count: 8 * 1024 * 1024).write(to: sourceURL)
        let remotePath = root.appendingPathComponent("cancel.bin").path

        let client = try await makeLiveClient(rootDir: root)
        defer { Task { await client.disconnect() } }

        let task = Task {
            try await client.uploadFile(
                localURL: sourceURL,
                remotePath: remotePath,
                options: TransferOptions(chunkSize: 32_768, maxInFlight: 2)
            )
        }
        task.cancel()

        do {
            try await task.value
            Issue.record("Expected cancelled upload to throw cancellation error")
        } catch let error as FileTransferError {
            #expect(error == .cancelled)
        } catch is CancellationError {
            // Also acceptable.
        }
    }
}
