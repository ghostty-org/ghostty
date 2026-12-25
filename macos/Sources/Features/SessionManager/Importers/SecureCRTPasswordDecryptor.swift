import Foundation
import CommonCrypto
import CryptoKit
import Security

enum SecureCRTPasswordFormat: Equatable, Sendable {
    case v2_02(hex: String)
    case v2_03(hex: String)
    case v1(hex: String)
    case unknown
}

enum SecureCRTDecryptError: Error, LocalizedError, Equatable, Sendable {
    case invalidFormat
    case invalidHex
    case invalidLength
    case checksumMismatch
    case wrongPassphrase
    case cryptoFailure(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidFormat:
            return "Unrecognized SecureCRT password format."
        case .invalidHex:
            return "Encrypted password contains invalid hexadecimal characters."
        case .invalidLength:
            return "Encrypted password payload length is invalid."
        case .checksumMismatch, .wrongPassphrase:
            return "Unable to decrypt password (wrong SecureCRT config passphrase?)."
        case let .cryptoFailure(status):
            return "CommonCrypto operation failed (status \(status))."
        }
    }
}

/// Decrypts VanDyke SecureCRT saved passwords (`Password V2` `02:` / `03:` and legacy `Password` v1).
/// Uses only Apple `CommonCrypto` and `CryptoKit` with zero external dependencies.
struct SecureCRTPasswordDecryptor: Sendable {
    private static let v1Key1 = Data([
        0x5f, 0xb0, 0x45, 0xa2, 0x94, 0x17, 0xd9, 0x16,
        0xc6, 0xc6, 0xa2, 0xff, 0x06, 0x41, 0x82, 0xb7,
    ])
    private static let v1Key2 = Data([
        0x24, 0xa6, 0x3d, 0xde, 0x5b, 0xd3, 0xb3, 0x82,
        0x9c, 0x7e, 0x06, 0xf4, 0x08, 0x16, 0xaa, 0x07,
    ])
    private static let zeroIV16 = Data(repeating: 0, count: 16)
    private static let zeroIV8 = Data(repeating: 0, count: 8)

    static func detectFormat(_ raw: String) -> SecureCRTPasswordFormat {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("02:") {
            return .v2_02(hex: String(trimmed.dropFirst(3)))
        }
        if trimmed.hasPrefix("03:") {
            return .v2_03(hex: String(trimmed.dropFirst(3)))
        }
        if trimmed.hasPrefix("u") && trimmed.count > 1 {
            return .v1(hex: String(trimmed.dropFirst(1)))
        }
        return .unknown
    }

    static func decrypt(_ raw: String, passphrase: String = "") throws -> String {
        switch detectFormat(raw) {
        case let .v2_02(hex):
            let cipherData = try dataFromHex(hex)
            guard !cipherData.isEmpty, cipherData.count % 16 == 0 else {
                throw SecureCRTDecryptError.invalidLength
            }
            let key = Data(SHA256.hash(data: Data(passphrase.utf8)))
            let decrypted = try crypt(
                operation: CCOperation(kCCDecrypt),
                algorithm: CCAlgorithm(kCCAlgorithmAES),
                key: key,
                iv: zeroIV16,
                input: cipherData
            )
            return try parseV2Payload(decrypted, hadPassphrase: !passphrase.isEmpty)

        case let .v2_03(hex):
            let rawData = try dataFromHex(hex)
            // First 16 bytes = random salt; remaining bytes = AES-256-CBC ciphertext.
            guard rawData.count > 16 else {
                throw SecureCRTDecryptError.invalidLength
            }
            let salt = rawData.subdata(in: 0..<16)
            let cipherData = rawData.subdata(in: 16..<rawData.count)
            guard !cipherData.isEmpty, cipherData.count % 16 == 0 else {
                throw SecureCRTDecryptError.invalidLength
            }
            let derived = BcryptPBKDF.derive(
                password: Data(passphrase.utf8),
                salt: salt,
                outputLength: 48,
                rounds: 16
            )
            let key = derived.subdata(in: 0..<32)
            let iv = derived.subdata(in: 32..<48)
            let decrypted = try crypt(
                operation: CCOperation(kCCDecrypt),
                algorithm: CCAlgorithm(kCCAlgorithmAES),
                key: key,
                iv: iv,
                input: cipherData
            )
            return try parseV2Payload(decrypted, hadPassphrase: !passphrase.isEmpty)

        case let .v1(hex):
            let cipherData = try dataFromHex(hex)
            guard cipherData.count >= 16, cipherData.count % 8 == 0 else {
                throw SecureCRTDecryptError.invalidLength
            }
            let outer = try crypt(
                operation: CCOperation(kCCDecrypt),
                algorithm: CCAlgorithm(kCCAlgorithmBlowfish),
                key: v1Key2,
                iv: zeroIV8,
                input: cipherData
            )
            guard outer.count > 8 else {
                throw SecureCRTDecryptError.invalidLength
            }
            let innerCipher = outer.subdata(in: 4..<(outer.count - 4))
            guard innerCipher.count % 8 == 0 else {
                throw SecureCRTDecryptError.invalidLength
            }
            let plainBytes = try crypt(
                operation: CCOperation(kCCDecrypt),
                algorithm: CCAlgorithm(kCCAlgorithmBlowfish),
                key: v1Key1,
                iv: zeroIV8,
                input: innerCipher
            )
            return decodeUTF16LENullTerminated(plainBytes)

        case .unknown:
            throw SecureCRTDecryptError.invalidFormat
        }
    }

    // MARK: - Test/Roundtrip Helpers

