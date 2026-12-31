import Foundation
import CryptoKit
import CommonCrypto
import AppKit

enum PrivatePinError: LocalizedError, Equatable {
    case invalidPinFormat
    case notConfigured
    case wrongPin(remainingAttempts: Int)
    case lockedOut(remainingSeconds: Int)
    case vaultCorrupted

    var errorDescription: String? {
        switch self {
        case .invalidPinFormat:
            return "请输入 4 位纯数字密码"
        case .notConfigured:
            return "尚未创建隐私空间"
        case .wrongPin(let remaining):
            if remaining > 0 {
                return "密码错误，还可尝试 \(remaining) 次"
            }
            return "密码错误次数过多，已进入冷却保护"
        case .lockedOut(let secs):
            return "尝试次数过多，请 \(secs) 秒后再试"
        case .vaultCorrupted:
            return "隐私空间密钥头损坏，无法解密"
        }
    }
}

/// In-memory cache for decrypted private thumbnails. Purged immediately on lock.
final class PrivateThumbnailCache {
    static let shared = PrivateThumbnailCache()
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 250
        cache.totalCostLimit = 64 * 1024 * 1024 // 64 MB cap for pre-decoded private thumbnails
    }

    func image(forPath path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    func store(_ image: NSImage, forPath path: String) {
        let rep = image.representations.first
        let cost = max(1, (rep?.pixelsWide ?? Int(image.size.width)) * (rep?.pixelsHigh ?? Int(image.size.height)) * 4)
        cache.setObject(image, forKey: path as NSString, cost: cost)
    }

    func remove(forPath path: String) {
        cache.removeObject(forKey: path as NSString)
        WebThumbnailByteCache.shared.remove(forPath: path, isPrivate: true)
    }

    func clear() {
        cache.removeAllObjects()
        WebThumbnailByteCache.shared.clear(isPrivate: true)
    }
}

/// Hardware-bound, 4-digit PIN protected Private Space vault.
/// - Isolated on disk under `~/Library/Application Support/Lumina/.private/` (POSIX 0700).
/// - Random 256-bit `PrivateMasterKey` sealed with `PBKDF2-HMAC-SHA256(pin + IOPlatformUUID, salt, 300_000)`.
/// - Progressive lockout cooldown persisted on disk (survives app restarts).
/// - No Touch ID; auto-locks whenever app terminates or user taps Lock (`⌘⇧L`).
/// - Strictly silent: zero console logging of private filenames, hosts, or paths.
final class PrivateSpaceManager: ObservableObject {
    static let shared = PrivateSpaceManager()

    private struct VaultHeader: Codable {
        let version: Int
        let iterations: UInt32
        let saltBase64: String
        let sealedMasterKeyBase64: String
        var failedAttempts: Int
        var cooldownUntil: Double?
    }

    private let lockObj = NSRecursiveLock()
    private var masterKey: SymmetricKey?
    /// Monotonically incremented on every lock / reset so in-flight background decrypts never re-populate RAM caches after lock.
    private var sessionGeneration: UInt64 = 1

    /// Returns the active private session generation iff currently unlocked (thread-safe, synchronous).
    func currentSessionGeneration() -> UInt64? {
        lockObj.lock()
        defer { lockObj.unlock() }
        return masterKey != nil ? sessionGeneration : nil
    }

    /// Atomically verifies the Private Space is still unlocked on the exact same session generation.
    func isSessionValid(generation: UInt64) -> Bool {
        lockObj.lock()
        defer { lockObj.unlock() }
        return masterKey != nil && sessionGeneration == generation
    }

    /// Serialize the final SQLite write with lock/reset. Never wait for a DB queue inside this closure.
    func withSession<T>(generation: UInt64, _ body: () throws -> T) throws -> T {
        lockObj.lock()
        defer { lockObj.unlock() }
        guard masterKey != nil, generation == sessionGeneration else { throw CancellationError() }
        return try body()
    }

    let privateRootDirectory: URL
    let privateThumbnailsDirectory: URL
    let privateSubtitlesDirectory: URL
    let privateTempSubtitlesDirectory: URL
    private let headerURL: URL
    private let credentialsURL: URL

    @Published private(set) var isUnlocked: Bool = false
    @Published private(set) var isConfigured: Bool = false

    private static let kdfIterations: UInt32 = 300_000
    private static let maxAttemptsBeforeCooldown = 5

    private init() {
        let base = DatabaseManager.shared.appSupportDirectory
        self.privateRootDirectory = base.appendingPathComponent(".private", isDirectory: true)
        self.privateThumbnailsDirectory = privateRootDirectory.appendingPathComponent("thumbs", isDirectory: true)
        self.privateSubtitlesDirectory = privateRootDirectory.appendingPathComponent("subs", isDirectory: true)
        self.privateTempSubtitlesDirectory = privateRootDirectory.appendingPathComponent("tmp_subs", isDirectory: true)
        self.headerURL = privateRootDirectory.appendingPathComponent(".vault_header.enc")
        self.credentialsURL = privateRootDirectory.appendingPathComponent(".credentials.enc")
        self.isConfigured = FileManager.default.fileExists(atPath: headerURL.path)
    }

