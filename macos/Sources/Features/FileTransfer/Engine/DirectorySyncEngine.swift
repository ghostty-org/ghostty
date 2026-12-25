import Foundation
import Darwin

enum FileDiffStatus: String, Sendable, Equatable {
    case same
    case onlyLocal
    case onlyRemote
    case localNewer
    case remoteNewer
    case sizeDiffers

    var isDifferent: Bool {
        self != .same
    }

    var badgeText: String {
        switch self {
        case .same: return ""
        case .onlyLocal: return "仅本地"
        case .onlyRemote: return "仅远程"
        case .localNewer: return "本地较新"
        case .remoteNewer: return "远程较新"
        case .sizeDiffers: return "大小不同"
        }
    }
}

enum SyncDirection: String, CaseIterable, Sendable {
    case upload
    case download
    case bidirectional

    var displayName: String {
        switch self {
        case .upload: return "本地 → 远程（上传更新）"
        case .download: return "远程 → 本地（下载更新）"
        case .bidirectional: return "双向同步（保留较新版本）"
        }
    }
}

enum SyncComparisonCriteria: String, CaseIterable, Sendable {
    case modifiedTimeAndSize
    case sizeOnly

    var displayName: String {
        switch self {
        case .modifiedTimeAndSize: return "修改时间 + 大小"
        case .sizeOnly: return "仅文件大小"
        }
    }
}

struct SyncOptions: Sendable, Equatable {
    var direction: SyncDirection
    var criteria: SyncComparisonCriteria
    var recursive: Bool
    var deleteExtraneous: Bool
    var ignorePatterns: [String]
    var timeToleranceSeconds: TimeInterval

    init(
        direction: SyncDirection = .upload,
        criteria: SyncComparisonCriteria = .modifiedTimeAndSize,
        recursive: Bool = true,
        deleteExtraneous: Bool = false,
        ignorePatterns: [String] = [".git", ".DS_Store", "node_modules"],
        timeToleranceSeconds: TimeInterval = 2.0
    ) {
        self.direction = direction
        self.criteria = criteria
        self.recursive = recursive
        self.deleteExtraneous = deleteExtraneous
        self.ignorePatterns = ignorePatterns
        self.timeToleranceSeconds = timeToleranceSeconds
    }
}

enum SyncActionKind: String, Sendable, Equatable {
    case uploadNew
    case uploadUpdate
    case downloadNew
    case downloadUpdate
    case deleteRemote
    case deleteLocal

    var displayLabel: String {
        switch self {
        case .uploadNew: return "上传新增"
        case .uploadUpdate: return "上传更新"
        case .downloadNew: return "下载新增"
        case .downloadUpdate: return "下载更新"
        case .deleteRemote: return "删除远程"
        case .deleteLocal: return "删除本地"
        }
    }

    var isDeletion: Bool {
        self == .deleteRemote || self == .deleteLocal
    }
}

struct SyncPlanItem: Identifiable, Sendable, Equatable {
    let id: UUID
    var isSelected: Bool
    let relativePath: String
    let isDirectory: Bool
    let action: SyncActionKind
    let localURL: URL
    let remotePath: String
    let localSize: UInt64?
    let remoteSize: UInt64?
    let localModifiedAt: Date?
    let remoteModifiedAt: Date?
    let reason: String

    init(
        id: UUID = UUID(),
        isSelected: Bool = true,
        relativePath: String,
        isDirectory: Bool,
        action: SyncActionKind,
        localURL: URL,
        remotePath: String,
        localSize: UInt64? = nil,
        remoteSize: UInt64? = nil,
        localModifiedAt: Date? = nil,
        remoteModifiedAt: Date? = nil,
        reason: String
    ) {
        self.id = id
        self.isSelected = isSelected
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.action = action
        self.localURL = localURL
        self.remotePath = remotePath
        self.localSize = localSize
        self.remoteSize = remoteSize
        self.localModifiedAt = localModifiedAt
        self.remoteModifiedAt = remoteModifiedAt
        self.reason = reason
    }
}

struct DirectoryDiffResult: Sendable, Equatable {
    let localStatusByID: [String: FileDiffStatus]
    let remoteStatusByID: [String: FileDiffStatus]

