import Foundation
import Testing
@testable import Ghostty

@Suite
@MainActor
struct DirectoryBookmarksTests {
    @Test func bookmarksAndPreferredEditorPersistAcrossReload() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-bm-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent("state.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = FileTransferPreferencesStore(fileURL: url)
        let hostKey = "prod-host"
        let bm1 = DirectoryBookmark(name: "App Logs", localPath: "/tmp/logs", remotePath: "/var/log/app")
        let bm2 = DirectoryBookmark(name: "Remote Only", localPath: nil, remotePath: "/etc/nginx")

        store.addBookmark(bm1, for: hostKey)
        store.addBookmark(bm2, for: hostKey)
        store.setPreferredEditorPath("/Applications/Visual Studio Code.app")

        let reloaded = FileTransferPreferencesStore(fileURL: url)
        #expect(reloaded.bookmarks(for: hostKey) == [bm1, bm2])
        #expect(reloaded.data.preferredEditorPath == "/Applications/Visual Studio Code.app")

        reloaded.removeBookmark(id: bm1.id, for: hostKey)
        let reloaded2 = FileTransferPreferencesStore(fileURL: url)
        #expect(reloaded2.bookmarks(for: hostKey) == [bm2])

        reloaded2.setPreferredEditorPath(nil)
        #expect(FileTransferPreferencesStore(fileURL: url).data.preferredEditorPath == nil)
    }
}

@Suite
struct DirectorySyncEngineTests {
    private let sftpServerPath = "/usr/libexec/sftp-server"

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    private func setMtime(_ date: Date, at url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    @Test func ignorePatternsAndFlatComparison() throws {
        let patterns = [".git", ".DS_Store", "node_modules", "*.log"]
        #expect(DirectorySyncEngine.matchesIgnorePatterns(name: ".git", relativePath: ".git", patterns: patterns))
        #expect(DirectorySyncEngine.matchesIgnorePatterns(name: "config", relativePath: ".git/config", patterns: patterns))
        #expect(DirectorySyncEngine.matchesIgnorePatterns(name: "app.log", relativePath: "logs/app.log", patterns: patterns))
        #expect(!DirectorySyncEngine.matchesIgnorePatterns(name: "main.swift", relativePath: "Sources/main.swift", patterns: patterns))

        let localDir = try makeTempDir()
        let remoteDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: localDir)
            try? FileManager.default.removeItem(at: remoteDir)
        }

        let base = Date(timeIntervalSince1970: 1_700_000_000)

        let sameLocal = localDir.appendingPathComponent("same.txt")
        try Data("same".utf8).write(to: sameLocal)
        try setMtime(base, at: sameLocal)

        let onlyLocal = localDir.appendingPathComponent("only-local.txt")
        try Data("l".utf8).write(to: onlyLocal)

        let newerLocal = localDir.appendingPathComponent("newer-local.txt")
        try Data("new".utf8).write(to: newerLocal)
        try setMtime(base.addingTimeInterval(30), at: newerLocal)

        let newerRemote = localDir.appendingPathComponent("newer-remote.txt")
        try Data("old".utf8).write(to: newerRemote)
        try setMtime(base, at: newerRemote)

        let sizeDiff = localDir.appendingPathComponent("size-diff.txt")
        try Data("short".utf8).write(to: sizeDiff)
        try setMtime(base, at: sizeDiff)