    /// Re-checks disk state (useful for unit tests).
    func refreshConfiguredState() {
        let exists = FileManager.default.fileExists(atPath: headerURL.path)
        if Thread.isMainThread {
            isConfigured = exists
        } else {
            DispatchQueue.main.async { self.isConfigured = exists }
        }
    }

    // MARK: - Setup / Unlock / Lock / Change PIN / Reset

    static func isValidPin(_ pin: String) -> Bool {
        pin.count == 4 && pin.allSatisfy(\.isNumber)
    }

    func remainingCooldownSeconds() -> Int {
        lockObj.lock()
        defer { lockObj.unlock() }
        guard let header = readHeaderUnsafe(),
              let until = header.cooldownUntil else { return 0 }
        let rem = Int(ceil(until - Date().timeIntervalSince1970))
        return max(0, rem)
    }

    /// Creates a brand-new isolated Private Space protected by a 4-digit PIN and unlocks it immediately.
    func setupNewSpace(pin: String) throws {
        guard Self.isValidPin(pin) else { throw PrivatePinError.invalidPinFormat }
        lockObj.lock()
        defer { lockObj.unlock() }

        ensureDirectoriesUnsafe()

        let newMaster = SymmetricKey(size: .bits256)
        var saltBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes)
        let salt = Data(saltBytes)

        let kek = deriveKEK(pin: pin, salt: salt, iterations: Self.kdfIterations)
        let masterData = newMaster.withUnsafeBytes { Data($0) }
        guard let sealed = try? AES.GCM.seal(masterData, using: kek).combined else {
            throw PrivatePinError.vaultCorrupted
        }

        let header = VaultHeader(
            version: 1,
            iterations: Self.kdfIterations,
            saltBase64: salt.base64EncodedString(),
            sealedMasterKeyBase64: sealed.base64EncodedString(),
            failedAttempts: 0,
            cooldownUntil: nil
        )
        try writeHeaderUnsafe(header)