    var totalDifferences: Int {
        localStatusByID.values.filter(\.isDifferent).count
            + remoteStatusByID.values.filter(\.isDifferent).count
    }
}

enum DirectorySyncEngine {
    static func matchesIgnorePatterns(name: String, relativePath: String, patterns: [String]) -> Bool {
        let components = relativePath.split(separator: "/").map(String.init)
        for rawPattern in patterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty else { continue }

            if fnmatch(pattern, name, 0) == 0 || fnmatch(pattern, relativePath, 0) == 0 {
                return true
            }
            if components.contains(where: { fnmatch(pattern, $0, 0) == 0 }) {
                return true
            }
        }
        return false
    }

    static func compareFlatDirectory(
        localEntries: [LocalFileEntry],
        remoteEntries: [RemoteFileEntry],
        timeTolerance: TimeInterval = 2.0
    ) -> DirectoryDiffResult {
        var localMap: [String: LocalFileEntry] = [:]
        for entry in localEntries {
            localMap[entry.name] = entry
        }
        var remoteMap: [String: RemoteFileEntry] = [:]
        for entry in remoteEntries {
            remoteMap[entry.name] = entry
        }

        var localStatuses: [String: FileDiffStatus] = [:]
        var remoteStatuses: [String: FileDiffStatus] = [:]

        let allNames = Set(localMap.keys).union(remoteMap.keys)
        for name in allNames {
            let local = localMap[name]
            let remote = remoteMap[name]

            if let local, remote == nil {
                localStatuses[local.id] = .onlyLocal
            } else if let remote, local == nil {
                remoteStatuses[remote.id] = .onlyRemote
            } else if let local, let remote {
                let status = comparePair(
                    localIsDir: local.isDirectory,
                    localSize: local.size,
                    localMtime: local.modifiedAt,
                    remoteIsDir: remote.isDirectory,
                    remoteSize: remote.size,
                    remoteMtime: remote.modifiedAt,
                    criteria: .modifiedTimeAndSize,
                    timeTolerance: timeTolerance
                )
                localStatuses[local.id] = status
                remoteStatuses[remote.id] = status
            }
        }

        return DirectoryDiffResult(
            localStatusByID: localStatuses,
            remoteStatusByID: remoteStatuses
        )
    }

    static func buildSyncPlan(
        localRoot: URL,
        remoteRoot: String,
        client: any RemoteFileSystemClient,
        options: SyncOptions
    ) async throws -> [SyncPlanItem] {
        struct ScannedFile {
            let relativePath: String
            let isDirectory: Bool
            let size: UInt64
            let modifiedAt: Date?
            let localURL: URL?
            let remotePath: String?
        }

        var localFiles: [String: ScannedFile] = [:]
        var localAncestors: Set<String> = []
        try scanLocal(
            dir: localRoot,
            prefix: "",
            recursive: options.recursive,
            ignorePatterns: options.ignorePatterns,
            activeAncestors: &localAncestors,
            into: &localFiles
        )

        var remoteFiles: [String: ScannedFile] = [:]
        var remoteAncestors: Set<String> = []
        try await scanRemote(
            dir: RemotePath.normalize(remoteRoot),
            prefix: "",
            client: client,
            recursive: options.recursive,
            ignorePatterns: options.ignorePatterns,
            activeAncestors: &remoteAncestors,
            into: &remoteFiles
        )

        let allPaths = Set(localFiles.keys).union(remoteFiles.keys).sorted()
        var plan: [SyncPlanItem] = []

        for relPath in allPaths {
            let local = localFiles[relPath]
            let remote = remoteFiles[relPath]
            let localURL = local?.localURL ?? localRoot.appendingPathComponent(relPath)
            let remotePath = remote?.remotePath ?? RemotePath.join(remoteRoot, relPath)

            // Skip matching directory entries (only sync files or extraneous empty/non-empty dirs).
            if let local, let remote, local.isDirectory && remote.isDirectory {
                continue
            }

            if let local, remote == nil {
                switch options.direction {
                case .upload, .bidirectional:
                    guard !local.isDirectory else { continue }
                    plan.append(SyncPlanItem(
                        relativePath: relPath,
                        isDirectory: false,
                        action: .uploadNew,
                        localURL: localURL,
                        remotePath: remotePath,
                        localSize: local.size,
                        localModifiedAt: local.modifiedAt,
                        reason: "远程不存在"
                    ))
                case .download:
                    if options.deleteExtraneous {
                        plan.append(SyncPlanItem(
                            relativePath: relPath,
                            isDirectory: local.isDirectory,
                            action: .deleteLocal,
                            localURL: localURL,
                            remotePath: remotePath,
                            localSize: local.size,
                            localModifiedAt: local.modifiedAt,
                            reason: "远程不存在（多余本地项）"
                        ))
                    }
                }
                continue
            }

            if let remote, local == nil {
                switch options.direction {
                case .download, .bidirectional:
                    guard !remote.isDirectory else { continue }
                    plan.append(SyncPlanItem(
                        relativePath: relPath,
                        isDirectory: false,
                        action: .downloadNew,
                        localURL: localURL,
                        remotePath: remotePath,
                        remoteSize: remote.size,
                        remoteModifiedAt: remote.modifiedAt,
                        reason: "本地不存在"
                    ))
                case .upload:
                    if options.deleteExtraneous {
                        plan.append(SyncPlanItem(
                            relativePath: relPath,
                            isDirectory: remote.isDirectory,
                            action: .deleteRemote,
                            localURL: localURL,
                            remotePath: remotePath,
                            remoteSize: remote.size,
                            remoteModifiedAt: remote.modifiedAt,
                            reason: "本地不存在（多余远程项）"
                        ))
                    }
                }
                continue
            }

            guard let local, let remote, !local.isDirectory && !remote.isDirectory else {
                continue
            }

            let status = comparePair(
                localIsDir: false,
                localSize: local.size,
                localMtime: local.modifiedAt,
                remoteIsDir: false,
                remoteSize: remote.size,
                remoteMtime: remote.modifiedAt,
                criteria: options.criteria,
                timeTolerance: options.timeToleranceSeconds
            )

            switch (options.direction, status) {
            case (_, .same):
                continue

            case (.upload, .localNewer):
                plan.append(SyncPlanItem(
                    relativePath: relPath,
                    isDirectory: false,
                    action: .uploadUpdate,
                    localURL: localURL,
                    remotePath: remotePath,
                    localSize: local.size,
                    remoteSize: remote.size,
                    localModifiedAt: local.modifiedAt,
                    remoteModifiedAt: remote.modifiedAt,
                    reason: "本地文件较新"
                ))

            case (.upload, .sizeDiffers):
                plan.append(SyncPlanItem(
                    relativePath: relPath,
                    isDirectory: false,
                    action: .uploadUpdate,
                    localURL: localURL,
                    remotePath: remotePath,
                    localSize: local.size,
                    remoteSize: remote.size,
                    localModifiedAt: local.modifiedAt,
                    remoteModifiedAt: remote.modifiedAt,
                    reason: "文件大小不同"
                ))

            case (.download, .remoteNewer):
                plan.append(SyncPlanItem(
                    relativePath: relPath,
                    isDirectory: false,
                    action: .downloadUpdate,
                    localURL: localURL,
                    remotePath: remotePath,
                    localSize: local.size,
                    remoteSize: remote.size,
                    localModifiedAt: local.modifiedAt,
                    remoteModifiedAt: remote.modifiedAt,
                    reason: "远程文件较新"
                ))

            case (.download, .sizeDiffers):
                plan.append(SyncPlanItem(
                    relativePath: relPath,
                    isDirectory: false,
                    action: .downloadUpdate,
                    localURL: localURL,
                    remotePath: remotePath,
                    localSize: local.size,
                    remoteSize: remote.size,
                    localModifiedAt: local.modifiedAt,
                    remoteModifiedAt: remote.modifiedAt,
                    reason: "文件大小不同"
                ))

            case (.bidirectional, .localNewer):
                plan.append(SyncPlanItem(
                    relativePath: relPath,
                    isDirectory: false,
                    action: .uploadUpdate,
                    localURL: localURL,
                    remotePath: remotePath,
                    localSize: local.size,
                    remoteSize: remote.size,
                    localModifiedAt: local.modifiedAt,
                    remoteModifiedAt: remote.modifiedAt,
                    reason: "双向同步：本地较新"
                ))

            case (.bidirectional, .remoteNewer):
                plan.append(SyncPlanItem(
                    relativePath: relPath,
                    isDirectory: false,
                    action: .downloadUpdate,
                    localURL: localURL,
                    remotePath: remotePath,
                    localSize: local.size,
                    remoteSize: remote.size,
                    localModifiedAt: local.modifiedAt,
                    remoteModifiedAt: remote.modifiedAt,
                    reason: "双向同步：远程较新"
                ))

            default:
                continue
            }
        }

        return plan

        func scanLocal(
            dir: URL,
            prefix: String,
            recursive: Bool,
            ignorePatterns: [String],
            activeAncestors: inout Set<String>,
            into map: inout [String: ScannedFile]
        ) throws {
            let canonical = canonicalLocalPath(dir.path)
            guard !activeAncestors.contains(canonical) else { return }
            activeAncestors.insert(canonical)
            defer { activeAncestors.remove(canonical) }

            let entries = try LocalFileSystemService.listDirectory(at: dir)
            for entry in entries {
                let rel = prefix.isEmpty ? entry.name : "\(prefix)/\(entry.name)"
                if matchesIgnorePatterns(name: entry.name, relativePath: rel, patterns: ignorePatterns) {
                    continue
                }
                map[rel] = ScannedFile(
                    relativePath: rel,
                    isDirectory: entry.isNavigableDirectory,
                    size: entry.size,
                    modifiedAt: entry.modifiedAt,
                    localURL: entry.url,
                    remotePath: nil
                )
                if recursive && entry.isNavigableDirectory {
                    try scanLocal(
                        dir: entry.url,
                        prefix: rel,
                        recursive: true,
                        ignorePatterns: ignorePatterns,
                        activeAncestors: &activeAncestors,
                        into: &map
                    )
                }
            }
        }

        func scanRemote(
            dir: String,
            prefix: String,
            client: any RemoteFileSystemClient,
            recursive: Bool,
            ignorePatterns: [String],
            activeAncestors: inout Set<String>,
            into map: inout [String: ScannedFile]
        ) async throws {
            let canonical = (try? await client.realpath(dir)) ?? dir
            guard !activeAncestors.contains(canonical) else { return }
            activeAncestors.insert(canonical)
            defer { activeAncestors.remove(canonical) }

            let entries = try await client.listDirectory(at: dir, resolveSymlinks: true)
            for entry in entries {
                let rel = prefix.isEmpty ? entry.name : "\(prefix)/\(entry.name)"
                if matchesIgnorePatterns(name: entry.name, relativePath: rel, patterns: ignorePatterns) {
                    continue
                }
                map[rel] = ScannedFile(
                    relativePath: rel,
                    isDirectory: entry.isNavigableDirectory,
                    size: entry.size,
                    modifiedAt: entry.modifiedAt,
                    localURL: nil,
                    remotePath: entry.path
                )
                if recursive && entry.isNavigableDirectory {
                    try await scanRemote(
                        dir: entry.path,
                        prefix: rel,
                        client: client,
                        recursive: true,
                        ignorePatterns: ignorePatterns,
                        activeAncestors: &activeAncestors,
                        into: &map
                    )
                }
            }
        }
    }

    static func comparePair(
        localIsDir: Bool,
        localSize: UInt64,
        localMtime: Date?,
        remoteIsDir: Bool,
        remoteSize: UInt64,
        remoteMtime: Date?,
        criteria: SyncComparisonCriteria,
        timeTolerance: TimeInterval
    ) -> FileDiffStatus {
        if localIsDir && remoteIsDir {
            return .same
        }
        if localIsDir != remoteIsDir {
            return .sizeDiffers
        }

        if criteria == .sizeOnly {
            return localSize == remoteSize ? .same : .sizeDiffers
        }

        if let lm = localMtime, let rm = remoteMtime {
            let delta = lm.timeIntervalSince(rm)
            if delta > timeTolerance {
                return .localNewer
            }
            if delta < -timeTolerance {
                return .remoteNewer
            }
        }

        if localSize != remoteSize {
            return .sizeDiffers
        }
        return .same
    }

    private static func canonicalLocalPath(_ path: String) -> String {
        if let resolved = Darwin.realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