        let localEntries = try LocalFileSystemService.listDirectory(at: localDir)
        let remoteEntries: [RemoteFileEntry] = [
            RemoteFileEntry(
                name: "same.txt", path: "/r/same.txt", size: 4,
                permissions: RemoteFilePermissions(rawValue: 0o100644),
                uid: 0, gid: 0, ownerName: nil, groupName: nil,
                modifiedAt: base.addingTimeInterval(1), accessedAt: nil,
                symlinkTarget: nil, symlinkTargetIsDirectory: false
            ),
            RemoteFileEntry(
                name: "only-remote.txt", path: "/r/only-remote.txt", size: 2,
                permissions: RemoteFilePermissions(rawValue: 0o100644),
                uid: 0, gid: 0, ownerName: nil, groupName: nil,
                modifiedAt: base, accessedAt: nil,
                symlinkTarget: nil, symlinkTargetIsDirectory: false
            ),
            RemoteFileEntry(
                name: "newer-local.txt", path: "/r/newer-local.txt", size: 3,
                permissions: RemoteFilePermissions(rawValue: 0o100644),
                uid: 0, gid: 0, ownerName: nil, groupName: nil,
                modifiedAt: base, accessedAt: nil,
                symlinkTarget: nil, symlinkTargetIsDirectory: false
            ),
            RemoteFileEntry(
                name: "newer-remote.txt", path: "/r/newer-remote.txt", size: 3,
                permissions: RemoteFilePermissions(rawValue: 0o100644),
                uid: 0, gid: 0, ownerName: nil, groupName: nil,
                modifiedAt: base.addingTimeInterval(60), accessedAt: nil,
                symlinkTarget: nil, symlinkTargetIsDirectory: false
            ),
            RemoteFileEntry(
                name: "size-diff.txt", path: "/r/size-diff.txt", size: 123,
                permissions: RemoteFilePermissions(rawValue: 0o100644),
                uid: 0, gid: 0, ownerName: nil, groupName: nil,
                modifiedAt: base, accessedAt: nil,
                symlinkTarget: nil, symlinkTargetIsDirectory: false
            ),
        ]

        let diff = DirectorySyncEngine.compareFlatDirectory(localEntries: localEntries, remoteEntries: remoteEntries)
        func localStatus(_ name: String) -> FileDiffStatus? {
            guard let entry = localEntries.first(where: { $0.name == name }) else { return nil }
            return diff.localStatusByID[entry.id]
        }
        #expect(localEntries.count == 5)
        #expect(localStatus("same.txt") == .same)
        #expect(localStatus("only-local.txt") == .onlyLocal)
        #expect(localStatus("newer-local.txt") == .localNewer)
        #expect(localStatus("newer-remote.txt") == .remoteNewer)
        #expect(localStatus("size-diff.txt") == .sizeDiffers)
        #expect(diff.remoteStatusByID["/r/only-remote.txt"] == .onlyRemote)
    }

    @Test func buildSyncPlanUploadDownloadAndBidirectionalLiveServer() async throws {
        let localRoot = try makeTempDir()
        let remoteRoot = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: localRoot)
            try? FileManager.default.removeItem(at: remoteRoot)
        }

        let base = Date(timeIntervalSince1970: 1_700_000_000)

        // Ignored files should never appear in any plan.
        try Data("ignored".utf8).write(to: localRoot.appendingPathComponent("debug.log"))

        // Only local
        try FileManager.default.createDirectory(at: localRoot.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("local-new".utf8).write(to: localRoot.appendingPathComponent("sub/new-local.txt"))

        // Only remote
        try Data("remote-only".utf8).write(to: remoteRoot.appendingPathComponent("extra-remote.txt"))

        // Local newer
        let lNewer = localRoot.appendingPathComponent("doc.txt")
        let rOlder = remoteRoot.appendingPathComponent("doc.txt")
        try Data("v2-local".utf8).write(to: lNewer)
        try Data("v1-remote".utf8).write(to: rOlder)
        try setMtime(base.addingTimeInterval(120), at: lNewer)
        try setMtime(base, at: rOlder)

        // Remote newer
        let lOlder = localRoot.appendingPathComponent("notes.txt")
        let rNewer = remoteRoot.appendingPathComponent("notes.txt")
        try Data("v1-local".utf8).write(to: lOlder)
        try Data("v2-remote".utf8).write(to: rNewer)
        try setMtime(base, at: lOlder)
        try setMtime(base.addingTimeInterval(120), at: rNewer)

        let transport = ProcessSFTPTransport(executablePath: sftpServerPath, arguments: ["-d", remoteRoot.path])
        let client = SFTPClient(stream: transport)
        try await client.connect()
        defer { Task { await client.disconnect() } }

        // Upload plan with deleteExtraneous = true
        let uploadPlan = try await DirectorySyncEngine.buildSyncPlan(
            localRoot: localRoot,
            remoteRoot: remoteRoot.path,
            client: client,
            options: SyncOptions(direction: .upload, recursive: true, deleteExtraneous: true, ignorePatterns: ["*.log"])
        )
        #expect(uploadPlan.first { $0.relativePath == "debug.log" } == nil)
        #expect(uploadPlan.first { $0.relativePath == "sub/new-local.txt" }?.action == .uploadNew)
        #expect(uploadPlan.first { $0.relativePath == "doc.txt" }?.action == .uploadUpdate)
        #expect(uploadPlan.first { $0.relativePath == "extra-remote.txt" }?.action == .deleteRemote)

        // Non-recursive upload skips sub/new-local.txt
        let flatPlan = try await DirectorySyncEngine.buildSyncPlan(
            localRoot: localRoot,
            remoteRoot: remoteRoot.path,
            client: client,
            options: SyncOptions(direction: .upload, recursive: false, deleteExtraneous: false, ignorePatterns: ["*.log"])
        )
        #expect(flatPlan.first { $0.relativePath == "sub/new-local.txt" } == nil)
        #expect(flatPlan.first { $0.relativePath == "extra-remote.txt" } == nil)

        // Bidirectional plan keeps newer on both sides and NEVER deletes
        let biPlan = try await DirectorySyncEngine.buildSyncPlan(
            localRoot: localRoot,
            remoteRoot: remoteRoot.path,
            client: client,
            options: SyncOptions(direction: .bidirectional, recursive: true, deleteExtraneous: true, ignorePatterns: ["*.log"])
        )
        #expect(biPlan.allSatisfy { !$0.action.isDeletion })
        #expect(biPlan.first { $0.relativePath == "sub/new-local.txt" }?.action == .uploadNew)
        #expect(biPlan.first { $0.relativePath == "extra-remote.txt" }?.action == .downloadNew)
        #expect(biPlan.first { $0.relativePath == "doc.txt" }?.action == .uploadUpdate)
        #expect(biPlan.first { $0.relativePath == "notes.txt" }?.action == .downloadUpdate)
    }
}