    static func encryptV2_02(_ password: String, passphrase: String = "") throws -> String {
        let payload = buildV2Payload(password)
        let key = Data(SHA256.hash(data: Data(passphrase.utf8)))
        let cipher = try crypt(
            operation: CCOperation(kCCEncrypt),
            algorithm: CCAlgorithm(kCCAlgorithmAES),
            key: key,
            iv: zeroIV16,
            input: payload
        )
        return "02:" + hexString(cipher)
    }

    static func encryptV2_03(_ password: String, passphrase: String = "", salt: Data? = nil) throws -> String {
        let actualSalt: Data
        if let salt {
            precondition(salt.count == 16)
            actualSalt = salt
        } else {
            var bytes = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            actualSalt = Data(bytes)
        }
        let derived = BcryptPBKDF.derive(
            password: Data(passphrase.utf8),
            salt: actualSalt,
            outputLength: 48,
            rounds: 16
        )
        let payload = buildV2Payload(password)
        let cipher = try crypt(
            operation: CCOperation(kCCEncrypt),
            algorithm: CCAlgorithm(kCCAlgorithmAES),
            key: derived.subdata(in: 0..<32),
            iv: derived.subdata(in: 32..<48),
            input: payload
        )
        return "03:" + hexString(actualSalt + cipher)
    }

    static func encryptV1(_ password: String) throws -> String {
        var utf16 = Data()
        for unit in password.utf16 {
            var le = unit.littleEndian
            withUnsafeBytes(of: &le) { utf16.append(contentsOf: $0) }
        }
        // Null terminator (2 bytes) + pad to 8-byte boundary.
        utf16.append(contentsOf: [0, 0])
        while utf16.count % 8 != 0 {
            utf16.append(0)
        }
        let inner = try crypt(
            operation: CCOperation(kCCEncrypt),
            algorithm: CCAlgorithm(kCCAlgorithmBlowfish),
            key: v1Key1,
            iv: zeroIV8,
            input: utf16
        )
        var wrapped = Data([0x11, 0x22, 0x33, 0x44])
        wrapped.append(inner)
        wrapped.append(contentsOf: [0x55, 0x66, 0x77, 0x88])
        let outer = try crypt(
            operation: CCOperation(kCCEncrypt),
            algorithm: CCAlgorithm(kCCAlgorithmBlowfish),
            key: v1Key2,
            iv: zeroIV8,
            input: wrapped
        )
        return "u" + hexString(outer)
    }

    // MARK: - Private Helpers

    private static func buildV2Payload(_ password: String) -> Data {
        let plain = Data(password.utf8)
        let digest = Data(SHA256.hash(data: plain))
        var lenLE = UInt32(plain.count).littleEndian
        var payload = Data()
        withUnsafeBytes(of: &lenLE) { payload.append(contentsOf: $0) }
        payload.append(plain)
        payload.append(digest)
        let remainder = payload.count % 16
        if remainder != 0 {
            payload.append(Data(repeating: 0, count: 16 - remainder))
        }
        return payload
    }

    private static func parseV2Payload(_ decrypted: Data, hadPassphrase: Bool) throws -> String {
        guard decrypted.count >= 4 + 32 else {
            throw SecureCRTDecryptError.invalidLength
        }
        let lenBytes = Array(decrypted[0..<4])
        let plainLen = Int(
            UInt32(lenBytes[0])
                | (UInt32(lenBytes[1]) << 8)
                | (UInt32(lenBytes[2]) << 16)
                | (UInt32(lenBytes[3]) << 24)
        )
        guard plainLen >= 0, 4 + plainLen + 32 <= decrypted.count else {
            throw hadPassphrase ? SecureCRTDecryptError.wrongPassphrase : SecureCRTDecryptError.checksumMismatch
        }
        let plain = decrypted.subdata(in: 4..<(4 + plainLen))
        let storedDigest = decrypted.subdata(in: (4 + plainLen)..<(4 + plainLen + 32))
        let computedDigest = Data(SHA256.hash(data: plain))
        guard computedDigest == storedDigest else {
            throw hadPassphrase ? SecureCRTDecryptError.wrongPassphrase : SecureCRTDecryptError.checksumMismatch
        }
        guard let string = String(data: plain, encoding: .utf8) else {
            throw SecureCRTDecryptError.checksumMismatch
        }
        return string
    }

    private static func decodeUTF16LENullTerminated(_ data: Data) -> String {
        var units: [UInt16] = []
        let bytes = Array(data)
        var i = 0
        while i + 1 < bytes.count {
            let unit = UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)
            if unit == 0 { break }
            units.append(unit)
            i += 2
        }
        return String(utf16CodeUnits: units, count: units.count)
    }

    private static func crypt(
        operation: CCOperation,
        algorithm: CCAlgorithm,
        key: Data,
        iv: Data,
        input: Data
    ) throws -> Data {
        let outCapacity = input.count
        var out = Data(count: outCapacity)
        var outMoved: size_t = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            input.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            operation,
                            algorithm,
                            CCOptions(0),
                            keyPtr.baseAddress,
                            key.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress,
                            input.count,
                            outPtr.baseAddress,
                            outCapacity,
                            &outMoved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw SecureCRTDecryptError.cryptoFailure(status)
        }
        out.count = outMoved
        return out
    }

    static func dataFromHex(_ hex: String) throws -> Data {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count % 2 == 0 else {
            throw SecureCRTDecryptError.invalidHex
        }
        var data = Data(capacity: cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let byte = UInt8(cleaned[idx..<next], radix: 16) else {
                throw SecureCRTDecryptError.invalidHex
            }
            data.append(byte)
            idx = next
        }
        return data
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
