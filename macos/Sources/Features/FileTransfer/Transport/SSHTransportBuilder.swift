import Foundation
import Security

enum ControlMasterMode: Sendable, Equatable {
    case none
    case primary(socketPath: String)
    case worker(socketPath: String)
}

enum SSHTransportBuilder {
    static let sshExecutablePath = "/usr/bin/ssh"
    static let scpExecutablePath = "/usr/bin/scp"

    /// Validates a proxy host/port for safe interpolation into OpenSSH `ProxyCommand` (`nc -x`).
    /// Rejects shell metacharacters, whitespace, leading `-`, and out-of-range ports; brackets IPv6 literals.
    static func formatSafeProxyEndpoint(host: String, port: Int) -> String? {
        guard port > 0 && port <= 65_535 else { return nil }
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let inner: String
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            inner = String(trimmed.dropFirst().dropLast())
        } else {
            inner = trimmed
        }
        guard !inner.isEmpty, !inner.hasPrefix("-") else { return nil }

        let isValidChars = inner.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            let isDigit = (0x30...0x39).contains(v)
            let isUpper = (0x41...0x5a).contains(v)
            let isLower = (0x61...0x7a).contains(v)
            return isDigit || isUpper || isLower || v == 0x2e || v == 0x5f || v == 0x2d || v == 0x3a
        }
        guard isValidChars else { return nil }

        if inner.contains(":") {
            let isValidIPv6 = inner.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                let isDigit = (0x30...0x39).contains(v)
                let isHexUpper = (0x41...0x46).contains(v)
                let isHexLower = (0x61...0x66).contains(v)
                return isDigit || isHexUpper || isHexLower || v == 0x3a || v == 0x2e
            }
            guard isValidIPv6 else { return nil }
            return "[\(inner)]:\(port)"
        }

        return "\(inner):\(port)"
    }

    static func isSafeSSHHostToken(_ value: String) -> Bool {
        guard !value.isEmpty, !value.hasPrefix("-") else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !CharacterSet.controlCharacters.contains(scalar)
        }
    }

    /// Generates a short ControlMaster socket path within macOS's 104-byte `sun_path` limit.
    static func makeControlSocketPath() -> String {
        var bytes = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let shortID = bytes.map { String(format: "%02x", $0) }.joined()

        let tempPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("gsftp-\(shortID).ctl", isDirectory: false)
            .path
        if tempPath.utf8.count < 100 {
            return tempPath
        }
        return "/tmp/gsftp-\(shortID).ctl"
    }

    static func buildSFTPArguments(
        for endpoint: SFTPEndpoint,
        controlMode: ControlMasterMode = .none
    ) throws -> [String] {
        var args = try buildBaseSSHOptions(for: endpoint, controlMode: controlMode)
        args.append("-T")
        args.append(destinationString(for: endpoint.host))
        args.append(contentsOf: ["-s", "sftp"])
        return args
    }

    static func buildSSHCommandArguments(
        for endpoint: SFTPEndpoint,
        remoteCommand: String,
        controlMode: ControlMasterMode = .none
    ) throws -> [String] {
        var args = try buildBaseSSHOptions(for: endpoint, controlMode: controlMode)
        args.append("-T")
        args.append(destinationString(for: endpoint.host))
        args.append(remoteCommand)
        return args
    }

    /// Builds legacy SCP (`-O`) arguments compatible with macOS OpenSSH 9.9.
    static func buildSCPArguments(
        for endpoint: SFTPEndpoint,
        sources: [String],
        destination: String,
        recursive: Bool = false,
        controlMode: ControlMasterMode = .none
    ) throws -> [String] {
        let host = endpoint.host
        guard host.protocolType == .ssh2 || host.protocolType == .ssh1 else {
            throw FileTransferError.invalidEndpoint("SCP requires an SSH host.")
        }
        let hostname = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostname.isEmpty else {
            throw FileTransferError.invalidEndpoint("Hostname is empty.")
        }

        // Critical: OpenSSH 9+ defaults scp to SFTP unless `-O` is explicitly supplied.
        var args: [String] = ["-O"]
        if recursive {
            args.append("-r")
        }
        if host.port > 0 && host.port != 22 {
            args.append(contentsOf: ["-P", String(host.port)])
        }

        args.append(contentsOf: try buildSharedSSHTransportFlags(for: host, proxies: endpoint.proxies, controlMode: controlMode))
        args.append(contentsOf: sources)
        args.append(destination)
        return args
    }

    static func destinationString(for host: HostConfig) -> String {
        let hostname = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        if let user = host.username?.trimmingCharacters(in: .whitespacesAndNewlines), !user.isEmpty {
            return "\(user)@\(hostname)"
        }
        return hostname
    }

    static func buildAskpassEntries(
        for endpoint: SFTPEndpoint,
        credentials: CredentialStoring = KeychainCredentialStore.shared
    ) -> [AskpassEntry] {
        let host = endpoint.host
        guard host.protocolType == .ssh2 || host.protocolType == .ssh1 else { return [] }

        var entries: [AskpassEntry] = []

        if let proxyID = host.proxyID,
           let proxy = endpoint.proxies.first(where: { $0.id == proxyID }),
           proxy.kind == .sshJump,
           let proxyAccountID = proxy.keychainAccountID,
           let proxyPassword = credentials.loadPassword(for: proxyAccountID) {
            var hints = [proxy.hostname]
            if let user = proxy.username, !user.isEmpty {
                hints.insert("\(user)@\(proxy.hostname)", at: 0)
            }
            entries.append(AskpassEntry(matchHints: hints, password: proxyPassword))
        }

        if let hostAccountID = host.auth.keychainAccountID,
           let hostPassword = credentials.loadPassword(for: hostAccountID) {
            var hints = [host.hostname]
            if let user = host.username, !user.isEmpty {
                hints.insert("\(user)@\(host.hostname)", at: 0)
            }
            entries.append(AskpassEntry(matchHints: hints, password: hostPassword))
        }

        return entries
    }

    static func isSFTPSubsystemUnavailable(stderr: String) -> Bool {
        let lower = stderr.lowercased()
        let indicators = [
            "subsystem request failed",
            "sftp-server",
            "sftp: command not found",
            "unable to execute sftp",
        ]
        if indicators.contains(where: { lower.contains($0) }) {
            return true
        }
        if lower.contains("sftp") && lower.contains("no such file or directory") {
            return true
        }
        return false
    }

    static func shellEscape(_ arg: String) -> String {
        if arg.isEmpty { return "''" }
        let safe = arg.allSatisfy { char in
            char.isASCII && (char.isLetter || char.isNumber || "-_./:=@%+".contains(char))
        }
        if safe { return arg }
        return "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Private Helpers

    private static func buildBaseSSHOptions(
        for endpoint: SFTPEndpoint,
        controlMode: ControlMasterMode
    ) throws -> [String] {
        let host = endpoint.host
        guard host.protocolType == .ssh2 || host.protocolType == .ssh1 else {
            throw FileTransferError.invalidEndpoint("SFTP requires an SSH2 or SSH1 host.")
        }
        let hostname = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostname.isEmpty else {
            throw FileTransferError.invalidEndpoint("Hostname is empty.")
        }

        var args: [String] = []
        if host.protocolType == .ssh1 {
            args.append("-1")
        }
        if host.port > 0 && host.port != 22 {
            args.append(contentsOf: ["-p", String(host.port)])
        }

        args.append(contentsOf: try buildSharedSSHTransportFlags(for: host, proxies: endpoint.proxies, controlMode: controlMode))

        if host.forwardAgent {
            args.append("-A")
        }

        // Filter out PTY-forcing flags that would corrupt binary SFTP framing.
        for rawExtra in host.extraArgs {
            let trimmed = rawExtra.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "-t", trimmed != "-tt" else { continue }
            args.append(trimmed)
        }

        return args
    }

    private static func buildSharedSSHTransportFlags(
        for host: HostConfig,
        proxies: [ProxyProfile],
        controlMode: ControlMasterMode
    ) throws -> [String] {
        var args: [String] = []

        if let rawIdentity = host.auth.identityFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawIdentity.isEmpty {
            let expanded = (rawIdentity as NSString).expandingTildeInPath
            args.append(contentsOf: ["-i", expanded])
        }

        if let keepAlive = host.keepAliveSeconds, keepAlive > 0 {
            // Use at least 60s on ControlMaster-managed SFTP connections to reduce idle wakeups.
            let effectiveKeepAlive = (controlMode != .none) ? max(keepAlive, 60) : keepAlive
            args.append(contentsOf: ["-o", "ServerAliveInterval=\(effectiveKeepAlive)"])
        }

        args.append(contentsOf: [
            "-o", "BatchMode=no",
            "-o", "ClearAllForwardings=yes",
            "-o", "NumberOfPasswordPrompts=3",
        ])

        switch controlMode {
        case .none:
            break
        case let .primary(socketPath):
            args.append(contentsOf: [
                "-o", "ControlMaster=auto",
                "-o", "ControlPath=\(socketPath)",
                "-o", "ControlPersist=no",
            ])
        case let .worker(socketPath):
            args.append(contentsOf: [
                "-o", "ControlMaster=no",
                "-o", "ControlPath=\(socketPath)",
            ])
        }

        if let customJump = host.customProxyJump?.trimmingCharacters(in: .whitespacesAndNewlines),
           !customJump.isEmpty {
            args.append(contentsOf: ["-J", customJump])
        } else if let proxyID = host.proxyID,
                  let proxy = proxies.first(where: { $0.id == proxyID }) {
            let proxyHost = proxy.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            if !proxyHost.isEmpty {
                switch proxy.kind {
                case .sshJump:
                    guard Self.isSafeSSHHostToken(proxyHost) else {
                        throw FileTransferError.invalidEndpoint("Invalid jump host.")
                    }
                    var jumpSpec = proxyHost
                    if let user = proxy.username?.trimmingCharacters(in: .whitespacesAndNewlines), !user.isEmpty {
                        jumpSpec = "\(user)@\(jumpSpec)"
                    }
                    if proxy.port > 0 && proxy.port != 22 {
                        jumpSpec += ":\(proxy.port)"
                    }
                    args.append(contentsOf: ["-J", jumpSpec])
                case .socks5:
                    guard let endpoint = Self.formatSafeProxyEndpoint(host: proxyHost, port: proxy.port) else {
                        throw FileTransferError.invalidEndpoint("Invalid proxy host or port.")
                    }
                    args.append(contentsOf: ["-o", "ProxyCommand=nc -X 5 -x \(endpoint) %h %p"])
                case .httpConnect:
                    guard let endpoint = Self.formatSafeProxyEndpoint(host: proxyHost, port: proxy.port) else {
                        throw FileTransferError.invalidEndpoint("Invalid proxy host or port.")
                    }
                    args.append(contentsOf: ["-o", "ProxyCommand=nc -X connect -x \(endpoint) %h %p"])
                }
            }
        }

        return args
    }
}