        self.masterKey = newMaster
        publishState(configured: true, unlocked: true)
    }

    /// Verifies the 4-digit PIN with persistent progressive cooldown and unlocks the Private Space in RAM.
    func unlock(pin: String) throws {
        guard Self.isValidPin(pin) else { throw PrivatePinError.invalidPinFormat }
        lockObj.lock()
        defer { lockObj.unlock() }

        guard var header = readHeaderUnsafe() else {
            throw PrivatePinError.notConfigured
        }

        let now = Date().timeIntervalSince1970
        if let until = header.cooldownUntil, until > now {
            throw PrivatePinError.lockedOut(remainingSeconds: Int(ceil(until - now)))
        }

        guard let salt = Data(base64Encoded: header.saltBase64),
              let sealedBlob = Data(base64Encoded: header.sealedMasterKeyBase64),
              let sealedBox = try? AES.GCM.SealedBox(combined: sealedBlob) else {
            throw PrivatePinError.vaultCorrupted
        }

        let kek = deriveKEK(pin: pin, salt: salt, iterations: header.iterations)
        do {
            let rawMaster = try AES.GCM.open(sealedBox, using: kek)
            self.masterKey = SymmetricKey(data: rawMaster)
            if header.failedAttempts > 0 || header.cooldownUntil != nil {
                header.failedAttempts = 0
                header.cooldownUntil = nil
                try? writeHeaderUnsafe(header)
            }
            ensureDirectoriesUnsafe()
            publishState(configured: true, unlocked: true)
        } catch {
            header.failedAttempts += 1
            let remAttempts = Self.maxAttemptsBeforeCooldown - header.failedAttempts
            if header.failedAttempts >= Self.maxAttemptsBeforeCooldown {
                let over = header.failedAttempts - Self.maxAttemptsBeforeCooldown
                let cooldownSec: Double = over == 0 ? 30 : (over == 1 ? 60 : 120)
                header.cooldownUntil = now + cooldownSec
                try? writeHeaderUnsafe(header)
                throw PrivatePinError.lockedOut(remainingSeconds: Int(cooldownSec))
            } else {
                try? writeHeaderUnsafe(header)
                throw PrivatePinError.wrongPin(remainingAttempts: max(0, remAttempts))
            }
        }
    }

    /// Re-wraps the existing `PrivateMasterKey` under a new 4-digit PIN (zero re-encryption of DB or thumbnails!).
    func changePin(oldPin: String, newPin: String) throws {
        guard Self.isValidPin(oldPin), Self.isValidPin(newPin) else {
            throw PrivatePinError.invalidPinFormat
        }
        lockObj.lock()
        defer { lockObj.unlock() }

        try unlock(pin: oldPin)
        guard let currentMaster = self.masterKey else { throw PrivatePinError.notConfigured }

        var saltBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes)
        let salt = Data(saltBytes)
        let newKEK = deriveKEK(pin: newPin, salt: salt, iterations: Self.kdfIterations)
        let masterData = currentMaster.withUnsafeBytes { Data($0) }
        guard let sealed = try? AES.GCM.seal(masterData, using: newKEK).combined else {
            throw PrivatePinError.vaultCorrupted
        }

        let header = VaultHeader(
            version: 1,
            iterations: Self.kdfIterations,
            saltBase64: salt.base64EncodedString(),
            sealedMasterKeyBase64: sealed.base64EncodedString(),
            failedAttempts: 0,
            cooldownUntil: nil
        )
        try writeHeaderUnsafe(header)
    }

    /// Immediately locks the Private Space, destroys RAM key material, clears thumbnail cache, and shreds temp subtitles.
    func lock() {
        lockObj.lock()
        sessionGeneration &+= 1
        masterKey = nil
        privateCredentialsCache = nil
        shredTempSubtitlesUnsafe()
        lockObj.unlock()

        DatabaseManager.progressWrites.async { PlaybackClaims.shared.clear(isPrivate: true) }
        PrivateThumbnailCache.shared.clear()
        SeekThumbnailService.shared.purgePrivateCache()
        SubtitleService.purgePrivateCache()
        SMBStreamingServer.shared.purgePrivateTargets()
        NFSClient.clearVersionCache()
        publishState(configured: FileManager.default.fileExists(atPath: headerURL.path), unlocked: false)
    }

    /// Permanently erases `.private/` (used when user forgets PIN and confirms reset). Does NOT touch normal library.
    func resetAndEraseSpace() {
        lockObj.lock()
        sessionGeneration &+= 1
        masterKey = nil
        privateCredentialsCache = nil
        try? FileManager.default.removeItem(at: privateRootDirectory)
        lockObj.unlock()

        DatabaseManager.progressWrites.async { PlaybackClaims.shared.clear(isPrivate: true) }
        PrivateThumbnailCache.shared.clear()
        SeekThumbnailService.shared.purgePrivateCache()
        SubtitleService.purgePrivateCache()
        SMBStreamingServer.shared.purgePrivateTargets()
        NFSClient.clearVersionCache()
        publishState(configured: false, unlocked: false)
    }

    // MARK: - Private Data Encryption (Strings, Thumbnails, Credentials)

    private static let stringPrefix = "prv:v1:"

    func encryptString(_ plain: String) throws -> String {
        guard let combined = encryptData(Data(plain.utf8)) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return Self.stringPrefix + combined.base64EncodedString()
    }

    func decryptString(_ stored: String) -> String {
        guard !stored.isEmpty else { return "" }
        guard stored.hasPrefix(Self.stringPrefix) else { return stored }
        lockObj.lock()
        let key = masterKey
        lockObj.unlock()
        guard let key else { return "" }
        let b64 = String(stored.dropFirst(Self.stringPrefix.count))
        guard let raw = Data(base64Encoded: b64),
              let box = try? AES.GCM.SealedBox(combined: raw),
              let plain = try? AES.GCM.open(box, using: key),
              let str = String(data: plain, encoding: .utf8) else {
            return ""
        }
        return str
    }

    func encryptOptionalString(_ plain: String?) throws -> String? {
        guard let plain else { return nil }
        return try encryptString(plain)
    }

    func decryptOptionalString(_ stored: String?) -> String? {
        guard let stored else { return nil }
        return decryptString(stored)
    }

    func encryptData(_ data: Data) -> Data? {
        lockObj.lock()
        let key = masterKey
        lockObj.unlock()
        guard let key else { return nil }
        return try? AES.GCM.seal(data, using: key).combined
    }

    func decryptData(_ data: Data) -> Data? {
        lockObj.lock()
        let key = masterKey
        lockObj.unlock()
        guard let key,
              let box = try? AES.GCM.SealedBox(combined: data) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }

    func writeEncryptedThumbnail(_ jpegData: Data, itemId: UUID) -> String? {
        guard let enc = encryptData(jpegData) else { return nil }
        ensureDirectoriesUnsafe()
        let outURL = privateThumbnailsDirectory.appendingPathComponent("\(itemId.uuidString).enc")
        do {
            try enc.write(to: outURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outURL.path)
            return outURL.path
        } catch {
            return nil
        }
    }

    func loadDecryptedThumbnail(at path: String, generation gen: UInt64) -> NSImage? {
        lockObj.lock()
        guard masterKey != nil, sessionGeneration == gen else { lockObj.unlock(); return nil }
        let cached = PrivateThumbnailCache.shared.image(forPath: path)
        lockObj.unlock()
        if let cached { return cached }
        guard let raw = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plain = decryptData(raw),
              let img = ThumbnailMemoryCache.decodeEagerly(fromData: plain) else {
            return nil
        }
        // Re-verify session generation atomically under lock so a concurrent `lock()` cannot be re-populated!
        lockObj.lock()
        let stillValid = (masterKey != nil && sessionGeneration == gen)
        if stillValid {
            PrivateThumbnailCache.shared.store(img, forPath: path)
        }
        lockObj.unlock()
        return stillValid ? img : nil
    }

    // MARK: - Isolated Private Credential Vault (RAM-cached while unlocked, zeroed on lock)

    private var privateCredentialsCache: [String: String]?

    func savePrivatePassword(_ password: String, account: String, generation: UInt64? = nil) throws {
        lockObj.lock()
        defer { lockObj.unlock() }
        if let generation, generation != sessionGeneration { throw CancellationError() }
        guard let key = masterKey else { throw PrivatePinError.notConfigured }
        var map = try loadPrivateCredentialsUnsafe(using: key)
        map[account] = password
        let json = try JSONEncoder().encode(map)
        guard let sealed = try AES.GCM.seal(json, using: key).combined else {
            throw PrivatePinError.vaultCorrupted
        }
        ensureDirectoriesUnsafe()
        try sealed.write(to: credentialsURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credentialsURL.path)
        privateCredentialsCache = map
    }

    func loadPrivatePassword(account: String) -> String? {
        lockObj.lock()
        defer { lockObj.unlock() }
        guard let key = masterKey else { return nil }
        return try? loadPrivateCredentialsUnsafe(using: key)[account]
    }

    func deletePrivatePassword(account: String, generation: UInt64? = nil) {
        lockObj.lock()
        defer { lockObj.unlock() }
        if let generation, generation != sessionGeneration { return }
        guard let key = masterKey else { return }
        guard var map = try? loadPrivateCredentialsUnsafe(using: key) else { return }
        map.removeValue(forKey: account)
        if let json = try? JSONEncoder().encode(map),
           let sealed = try? AES.GCM.seal(json, using: key).combined {
            do {
                try sealed.write(to: credentialsURL, options: .atomic)
                privateCredentialsCache = map
            } catch { return }
        }
    }

    private func loadPrivateCredentialsUnsafe(using key: SymmetricKey) throws -> [String: String] {
        if let cached = privateCredentialsCache { return cached }
        let raw: Data
        do {
            raw = try Data(contentsOf: credentialsURL)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
        let box = try AES.GCM.SealedBox(combined: raw)
        let plain = try AES.GCM.open(box, using: key)
        let map = try JSONDecoder().decode([String: String].self, from: plain)
        privateCredentialsCache = map
        return map
    }

    // MARK: - Internal Helpers

    private func ensureDirectoriesUnsafe() {
        let fm = FileManager.default
        for dir in [privateRootDirectory, privateThumbnailsDirectory, privateSubtitlesDirectory, privateTempSubtitlesDirectory] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    private func shredTempSubtitlesUnsafe() {
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: privateTempSubtitlesDirectory, includingPropertiesForKeys: nil) {
            for url in files {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func readHeaderUnsafe() -> VaultHeader? {
        guard let data = try? Data(contentsOf: headerURL) else { return nil }
        return try? JSONDecoder().decode(VaultHeader.self, from: data)
    }

    private func writeHeaderUnsafe(_ header: VaultHeader) throws {
        ensureDirectoriesUnsafe()
        let data = try JSONEncoder().encode(header)
        try data.write(to: headerURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: headerURL.path)
    }

    private func deriveKEK(pin: String, salt: Data, iterations: UInt32) -> SymmetricKey {
        let hwUUID = KeychainService.hardwarePlatformUUID()
        let passwordData = Data("\(pin)|\(hwUUID)|lumina-private-v1".utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        passwordData.withUnsafeBytes { passRaw in
            salt.withUnsafeBytes { saltRaw in
                _ = CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passRaw.bindMemory(to: Int8.self).baseAddress,
                    passwordData.count,
                    saltRaw.bindMemory(to: UInt8.self).baseAddress,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &derived,
                    derived.count
                )
            }
        }
        return SymmetricKey(data: Data(derived))
    }

    private func publishState(configured: Bool, unlocked: Bool) {
        if Thread.isMainThread {
            self.isConfigured = configured
            self.isUnlocked = unlocked
        } else {
            DispatchQueue.main.async {
                self.isConfigured = configured
                self.isUnlocked = unlocked
            }
        }
    }
}
