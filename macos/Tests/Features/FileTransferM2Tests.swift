import Foundation
import Testing
@testable import Ghostty

@Suite
@MainActor
struct FileTransferPreferencesStoreTests {
    private func makeTempStoreURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-ft-prefs-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("file_transfer_state.json", isDirectory: false)
    }

    @Test func saveReloadRoundtripAndHostKey() {
        let url = makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = FileTransferPreferencesStore(fileURL: url)
        let hostID = UUID()
        let savedEndpoint = SFTPEndpoint(
            hostID: hostID,
            displayName: "prod",
            host: HostConfig(hostname: "10.0.0.1", port: 22, username: "root")
        )
        let quickEndpoint = SFTPEndpoint(
            hostID: nil,
            displayName: "quick",
            host: HostConfig(hostname: "192.168.1.9", port: 2222, username: "ops")
        )

        #expect(store.hostKey(for: savedEndpoint) == hostID.uuidString)
        #expect(store.hostKey(for: quickEndpoint) == "ops@192.168.1.9:2222")

        store.updateLastLocalPath("/Users/test/Downloads", for: hostID.uuidString)
        store.updateLastRemotePath("/var/www/app", for: hostID.uuidString)
        store.setConflictPolicy(.rename)
        store.setMaxConcurrentTransfers(5)

        let reloaded = FileTransferPreferencesStore(fileURL: url)
        let state = reloaded.state(for: hostID.uuidString)
        #expect(state.lastLocalPath == "/Users/test/Downloads")
        #expect(state.lastRemotePath == "/var/www/app")
        #expect(reloaded.data.defaultConflictPolicy == .rename)
        #expect(reloaded.data.maxConcurrentTransfers == 5)
    }

    @Test func debouncedSaveAndFlushSynchronously() {
        let url = makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = FileTransferPreferencesStore(fileURL: url, saveDebounceInterval: 2.0)
        store.updateLastLocalPath("/tmp/a", for: "host-1")
        store.updateLastRemotePath("/var/b", for: "host-1")
        #expect(!FileManager.default.fileExists(atPath: url.path))

        store.flushPendingSaveSynchronously()
        let reloaded = FileTransferPreferencesStore(fileURL: url)
        #expect(reloaded.state(for: "host-1").lastLocalPath == "/tmp/a")
        #expect(reloaded.state(for: "host-1").lastRemotePath == "/var/b")
    }
}

@Suite
struct LocalFileSystemServiceTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-localfs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func listDirectoryAndUniqueNameResolution() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let subDir = dir.appendingPathComponent("sub")
        try LocalFileSystemService.createDirectory(at: subDir)

        let fileA = dir.appendingPathComponent("report.txt")
        try LocalFileSystemService.createEmptyFile(at: fileA)
        try LocalFileSystemService.setPermissions(at: fileA, mode: 0o640)

        let link = dir.appendingPathComponent("sub-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: subDir.path)

        let entries = try LocalFileSystemService.listDirectory(at: dir)
        #expect(entries.count == 3)

        let fileEntry = entries.first { $0.name == "report.txt" }
        #expect(fileEntry?.permissions.modeBits == 0o640)
        #expect(fileEntry?.isDirectory == false)

        let linkEntry = entries.first { $0.name == "sub-link" }
        #expect(linkEntry?.isSymlink == true)
        #expect(linkEntry?.symlinkTargetIsDirectory == true)
        #expect(linkEntry?.isNavigableDirectory == true)

        let uniqueLocal = LocalFileSystemService.resolveUniqueURL(for: fileA)
        #expect(uniqueLocal.lastPathComponent == "report (1).txt")

        let uniqueRemote = LocalFileSystemService.resolveUniqueRemotePath(
            "/data/report.txt",
            existingNames: ["report.txt", "report (1).txt"]
        )
        #expect(uniqueRemote == "/data/report (2).txt")
    }

    @Test func enumerateForUploadSkipsSymlinkLoops() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let folder = root.appendingPathComponent("project")
        let nested = folder.appendingPathComponent("nested")
        try LocalFileSystemService.createDirectory(at: nested)
        try Data("hello".utf8).write(to: nested.appendingPathComponent("a.txt"))

        // Create a real directory symlink cycle: project/nested/loop -> project
        let loopLink = nested.appendingPathComponent("loop")
        try FileManager.default.createSymbolicLink(atPath: loopLink.path, withDestinationPath: folder.path)

        let items = try LocalFileSystemService.enumerateForUpload(localURLs: [folder])
        let files = items.filter { !$0.isDirectory }
        #expect(files.count == 1)
        #expect(files[0].relativePath == "project/nested/a.txt")
    }
}

