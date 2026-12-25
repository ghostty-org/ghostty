import Foundation
import Testing
@testable import Ghostty

@Suite
struct SecureCRTPasswordDecryptorTests {
    @Test func v2_02RoundtripAndPassphraseValidation() throws {
        let encryptedNoPass = try SecureCRTPasswordDecryptor.encryptV2_02("P@ssw0rd!2026#中文")
        #expect(encryptedNoPass.hasPrefix("02:"))
        #expect(try SecureCRTPasswordDecryptor.decrypt(encryptedNoPass) == "P@ssw0rd!2026#中文")

        #expect(throws: SecureCRTDecryptError.self) {
            _ = try SecureCRTPasswordDecryptor.decrypt(encryptedNoPass, passphrase: "wrong")
        }

        let encryptedWithPass = try SecureCRTPasswordDecryptor.encryptV2_02("secret-prod-pass", passphrase: "master-passphrase")
        #expect(try SecureCRTPasswordDecryptor.decrypt(encryptedWithPass, passphrase: "master-passphrase") == "secret-prod-pass")
        #expect(throws: SecureCRTDecryptError.self) {
            _ = try SecureCRTPasswordDecryptor.decrypt(encryptedWithPass, passphrase: "")
        }
    }

    @Test func v2_03RoundtripWithBcryptPBKDF() throws {
        let salt = Data(0..<16)
        let encryptedEmpty = try SecureCRTPasswordDecryptor.encryptV2_03("empty-master-secret", passphrase: "", salt: salt)
        #expect(encryptedEmpty.hasPrefix("03:"))
        #expect(try SecureCRTPasswordDecryptor.decrypt(encryptedEmpty, passphrase: "") == "empty-master-secret")

        let encryptedPass = try SecureCRTPasswordDecryptor.encryptV2_03("bcrypt-protected-密码", passphrase: "my-config-pass", salt: salt)
        #expect(try SecureCRTPasswordDecryptor.decrypt(encryptedPass, passphrase: "my-config-pass") == "bcrypt-protected-密码")
        #expect(throws: SecureCRTDecryptError.self) {
            _ = try SecureCRTPasswordDecryptor.decrypt(encryptedPass, passphrase: "incorrect")
        }
    }

    @Test func v1BlowfishRoundtripASCIIAndUnicode() throws {
        for sample in ["legacyPass123", "ops@2026!", "密码测试"] {
            let encrypted = try SecureCRTPasswordDecryptor.encryptV1(sample)
            #expect(encrypted.hasPrefix("u"))
            #expect(try SecureCRTPasswordDecryptor.decrypt(encrypted) == sample)
        }
    }

    @Test func bcryptPBKDFDeterministicAndLength() {
        let salt = Data("0123456789abcdef".utf8)
        let out1 = BcryptPBKDF.derive(password: Data("password".utf8), salt: salt, outputLength: 48, rounds: 4)
        let out2 = BcryptPBKDF.derive(password: Data("password".utf8), salt: salt, outputLength: 48, rounds: 4)
        let out3 = BcryptPBKDF.derive(password: Data("other".utf8), salt: salt, outputLength: 48, rounds: 4)
        #expect(out1.count == 48)
        #expect(out1 == out2)
        #expect(out1 != out3)
    }
}