@Suite
@MainActor
struct RemoteFileEditManagerTests {
    private let sftpServerPath = "/usr/libexec/sftp-server"

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-edit-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func atomicSaveAutoUploadsAndConflictDeclineProtectsRemote() async throws {
        let remoteRoot = try makeTempDir()
        let tempEditRoot = try makeTempDir()
        let prefsURL = tempEditRoot.appendingPathComponent("prefs.json")
        defer {
            try? FileManager.default.removeItem(at: remoteRoot)
            try? FileManager.default.removeItem(at: tempEditRoot)
        }

        let remoteFileURL = remoteRoot.appendingPathComponent("nginx.conf")
        try Data("server { listen 80; }".utf8).write(to: remoteFileURL)

        let transport = ProcessSFTPTransport(executablePath: sftpServerPath, arguments: ["-d", remoteRoot.path])
        let client = SFTPClient(stream: transport)
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let entries = try await client.listDirectory(at: remoteRoot.path, resolveSymlinks: false)
        let entry = try #require(entries.first { $0.name == "nginx.conf" })

        var conflictCalled = false
        let prefs = FileTransferPreferencesStore(fileURL: prefsURL)
        let manager = RemoteFileEditManager(
            tempRootURL: tempEditRoot,
            debounceInterval: 0.1,
            preferencesStore: prefs,
            conflictConfirm: { _, _, _ in
                conflictCalled = true
                return false
            }
        )

        let sessionID = UUID()
        let tracked = try await manager.openForEditing(
            entry: entry,
            sessionID: sessionID,
            client: client,
            openWithWorkspace: false
        )
        #expect(try Data(contentsOf: tracked.localFileURL) == Data("server { listen 80; }".utf8))

        // Simulate atomic save (write sibling temp file + rename over original inode, like VS Code/Vim).
        let atomicPayload = Data("server { listen 443 ssl; }".utf8)
        let stagingURL = tracked.localTempDir.appendingPathComponent(".nginx.conf.tmp")
        try atomicPayload.write(to: stagingURL)
        _ = try FileManager.default.replaceItemAt(tracked.localFileURL, withItemAt: stagingURL)

        // Wait for debounce + auto-upload.
        var uploaded = false
        for _ in 0..<50 {
            if (try? Data(contentsOf: remoteFileURL)) == atomicPayload {
                uploaded = true
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(uploaded)

        // Simulate concurrent external edit on server (bump mtime +60s and content).
        let externalPayload = Data("server { listen 8080; }".utf8)
        try externalPayload.write(to: remoteFileURL)
        let futureDate = Date().addingTimeInterval(60)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: remoteFileURL.path)

        // Local user saves again; conflict handler returns false so remote MUST remain untouched.
        try Data("local-overwrite-attempt".utf8).write(to: tracked.localFileURL)
        await manager.forceUploadNow(id: tracked.id)

        #expect(conflictCalled == true)
        #expect(try Data(contentsOf: remoteFileURL) == externalPayload)

        // Cleanup removes temp directory & stops tracking.
        manager.cleanupSession(sessionID: sessionID)
        #expect(manager.trackedEdits(for: sessionID).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tracked.localTempDir.path))
    }

    @Test func sanitizedLocalFileNamePreventsPathTraversal() {
        #expect(RemoteFileEditManager.sanitizedLocalFileName("../evil/path.txt") == "path.txt")
        #expect(RemoteFileEditManager.sanitizedLocalFileName("..\\windows\\secret.ini") == "secret.ini")
        #expect(RemoteFileEditManager.sanitizedLocalFileName("..") == "remote-file")
        #expect(RemoteFileEditManager.sanitizedLocalFileName(".") == "remote-file")
        #expect(RemoteFileEditManager.sanitizedLocalFileName("") == "remote-file")
        #expect(RemoteFileEditManager.sanitizedLocalFileName("a\0b.conf") == "ab.conf")
        #expect(RemoteFileEditManager.sanitizedLocalFileName("nginx.conf") == "nginx.conf")
    }

    @Test func inPlaceOverwriteTriggersAutoUpload() async throws {
        let remoteRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-edit-inplace-remote-\(UUID().uuidString)", isDirectory: true)
        let tempEditRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-edit-inplace-local-\(UUID().uuidString)", isDirectory: true)
        let prefsURL = tempEditRoot.appendingPathComponent("prefs.json")
        try FileManager.default.createDirectory(at: remoteRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempEditRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: remoteRoot)
            try? FileManager.default.removeItem(at: tempEditRoot)
        }

        let remoteFileURL = remoteRoot.appendingPathComponent("app.conf")
        try Data("mode=dev\n".utf8).write(to: remoteFileURL)

        let transport = ProcessSFTPTransport(executablePath: sftpServerPath, arguments: ["-d", remoteRoot.path])
        let client = SFTPClient(stream: transport)
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let entries = try await client.listDirectory(at: remoteRoot.path, resolveSymlinks: false)
        let entry = try #require(entries.first { $0.name == "app.conf" })

        let prefs = FileTransferPreferencesStore(fileURL: prefsURL)
        let manager = RemoteFileEditManager(
            tempRootURL: tempEditRoot,
            debounceInterval: 0.1,
            preferencesStore: prefs,
            conflictConfirm: { _, _, _ in true }
        )

        let sessionID = UUID()
        let tracked = try await manager.openForEditing(
            entry: entry,
            sessionID: sessionID,
            client: client,
            openWithWorkspace: false
        )
        defer { manager.cleanupSession(sessionID: sessionID) }

        // In-place overwrite (truncate + write on existing inode, no directory rename).
        let updatedPayload = Data("mode=prod\nworkers=4\n".utf8)
        let handle = try FileHandle(forWritingTo: tracked.localFileURL)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: updatedPayload)
        try handle.synchronize()
        try handle.close()

        var uploaded = false
        for _ in 0..<50 {
            if (try? Data(contentsOf: remoteFileURL)) == updatedPayload {
                uploaded = true
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(uploaded)
    }
}
