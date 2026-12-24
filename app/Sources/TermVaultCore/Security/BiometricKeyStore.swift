import CryptoKit
import Foundation
import LocalAuthentication
import os.log
import Security

public enum BiometricTier: String, Sendable {
    case secureEnclave = "SecureEnclave"
    case loginKeychainBiometric = "LoginKeychain+LAContext"
    case disabled = "Disabled"
}

private struct SealedEnvelope: Codable {
    let privateKeyDataRep: Data
    let ciphertext: Data
    let tier: String
}

/// Dual-tier Touch ID master password store:
/// - Tier 1: Secure Enclave P-256 ECIES key with .biometryCurrentSet (persists across restarts when supported).
/// - Tier 2: Standard macOS login Keychain (non-Data-Protection, avoids errSecMissingEntitlement -34018 on
///   SwiftPM builds without embedded provisioning profiles) gated by mandatory LAContext biometric evaluation.
public final class BiometricKeyStore: @unchecked Sendable {
    private let logger = Logger(subsystem: TermVaultIdentifiers.logSubsystem, category: "BiometricKeyStore")
    private let service = TermVaultIdentifiers.keychainService
    private let account = "terminal-kdbx-master"
    private let sealedFileURL: URL

    public init(dataDir: String? = nil) {
        let dir: URL
        if let custom = dataDir {
            dir = URL(fileURLWithPath: custom)
        } else {
            dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/TermVault")
        }
        self.sealedFileURL = dir.appendingPathComponent("sealed-master.json")
    }

    public var isConfigured: Bool {
        if FileManager.default.fileExists(atPath: sealedFileURL.path) {
            return true
        }
        return existsInLoginKeychain()
    }

    public var activeTier: BiometricTier {
        if FileManager.default.fileExists(atPath: sealedFileURL.path) {
            return .secureEnclave
        }
        if existsInLoginKeychain() {
            return .loginKeychainBiometric
        }
        return .disabled
    }

    public func isBiometryAvailable() -> Bool {
        let ctx = LAContext()
        var err: NSError?
        return ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
    }

