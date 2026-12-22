// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Cross-platform authenticated encryption (`SHENC1`) shared by Shiori (iOS) and Playnite (Windows PS 5.1 / .NET 4.8).
///
/// Format:
///   [0..5]   ASCII "SHENC1"
///   [6]      Version 0x01
///   [7]      Flags   0x00
///   [8..11]  PBKDF2-HMAC-SHA256 iterations (uint32 big-endian, default 200,000)
///   [12..27] Random salt (16 bytes)
///   [28..43] Random IV (16 bytes)
///   [44..<]  AES-256-CBC-PKCS7 ciphertext
///   [last32] HMAC-SHA256 tag over all preceding bytes (Encrypt-then-MAC)
enum ShioriCrypto {
    static let encryptedExtension = "senc"
    static let magic = Data("SHENC1".utf8)
    static let version: UInt8 = 1
    static let defaultIterations: UInt32 = 200_000
    private static let headerSize = 44
    private static let tagSize = 32
    private static let saltSize = 16
    private static let ivSize = 16

    enum CryptoError: LocalizedError {
        case emptyPassphrase
        case randomFailed
        case keyDerivationFailed
        case cryptFailed(Int32)
        case invalidFormat
        case wrongPassphraseOrCorrupted

        var errorDescription: String? {
            switch self {
            case .emptyPassphrase: "Encryption passphrase is empty."
            case .randomFailed: "Couldn't generate secure random bytes."
            case .keyDerivationFailed: "Couldn't derive encryption key."
            case let .cryptFailed(code): "Encryption operation failed (code \(code))."
            case .invalidFormat: "Encrypted file header is invalid or unsupported."
            case .wrongPassphraseOrCorrupted: "Wrong encryption passphrase or corrupted cloud file."
            }
        }
    }

    nonisolated static func isEncryptedFileName(_ name: String) -> Bool {
        name.lowercased().hasSuffix("." + encryptedExtension)
    }

    nonisolated static func encrypt(_ plaintext: Data, passphrase: String, iterations: UInt32 = defaultIterations) throws -> Data {
        guard !passphrase.isEmpty else { throw CryptoError.emptyPassphrase }
        let salt = try randomBytes(saltSize)
        let iv = try randomBytes(ivSize)
        let (encKey, macKey) = try deriveKeys(passphrase: passphrase, salt: salt, iterations: iterations)
        let ciphertext = try aesCBC(operation: CCOperation(kCCEncrypt), input: plaintext, key: encKey, iv: iv)

        var out = Data()
        out.reserveCapacity(headerSize + ciphertext.count + tagSize)
        out.append(magic)
        out.append(version)
        out.append(0)
        var iterBE = iterations.bigEndian
        withUnsafeBytes(of: &iterBE) { out.append(contentsOf: $0) }
        out.append(salt)
        out.append(iv)
        out.append(ciphertext)

        let tag = HMAC<SHA256>.authenticationCode(for: out, using: SymmetricKey(data: macKey))
        out.append(contentsOf: tag)
        return out
    }

    nonisolated static func decrypt(_ blob: Data, passphrase: String) throws -> Data {
        guard !passphrase.isEmpty else { throw CryptoError.emptyPassphrase }
        guard blob.count >= headerSize + tagSize + 16 else { throw CryptoError.invalidFormat }
        let bytes = [UInt8](blob)
        guard Data(bytes[0 ..< 6]) == magic, bytes[6] == version else {
            throw CryptoError.invalidFormat
        }
        let iterations = (UInt32(bytes[8]) << 24) | (UInt32(bytes[9]) << 16) | (UInt32(bytes[10]) << 8) | UInt32(bytes[11])
        guard iterations >= 10_000, iterations <= 2_000_000 else {
            throw CryptoError.invalidFormat
        }
        let salt = Data(bytes[12 ..< 28])
        let iv = Data(bytes[28 ..< 44])
        let bodyEnd = bytes.count - tagSize
        let storedTag = bytes[bodyEnd ..< bytes.count]
        let signedData = Data(bytes[0 ..< bodyEnd])
        let ciphertext = Data(bytes[headerSize ..< bodyEnd])

        let (encKey, macKey) = try deriveKeys(passphrase: passphrase, salt: salt, iterations: iterations)
        let computedTag = Array(HMAC<SHA256>.authenticationCode(for: signedData, using: SymmetricKey(data: macKey)))
        guard computedTag.count == tagSize, constantTimeEqual(computedTag, storedTag) else {
            throw CryptoError.wrongPassphraseOrCorrupted
        }
        return try aesCBC(operation: CCOperation(kCCDecrypt), input: ciphertext, key: encKey, iv: iv)
    }

    nonisolated private static func randomBytes(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else { throw CryptoError.randomFailed }
        return Data(bytes)
    }

    nonisolated private static func deriveKeys(passphrase: String, salt: Data, iterations: UInt32) throws -> (Data, Data) {
        let passData = Data(passphrase.utf8)
        var derived = [UInt8](repeating: 0, count: 64)
        let status: Int32 = passData.withUnsafeBytes { passRaw in
            salt.withUnsafeBytes { saltRaw in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passRaw.bindMemory(to: CChar.self).baseAddress,
                    passData.count,
                    saltRaw.bindMemory(to: UInt8.self).baseAddress,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &derived,
                    derived.count
                )
            }
        }
        guard status == kCCSuccess else { throw CryptoError.keyDerivationFailed }
        return (Data(derived[0 ..< 32]), Data(derived[32 ..< 64]))
    }

    nonisolated private static func aesCBC(operation: CCOperation, input: Data, key: Data, iv: Data) throws -> Data {
        let outCapacity = input.count + kCCBlockSizeAES128
        var output = [UInt8](repeating: 0, count: outCapacity)
        var moved = 0
        let status: CCCryptorStatus = key.withUnsafeBytes { keyRaw in
            iv.withUnsafeBytes { ivRaw in
                input.withUnsafeBytes { inRaw in
                    CCCrypt(
                        operation,
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyRaw.baseAddress, kCCKeySizeAES256,
                        ivRaw.baseAddress,
                        inRaw.baseAddress, input.count,
                        &output, outCapacity,
                        &moved
                    )
                }
            }
        }
        guard status == kCCSuccess else { throw CryptoError.cryptFailed(status) }
        return Data(output[0 ..< moved])
    }

    nonisolated private static func constantTimeEqual(_ a: [UInt8], _ b: ArraySlice<UInt8>) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}