import Foundation

/// Normalizes SecureCRT `.ini` directories and `.xml` exports into Ghostty's `SessionStore`
/// and writes decrypted passwords directly into `CredentialStoring` (macOS Keychain).
struct SecureCRTImporter {
    static func loadBundle(from url: URL) throws -> SecureCRTImportBundle {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw SecureCRTImportError.sourceNotFound(url)
        }
        if isDir.boolValue {
            return try SecureCRTIniParser.parseDirectory(at: url)
        }
        let ext = url.pathExtension.lowercased()
        if ext == "xml" {
            return try SecureCRTXmlParser.parseFile(at: url)
        }
        if url.lastPathComponent == "config" {
            return try SSHConfigImporter.parseFile(at: url)
        }
        throw SecureCRTImportError.unsupportedSource(url)
    }

    static func preview(bundle: SecureCRTImportBundle, passphrase: String = "") -> SecureCRTImportPreview {
        var preview = SecureCRTImportPreview()
        preview.firewallCount = bundle.firewalls.count

        var groupBuckets: [String: (display: String, hostCount: Int, passwordCount: Int, paths: [String])] = [:]
        var telnetCount = 0
        var windowsKeyPathCount = 0

        func walk(_ nodes: [SecureCRTRawNode], groupKey: String) {
            for node in nodes {
                switch node {
                case let .folder(name, relPath, children):
                    preview.folderCount += 1
                    walk(children, groupKey: relPath.isEmpty ? name : relPath)

                case let .session(_, relPath, fields):
                    preview.hostCount += 1
                    let proto = fields.string("Protocol Name", fallback: bundle.defaultFields)?.uppercased() ?? "SSH2"
                    if proto == "TELNET" {
                        telnetCount += 1
                    }

                    if let pf = fields.array("Port Forward Table V2", fallback: bundle.defaultFields) {
                        preview.portForwardCount += pf.count
                    }

                    if let keyPath = fields.string("Identity Filename V2", fallback: bundle.defaultFields)
                        ?? fields.string("Identity Filename", fallback: bundle.defaultFields),
                       keyPath.contains("\\") || (keyPath.count >= 2 && keyPath[keyPath.index(after: keyPath.startIndex)] == ":") {
                        windowsKeyPathCount += 1
                    }

                    var hasPassword = false
                    if let rawPass = extractEncryptedPassword(from: fields, fallback: bundle.defaultFields) {
                        hasPassword = true
                        if (try? SecureCRTPasswordDecryptor.decrypt(rawPass, passphrase: passphrase)) != nil {
                            preview.decryptablePasswordCount += 1
                        } else {
                            preview.undecryptablePasswordCount += 1
                            if case .v2_03 = SecureCRTPasswordDecryptor.detectFormat(rawPass) {
                                preview.needsPassphrase = true
                            } else if case .v2_02 = SecureCRTPasswordDecryptor.detectFormat(rawPass), passphrase.isEmpty {
                                preview.needsPassphrase = true
                            }
                        }
                    }

                    var bucket = groupBuckets[groupKey] ?? (
                        display: groupKey.isEmpty ? "根目录主机" : groupKey.replacingOccurrences(of: "/", with: " / "),
                        hostCount: 0,
                        passwordCount: 0,
                        paths: []
                    )
                    bucket.hostCount += 1
                    if hasPassword { bucket.passwordCount += 1 }
                    bucket.paths.append(relPath)
                    groupBuckets[groupKey] = bucket
                }
            }
        }

        walk(bundle.rootEntries, groupKey: "")

        preview.groups = groupBuckets.keys.sorted { lhs, rhs in
            if lhs.isEmpty { return false }
            if rhs.isEmpty { return true }
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }.compactMap { key in
            guard let b = groupBuckets[key] else { return nil }
            return SecureCRTPreviewGroup(
                id: key,
                displayName: b.display,
                hostCount: b.hostCount,
                passwordCount: b.passwordCount,
                sessionPaths: b.paths
            )
        }

        if telnetCount > 0 {
            preview.warnings.append("\(telnetCount) 台主机为 Telnet 协议（连接时将调用 telnet 命令）")
        }
        if windowsKeyPathCount > 0 {
            preview.warnings.append("\(windowsKeyPathCount) 台主机包含 Windows 风格的私钥路径，导入后请在属性中重新选择 macOS 私钥")
        }
        if preview.undecryptablePasswordCount > 0 {
            preview.warnings.append("\(preview.undecryptablePasswordCount) 个密码无法使用当前主密码解密（可输入 SecureCRT Config Passphrase 重试，或跳过密码仅导入主机）")
        }

        return preview
    }

    @MainActor
    static func apply(
        bundle: SecureCRTImportBundle,
        options: SecureCRTImportOptions,
        store: SessionStore,
        credentials: CredentialStoring
    ) -> SecureCRTImportResult {
        var result = SecureCRTImportResult()
        var proxyIDByName: [String: UUID] = [:]

        // Map existing proxies by name so re-importing avoids duplicates.
        for existing in store.library.proxies {
            proxyIDByName[existing.name.lowercased()] = existing.id
        }

        if options.importFirewalls {
            for (name, fields) in bundle.firewalls.sorted(by: { $0.key < $1.key }) {
                if let existingID = proxyIDByName[name.lowercased()] {
                    _ = existingID
                    continue
                }
                guard let profile = buildProxyProfile(name: name, fields: fields, options: options, credentials: credentials) else {
                    continue
                }
                store.addProxy(profile)
                proxyIDByName[name.lowercased()] = profile.id
                result.importedProxies += 1
            }
        }

        // Recursive import preserving folder hierarchy.
        func importNodes(_ nodes: [SecureCRTRawNode], parentFolderID: UUID?) {
            for node in nodes {
                switch node {
                case let .folder(name, _, children):
                    guard hasSelectedDescendant(in: children, selected: options.selectedRelativePaths) else {
                        continue
                    }
                    let folderID: UUID
                    if let existingFolder = findChildFolder(named: name, inFolder: parentFolderID, library: store.library) {
                        folderID = existingFolder.id
                    } else {
                        let created = store.addFolder(name: name, inFolder: parentFolderID)
                        folderID = created.id
                        result.importedFolders += 1
                    }
                    importNodes(children, parentFolderID: folderID)

                case let .session(name, relPath, fields):
                    if let selected = options.selectedRelativePaths, !selected.contains(relPath) {
                        continue
                    }
                    var config = mapHostConfig(
                        fields: fields,
                        fallback: bundle.defaultFields,
                        relativePath: relPath,
                        proxyIDByName: proxyIDByName,
                        options: options,
                        credentials: credentials,
                        result: &result
                    )
                    config.importOrigin = ImportOrigin(source: sourceLabel(bundle.sourceKind), relativePath: relPath)

                    if let existing = findChildHost(named: name, inFolder: parentFolderID, library: store.library) {
                        switch options.conflictStrategy {
                        case .skip:
                            // Clean up newly written password if we skip.
                            if let pwID = config.auth.keychainAccountID {
                                credentials.deletePassword(for: pwID)
                            }
                            result.skippedHosts += 1
                        case .overwrite:
                            var updated = existing
                            if let oldPw = existing.hostConfig?.auth.keychainAccountID,
                               oldPw != config.auth.keychainAccountID {
                                credentials.deletePassword(for: oldPw)
                            }
                            updated.kind = .host(config)
                            store.updateNode(updated)
                            result.updatedHosts += 1
                        case .keepCopy:
                            let uniqueName = nextCopyName(base: name, inFolder: parentFolderID, library: store.library)
                            store.addHost(name: uniqueName, config: config, inFolder: parentFolderID)
                            result.importedHosts += 1
                        }
                    } else {
                        store.addHost(name: name, config: config, inFolder: parentFolderID)
                        result.importedHosts += 1
                    }
                }
            }
        }

        importNodes(bundle.rootEntries, parentFolderID: nil)
        store.save()
        return result
    }

    // MARK: - Field Mapping

    private static func mapHostConfig(
        fields: SecureCRTRawFields,
        fallback: SecureCRTRawFields,
        relativePath: String,
        proxyIDByName: [String: UUID],
        options: SecureCRTImportOptions,
        credentials: CredentialStoring,
        result: inout SecureCRTImportResult
    ) -> HostConfig {
        let protoRaw = fields.string("Protocol Name", fallback: fallback)?.uppercased() ?? "SSH2"
        let protocolType: ProtocolType
        switch protoRaw {
        case "SSH1": protocolType = .ssh1
        case "TELNET": protocolType = .telnet
        case "LOCAL", "LOCAL SHELL": protocolType = .localShell
        default: protocolType = .ssh2
        }

        let hostname = fields.string("Hostname", fallback: fallback) ?? ""
        let port: Int
        switch protocolType {
        case .ssh2:
            port = Int(fields.dword("[SSH2] Port", fallback: fallback) ?? fields.dword("Port", fallback: fallback) ?? 22)
        case .ssh1:
            port = Int(fields.dword("[SSH1] Port", fallback: fallback) ?? fields.dword("Port", fallback: fallback) ?? 22)
        case .telnet:
            port = Int(fields.dword("[Telnet] Port", fallback: fallback) ?? fields.dword("Port", fallback: fallback) ?? 23)
        default:
            port = 0
        }

        let username = fields.string("Username", fallback: fallback)
        let notes = fields.string("Description", fallback: fallback)

        // Identity file
        var identityPath = fields.string("Identity Filename V2", fallback: fallback)
            ?? fields.string("Identity Filename", fallback: fallback)
        if let path = identityPath, path.contains("${VDS_CONFIG_PATH}") {
            let configDir = SecureCRTIniParser.defaultConfigDirectory().path
            identityPath = path.replacingOccurrences(of: "${VDS_CONFIG_PATH}", with: configDir)
        }
        if let path = identityPath, path.contains("\\") {
            result.warnings.append("\(relativePath): 包含 Windows 私钥路径 \(path)")
        }

        // Auth & password decryption
        var auth = AuthConfig(method: .agent, identityFilePath: identityPath)
        if let rawPass = extractEncryptedPassword(from: fields, fallback: fallback), options.importPasswords {
            do {
                let decrypted = try SecureCRTPasswordDecryptor.decrypt(rawPass, passphrase: options.passphrase)
                let accountID = UUID()
                try credentials.savePassword(decrypted, for: accountID)
                auth.method = .password
                auth.keychainAccountID = accountID
                result.importedPasswords += 1
            } catch {
                result.warnings.append("\(relativePath): 密码解密失败，已跳过密码导入")
                if identityPath != nil {
                    auth.method = .identityFile
                } else {
                    auth.method = .interactive
                }
            }
        } else if identityPath != nil {
            auth.method = .identityFile
        }

        // Firewall / Jump host
        var proxyID: UUID?
        var customJump: String?
        if let fwName = fields.string("Firewall Name", fallback: fallback),
           fwName.caseInsensitiveCompare("None") != .orderedSame,
           fwName != "无" {
            if fwName.hasPrefix("Session:") {
                customJump = String(fwName.dropFirst("Session:".count))
            } else if let matchedID = proxyIDByName[fwName.lowercased()] {
                proxyID = matchedID
            } else if let rawJump = fields.string("ProxyJump", fallback: fallback) {
                customJump = rawJump
            }
        } else if let rawJump = fields.string("ProxyJump", fallback: fallback) {
            customJump = rawJump
        }

        // Port forwards
        var portForwards: [PortForward] = []
        if let pfLines = fields.array("Port Forward Table V2", fallback: fallback) {
            for line in pfLines {
                if let pf = parsePortForwardEntry(line) {
                    portForwards.append(pf)
                }
            }
        }

        // KeepAlive
        let keepAlive: Int?
        if let useKA = fields.dword("Use Keepalive", fallback: fallback), useKA == 0 {
            keepAlive = nil
        } else if let interval = fields.dword("Keepalive Interval", fallback: fallback), interval > 0 {
            keepAlive = Int(interval)
        } else {
            keepAlive = 30
        }

        // Logging (autoStart defaults to true per user decision unless template explicitly overrides)
        let logTemplate = fields.string("Log Filename V2", fallback: fallback) ?? "~/Logs/ghostty/%Y-%M-%D_%S.log"
        let logging = LoggingConfig(
            autoStart: true,
            pathTemplate: normalizeLogTemplate(logTemplate),
            stripANSI: true,
            prependTimestamp: false
        )

        return HostConfig(
            protocolType: protocolType,
            hostname: hostname,
            port: port,
            username: username,
            auth: auth,
            proxyID: proxyID,
            customProxyJump: customJump,
            portForwards: portForwards,
            keepAliveSeconds: keepAlive,
            forwardAgent: (fields.dword("Forward Agent", fallback: fallback) ?? 0) != 0,
            useGhosttySSHWrapper: true,
            tabColor: .none,
            logging: logging,
            notes: notes
        )
    }

    private static func buildProxyProfile(
        name: String,
        fields: SecureCRTRawFields,
        options: SecureCRTImportOptions,
        credentials: CredentialStoring
    ) -> ProxyProfile? {
        guard let hostname = fields.string("Hostname"), !hostname.isEmpty else {
            return nil
        }
        let typeString = fields.string("Type")?.lowercased() ?? ""
        let kind: ProxyProfile.Kind
        if typeString.contains("socks") {
            kind = .socks5
        } else if typeString.contains("http") {
            kind = .httpConnect
        } else {
            kind = .sshJump
        }
        let defaultPort = kind == .sshJump ? 22 : (kind == .socks5 ? 1080 : 8080)
        let port = Int(fields.dword("Port") ?? UInt32(defaultPort))
        let username = fields.string("Username")

        var accountID: UUID?
        if options.importPasswords, let rawPass = extractEncryptedPassword(from: fields, fallback: nil),
           let decrypted = try? SecureCRTPasswordDecryptor.decrypt(rawPass, passphrase: options.passphrase) {
            let id = UUID()
            if (try? credentials.savePassword(decrypted, for: id)) != nil {
                accountID = id
            }
        }

        return ProxyProfile(
            name: name,
            kind: kind,
            hostname: hostname,
            port: port,
            username: username,
            keychainAccountID: accountID
        )
    }

    static func parsePortForwardEntry(_ raw: String) -> PortForward? {
        // Common SecureCRT format: "LocalName,127.0.0.1,13306,10.0.0.5,3306" or "ssh-L 127.0.0.1:13306:10.0.0.5:3306"
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Handle SSH-style specs produced by SSHConfigImporter.
        if trimmed.hasPrefix("-L ") || trimmed.hasPrefix("-R ") || trimmed.hasPrefix("-D ") {
            let dir: PortForward.Direction = trimmed.hasPrefix("-R ") ? .remote : (trimmed.hasPrefix("-D ") ? .dynamic : .local)
            let spec = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            let parts = spec.split(separator: ":").map(String.init)
            if dir == .dynamic {
                if parts.count == 1, let p = Int(parts[0]) {
                    return PortForward(direction: .dynamic, bindAddress: "127.0.0.1", bindPort: p)
                } else if parts.count >= 2, let p = Int(parts[1]) {
                    return PortForward(direction: .dynamic, bindAddress: parts[0], bindPort: p)
                }
            } else if parts.count == 3, let lp = Int(parts[0]), let dp = Int(parts[2]) {
                return PortForward(direction: dir, bindAddress: "127.0.0.1", bindPort: lp, destHost: parts[1], destPort: dp)
            } else if parts.count >= 4, let lp = Int(parts[1]), let dp = Int(parts[3]) {
                return PortForward(direction: dir, bindAddress: parts[0], bindPort: lp, destHost: parts[2], destPort: dp)
            }
            return nil
        }

        // SecureCRT comma-separated Port Forward Table V2:
        // e.g. "MySQL,127.0.0.1,13306,0,10.10.2.8,3306" or "MySQL,127.0.0.1,13306,10.10.2.8,3306"
        let fields = trimmed.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard fields.count >= 5 else { return nil }
        let comment = fields[0].isEmpty ? nil : fields[0]
        let bindAddress = fields[1].isEmpty ? "127.0.0.1" : fields[1]
        guard let bindPort = Int(fields[2]), bindPort > 0 else { return nil }

        // SecureCRT may include a flag column between bindPort and destHost.
        if fields.count >= 6, let destPort = Int(fields[5]), !fields[4].isEmpty {
            return PortForward(direction: .local, bindAddress: bindAddress, bindPort: bindPort, destHost: fields[4], destPort: destPort, comment: comment)
        }
        if let destPort = Int(fields[4]), !fields[3].isEmpty {
            return PortForward(direction: .local, bindAddress: bindAddress, bindPort: bindPort, destHost: fields[3], destPort: destPort, comment: comment)
        }
        return nil
    }

    private static func extractEncryptedPassword(from fields: SecureCRTRawFields, fallback: SecureCRTRawFields?) -> String? {
        if let v2 = fields.string("Password V2", fallback: fallback), !v2.isEmpty {
            return v2
        }
        if let v1 = fields.string("Password", fallback: fallback), v1.hasPrefix("u") {
            return v1
        }
        return nil
    }

    private static func normalizeLogTemplate(_ raw: String) -> String {
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "~/Logs/ghostty/%Y-%M-%D_%S.log"
        }
        // Keep SecureCRT placeholders as-is (our template spec matches %Y/%M/%D/%H/%m/%s/%S/%h).
        return raw
    }

    private static func sourceLabel(_ kind: SecureCRTImportBundle.SourceKind) -> String {
        switch kind {
        case .iniDirectory: return "securecrt-ini"
        case .xmlFile: return "securecrt-xml"
        case .sshConfig: return "ssh-config"
        }
    }

    private static func hasSelectedDescendant(in nodes: [SecureCRTRawNode], selected: Set<String>?) -> Bool {
        guard let selected else { return true }
        for node in nodes {
            switch node {
            case let .session(_, relPath, _):
                if selected.contains(relPath) { return true }
            case let .folder(_, _, children):
                if hasSelectedDescendant(in: children, selected: selected) { return true }
            }
        }
        return false
    }

    private static func findChildFolder(named name: String, inFolder folderID: UUID?, library: SessionLibrary) -> SessionNode? {
        let siblings: [SessionNode]
        if let folderID, let node = library.node(id: folderID), case let .folder(children) = node.kind {
            siblings = children
        } else {
            siblings = library.root
        }
        return siblings.first { $0.isFolder && $0.name == name }
    }

    private static func findChildHost(named name: String, inFolder folderID: UUID?, library: SessionLibrary) -> SessionNode? {
        let siblings: [SessionNode]
        if let folderID, let node = library.node(id: folderID), case let .folder(children) = node.kind {
            siblings = children
        } else {
            siblings = library.root
        }
        return siblings.first { !$0.isFolder && $0.name == name }
    }

    private static func nextCopyName(base: String, inFolder folderID: UUID?, library: SessionLibrary) -> String {
        var idx = 1
        while true {
            let candidate = "\(base) (\(idx))"
            if findChildHost(named: candidate, inFolder: folderID, library: library) == nil {
                return candidate
            }
            idx += 1
        }
    }
}
