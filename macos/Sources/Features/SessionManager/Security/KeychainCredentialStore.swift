import CryptoKit
import Foundation
import Security

/// Abstraction over credential persistence so unit tests and dry runs can avoid mutating macOS Keychain.
protocol CredentialStoring: Sendable {
    func savePassword(_ password: String, for accountID: UUID) throws
    func loadPassword(for accountID: UUID) -> String?
    func deletePassword(for accountID: UUID)
    func hasPassword(for accountID: UUID) -> Bool
}

enum KeychainError: Error, LocalizedError, Equatable, Sendable {
    case encodingFailed
    case status(OSStatus)
    case vaultCorrupted
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Unable to encode password as UTF-8."
        case let .status(code):
            if let message = SecCopyErrorMessageString(code, nil) as String? {
                return "Keychain error (\(code)): \(message)"
            }
            return "Keychain error (\(code))."
        case .vaultCorrupted:
            return "Credential vault is corrupted or its master key is missing."
        case let .ioFailed(message):
            return "Credential vault I/O error: \(message)"
        }
    }
}

enum MasterKeyLoadResult: Sendable {
    case found(Data)
    case notFound
    case failed(OSStatus)
}

protocol VaultMasterKeyStoring: Sendable {
    func loadMasterKey() -> MasterKeyLoadResult
    func saveMasterKey(_ keyData: Data) throws
}

/// Stores a single 256-bit vault master key in macOS Keychain so users only ever approve Keychain access once.
final class KeychainMasterKeyStore: VaultMasterKeyStoring, @unchecked Sendable {
    let service: String
    let account: String
    let label: String

    init(
        service: String = "com.mitchellh.ghostty.sessions.vault",
        account: String = "vault-master-key-v1",
        label: String = "GhosttyPro Session Vault Master Key"
    ) {
        self.service = service
        self.account = account
        self.label = label
    }

    func loadMasterKey() -> MasterKeyLoadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else {
                return .failed(errSecDecode)
            }
            return .found(data)
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed(status)
        }
    }

    func saveMasterKey(_ keyData: Data) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: keyData,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var newItem = query
            for (k, v) in attributes {
                newItem[k] = v
            }
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.status(addStatus)
            }
            return
        }

        throw KeychainError.status(updateStatus)
    }
}

/// Thread-safe in-memory master key store for unit tests.
final class InMemoryMasterKeyStore: VaultMasterKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var keyData: Data?
    var forcedLoadError: OSStatus?
    private(set) var loadCallCount = 0
    private(set) var saveCallCount = 0

    func loadMasterKey() -> MasterKeyLoadResult {
        lock.lock()
        defer { lock.unlock() }
        loadCallCount += 1
        if let forcedLoadError {
            return .failed(forcedLoadError)
        }
        guard let keyData else {
            return .notFound
        }
        return .found(keyData)
    }

    func saveMasterKey(_ keyData: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        saveCallCount += 1
        self.keyData = keyData
    }

    func setForcedLoadError(_ status: OSStatus?) {
        lock.lock()
        defer { lock.unlock() }
        forcedLoadError = status
    }
}

/// Legacy per-host macOS Keychain storage kept solely for transparent fallback and migration into the encrypted vault.
final class LegacyPerHostKeychainStore: CredentialStoring, @unchecked Sendable {
    let service: String

    init(service: String = "com.mitchellh.ghostty.sessions") {
        self.service = service
    }

    func savePassword(_ password: String, for accountID: UUID) throws {
        guard let data = password.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID.uuidString,
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var newItem = query
            for (k, v) in attributes {
                newItem[k] = v
            }
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.status(addStatus)
            }
            return
        }

        throw KeychainError.status(updateStatus)
    }

    func loadPassword(for accountID: UUID) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func deletePassword(for accountID: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID.uuidString,
        ]
        SecItemDelete(query as CFDictionary)
    }

    func hasPassword(for accountID: UUID) -> Bool {
        // Metadata-only check: never requests kSecReturnData so macOS will not prompt for Keychain access.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID.uuidString,
            kSecReturnData as String: false,
            kSecReturnAttributes as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }
}

