import Foundation

enum SecureCRTImportError: Error, LocalizedError, Sendable {
    case sourceNotFound(URL)
    case invalidXML(String)
    case unsupportedSource(URL)

    var errorDescription: String? {
        switch self {
        case let .sourceNotFound(url):
            return "找不到导入路径：\(url.path)"
        case let .invalidXML(reason):
            return "XML 解析失败：\(reason)"
        case let .unsupportedSource(url):
            return "不支持的导入文件类型：\(url.lastPathComponent)"
        }
    }
}

/// Parses a SecureCRT `Config/` directory (or `Sessions/` directory directly) into a `SecureCRTImportBundle`.
struct SecureCRTIniParser {
    static func defaultConfigDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("VanDyke", isDirectory: true)
            .appendingPathComponent("SecureCRT", isDirectory: true)
            .appendingPathComponent("Config", isDirectory: true)
    }

    static func parseDirectory(at url: URL) throws -> SecureCRTImportBundle {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw SecureCRTImportError.sourceNotFound(url)
        }

        let sessionsDir: URL
        let firewallsDir: URL?

        let candidateSessions = url.appendingPathComponent("Sessions", isDirectory: true)
        var candidateIsDir: ObjCBool = false
        if fm.fileExists(atPath: candidateSessions.path, isDirectory: &candidateIsDir), candidateIsDir.boolValue {
            sessionsDir = candidateSessions
            let candidateFirewalls = url.appendingPathComponent("Firewalls", isDirectory: true)
            var fwIsDir: ObjCBool = false
            firewallsDir = (fm.fileExists(atPath: candidateFirewalls.path, isDirectory: &fwIsDir) && fwIsDir.boolValue)
                ? candidateFirewalls
                : nil
        } else {
            sessionsDir = url
            let siblingFirewalls = url.deletingLastPathComponent().appendingPathComponent("Firewalls", isDirectory: true)
            var fwIsDir: ObjCBool = false
            firewallsDir = (fm.fileExists(atPath: siblingFirewalls.path, isDirectory: &fwIsDir) && fwIsDir.boolValue)
                ? siblingFirewalls
                : nil
        }

        var bundle = SecureCRTImportBundle(sourceKind: .iniDirectory(url))

        // Parse Default.ini if present.
        let defaultURL = sessionsDir.appendingPathComponent("Default.ini", isDirectory: false)
        if let text = readTextFile(defaultURL) {
            bundle.defaultFields = parseIniContent(text)
        }

        // Parse Firewalls/*.ini if present.
        if let firewallsDir,
           let items = try? fm.contentsOfDirectory(at: firewallsDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for item in items where item.pathExtension.lowercased() == "ini" {
                let rawName = item.deletingPathExtension().lastPathComponent
                if rawName.caseInsensitiveCompare("Default") == .orderedSame { continue }
                let decodedName = decodeSecureCRTName(rawName)
                if let text = readTextFile(item) {
                    bundle.firewalls[decodedName] = parseIniContent(text)
                }
            }
        }

        bundle.rootEntries = scanFolder(at: sessionsDir, relativePrefix: "")
        return bundle
    }

    static func parseIniContent(_ text: String) -> SecureCRTRawFields {
        var fields = SecureCRTRawFields()
        var cleaned = text
        if cleaned.hasPrefix("\u{FEFF}") {
            cleaned.removeFirst()
        }
        let lines = cleaned.components(separatedBy: .newlines)
        var i = 0
        while i < lines.count {
            let line = lines[i]
            i += 1
            guard line.count >= 4 else { continue }
            let typePrefix = line[line.startIndex]
            let second = line[line.index(after: line.startIndex)]
            let third = line[line.index(line.startIndex, offsetBy: 2)]
            guard second == ":", third == "\"" else { continue }

            let keyStart = line.index(line.startIndex, offsetBy: 3)
            guard let eqRange = line.range(of: "\"=", range: keyStart..<line.endIndex) else {
                continue
            }
            let key = String(line[keyStart..<eqRange.lowerBound])
            let value = String(line[eqRange.upperBound...])

            switch typePrefix {
            case "S":
                fields.strings[key] = value

            case "D":
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = UInt32(trimmed, radix: 16) {
                    fields.dwords[key] = parsed
                }

            case "Z":
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let count = Int(trimmed, radix: 16) ?? 0
                var entries: [String] = []
                entries.reserveCapacity(max(0, count))
                for _ in 0..<max(0, count) {
                    guard i < lines.count else { break }
                    let entry = lines[i].trimmingCharacters(in: .whitespaces)
                    i += 1
                    if !entry.isEmpty {
                        entries.append(entry)
                    }
                }
                fields.arrays[key] = entries

            default:
                continue
            }
        }
        return fields
    }

    static func decodeSecureCRTName(_ raw: String) -> String {
        raw.removingPercentEncoding ?? raw
    }

    private static func scanFolder(at directory: URL, relativePrefix: String) -> [SecureCRTRawNode] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var folders: [SecureCRTRawNode] = []
        var sessions: [SecureCRTRawNode] = []

        let sorted = items.sorted {
            $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
        }

        for item in sorted {
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                let name = decodeSecureCRTName(item.lastPathComponent)
                let relPath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
                let children = scanFolder(at: item, relativePrefix: relPath)
                if !children.isEmpty {
                    folders.append(.folder(name: name, relativePath: relPath, children: children))
                }
            } else if item.pathExtension.lowercased() == "ini" {
                let fileName = item.lastPathComponent
                if fileName.caseInsensitiveCompare("__FolderData__.ini") == .orderedSame { continue }
                if fileName.caseInsensitiveCompare("Default.ini") == .orderedSame { continue }
                let rawName = item.deletingPathExtension().lastPathComponent
                let name = decodeSecureCRTName(rawName)
                let relPath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
                if let text = readTextFile(item) {
                    let fields = parseIniContent(text)
                    sessions.append(.session(name: name, relativePath: relPath, fields: fields))
                }
            }
        }

        return folders + sessions
    }

    private static func readTextFile(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return String(data: data, encoding: .isoLatin1)
    }
}
