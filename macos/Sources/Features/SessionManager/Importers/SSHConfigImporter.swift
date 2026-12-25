import Foundation

/// Parses `~/.ssh/config` into a `SecureCRTImportBundle` so users can import OpenSSH hosts
/// through the same preview & conflict-resolution wizard.
struct SSHConfigImporter {
    static var defaultSSHConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config", isDirectory: false)
    }

    static func parseFile(at url: URL = defaultSSHConfigURL) throws -> SecureCRTImportBundle {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SecureCRTImportError.sourceNotFound(url)
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        return parseContent(text, sourceURL: url)
    }

    static func parseContent(_ text: String, sourceURL: URL = defaultSSHConfigURL) -> SecureCRTImportBundle {
        var bundle = SecureCRTImportBundle(sourceKind: .sshConfig(sourceURL))

        struct Block {
            var patterns: [String]
            var fields = SecureCRTRawFields()
            var portForwards: [String] = []
        }

        var blocks: [Block] = []
        var current: Block?

        for rawLine in text.components(separatedBy: .newlines) {
            let stripped = rawLine.trimmingCharacters(in: .whitespaces)
            if stripped.isEmpty || stripped.hasPrefix("#") { continue }

            let parts = splitKeyValue(stripped)
            guard let key = parts?.key.lowercased(), let value = parts?.value, !value.isEmpty else {
                continue
            }

            if key == "host" {
                if let block = current {
                    blocks.append(block)
                }
                let patterns = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                current = Block(patterns: patterns)
                continue
            }

            guard current != nil else { continue }
            switch key {
            case "hostname":
                current?.fields.strings["Hostname"] = value
            case "user":
                current?.fields.strings["Username"] = value
            case "port":
                if let p = UInt32(value) {
                    current?.fields.dwords["[SSH2] Port"] = p
                }
            case "identityfile":
                current?.fields.strings["Identity Filename V2"] = value
            case "proxyjump":
                current?.fields.strings["ProxyJump"] = value
            case "forwardagent":
                current?.fields.dwords["Forward Agent"] = value.lowercased() == "yes" ? 1 : 0
            case "serveraliveinterval":
                if let sec = UInt32(value) {
                    current?.fields.dwords["Keepalive Interval"] = sec
                    current?.fields.dwords["Use Keepalive"] = sec > 0 ? 1 : 0
                }
            case "localforward":
                let spec = value.replacingOccurrences(of: " ", with: ":")
                current?.portForwards.append("-L \(spec)")
            case "remoteforward":
                let spec = value.replacingOccurrences(of: " ", with: ":")
                current?.portForwards.append("-R \(spec)")
            case "dynamicforward":
                current?.portForwards.append("-D \(value)")
            default:
                break
            }
        }
        if let block = current {
            blocks.append(block)
        }

        // Apply `Host *` block as default fallback.
        for block in blocks where block.patterns == ["*"] {
            for (k, v) in block.fields.strings where bundle.defaultFields.strings[k] == nil {
                bundle.defaultFields.strings[k] = v
            }
            for (k, v) in block.fields.dwords where bundle.defaultFields.dwords[k] == nil {
                bundle.defaultFields.dwords[k] = v
            }
        }

        var sessionNodes: [SecureCRTRawNode] = []
        for block in blocks {
            for pattern in block.patterns {
                if pattern.contains("*") || pattern.contains("?") || pattern.hasPrefix("!") {
                    continue
                }
                var fields = block.fields
                fields.strings["Protocol Name"] = "SSH2"
                if fields.strings["Hostname"] == nil {
                    fields.strings["Hostname"] = pattern
                }
                if !block.portForwards.isEmpty {
                    fields.arrays["Port Forward Table V2"] = block.portForwards
                }
                sessionNodes.append(.session(name: pattern, relativePath: "SSH Config/\(pattern)", fields: fields))
            }
        }

        if !sessionNodes.isEmpty {
            bundle.rootEntries = [.folder(name: "SSH Config", relativePath: "SSH Config", children: sessionNodes)]
        }

        return bundle
    }

    private static func splitKeyValue(_ line: String) -> (key: String, value: String)? {
        if let idx = line.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" }) {
            let key = String(line[..<idx]).trimmingCharacters(in: .whitespaces)
            var rest = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("=") {
                rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            return (key, rest)
        }
        return nil
    }
}