@Suite
@MainActor
struct SecureCRTImporterTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-crt-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func iniDirectoryImportWithFoldersFirewallsTunnelsAndPasswords() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionsDir = root.appendingPathComponent("Sessions", isDirectory: true)
        let nestedDir = sessionsDir.appendingPathComponent("out/whu", isDirectory: true)
        let fwDir = root.appendingPathComponent("Firewalls", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fwDir, withIntermediateDirectories: true)

        let encryptedPass = try SecureCRTPasswordDecryptor.encryptV2_02("ssh-secret-123")

        // Default.ini fallback
        try """
        D:"Use Keepalive"=00000001
        D:"Keepalive Interval"=0000002d
        """.write(to: sessionsDir.appendingPathComponent("Default.ini"), atomically: true, encoding: .utf8)

        // __FolderData__.ini should be skipped
        try "S:\"Notes\"=folder".write(to: nestedDir.appendingPathComponent("__FolderData__.ini"), atomically: true, encoding: .utf8)

        // Firewall preset
        try """
        S:"Type"=SOCKS Version 5
        S:"Hostname"=127.0.0.1
        D:"Port"=00000438
        """.write(to: fwDir.appendingPathComponent("local-socks.ini"), atomically: true, encoding: .utf8)

        // Nested session with URL-encoded space in filename
        try """
        S:"Protocol Name"=SSH2
        S:"Hostname"=180.184.55.18
        D:"[SSH2] Port"=000008ae
        S:"Username"=root
        S:"Password V2"=\(encryptedPass)
        S:"Firewall Name"=local-socks
        S:"Description"=华商外部节点
        Z:"Port Forward Table V2"=00000001
         MySQL,127.0.0.1,13306,0,10.10.2.8,3306
        """.write(to: nestedDir.appendingPathComponent("180.184.55.18%20hs.ini"), atomically: true, encoding: .utf8)

        let bundle = try SecureCRTImporter.loadBundle(from: root)
        let preview = SecureCRTImporter.preview(bundle: bundle)
        #expect(preview.folderCount == 2)
        #expect(preview.hostCount == 1)
        #expect(preview.decryptablePasswordCount == 1)
        #expect(preview.firewallCount == 1)
        #expect(preview.portForwardCount == 1)
        #expect(!preview.needsPassphrase)

        let store = SessionStore(fileURL: root.appendingPathComponent("sessions.json"))
        let creds = InMemoryCredentialStore()
        let result = SecureCRTImporter.apply(
            bundle: bundle,
            options: SecureCRTImportOptions(importPasswords: true, importFirewalls: true, conflictStrategy: .skip),
            store: store,
            credentials: creds
        )
        #expect(result.importedHosts == 1)
        #expect(result.importedFolders == 2)
        #expect(result.importedPasswords == 1)
        #expect(result.importedProxies == 1)

        let importedHost = store.library.allHosts().first!
        #expect(importedHost.name == "180.184.55.18 hs")
        #expect(store.library.folderPath(of: importedHost.id) == "Sessions / out / whu")
        let cfg = importedHost.hostConfig!
        #expect(cfg.hostname == "180.184.55.18")
        #expect(cfg.port == 2222)
        #expect(cfg.username == "root")
        #expect(cfg.keepAliveSeconds == 45)
        #expect(cfg.notes == "华商外部节点")
        #expect(cfg.portForwards.count == 1)
        #expect(cfg.portForwards.first?.bindPort == 13306)
        #expect(cfg.portForwards.first?.destPort == 3306)
        #expect(cfg.proxyID != nil)
        #expect(store.library.proxy(id: cfg.proxyID)?.kind == .socks5)
        #expect(store.library.proxy(id: cfg.proxyID)?.port == 1080)
        #expect(creds.loadPassword(for: cfg.auth.keychainAccountID!) == "ssh-secret-123")
    }

    @Test func xmlExportImportAndConflictStrategies() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let encryptedPass = try SecureCRTPasswordDecryptor.encryptV2_02("xml-secret")
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <VanDyke version="3.0">
          <key name="Firewalls">
            <key name="bastion-prod">
              <string name="Type">SSH</string>
              <string name="Hostname">10.0.1.10</string>
              <dword name="Port">22</dword>
              <string name="Username">ops</string>
            </key>
          </key>
          <key name="Sessions">
            <key name="Default">
              <dword name="Use Keepalive">1</dword>
              <dword name="Keepalive Interval">60</dword>
            </key>
            <key name="UP-ALY">
              <key name="106.52.127.40-tars3">
                <string name="Protocol Name">SSH2</string>
                <string name="Hostname">106.52.127.40</string>
                <dword name="Port">22</dword>
                <string name="Username">root</string>
                <string name="Password V2">\(encryptedPass)</string>
                <string name="Firewall Name">bastion-prod</string>
                <array name="Port Forward Table V2">
                  <Item Type="string">API,127.0.0.1,18080,0,10.0.0.2,8080</Item>
                </array>
              </key>
            </key>
          </key>
        </VanDyke>
        """
        let xmlURL = root.appendingPathComponent("SecureCRTExport.xml")
        try xml.write(to: xmlURL, atomically: true, encoding: .utf8)

        let bundle = try SecureCRTImporter.loadBundle(from: xmlURL)
        let store = SessionStore(fileURL: root.appendingPathComponent("sessions.json"))
        let creds = InMemoryCredentialStore()

        let r1 = SecureCRTImporter.apply(bundle: bundle, options: SecureCRTImportOptions(conflictStrategy: .skip), store: store, credentials: creds)
        #expect(r1.importedHosts == 1)
        #expect(r1.importedPasswords == 1)
        #expect(r1.importedProxies == 1)

        // Conflict: skip
        let rSkip = SecureCRTImporter.apply(bundle: bundle, options: SecureCRTImportOptions(conflictStrategy: .skip), store: store, credentials: creds)
        #expect(rSkip.skippedHosts == 1)
        #expect(store.library.allHosts().count == 1)

        // Conflict: overwrite
        let rOverwrite = SecureCRTImporter.apply(bundle: bundle, options: SecureCRTImportOptions(conflictStrategy: .overwrite), store: store, credentials: creds)
        #expect(rOverwrite.updatedHosts == 1)
        #expect(store.library.allHosts().count == 1)

        // Conflict: keepCopy
        let rCopy = SecureCRTImporter.apply(bundle: bundle, options: SecureCRTImportOptions(conflictStrategy: .keepCopy), store: store, credentials: creds)
        #expect(rCopy.importedHosts == 1)
        #expect(store.library.allHosts().count == 2)
    }

    @Test func sshConfigImporterParsesHostsAndFallback() {
        let content = """
        Host *
            ServerAliveInterval 30
            User ops

        Host web-prod
            HostName 47.98.12.88
            Port 2222
            IdentityFile ~/.ssh/id_ed25519
            ProxyJump bastion.corp
            LocalForward 13306 10.0.0.5:3306
        """
        let bundle = SSHConfigImporter.parseContent(content)
        let preview = SecureCRTImporter.preview(bundle: bundle)
        #expect(preview.hostCount == 1)
        #expect(preview.folderCount == 1)
        #expect(preview.portForwardCount == 1)
    }
}

@Suite
struct AskpassBridgeTests {
    @Test func helperScriptMatchesJumpAndTargetPromptsAndRejectsWrongToken() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-askpass-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let helperURL = tempDir.appendingPathComponent("ghostty-askpass")
        let session = try AskpassBridge.shared.prepareSession(
            entries: [
                AskpassEntry(matchHints: ["ops@bastion.corp", "bastion.corp"], password: "JUMP_PASSWORD"),
                AskpassEntry(matchHints: ["root@180.184.55.18", "180.184.55.18"], password: "TARGET_PASSWORD"),
            ],
            timeout: 15,
            helperScriptURL: helperURL
        )
        defer { session.invalidate() }

        func invoke(prompt: String, tokenOverride: String? = nil) throws -> String {
            let proc = Process()
            proc.executableURL = helperURL
            proc.arguments = [prompt]
            var env = session.environmentVariables()
            if let tokenOverride {
                env["GHOSTTY_ASKPASS_TOKEN"] = tokenOverride
            }
            proc.environment = env
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = Pipe()
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        }

        #expect(try invoke(prompt: "ops@bastion.corp's password:") == "JUMP_PASSWORD")
        #expect(try invoke(prompt: "root@180.184.55.18's password:") == "TARGET_PASSWORD")
        #expect(try invoke(prompt: "root@180.184.55.18's password:", tokenOverride: "bad-token") == "")

        session.invalidate()
        #expect(!FileManager.default.fileExists(atPath: session.socketURL.path))
    }

    @Test func askpassSessionDeallocatesAfterInvalidate() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-askpass-dealloc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let helperURL = tempDir.appendingPathComponent("ghostty-askpass")
        weak var weakSession: AskpassSession?
        do {
            let session = try AskpassBridge.shared.prepareSession(
                entries: [AskpassEntry(matchHints: ["example.com"], password: "secret")],
                timeout: 15,
                helperScriptURL: helperURL
            )
            weakSession = session
            session.invalidate()
        }
        #expect(weakSession == nil)
    }

    @Test func sessionLogWriterCreatesFilesWithOwnerOnlyPermissions() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-log-perms-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logURL = tempDir.appendingPathComponent("session.log")
        let writer = SessionLogWriter(fileURL: logURL, config: LoggingConfig(autoStart: true, stripANSI: false))
        try writer.start()
        writer.enqueue(Data("hello\n".utf8))
        writer.closeSynchronously()

        let attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
    }
}

@Suite
struct KeychainVaultTests {
    private func makeTempVaultURL() throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-vault-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("credentials.vault"))
    }

    @Test func vaultRoundTripEncryptionAndPermissions() throws {
        let (dir, vaultURL) = try makeTempVaultURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let masterKeyStore = InMemoryMasterKeyStore()
        let store = KeychainCredentialStore(
            vaultURL: vaultURL,
            masterKeyStore: masterKeyStore,
            legacyStore: nil
        )

        var entries: [(UUID, String)] = []
        for i in 0..<10 {
            let id = UUID()
            let password = "SuperSecret-Host-\(i)-P@ssw0rd!"
            entries.append((id, password))
            try store.savePassword(password, for: id)
        }

        // Verify on-disk format is encrypted with GSV1 header and mode 0600
        let rawData = try Data(contentsOf: vaultURL)
        #expect(rawData.prefix(4) == Data("GSV1".utf8))
        for (_, password) in entries {
            #expect(rawData.range(of: Data(password.utf8)) == nil)
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: vaultURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        // Fresh instance loads all 10 passwords while fetching master key only once
        let loadCountBefore = masterKeyStore.loadCallCount
        let reloaded = KeychainCredentialStore(
            vaultURL: vaultURL,
            masterKeyStore: masterKeyStore,
            legacyStore: nil
        )
        for (id, expected) in entries {
            #expect(reloaded.hasPassword(for: id))
            #expect(reloaded.loadPassword(for: id) == expected)
        }
        #expect(masterKeyStore.loadCallCount - loadCountBefore == 1)
    }

    @Test func vaultDeletePersistsAcrossReload() throws {
        let (dir, vaultURL) = try makeTempVaultURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let masterKeyStore = InMemoryMasterKeyStore()
        let id = UUID()
        let store = KeychainCredentialStore(
            vaultURL: vaultURL,
            masterKeyStore: masterKeyStore,
            legacyStore: nil
        )
        try store.savePassword("to-be-deleted", for: id)
        #expect(store.hasPassword(for: id))

        store.deletePassword(for: id)
        #expect(!store.hasPassword(for: id))

        let reloaded = KeychainCredentialStore(
            vaultURL: vaultURL,
            masterKeyStore: masterKeyStore,
            legacyStore: nil
        )
        #expect(!reloaded.hasPassword(for: id))
        #expect(reloaded.loadPassword(for: id) == nil)
    }

    @Test func legacyFallbackAutoMigratesToVault() throws {
        let (dir, vaultURL) = try makeTempVaultURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let masterKeyStore = InMemoryMasterKeyStore()
        let legacyStore = InMemoryCredentialStore()
        let id = UUID()
        try legacyStore.savePassword("legacy-secret-123", for: id)

        let store = KeychainCredentialStore(
            vaultURL: vaultURL,
            masterKeyStore: masterKeyStore,
            legacyStore: legacyStore
        )

        #expect(store.hasPassword(for: id))
        #expect(store.loadPassword(for: id) == "legacy-secret-123")
        // Legacy item should have been migrated and removed
        #expect(!legacyStore.hasPassword(for: id))
        #expect(FileManager.default.fileExists(atPath: vaultURL.path))

        // Fresh store with nil legacyStore must still load the migrated password
        let reloaded = KeychainCredentialStore(
            vaultURL: vaultURL,
            masterKeyStore: masterKeyStore,
            legacyStore: nil
        )
        #expect(reloaded.loadPassword(for: id) == "legacy-secret-123")
    }

    @Test func masterKeyDeniedDoesNotOverwriteKeyOrVault() throws {
        let (dir, vaultURL) = try makeTempVaultURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let masterKeyStore = InMemoryMasterKeyStore()
        let id = UUID()
        let writer = KeychainCredentialStore(
            vaultURL: vaultURL,
            masterKeyStore: masterKeyStore,
            legacyStore: nil
        )
        try writer.savePassword("preserved-password", for: id)
        let saveCountBefore = masterKeyStore.saveCallCount

        // Simulate user canceling / denying Keychain prompt
        masterKeyStore.setForcedLoadError(errSecUserCanceled)
        let denied = KeychainCredentialStore(
            vaultURL: vaultURL,
            masterKeyStore: masterKeyStore,
            legacyStore: nil
        )
        #expect(denied.loadPassword(for: id) == nil)
        #expect(throws: KeychainError.status(errSecUserCanceled)) {
            try denied.savePassword("overwrite-attempt", for: UUID())
        }
        #expect(masterKeyStore.saveCallCount == saveCountBefore)

        // Once error clears, original key and password remain intact
        masterKeyStore.setForcedLoadError(nil)
        let recovered = KeychainCredentialStore(
            vaultURL: vaultURL,
            masterKeyStore: masterKeyStore,
            legacyStore: nil
        )
        #expect(recovered.loadPassword(for: id) == "preserved-password")
    }
}
