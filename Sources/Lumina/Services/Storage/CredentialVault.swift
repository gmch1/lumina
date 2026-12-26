import Foundation
import CryptoKit
import IOKit

/// App-managed local encrypted vault (AES-256-GCM + HKDF-SHA256 hardware-bound key derivation).
///
/// Security model:
/// - No raw symmetric key is stored on disk. The 256-bit key is derived at runtime via HKDF-SHA256
///   from this Mac's hardware IOPlatformUUID + current user UID + compiled app pepper + per-install
///   random salt (stored 0600).
/// - Copying files from ~/Library/Application Support/Lumina to another machine or static disk scanning
///   cannot decrypt stored credentials or encrypted playback metadata.
/// - Zero macOS Login Keychain popups across local rebuilds.
typealias KeychainService = CredentialVault

enum CredentialVault {
    private struct VaultEnvelope: Codable {
        let version: Int
        let kdf: String
        let cipher: String
        let payload: Data // AES.GCM combined (nonce + ciphertext + tag)
    }

    private static let lock = NSLock()
    private static var memoryCache: [String: String]?
    private static var cachedMasterKey: SymmetricKey?

    private static let fieldPrefix = "enc:v2:"
    // Compiled app pepper (combined with hardware UUID + per-install salt at runtime)
    private static let appPepper = "Lumina::macOS::arm64::VaultPepper::2026"

    private static var storeDirectory: URL {
        let dir = AppDataPaths.baseDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var legacyKeyFileURL: URL {
        storeDirectory.appendingPathComponent(".vault.key")
    }

    private static var saltFileURL: URL {
        storeDirectory.appendingPathComponent(".vault.salt")
    }

    private static var dataFileURL: URL {
        storeDirectory.appendingPathComponent(".credentials.enc")
    }

    // MARK: - Hardware-Bound Master Key Derivation

    static func hardwarePlatformUUID() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return Host.current().localizedName ?? "mac-arm64" }
        defer { IOObjectRelease(service) }
        if let prop = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
            return prop
        }
        return Host.current().localizedName ?? "mac-arm64"
    }

    private static func loadOrCreateSaltUnsafe() -> Data {
        if let existing = try? Data(contentsOf: saltFileURL), existing.count == 32 {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let data = Data(bytes)
        try? data.write(to: saltFileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: saltFileURL.path)
        return data
    }

    private static func masterKeyUnsafe() -> SymmetricKey {
        if let cachedMasterKey { return cachedMasterKey }
        let hwUUID = hardwarePlatformUUID()
        let uid = getuid()
        let ikmString = "\(hwUUID)|uid:\(uid)|\(appPepper)"
        let ikm = SymmetricKey(data: Data(ikmString.utf8))
        let salt = loadOrCreateSaltUnsafe()
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: Data("lumina.vault.master.v2".utf8),
            outputByteCount: 32
        )
        cachedMasterKey = derived
        return derived
    }

    // MARK: - Field-Level Encryption (for SQLite sensitive columns & playback data)

    static func encryptField(_ plaintext: String) -> String {
        guard !plaintext.isEmpty else { return "" }
        lock.lock()
        let key = masterKeyUnsafe()
        lock.unlock()
        guard let box = try? AES.GCM.seal(Data(plaintext.utf8), using: key),
              let combined = box.combined else {
            return plaintext
        }
        return fieldPrefix + combined.base64EncodedString()
    }

    static func decryptField(_ stored: String) -> String {
        guard stored.hasPrefix(fieldPrefix) else {
            // Backward-compatible with v1 plaintext rows before migration
            return stored
        }
        let b64 = String(stored.dropFirst(fieldPrefix.count))
        guard let raw = Data(base64Encoded: b64) else { return "" }
        lock.lock()
        let key = masterKeyUnsafe()
        lock.unlock()
        guard let box = try? AES.GCM.SealedBox(combined: raw),
              let plain = try? AES.GCM.open(box, using: key),
              let text = String(data: plain, encoding: .utf8) else {
            return ""
        }
        return text
    }

    static func encryptOptionalField(_ value: String?) -> String? {
        guard let value else { return nil }
        return encryptField(value)
    }

    static func decryptOptionalField(_ value: String?) -> String? {
        guard let value else { return nil }
        return decryptField(value)
    }

    // MARK: - Credential Vault CRUD (with transparent v1 -> v2 migration)

    private static func loadAllUnsafe() throws -> [String: String] {
        if let cache = memoryCache { return cache }
        let rawFile: Data
        do {
            rawFile = try Data(contentsOf: dataFileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }

        // Try v2 versioned envelope (hardware-bound HKDF master key)
        if let env = try? JSONDecoder().decode(VaultEnvelope.self, from: rawFile),
           env.version == AppVersions.vaultFormatVersion,
           let box = try? AES.GCM.SealedBox(combined: env.payload),
           let plain = try? AES.GCM.open(box, using: masterKeyUnsafe()),
           let dict = try? JSONDecoder().decode([String: String].self, from: plain) {
            memoryCache = dict
            return dict
        }

        // Transparent migration from v1 (.vault.key raw key file) -> v2 hardware-bound vault
        if let legacyKeyRaw = try? Data(contentsOf: legacyKeyFileURL),
           legacyKeyRaw.count == 32,
           let box = try? AES.GCM.SealedBox(combined: rawFile),
           let plain = try? AES.GCM.open(box, using: SymmetricKey(data: legacyKeyRaw)),
           let dict = try? JSONDecoder().decode([String: String].self, from: plain) {
            memoryCache = dict
            do { try persistUnsafe(dict) } catch { return dict }
            // Securely wipe and remove legacy raw key file from disk
            let zeros = Data(repeating: 0, count: 32)
            try? zeros.write(to: legacyKeyFileURL, options: .atomic)
            try? FileManager.default.removeItem(at: legacyKeyFileURL)
            print("[Vault] Migrated credentials from v1 raw-key format to v2 hardware-bound HKDF vault")
            return dict
        }

        throw CocoaError(.fileReadCorruptFile)
    }

    private static func persistUnsafe(_ dict: [String: String]) throws {
        let plain = try JSONEncoder().encode(dict)
        let box = try AES.GCM.seal(plain, using: masterKeyUnsafe())
        guard let combined = box.combined else { throw CocoaError(.fileWriteUnknown) }
        let envelope = VaultEnvelope(
            version: AppVersions.vaultFormatVersion,
            kdf: "hkdf-sha256-hw-uuid",
            cipher: "aes-256-gcm",
            payload: combined
        )
        let encoded = try JSONEncoder().encode(envelope)
        try encoded.write(to: dataFileURL, options: .atomic)
        memoryCache = dict
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dataFileURL.path)

        // Ensure legacy raw key file is cleaned up if still present
        if FileManager.default.fileExists(atPath: legacyKeyFileURL.path) {
            try? FileManager.default.removeItem(at: legacyKeyFileURL)
        }
    }

    static func savePassword(_ password: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var dict = try loadAllUnsafe()
        dict[account] = password
        try persistUnsafe(dict)
    }

    static func loadPassword(account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return try? loadAllUnsafe()[account]
    }

    static func deletePassword(account: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var dict = try? loadAllUnsafe() else { return }
        dict.removeValue(forKey: account)
        try? persistUnsafe(dict)
    }
}
