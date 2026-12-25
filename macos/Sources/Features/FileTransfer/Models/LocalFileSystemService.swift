import Foundation
import Darwin

struct LocalFileEntry: Identifiable, Sendable, Equatable, Hashable {
    var id: String { url.path }
    let name: String
    let url: URL
    let size: UInt64
    let permissions: RemoteFilePermissions
    let modifiedAt: Date?
    let symlinkTarget: String?
    let symlinkTargetIsDirectory: Bool

    var isDirectory: Bool { permissions.isDirectory }
    var isSymlink: Bool { permissions.isSymlink }
    var isNavigableDirectory: Bool { isDirectory || (isSymlink && symlinkTargetIsDirectory) }
}

struct UploadEnumerationItem: Sendable, Equatable {
    let localURL: URL
    let relativePath: String
    let isDirectory: Bool
    let size: UInt64
    let mode: UInt32?
}

enum LocalFileSystemService {
    static func listDirectory(at url: URL) throws -> [LocalFileEntry] {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: []
        )

        var entries: [LocalFileEntry] = []
        entries.reserveCapacity(children.count)

        for childURL in children {
            let name = childURL.lastPathComponent
            var lstatBuf = stat()
            guard lstat(childURL.path, &lstatBuf) == 0 else {
                continue
            }

            let permissions = RemoteFilePermissions(rawValue: UInt32(lstatBuf.st_mode))
            let size = UInt64(max(0, lstatBuf.st_size))
            let modifiedAt = Date(timeIntervalSince1970: TimeInterval(lstatBuf.st_mtimespec.tv_sec))

            var symlinkTarget: String?
            var targetIsDir = false
            if permissions.isSymlink {
                symlinkTarget = try? fm.destinationOfSymbolicLink(atPath: childURL.path)
                var statBuf = stat()
                if stat(childURL.path, &statBuf) == 0 {
                    let targetPerms = RemoteFilePermissions(rawValue: UInt32(statBuf.st_mode))
                    targetIsDir = targetPerms.isDirectory
                }
            }

            entries.append(LocalFileEntry(
                name: name,
                url: childURL,
                size: size,
                permissions: permissions,
                modifiedAt: modifiedAt,
                symlinkTarget: symlinkTarget,
                symlinkTargetIsDirectory: targetIsDir
            ))
        }