/// Stores all session passwords in a local AES-256-GCM encrypted vault (`credentials.vault`, mode `0600`)
/// protected by a single 256-bit master key in macOS Keychain.
///
/// This eliminates per-host Keychain authorization prompts while keeping zero plaintext secrets on disk.
/// Legacy per-host Keychain entries are read as a fallback and transparently migrated into the vault.
final class KeychainCredentialStore: CredentialStoring, @unchecked Sendable {
    static let shared = KeychainCredentialStore()

    private static let vaultMagic = Data("GSV1".utf8)
    private static let masterKeyByteCount = 32

    private struct VaultPayload: Codable {
        var version: Int = 1
        var passwords: [String: String]
    }

    let service: String
    let vaultURL: URL
    private let masterKeyStore: VaultMasterKeyStoring
    private let legacyStore: CredentialStoring?

    private let lock = NSLock()
    private var cachedMasterKey: SymmetricKey?
    private var cachedPasswords: [String: String]?

    init(
        service: String = "com.mitchellh.ghostty.sessions",
        vaultURL: URL? = nil,
        masterKeyStore: VaultMasterKeyStoring? = nil,
        legacyStore: CredentialStoring? = LegacyPerHostKeychainStore(service: "com.mitchellh.ghostty.sessions")
    ) {
        self.service = service
        self.vaultURL = vaultURL ?? Self.defaultVaultURL()
        self.masterKeyStore = masterKeyStore ?? KeychainMasterKeyStore(service: "\(service).vault")
        self.legacyStore = legacyStore
    }