@Suite
@MainActor
struct TransferQueueManagerTests {
    private let sftpServerPath = "/usr/libexec/sftp-server"

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeQueue(
        rootDir: URL,
        prefsURL: URL,
        resolver: TransferConflictResolver? = nil
    ) -> (TransferQueueManager, FileTransferPreferencesStore) {
        let prefs = FileTransferPreferencesStore(fileURL: prefsURL)
        let factory: TransferClientFactory = { [sftpServerPath] _ in
            let transport = ProcessSFTPTransport(
                executablePath: sftpServerPath,
                arguments: ["-d", rootDir.path]
            )
            let client = SFTPClient(stream: transport)
            try await client.connect()
            return client
        }
        let queue = TransferQueueManager(
            preferencesStore: prefs,
            clientFactory: factory,
            conflictResolver: resolver
        )
        return (queue, prefs)
    }

    private func waitForQueueIdle(_ queue: TransferQueueManager) async {
        for _ in 0..<200 {
            if queue.activeCount == 0 && !queue.items.isEmpty {
                return
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    @Test func recursiveUploadAndDownloadRoundtrip() async throws {
        let remoteRoot = try makeTempDir()
        let localSrcRoot = try makeTempDir()
        let localDstRoot = try makeTempDir()
        let prefsURL = localSrcRoot.appendingPathComponent("prefs.json")
        defer {
            try? FileManager.default.removeItem(at: remoteRoot)
            try? FileManager.default.removeItem(at: localSrcRoot)
            try? FileManager.default.removeItem(at: localDstRoot)
        }

        let folder = localSrcRoot.appendingPathComponent("bundle")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let content1 = Data("file-one-contents".utf8)
        let content2 = Data("file-two-contents".utf8)
        try content1.write(to: folder.appendingPathComponent("one.txt"))
        try content2.write(to: folder.appendingPathComponent("sub/two.txt"))

        let (queue, _) = makeQueue(rootDir: remoteRoot, prefsURL: prefsURL)
        let browserTransport = ProcessSFTPTransport(executablePath: sftpServerPath, arguments: ["-d", remoteRoot.path])
        let browser = SFTPClient(stream: browserTransport)
        try await browser.connect()
        defer { Task { await browser.disconnect() } }

        let endpoint = SFTPEndpoint(displayName: "local-test", host: HostConfig(hostname: "localhost"))
        let context = TransferSessionContext(
            sessionID: UUID(),
            endpoint: endpoint,
            protocolKind: .sftp,
            browsingClient: browser
        )

        await queue.enqueueUpload(localURLs: [folder], remoteDir: remoteRoot.path, context: context)
        await waitForQueueIdle(queue)

        #expect(queue.items.count == 2)
        #expect(queue.items.allSatisfy { $0.status == .completed })
        #expect(try Data(contentsOf: remoteRoot.appendingPathComponent("bundle/one.txt")) == content1)
        #expect(try Data(contentsOf: remoteRoot.appendingPathComponent("bundle/sub/two.txt")) == content2)

        let remoteEntries = try await browser.listDirectory(at: remoteRoot.path, resolveSymlinks: true)
        let bundleEntry = try #require(remoteEntries.first { $0.name == "bundle" })

        queue.clearFinished()
        await queue.enqueueDownload(remoteEntries: [bundleEntry], localDir: localDstRoot, context: context)
        await waitForQueueIdle(queue)

        #expect(queue.items.count == 2)
        #expect(queue.items.allSatisfy { $0.status == .completed })
        #expect(try Data(contentsOf: localDstRoot.appendingPathComponent("bundle/one.txt")) == content1)
        #expect(try Data(contentsOf: localDstRoot.appendingPathComponent("bundle/sub/two.txt")) == content2)
    }

    @Test func conflictPoliciesSkipRenameOverwriteAndApplyToBatch() async throws {
        let remoteRoot = try makeTempDir()
        let localDir = try makeTempDir()
        let prefsURL = localDir.appendingPathComponent("prefs.json")
        defer {
            try? FileManager.default.removeItem(at: remoteRoot)
            try? FileManager.default.removeItem(at: localDir)
        }

        let fileA = localDir.appendingPathComponent("a.txt")
        let fileB = localDir.appendingPathComponent("b.txt")
        try Data("NEW-A".utf8).write(to: fileA)
        try Data("NEW-B".utf8).write(to: fileB)
        try Data("OLD-A".utf8).write(to: remoteRoot.appendingPathComponent("a.txt"))
        try Data("OLD-B".utf8).write(to: remoteRoot.appendingPathComponent("b.txt"))

        var promptCount = 0
        let (queue, _) = makeQueue(rootDir: remoteRoot, prefsURL: prefsURL) { _ in
            promptCount += 1
            return (.rename, true)
        }
        queue.maxConcurrentTransfers = 1
        queue.defaultConflictPolicy = .ask

        let endpoint = SFTPEndpoint(displayName: "local-test", host: HostConfig(hostname: "localhost"))
        let context = TransferSessionContext(sessionID: UUID(), endpoint: endpoint, protocolKind: .sftp)

        await queue.enqueueUpload(localURLs: [fileA, fileB], remoteDir: remoteRoot.path, context: context)
        await waitForQueueIdle(queue)

        // Because applyToBatch == true, prompt should be shown ONLY once for the 2-file batch.
        #expect(promptCount == 1)
        #expect(try Data(contentsOf: remoteRoot.appendingPathComponent("a.txt")) == Data("OLD-A".utf8))
        #expect(try Data(contentsOf: remoteRoot.appendingPathComponent("a (1).txt")) == Data("NEW-A".utf8))
        #expect(try Data(contentsOf: remoteRoot.appendingPathComponent("b.txt")) == Data("OLD-B".utf8))
        #expect(try Data(contentsOf: remoteRoot.appendingPathComponent("b (1).txt")) == Data("NEW-B".utf8))

        // Verify .skip leaves original intact
        queue.clearFinished()
        queue.defaultConflictPolicy = .skip
        await queue.enqueueUpload(localURLs: [fileA], remoteDir: remoteRoot.path, context: context)
        await waitForQueueIdle(queue)
        #expect(queue.items.first?.status == .skipped)
        #expect(try Data(contentsOf: remoteRoot.appendingPathComponent("a.txt")) == Data("OLD-A".utf8))

        // Verify .overwrite replaces original
        queue.clearFinished()
        queue.defaultConflictPolicy = .overwrite
        await queue.enqueueUpload(localURLs: [fileA], remoteDir: remoteRoot.path, context: context)
        await waitForQueueIdle(queue)
        #expect(queue.items.first?.status == .completed)
        #expect(try Data(contentsOf: remoteRoot.appendingPathComponent("a.txt")) == Data("NEW-A".utf8))
    }

    @Test func resumeConflictCompletesPartialUpload() async throws {
        let remoteRoot = try makeTempDir()
        let localDir = try makeTempDir()
        let prefsURL = localDir.appendingPathComponent("prefs.json")
        defer {
            try? FileManager.default.removeItem(at: remoteRoot)
            try? FileManager.default.removeItem(at: localDir)
        }

        let fullPayload = Data((0..<200_000).map { UInt8(($0 * 13 + 7) & 0xFF) })
        let localFile = localDir.appendingPathComponent("partial.bin")
        try fullPayload.write(to: localFile)
        try fullPayload.prefix(80_000).write(to: remoteRoot.appendingPathComponent("partial.bin"))

        let (queue, _) = makeQueue(rootDir: remoteRoot, prefsURL: prefsURL) { prompt in
            #expect(prompt.canResume == true)
            #expect(prompt.destinationSize == 80_000)
            return (.resume, false)
        }
        queue.defaultConflictPolicy = .ask

        let endpoint = SFTPEndpoint(displayName: "local-test", host: HostConfig(hostname: "localhost"))
        let context = TransferSessionContext(sessionID: UUID(), endpoint: endpoint, protocolKind: .sftp)

        await queue.enqueueUpload(localURLs: [localFile], remoteDir: remoteRoot.path, context: context)
        await waitForQueueIdle(queue)

        #expect(queue.items.first?.status == .completed)
        #expect(try Data(contentsOf: remoteRoot.appendingPathComponent("partial.bin")) == fullPayload)
    }

    @Test func sftpWorkerPoolReusesSingleClientAcrossSequentialFiles() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() {
                lock.lock()
                value += 1
                lock.unlock()
            }
            func get() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        let remoteRoot = try makeTempDir()
        let localDir = try makeTempDir()
        let prefsURL = localDir.appendingPathComponent("prefs.json")
        defer {
            try? FileManager.default.removeItem(at: remoteRoot)
            try? FileManager.default.removeItem(at: localDir)
        }

        var localFiles: [URL] = []
        for i in 0..<5 {
            let fileURL = localDir.appendingPathComponent("f\(i).txt")
            try Data("payload-\(i)".utf8).write(to: fileURL)
            localFiles.append(fileURL)
        }

        let createdCount = Counter()
        let prefs = FileTransferPreferencesStore(fileURL: prefsURL)
        let factory: TransferClientFactory = { [sftpServerPath] _ in
            createdCount.increment()
            let transport = ProcessSFTPTransport(
                executablePath: sftpServerPath,
                arguments: ["-d", remoteRoot.path]
            )
            let client = SFTPClient(stream: transport)
            try await client.connect()
            return client
        }
        let queue = TransferQueueManager(
            preferencesStore: prefs,
            clientFactory: factory,
            workerIdleTimeout: 10.0,
            progressFlushInterval: 0.05,
            completionDebounceInterval: 0.05
        )
        queue.maxConcurrentTransfers = 1
        queue.defaultConflictPolicy = .overwrite

        let endpoint = SFTPEndpoint(displayName: "pool-test", host: HostConfig(hostname: "localhost"))
        let context = TransferSessionContext(sessionID: UUID(), endpoint: endpoint, protocolKind: .sftp)

        await queue.enqueueUpload(localURLs: localFiles, remoteDir: remoteRoot.path, context: context)
        await waitForQueueIdle(queue)

        #expect(queue.items.count == 5)
        #expect(queue.items.allSatisfy { $0.status == .completed })
        #expect(createdCount.get() == 1)

        queue.shutdownAllWorkers()
    }

    @Test func viewModelCachesRowItemsAndSuspendForIdlePreservesPaths() async throws {
        let localDir = try makeTempDir()
        let prefsDir = try makeTempDir()
        let prefsURL = prefsDir.appendingPathComponent("prefs.json")
        defer {
            try? FileManager.default.removeItem(at: localDir)
            try? FileManager.default.removeItem(at: prefsDir)
        }

        try Data("a".utf8).write(to: localDir.appendingPathComponent("beta.txt"))
        try Data("b".utf8).write(to: localDir.appendingPathComponent("alpha.txt"))
        try Data("h".utf8).write(to: localDir.appendingPathComponent(".secret"))

        let prefs = FileTransferPreferencesStore(fileURL: prefsURL)
        let endpoint = SFTPEndpoint(displayName: "vm-test", host: HostConfig(hostname: "localhost"))
        let vm = FileTransferSessionViewModel(endpoint: endpoint, preferencesStore: prefs)
        vm.navigateLocal(to: localDir.path)
        vm.showLocalHiddenFiles = false
        #expect(vm.localRowItems.map(\.name) == ["alpha.txt", "beta.txt"])

        vm.showLocalHiddenFiles = true
        #expect(vm.localRowItems.map(\.name) == [".secret", "alpha.txt", "beta.txt"])

        vm.localSearchQuery = "bet"
        #expect(vm.localRowItems.map(\.name) == ["beta.txt"])

        vm.localSearchQuery = ""
        vm.localSortKey = .name
        vm.localSortAscending = false
        #expect(vm.localRowItems.map(\.name) == ["beta.txt", "alpha.txt", ".secret"])

        // Verify suspendForIdle preserves localPath and remotePath.
        vm.remotePath = "/var/log/app"
        await vm.suspendForIdle()
        #expect(vm.localPath == localDir.path)
        #expect(vm.remotePath == "/var/log/app")
    }
}