        return entries
    }

    static func createDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func createEmptyFile(at url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !fm.fileExists(atPath: url.path) else {
            throw FileTransferError.localIOError("文件已存在：\(url.lastPathComponent)")
        }
        guard fm.createFile(atPath: url.path, contents: Data()) else {
            throw FileTransferError.localIOError("无法创建文件：\(url.lastPathComponent)")
        }
    }

    static func rename(from oldURL: URL, to newURL: URL) throws {
        try FileManager.default.moveItem(at: oldURL, to: newURL)
    }

    static func copyItem(from sourceURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        let targetURL = fm.fileExists(atPath: destinationURL.path)
            ? resolveUniqueURL(for: destinationURL)
            : destinationURL
        try fm.copyItem(at: sourceURL, to: targetURL)
    }

    static func trashOrRemove(at url: URL) throws {
        let fm = FileManager.default
        do {
            var resultingURL: NSURL?
            try fm.trashItem(at: url, resultingItemURL: &resultingURL)
        } catch {
            try fm.removeItem(at: url)
        }
    }

    static func setPermissions(at url: URL, mode: UInt32) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: mode & 0o7777)],
            ofItemAtPath: url.path
        )
    }

    static func fileInfo(at url: URL) -> (exists: Bool, size: UInt64, modifiedAt: Date?) {
        var statBuf = stat()
        guard stat(url.path, &statBuf) == 0 else {
            return (false, 0, nil)
        }
        let size = UInt64(max(0, statBuf.st_size))
        let mtime = Date(timeIntervalSince1970: TimeInterval(statBuf.st_mtimespec.tv_sec))
        return (true, size, mtime)
    }

    /// Generates a non-conflicting sibling URL such as `report (1).txt`.
    static func resolveUniqueURL(for url: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            return url
        }

        let dir = url.deletingLastPathComponent()
        let filename = url.lastPathComponent
        let (stem, ext) = splitStemAndExtension(filename)

        var counter = 1
        while counter < 10_000 {
            let candidateName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            let candidateURL = dir.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidateURL.path) {
                return candidateURL
            }
            counter += 1
        }
        return dir.appendingPathComponent("\(stem)-\(UUID().uuidString)\(ext.isEmpty ? "" : ".\(ext)")")
    }

    /// Generates a non-conflicting remote path given existing filenames in the target directory.
    static func resolveUniqueRemotePath(_ path: String, existingNames: Set<String>) -> String {
        let parent = RemotePath.parent(of: path)
        let filename = RemotePath.lastComponent(of: path)
        if !existingNames.contains(filename) {
            return path
        }

        let (stem, ext) = splitStemAndExtension(filename)
        var counter = 1
        while counter < 10_000 {
            let candidateName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            if !existingNames.contains(candidateName) {
                return RemotePath.join(parent, candidateName)
            }
            counter += 1
        }
        let fallbackName = "\(stem)-\(UUID().uuidString)\(ext.isEmpty ? "" : ".\(ext)")"
        return RemotePath.join(parent, fallbackName)
    }

    /// Recursively enumerates local files and directories for upload, following symlinks
    /// for file content while detecting and skipping symlink directory loops.
    static func enumerateForUpload(localURLs: [URL]) throws -> [UploadEnumerationItem] {
        var result: [UploadEnumerationItem] = []
        var activeAncestorCanonicalPaths: Set<String> = []

        for url in localURLs {
            try collectUploadItem(
                url: url,
                relativePath: url.lastPathComponent,
                activeAncestors: &activeAncestorCanonicalPaths,
                into: &result
            )
        }

        return result
    }

    private static func collectUploadItem(
        url: URL,
        relativePath: String,
        activeAncestors: inout Set<String>,
        into result: inout [UploadEnumerationItem]
    ) throws {
        var statBuf = stat()
        guard stat(url.path, &statBuf) == 0 else {
            // Broken symlink or unreadable path — skip cleanly.
            return
        }

        let perms = RemoteFilePermissions(rawValue: UInt32(statBuf.st_mode))
        let mode = perms.modeBits

        if perms.isDirectory {
            let canonical = canonicalPath(for: url.path)
            if activeAncestors.contains(canonical) {
                // Detected symlink loop; skip without infinite recursion.
                return
            }

            result.append(UploadEnumerationItem(
                localURL: url,
                relativePath: relativePath,
                isDirectory: true,
                size: 0,
                mode: mode
            ))

            activeAncestors.insert(canonical)
            defer { activeAncestors.remove(canonical) }

            let children = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: []
            ).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

            for child in children {
                let childRel = "\(relativePath)/\(child.lastPathComponent)"
                try collectUploadItem(
                    url: child,
                    relativePath: childRel,
                    activeAncestors: &activeAncestors,
                    into: &result
                )
            }
        } else if perms.isRegularFile {
            let size = UInt64(max(0, statBuf.st_size))
            result.append(UploadEnumerationItem(
                localURL: url,
                relativePath: relativePath,
                isDirectory: false,
                size: size,
                mode: mode
            ))
        }
    }

    private static func canonicalPath(for path: String) -> String {
        if let resolved = Darwin.realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func splitStemAndExtension(_ filename: String) -> (stem: String, ext: String) {
        if filename.hasPrefix(".") && !filename.dropFirst().contains(".") {
            return (filename, "")
        }
        let ns = filename as NSString
        let ext = ns.pathExtension
        if ext.isEmpty {
            return (filename, "")
        }
        return (ns.deletingPathExtension, ext)
    }
}