    /// Evaluates Touch ID (falling back to device passcode if unavailable) without requiring a sealed master key.
    public func evaluateBiometricsOnly(reason: String) async throws {
        let ctx = LAContext()
        var authErr: NSError?
        let policy: LAPolicy = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authErr)
            ? .deviceOwnerAuthenticationWithBiometrics
            : .deviceOwnerAuthentication
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            ctx.evaluatePolicy(policy, localizedReason: reason) { ok, err in
                if ok {
                    cont.resume()
                } else {
                    cont.resume(throwing: err ?? NSError(domain: LAErrorDomain, code: LAError.authenticationFailed.rawValue))
                }
            }
        }
    }

    public func saveMasterPassword(_ password: String) throws {
        clear()
        let plaintext = Data(password.utf8)

        // Tier 1: Try Secure Enclave ECIES sealing.
        if SecureEnclave.isAvailable {
            do {
                var acErr: Unmanaged<CFError>?
                if let access = SecAccessControlCreateWithFlags(
                    kCFAllocatorDefault,
                    kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                    [.privateKeyUsage, .biometryCurrentSet],
                    &acErr
                ) {
                    let privKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
                    let sealedBox = try sealWithECIES(plaintext: plaintext, recipientPubKey: privKey.publicKey)
                    let env = SealedEnvelope(
                        privateKeyDataRep: privKey.dataRepresentation,
                        ciphertext: sealedBox,
                        tier: BiometricTier.secureEnclave.rawValue
                    )
                    let dir = sealedFileURL.deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let encoded = try JSONEncoder().encode(env)
                    try encoded.write(to: sealedFileURL, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sealedFileURL.path)
                    logger.info("Configured Touch ID using Tier 1 Secure Enclave")
                    return
                }
            } catch {
                logger.warning("Tier 1 Secure Enclave unavailable (\(error.localizedDescription, privacy: .public)); falling back to Tier 2 login Keychain")
            }
        }

        // Tier 2: Standard login Keychain (local only, never synced to iCloud Keychain) + LAContext gate.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: plaintext,
            kSecAttrLabel as String: "TermVault Master Key (Local Touch ID)"
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            logger.error("Tier 2 Keychain save failed: OSStatus \(status)")
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "保存 Touch ID 主密钥失败 (OSStatus \(status))"
            ])
        }
        logger.info("Configured Touch ID using Tier 2 Login Keychain + LAContext")
    }

    public func unlockMasterPassword(reason: String) async throws -> String {
        if FileManager.default.fileExists(atPath: sealedFileURL.path) {
            let data = try Data(contentsOf: sealedFileURL)
            let env = try JSONDecoder().decode(SealedEnvelope.self, from: data)
            let ctx = LAContext()
            ctx.localizedReason = reason
            let privKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(
                dataRepresentation: env.privateKeyDataRep,
                authenticationContext: ctx
            )
            let plainData = try openWithECIES(blob: env.ciphertext, recipientPrivKey: privKey)
            guard let pw = String(data: plainData, encoding: .utf8) else {
                throw NSError(domain: "TermVault", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法解码已密封的主密码"])
            }
            logger.info("Unlocked master key via Tier 1 Secure Enclave")
            return pw
        }

        guard existsInLoginKeychain() else {
            throw NSError(domain: "TermVault", code: -1, userInfo: [NSLocalizedDescriptionKey: "尚未启用 Touch ID 快速解锁"])
        }

        let ctx = LAContext()
        var authErr: NSError?
        let policy: LAPolicy = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authErr)
            ? .deviceOwnerAuthenticationWithBiometrics
            : .deviceOwnerAuthentication

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            ctx.evaluatePolicy(policy, localizedReason: reason) { ok, err in
                if ok {
                    cont.resume()
                } else {
                    cont.resume(throwing: err ?? NSError(domain: LAErrorDomain, code: LAError.authenticationFailed.rawValue))
                }
            }
        }

        let pw = try readFromLoginKeychain()
        logger.info("Unlocked master key via Tier 2 Login Keychain + LAContext")
        return pw
    }

    public func clear() {
        try? FileManager.default.removeItem(at: sealedFileURL)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func existsInLoginKeychain() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true
        ]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    private func readFromLoginKeychain() throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data, let pw = String(data: data, encoding: .utf8) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "读取钥匙串主密钥失败 (OSStatus \(status))"
            ])
        }
        return pw
    }

    // Minimal ECIES using ephemeral P-256 ECDH + HKDF-SHA256 + AES-GCM.
    private func sealWithECIES(plaintext: Data, recipientPubKey: P256.KeyAgreement.PublicKey) throws -> Data {
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipientPubKey)
        let symKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("TermVault-SE-ECIES-v1".utf8),
            sharedInfo: Data(),
            outputByteCount: 32
        )
        let sealed = try AES.GCM.seal(plaintext, using: symKey)
        guard let combined = sealed.combined else {
            throw NSError(domain: "TermVault", code: -3, userInfo: [NSLocalizedDescriptionKey: "AES-GCM 密封失败"])
        }
        var out = Data()
        let ephBytes = ephemeral.publicKey.x963Representation
        var len = UInt16(ephBytes.count).bigEndian
        out.append(Data(bytes: &len, count: 2))
        out.append(ephBytes)
        out.append(combined)
        return out
    }

    private func openWithECIES(blob: Data, recipientPrivKey: SecureEnclave.P256.KeyAgreement.PrivateKey) throws -> Data {
        guard blob.count > 2 else {
            throw NSError(domain: "TermVault", code: -4, userInfo: [NSLocalizedDescriptionKey: "密封数据损坏"])
        }
        let len = Int(UInt16(bigEndian: blob.prefix(2).withUnsafeBytes { $0.load(as: UInt16.self) }))
        guard blob.count > 2 + len else {
            throw NSError(domain: "TermVault", code: -5, userInfo: [NSLocalizedDescriptionKey: "密封公钥长度异常"])
        }
        let ephBytes = blob.subdata(in: 2..<(2 + len))
        let combined = blob.subdata(in: (2 + len)..<blob.count)
        let ephPub = try P256.KeyAgreement.PublicKey(x963Representation: ephBytes)
        let shared = try recipientPrivKey.sharedSecretFromKeyAgreement(with: ephPub)
        let symKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("TermVault-SE-ECIES-v1".utf8),
            sharedInfo: Data(),
            outputByteCount: 32
        )
        let box = try AES.GCM.SealedBox(combined: combined)
        return try AES.GCM.open(box, using: symKey)
    }
}