    static func defaultVaultURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("com.mitchellh.ghostty", isDirectory: true)
            .appendingPathComponent("credentials.vault")
    }

    func savePassword(_ password: String, for accountID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }

        guard var (passwords, key) = try loadVaultLocked(createIfMissing: true) else {
            throw KeychainError.vaultCorrupted
        }

        passwords[accountID.uuidString] = password
        try persistVaultLocked(passwords, key: key)
        cachedPasswords = passwords

        if legacyStore?.hasPassword(for: accountID) == true {
            legacyStore?.deletePassword(for: accountID)
        }
    }

    func loadPassword(for accountID: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }

        if let (passwords, _) = try? loadVaultLocked(createIfMissing: false),
           let found = passwords[accountID.uuidString] {
            return found
        }

        // Only query legacy Keychain item data when metadata confirms the item exists.
        guard let legacyStore, legacyStore.hasPassword(for: accountID) else {
            return nil
        }
        guard let legacyPassword = legacyStore.loadPassword(for: accountID) else {
            return nil
        }

        // Best-effort transparent migration into the single-key encrypted vault.
        if var (passwords, key) = try? loadVaultLocked(createIfMissing: true) {
            passwords[accountID.uuidString] = legacyPassword
            if (try? persistVaultLocked(passwords, key: key)) != nil {
                cachedPasswords = passwords
                legacyStore.deletePassword(for: accountID)
            }
        }

        return legacyPassword
    }

    func deletePassword(for accountID: UUID) {
        lock.lock()
        defer { lock.unlock() }

        if var (passwords, key) = try? loadVaultLocked(createIfMissing: false),
           passwords.removeValue(forKey: accountID.uuidString) != nil {
            if (try? persistVaultLocked(passwords, key: key)) != nil {
                cachedPasswords = passwords
            }
        }

        if legacyStore?.hasPassword(for: accountID) == true {
            legacyStore?.deletePassword(for: accountID)
        }
    }

    func hasPassword(for accountID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if let (passwords, _) = try? loadVaultLocked(createIfMissing: false),
           passwords[accountID.uuidString] != nil {
            return true
        }

        return legacyStore?.hasPassword(for: accountID) ?? false
    }

    // MARK: - Vault Internals (Caller must hold `lock`)

    private func loadOrCreateMasterKeyLocked(createIfMissing: Bool) throws -> SymmetricKey? {
        if let cachedMasterKey {
            return cachedMasterKey
        }

        switch masterKeyStore.loadMasterKey() {
        case let .found(data):
            guard data.count == Self.masterKeyByteCount else {
                throw KeychainError.vaultCorrupted
            }
            let key = SymmetricKey(data: data)
            cachedMasterKey = key
            return key

        case let .failed(status):
            // Never overwrite or replace a master key on Keychain denial/error.
            throw KeychainError.status(status)

        case .notFound:
            guard createIfMissing else {
                return nil
            }
            if FileManager.default.fileExists(atPath: vaultURL.path) {
                throw KeychainError.vaultCorrupted
            }
            let key = SymmetricKey(size: .bits256)
            let keyData = key.withUnsafeBytes { Data($0) }
            try masterKeyStore.saveMasterKey(keyData)
            cachedMasterKey = key
            return key
        }
    }

    private func loadVaultLocked(createIfMissing: Bool) throws -> ([String: String], SymmetricKey)? {
        if let cachedPasswords, let cachedMasterKey {
            return (cachedPasswords, cachedMasterKey)
        }

        if FileManager.default.fileExists(atPath: vaultURL.path) {
            guard let key = try loadOrCreateMasterKeyLocked(createIfMissing: false) else {
                throw KeychainError.vaultCorrupted
            }
            let rawData: Data
            do {
                rawData = try Data(contentsOf: vaultURL)
            } catch {
                throw KeychainError.ioFailed(error.localizedDescription)
            }

            guard rawData.count > Self.vaultMagic.count,
                  rawData.prefix(Self.vaultMagic.count) == Self.vaultMagic else {
                throw KeychainError.vaultCorrupted
            }

            let combined = rawData.dropFirst(Self.vaultMagic.count)
            let plaintext: Data
            do {
                let sealedBox = try AES.GCM.SealedBox(combined: combined)
                plaintext = try AES.GCM.open(sealedBox, using: key)
            } catch {
                throw KeychainError.vaultCorrupted
            }

            let payload: VaultPayload
            do {
                payload = try JSONDecoder().decode(VaultPayload.self, from: plaintext)
            } catch {
                throw KeychainError.vaultCorrupted
            }

            cachedPasswords = payload.passwords
            return (payload.passwords, key)
        }

        guard createIfMissing else {
            return nil
        }

        guard let key = try loadOrCreateMasterKeyLocked(createIfMissing: true) else {
            throw KeychainError.vaultCorrupted
        }
        cachedPasswords = [:]
        return ([:], key)
    }

    private func persistVaultLocked(_ passwords: [String: String], key: SymmetricKey) throws {
        let payload = VaultPayload(version: 1, passwords: passwords)
        let jsonData: Data
        do {
            jsonData = try JSONEncoder().encode(payload)
        } catch {
            throw KeychainError.encodingFailed
        }

        let sealedData: Data
        do {
            let sealedBox = try AES.GCM.seal(jsonData, using: key)
            guard let combined = sealedBox.combined else {
                throw KeychainError.vaultCorrupted
            }
            sealedData = Self.vaultMagic + combined
        } catch {
            throw KeychainError.vaultCorrupted
        }

        let parentDir = vaultURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw KeychainError.ioFailed(error.localizedDescription)
        }

        let tmpPath = "\(vaultURL.path).tmp.\(UUID().uuidString)"
        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw KeychainError.ioFailed(String(cString: strerror(errno)))
        }

        var writeSucceeded = false
        defer {
            close(fd)
            if !writeSucceeded {
                unlink(tmpPath)
            }
        }

        let writeResult: Int = sealedData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return 0 }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = write(fd, baseAddress.advanced(by: totalWritten), rawBuffer.count - totalWritten)
                if written < 0 {
                    if errno == EINTR { continue }
                    return -1
                }
                totalWritten += written
            }
            return totalWritten
        }

        guard writeResult == sealedData.count else {
            throw KeychainError.ioFailed(String(cString: strerror(errno)))
        }

        if fchmod(fd, S_IRUSR | S_IWUSR) != 0 {
            throw KeychainError.ioFailed(String(cString: strerror(errno)))
        }

        guard fsync(fd) == 0 else {
            throw KeychainError.ioFailed(String(cString: strerror(errno)))
        }

        guard rename(tmpPath, vaultURL.path) == 0 else {
            throw KeychainError.ioFailed(String(cString: strerror(errno)))
        }
        writeSucceeded = true
    }
}

/// Thread-safe in-memory credential store for unit tests and previews.
final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UUID: String] = [:]

    func savePassword(_ password: String, for accountID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[accountID] = password
    }

    func loadPassword(for accountID: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[accountID]
    }

    func deletePassword(for accountID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: accountID)
    }

    func hasPassword(for accountID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage[accountID] != nil
    }
}
