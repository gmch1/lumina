import Foundation
import SQLite3

struct SavedSubtitle: Identifiable, Hashable, Codable {
    let id: UUID
    let itemId: UUID
    let fileName: String
    let localPath: String
    let language: String
    let provider: String
    let createdAt: Date
}

/// Centralizes the root data directory so XCTest runs ALWAYS use an isolated temporary directory
/// and can NEVER touch, mutate, or erase the user's real `~/Library/Application Support/Lumina` data.
enum AppDataPaths {
    static let isRunningUnitTests: Bool = {
        NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }()

    static let baseDirectory: URL = {
        let fm = FileManager.default
        let dir: URL
        if isRunningUnitTests {
            dir = fm.temporaryDirectory
                .resolvingSymlinksInPath()
                .appendingPathComponent("LuminaTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        } else {
            let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            dir = base.appendingPathComponent("Lumina", isDirectory: true)
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
}

final class DatabaseManager: @unchecked Sendable {
    static let shared: DatabaseManager = {
        return DatabaseManager(baseDirectory: AppDataPaths.baseDirectory, dbFileName: "lumina.sqlite", isPrivate: false)
    }()

    private struct EncryptedPlaybackPayload: Codable {
        let position: Double
        let isWatched: Bool
        let lastPlayedAt: Double?
    }

    struct ProbeUpdateBatchItem {
        let itemId: UUID
        let fingerprint: String
        let duration: Double
        let width: Int
        let height: Int
        let videoCodec: String?
        let audioCodec: String?
        let frameRate: Double?
        let hdrType: String?
        let thumbnailPath: String?
        let status: ProbeStatus
        let needsTimelineFix: Bool
        let timelineIssue: String?
        let capturedAt: Date?
        let cameraModel: String?
        var previousThumbnailPath: String? = nil

        func apply(to item: inout MediaItem) {
            guard item.id == itemId, item.fileFingerprint == fingerprint else { return }
            if status == .failed {
                item.probeStatus = .failed
                item.thumbnailVersion = 0
                return
            }
            item.duration = duration
            item.width = width
            item.height = height
            item.videoCodec = videoCodec
            item.audioCodec = audioCodec
            item.frameRate = frameRate
            item.hdrType = hdrType
            item.thumbnailPath = thumbnailPath
            item.probeStatus = status
            item.thumbnailVersion = status == .done ? AppVersions.thumbnailVersion : 0
            item.needsTimelineFix = needsTimelineFix
            item.timelineIssue = timelineIssue
            item.capturedAt = capturedAt
            item.cameraModel = cameraModel
        }
    }

    // Reused exclusively inside `self.queue.sync` (eliminates thousands of per-row allocator churns)
    private let jsonDecoder = JSONDecoder()
    private let jsonEncoder = JSONEncoder()

    // Mac heartbeats and explicit Mac/Web actions may use different SQLite handles.
    static let progressWrites = DispatchQueue(label: "com.lumina.library.progressWrite", qos: .utility)
    private let queue: DispatchQueue
    private var db: OpaquePointer?

    private let privateGeneration: UInt64?
    let isPrivate: Bool
    let appSupportDirectory: URL
    let thumbnailsDirectory: URL
    let subtitlesCacheDirectory: URL

    var currentSchemaVersion: Int32 {
        queue.sync { readUserVersionUnsafe() }
    }

    init(baseDirectory: URL, dbFileName: String, isPrivate: Bool) {
        self.isPrivate = isPrivate
        self.privateGeneration = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        self.queue = DispatchQueue(label: isPrivate ? "com.lumina.database.private" : "com.lumina.database", qos: .userInitiated)
        let fm = FileManager.default
        self.appSupportDirectory = baseDirectory
        self.thumbnailsDirectory = baseDirectory.appendingPathComponent(isPrivate ? "thumbs" : "Thumbnails", isDirectory: true)
        self.subtitlesCacheDirectory = baseDirectory.appendingPathComponent(isPrivate ? "subs" : "Subtitles", isDirectory: true)

        try? fm.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: thumbnailsDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: subtitlesCacheDirectory, withIntermediateDirectories: true)
        if isPrivate {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appSupportDirectory.path)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: thumbnailsDirectory.path)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: subtitlesCacheDirectory.path)
        }

        let dbURL = appSupportDirectory.appendingPathComponent(dbFileName)
        if sqlite3_open(dbURL.path, &db) != SQLITE_OK {
            if !isPrivate {
                print("[Database] Failed to open \(dbURL.path), falling back to in-memory SQLite")
            }
            if let bad = db {
                sqlite3_close(bad)
                db = nil
            }
            _ = sqlite3_open(":memory:", &db)
        } else {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbURL.path)
        }

        execute("PRAGMA busy_timeout = 5000;")
        execute("PRAGMA auto_vacuum = INCREMENTAL;")
        execute("PRAGMA journal_mode = WAL;")
        execute("PRAGMA synchronous = NORMAL;")
        execute("PRAGMA temp_store = MEMORY;")
        execute("PRAGMA foreign_keys = ON;")
        runMigrations()
        if isPrivate { migratePrivateBookmarksUnsafe() }
    }

    func close() {
        queue.sync {
            if let db {
                sqlite3_close(db)
                self.db = nil
            }
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    private static let bookmarkPrefix = Data("prv:bookmark:v1:".utf8)

    private func storedBookmark(_ data: Data?) throws -> Data? {
        guard isPrivate, let data else { return data }
        guard let sealed = PrivateSpaceManager.shared.encryptData(data) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return Self.bookmarkPrefix + sealed
    }

    private func decodedBookmark(_ data: Data?) -> Data? {
        guard isPrivate else { return data }
        guard let data, PrivateSpaceManager.shared.currentSessionGeneration() != nil else { return nil }
        guard data.starts(with: Self.bookmarkPrefix) else { return data } // Legacy row during schema upgrade.
        return PrivateSpaceManager.shared.decryptData(Data(data.dropFirst(Self.bookmarkPrefix.count)))
    }

    // Retry legacy rows on the next unlocked open if migration is interrupted.
    private func migratePrivateBookmarksUnsafe() {
        guard PrivateSpaceManager.shared.currentSessionGeneration() != nil else { return }
        transactionUnsafe {
            var read: OpaquePointer?
            var write: OpaquePointer?
            defer { sqlite3_finalize(read); sqlite3_finalize(write) }
            let query = "SELECT id, bookmark_data FROM media_sources WHERE bookmark_data IS NOT NULL"
            let update = "UPDATE media_sources SET bookmark_data = ? WHERE id = ?"
            guard sqlite3_prepare_v2(db, query, -1, &read, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(db, update, -1, &write, nil) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
            var rows: [(String, Data)] = []
            while true {
                let rc = sqlite3_step(read)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW, let id = columnText(read, 0), let data = columnBlob(read, 1)
                else { throw CocoaError(.fileReadCorruptFile) }
                if !data.starts(with: Self.bookmarkPrefix) { rows.append((id, data)) }
            }
            for (id, data) in rows {
                sqlite3_reset(write)
                bindOptionalBlob(write, 1, try storedBookmark(data))
                bindText(write, 2, id)
                try stepWrite(write)
            }
        }
    }

    private func authorizedWrite<T>(_ body: () throws -> T) throws -> T {
        guard db != nil else { throw CocoaError(.fileWriteUnknown) }
        guard isPrivate else { return try body() }
        guard let privateGeneration else { throw CancellationError() }
        return try PrivateSpaceManager.shared.withSession(generation: privateGeneration, body)
    }

    private func stepWrite(_ stmt: OpaquePointer?) throws {
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }

    @discardableResult
    private func transactionUnsafe(_ body: () throws -> Void) -> Bool {
        guard let db, sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return false }
        do {
            try body()
            let rc = try authorizedWrite { sqlite3_exec(db, "COMMIT", nil, nil, nil) }
            if rc == SQLITE_OK { return true }
        } catch {
            // Roll back both SQL and encryption failures.
        }
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        return false
    }

    // MARK: - Space-Aware Field Encryption Helpers

    private func encSensitive(_ plain: String) throws -> String {
        isPrivate ? try PrivateSpaceManager.shared.encryptString(plain) : KeychainService.encryptField(plain)
    }

    private func decSensitive(_ stored: String) -> String {
        isPrivate ? PrivateSpaceManager.shared.decryptString(stored) : KeychainService.decryptField(stored)
    }

    private func encOptSensitive(_ plain: String?) throws -> String? {
        isPrivate ? try PrivateSpaceManager.shared.encryptOptionalString(plain) : KeychainService.encryptOptionalField(plain)
    }

    private func decOptSensitive(_ stored: String?) -> String? {
        isPrivate ? PrivateSpaceManager.shared.decryptOptionalString(stored) : KeychainService.decryptOptionalField(stored)
    }

    /// Encrypts display/path metadata strictly in Private Space; leaves plaintext in Normal Space for fast indexing.
    private func encPrivateOnly(_ plain: String) throws -> String {
        isPrivate ? try PrivateSpaceManager.shared.encryptString(plain) : plain
    }

    private func decPrivateOnly(_ stored: String) -> String {
        isPrivate ? PrivateSpaceManager.shared.decryptString(stored) : stored
    }

    private func encOptPrivateOnly(_ plain: String?) throws -> String? {
        guard let plain else { return nil }
        return isPrivate ? try PrivateSpaceManager.shared.encryptString(plain) : plain
    }

    private func decOptPrivateOnly(_ stored: String?) -> String? {
        guard let stored else { return nil }
        return isPrivate ? PrivateSpaceManager.shared.decryptString(stored) : stored
    }

    // MARK: - Versioned Schema Migrations (PRAGMA user_version + schema_migrations)

    private func runMigrations() {
        execute("""
        CREATE TABLE IF NOT EXISTS schema_migrations (
            version INTEGER PRIMARY KEY,
            description TEXT NOT NULL,
            app_version TEXT NOT NULL,
            applied_at REAL NOT NULL
        );
        """)

        let current = readUserVersionUnsafe()

        guard current < AppVersions.databaseSchemaVersion else { return }
        let migrated = transactionUnsafe {
            if current < 1 {
                try migrateToV1Unsafe()
                try recordMigrationUnsafe(version: 1, description: "Initial media_sources and media_items schema")
            }
            if current < 2 {
                try migrateToV2Unsafe()
                try recordMigrationUnsafe(version: 2, description: "Add scraper/thumbnail versions, fingerprints, and AES-256-GCM encrypted playback/source fields")
            }
            if current < 3 {
                try migrateToV3Unsafe()
                try recordMigrationUnsafe(version: 3, description: "Add MP4 B-frame missing-ctts timeline anomaly detection flags")
            }
            if current < 4 {
                try migrateToV4Unsafe()
                try recordMigrationUnsafe(version: 4, description: "Add library content_type, photo EXIF metadata, and saved_subtitles table")
            }
            if current < 5 {
                try migrateToV5Unsafe()
                try recordMigrationUnsafe(version: 5, description: "Add WebDAV, FTPS, FTP, and NFS protocol TLS flags on media_sources")
            }
            if current < 6 {
                try migrateToV6Unsafe()
                try recordMigrationUnsafe(version: 6, description: "Drop redundant idx_items_source and unused idx_items_played indexes to cut SSD write amplification")
            }
            // Backfill only after all columns used by the current row decoders exist.
            if current < 2 { try backfillLegacyRowsUnsafe() }
            try executeMigrationSQL("PRAGMA user_version = \(AppVersions.databaseSchemaVersion);")
        }
        if migrated && current > 0 && scalarInt64Unsafe("PRAGMA auto_vacuum;") != 2 {
            execute("PRAGMA auto_vacuum = INCREMENTAL;")
            execute("VACUUM;")
        }
    }

    private func executeMigrationSQL(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    private func migrateToV6Unsafe() throws {
        // `UNIQUE(source_id, relative_path)` already provides an automatic leading-column index on `source_id`,
        // and `last_played_at` is stored encrypted inside `encrypted_playback` (plaintext column is always NULL).
        try executeMigrationSQL("DROP INDEX IF EXISTS idx_items_source;")
        try executeMigrationSQL("DROP INDEX IF EXISTS idx_items_played;")
    }

    private func migrateToV1Unsafe() throws {
        try executeMigrationSQL("""
        CREATE TABLE IF NOT EXISTS media_sources (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            kind TEXT NOT NULL,
            local_path TEXT,
            bookmark_data BLOB,
            smb_host TEXT,
            smb_port INTEGER NOT NULL DEFAULT 445,
            smb_share TEXT,
            smb_subpath TEXT NOT NULL DEFAULT '',
            smb_username TEXT,
            keychain_account TEXT,
            created_at REAL NOT NULL,
            last_scanned_at REAL
        );
        """)

        try executeMigrationSQL("""
        CREATE TABLE IF NOT EXISTS media_items (
            id TEXT PRIMARY KEY,
            source_id TEXT NOT NULL,
            relative_path TEXT NOT NULL,
            file_name TEXT NOT NULL,
            file_size INTEGER NOT NULL,
            modified_at REAL NOT NULL,
            title TEXT NOT NULL,
            secondary_title TEXT,
            year INTEGER,
            media_kind TEXT NOT NULL,
            series_name TEXT,
            series_key TEXT,
            season_number INTEGER,
            episode_number INTEGER,
            quality_tags TEXT NOT NULL DEFAULT '[]',
            duration REAL NOT NULL DEFAULT 0,
            width INTEGER NOT NULL DEFAULT 0,
            height INTEGER NOT NULL DEFAULT 0,
            video_codec TEXT,
            audio_codec TEXT,
            frame_rate REAL,
            hdr_type TEXT,
            thumbnail_path TEXT,
            probe_status TEXT NOT NULL DEFAULT 'pending',
            playback_position REAL NOT NULL DEFAULT 0,
            is_watched INTEGER NOT NULL DEFAULT 0,
            last_played_at REAL,
            added_at REAL NOT NULL,
            UNIQUE(source_id, relative_path),
            FOREIGN KEY(source_id) REFERENCES media_sources(id) ON DELETE CASCADE
        );
        """)

        try executeMigrationSQL("CREATE INDEX IF NOT EXISTS idx_items_source ON media_items(source_id);")
        try executeMigrationSQL("CREATE INDEX IF NOT EXISTS idx_items_series ON media_items(series_key);")
        try executeMigrationSQL("CREATE INDEX IF NOT EXISTS idx_items_played ON media_items(last_played_at);")
    }

    private func migrateToV2Unsafe() throws {
        let existingCols = tableColumnsUnsafe("media_items")
        if !existingCols.contains("scraper_version") {
            try executeMigrationSQL("ALTER TABLE media_items ADD COLUMN scraper_version INTEGER NOT NULL DEFAULT 1;")
        }
        if !existingCols.contains("thumbnail_version") {
            try executeMigrationSQL("ALTER TABLE media_items ADD COLUMN thumbnail_version INTEGER NOT NULL DEFAULT 1;")
        }
        if !existingCols.contains("file_fingerprint") {
            try executeMigrationSQL("ALTER TABLE media_items ADD COLUMN file_fingerprint TEXT NOT NULL DEFAULT '';")
        }
        if !existingCols.contains("encrypted_playback") {
            try executeMigrationSQL("ALTER TABLE media_items ADD COLUMN encrypted_playback TEXT;")
        }
    }

    private func backfillLegacyRowsUnsafe() throws {
        // Backfill fingerprints & encrypt existing plaintext playback history in place
        let itemsToMigrate = fetchAllItemsUnsafe()
        for var item in itemsToMigrate {
            if item.fileFingerprint.isEmpty {
                item.fileFingerprint = MediaItem.makeFingerprint(size: item.fileSize, modifiedAt: item.modifiedAt)
            }
            try saveItemUnsafe(item)
        }

        // Encrypt existing plaintext sensitive fields on media_sources (host, username, local_path)
        let sourcesToMigrate = fetchSourcesUnsafe()
        for src in sourcesToMigrate {
            try saveSourceUnsafe(src)
        }
    }

    private func migrateToV3Unsafe() throws {
        let existingCols = tableColumnsUnsafe("media_items")
        if !existingCols.contains("needs_timeline_fix") {
            try executeMigrationSQL("ALTER TABLE media_items ADD COLUMN needs_timeline_fix INTEGER NOT NULL DEFAULT 0;")
        }
        if !existingCols.contains("timeline_issue") {
            try executeMigrationSQL("ALTER TABLE media_items ADD COLUMN timeline_issue TEXT;")
        }
    }

    private func migrateToV4Unsafe() throws {
        let srcCols = tableColumnsUnsafe("media_sources")
        if !srcCols.contains("content_type") {
            try executeMigrationSQL("ALTER TABLE media_sources ADD COLUMN content_type TEXT NOT NULL DEFAULT 'mixed';")
        }
        let itemCols = tableColumnsUnsafe("media_items")
        if !itemCols.contains("captured_at") {
            try executeMigrationSQL("ALTER TABLE media_items ADD COLUMN captured_at REAL;")
        }
        if !itemCols.contains("camera_model") {
            try executeMigrationSQL("ALTER TABLE media_items ADD COLUMN camera_model TEXT;")
        }
        try executeMigrationSQL("""
        CREATE TABLE IF NOT EXISTS saved_subtitles (
            id TEXT PRIMARY KEY,
            item_id TEXT NOT NULL,
            file_name TEXT NOT NULL,
            local_path TEXT NOT NULL,
            language TEXT NOT NULL DEFAULT '',
            provider TEXT NOT NULL DEFAULT 'local',
            created_at REAL NOT NULL,
            FOREIGN KEY(item_id) REFERENCES media_items(id) ON DELETE CASCADE
        );
        """)
        try executeMigrationSQL("CREATE INDEX IF NOT EXISTS idx_subs_item ON saved_subtitles(item_id);")
    }

    private func migrateToV5Unsafe() throws {
        let srcCols = tableColumnsUnsafe("media_sources")
        if !srcCols.contains("use_tls") {
            try executeMigrationSQL("ALTER TABLE media_sources ADD COLUMN use_tls INTEGER NOT NULL DEFAULT 1;")
        }
        if !srcCols.contains("allow_insecure_tls") {
            try executeMigrationSQL("ALTER TABLE media_sources ADD COLUMN allow_insecure_tls INTEGER NOT NULL DEFAULT 0;")
        }
    }

    private func tableColumnsUnsafe(_ table: String) -> Set<String> {
        var cols: Set<String> = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else { return cols }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = columnText(stmt, 1) {
                cols.insert(name)
            }
        }
        return cols
    }

    private func readUserVersionUnsafe() -> Int32 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt, 0) : 0
    }

    private func recordMigrationUnsafe(version: Int32, description: String) throws {
        let sql = "INSERT OR REPLACE INTO schema_migrations (version, description, app_version, applied_at) VALUES (?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, version)
        bindText(stmt, 2, description)
        bindText(stmt, 3, AppVersions.appVersion)
        sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        try stepWrite(stmt)
    }

    private func execute(_ sql: String) {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(errMsg)
            if !isPrivate {
                print("[DB] SQL error: \(msg)")
            }
        }
    }

    // MARK: - Sources

    func fetchSources() -> [MediaSource] {
        queue.sync { fetchSourcesUnsafe() }
    }

    private func fetchSourcesUnsafe() -> [MediaSource] {
        var results: [MediaSource] = []
        let sql = """
        SELECT id, name, kind, local_path, bookmark_data, smb_host, smb_port,
               smb_share, smb_subpath, smb_username, keychain_account, created_at, last_scanned_at, content_type,
               use_tls, allow_insecure_tls
        FROM media_sources ORDER BY created_at ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return results }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, 0),
                  let id = UUID(uuidString: idStr),
                  let name = columnText(stmt, 1),
                  let kindStr = columnText(stmt, 2),
                  let kind = SourceKind(rawValue: kindStr) else { continue }

            let ctStr = columnText(stmt, 13) ?? "mixed"
            let contentType = LibraryContentType(rawValue: ctStr) ?? .mixed
            let useTLS = sqlite3_column_type(stmt, 14) == SQLITE_NULL ? (kind == .webdav || kind == .ftps) : (sqlite3_column_int(stmt, 14) != 0)
            let allowInsecureTLS = sqlite3_column_type(stmt, 15) == SQLITE_NULL ? false : (sqlite3_column_int(stmt, 15) != 0)

            let source = MediaSource(
                id: id,
                name: decPrivateOnly(name),
                kind: kind,
                contentType: contentType,
                localPath: decOptSensitive(columnText(stmt, 3)),
                bookmarkData: decodedBookmark(columnBlob(stmt, 4)),
                smbHost: decOptSensitive(columnText(stmt, 5)),
                smbPort: Int(sqlite3_column_int(stmt, 6)),
                smbShare: decOptSensitive(columnText(stmt, 7)),
                smbSubpath: decSensitive(columnText(stmt, 8) ?? ""),
                smbUsername: decOptSensitive(columnText(stmt, 9)),
                keychainAccount: columnText(stmt, 10),
                useTLS: useTLS,
                allowInsecureTLS: allowInsecureTLS,
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11)),
                lastScannedAt: sqlite3_column_type(stmt, 12) == SQLITE_NULL
                    ? nil
                    : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))
            )
            results.append(source)
        }
        return results
    }

    @discardableResult
    func saveSource(_ source: MediaSource, expected: MediaSource? = nil) -> Bool {
        queue.sync {
            transactionUnsafe {
                try validateSourceUnsafe(expected, id: source.id, editing: true)
                try saveSourceUnsafe(source)
            }
        }
    }

    // Run inside BEGIN IMMEDIATE so another Mac/Web connection cannot delete or replace
    // the source between the comparison and the write.
    private func validateSourceUnsafe(_ expected: MediaSource?, id: UUID, editing: Bool) throws {
        guard let expected else { return }
        guard expected.id == id, let current = fetchSourcesUnsafe().first(where: { $0.id == id }),
              current.hasSameScanConfiguration(as: expected), !editing || current.name == expected.name
        else { throw CancellationError() }
    }

    /// Stage a changed password under a fresh account. Only the SQLite commit switches
    /// the active account. An aborted edit never overwrites the old credential.
    func persistRemoteSource(_ candidate: MediaSource, replacing previous: MediaSource?,
                             password: String, scan: ScanSnapshot? = nil) throws -> (source: MediaSource, retiredIDs: [UUID]) {
        try Task.checkCancellation()
        try candidate.validatePassword(password, replacing: previous)
        if let previous, !candidate.hasSameLocation(as: previous), scan?.skipped.isEmpty != true {
            throw NSError(domain: "LuminaSource", code: 409, userInfo: [
                NSLocalizedDescriptionKey: "新位置未能完整扫描，已保留原媒体库和连接设置"
            ])
        }
        var source = candidate
        let oldAccount = previous?.keychainAccount
        var staged: String?
        func discard(_ account: String) {
            if isPrivate {
                PrivateSpaceManager.shared.deletePrivatePassword(account: account, generation: privateGeneration)
            } else {
                KeychainService.deletePassword(account: account)
            }
        }
        if isPrivate {
            guard let privateGeneration, PrivateSpaceManager.shared.isSessionValid(generation: privateGeneration)
            else { throw CancellationError() }
        }
        if source.kind == .nfs {
            source.keychainAccount = nil
        } else if password.isEmpty {
            source.keychainAccount = oldAccount
        } else {
            let account = "\(source.kind.rawValue)-\(UUID().uuidString)"
            if isPrivate {
                try PrivateSpaceManager.shared.savePrivatePassword(password, account: account, generation: privateGeneration)
            } else {
                try KeychainService.savePassword(password, account: account)
            }
            staged = account
            source.keychainAccount = account
        }
        var retiredIDs: [UUID] = []
        let committed: Bool
        if let scan {
            committed = upsertScannedItems(sourceId: source.id, items: scan.items, scannedAt: Date(),
                                            saving: source, expected: previous, skipped: scan.skipped) { retiredIDs = $0 }
        } else {
            committed = saveSource(source, expected: previous)
        }
        guard committed else {
            if let staged { discard(staged) }
            throw NSError(domain: "LuminaSource", code: 409, userInfo: [
                NSLocalizedDescriptionKey: "媒体库已变更或保存失败，请刷新后重试"
            ])
        }
        if let oldAccount, oldAccount != source.keychainAccount { discard(oldAccount) }
        return (source, retiredIDs)
    }

    private func saveSourceUnsafe(_ source: MediaSource) throws {
        let sql = """
        INSERT INTO media_sources (
            id, name, kind, local_path, bookmark_data, smb_host, smb_port,
            smb_share, smb_subpath, smb_username, keychain_account, created_at, last_scanned_at, content_type,
            use_tls, allow_insecure_tls
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            kind = excluded.kind,
            local_path = excluded.local_path,
            bookmark_data = excluded.bookmark_data,
            smb_host = excluded.smb_host,
            smb_port = excluded.smb_port,
            smb_share = excluded.smb_share,
            smb_subpath = excluded.smb_subpath,
            smb_username = excluded.smb_username,
            keychain_account = excluded.keychain_account,
            last_scanned_at = excluded.last_scanned_at,
            content_type = excluded.content_type,
            use_tls = excluded.use_tls,
            allow_insecure_tls = excluded.allow_insecure_tls;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, source.id.uuidString)
        bindText(stmt, 2, try encPrivateOnly(source.name))
        bindText(stmt, 3, source.kind.rawValue)
        bindOptionalText(stmt, 4, try encOptSensitive(source.localPath))
        bindOptionalBlob(stmt, 5, try storedBookmark(source.bookmarkData))
        bindOptionalText(stmt, 6, try encOptSensitive(source.smbHost))
        sqlite3_bind_int(stmt, 7, Int32(source.smbPort))
        bindOptionalText(stmt, 8, try encOptSensitive(source.smbShare))
        bindText(stmt, 9, try encSensitive(source.smbSubpath))
        bindOptionalText(stmt, 10, try encOptSensitive(source.smbUsername))
        bindOptionalText(stmt, 11, source.keychainAccount)
        sqlite3_bind_double(stmt, 12, source.createdAt.timeIntervalSince1970)
        if let lastScanned = source.lastScannedAt {
            sqlite3_bind_double(stmt, 13, lastScanned.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, 13)
        }
        bindText(stmt, 14, source.contentType.rawValue)
        sqlite3_bind_int(stmt, 15, source.useTLS ? 1 : 0)
        sqlite3_bind_int(stmt, 16, source.allowInsecureTLS ? 1 : 0)
        try stepWrite(stmt)
    }

    /// Removes a media source AND synchronously cleans up all associated thumbnails,
    /// saved/cached subtitle files & directories, and reclaims SQLite disk space via VACUUM.
    /// Returns the deleted item UUIDs so callers can purge in-memory stream/preview caches.
    @discardableResult
    func deleteSource(id: UUID) -> [UUID] {
        deleteSource(id: id, expected: nil) ?? []
    }

    func deleteSource(id: UUID, expected: MediaSource?) -> [UUID]? {
        queue.sync {
            var itemIds: [UUID] = []
            var thumbPaths: [String] = []
            var subPaths: [String] = []
            var account: String?
            let committed = transactionUnsafe {
                guard let current = fetchSourcesUnsafe().first(where: { $0.id == id }),
                      expected?.hasSameScanConfiguration(as: current) != false else { throw CancellationError() }
                account = current.keychainAccount
                itemIds = fetchItemIdsUnsafe(sourceId: id)
                thumbPaths = fetchThumbnailPathsUnsafe(sourceId: id)
                subPaths = fetchSubtitlePathsUnsafe(sourceId: id)
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                let sql = "DELETE FROM media_sources WHERE id = ?;"
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw CocoaError(.fileWriteUnknown)
                }
                bindText(stmt, 1, id.uuidString)
                try stepWrite(stmt)
                guard sqlite3_changes(db) == 1 else { throw CocoaError(.fileWriteUnknown) }
            }
            guard committed else { return nil }
            if let account {
                if isPrivate {
                    PrivateSpaceManager.shared.deletePrivatePassword(account: account, generation: privateGeneration)
                } else {
                    KeychainService.deletePassword(account: account)
                }
            }
            let fm = FileManager.default
            for p in thumbPaths {
                try? fm.removeItem(atPath: p)
            }
            for p in subPaths {
                try? fm.removeItem(atPath: p)
            }
            removeSubtitleDirectories(itemIds)
            vacuumDatabaseIfNeededUnsafe(force: false)
            return itemIds
        }
    }

    private func removeSubtitleDirectories(_ itemIds: [UUID]) {
        let fm = FileManager.default
        for itemId in itemIds {
            let subDir = subtitlesCacheDirectory.appendingPathComponent(itemId.uuidString, isDirectory: true)
            try? fm.removeItem(at: subDir)
            if isPrivate {
                let tmpSubDir = PrivateSpaceManager.shared.privateTempSubtitlesDirectory
                    .appendingPathComponent(itemId.uuidString, isDirectory: true)
                try? fm.removeItem(at: tmpSubDir)
            }
        }
    }

    /// Permanently removes specific media items from SQLite along with their cached thumbnails
    /// and saved/temp subtitle files. Returns deleted thumbnail file paths for RAM cache eviction.
    @discardableResult
    func deleteItems(ids: [UUID]) -> [String] {
        guard !ids.isEmpty else { return [] }
        return queue.sync {
            let fm = FileManager.default
            var removedThumbs: [String] = []
            var removedSubPaths: [String] = []

            let committed = transactionUnsafe {
                let selectThumbSQL = "SELECT thumbnail_path FROM media_items WHERE id = ?;"
                let selectSubSQL = "SELECT local_path FROM saved_subtitles WHERE item_id = ?;"
                let deleteItemSQL = "DELETE FROM media_items WHERE id = ?;"

                var thumbStmt: OpaquePointer?
                var subStmt: OpaquePointer?
                var delStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, selectThumbSQL, -1, &thumbStmt, nil) == SQLITE_OK,
                      sqlite3_prepare_v2(db, selectSubSQL, -1, &subStmt, nil) == SQLITE_OK,
                      sqlite3_prepare_v2(db, deleteItemSQL, -1, &delStmt, nil) == SQLITE_OK else {
                    if thumbStmt != nil { sqlite3_finalize(thumbStmt) }
                    if subStmt != nil { sqlite3_finalize(subStmt) }
                    if delStmt != nil { sqlite3_finalize(delStmt) }
                    throw CocoaError(.fileWriteUnknown)
                }
                defer {
                    sqlite3_finalize(thumbStmt)
                    sqlite3_finalize(subStmt)
                    sqlite3_finalize(delStmt)
                }

                for id in ids {
                    let idStr = id.uuidString

                    sqlite3_reset(thumbStmt)
                    sqlite3_clear_bindings(thumbStmt)
                    bindText(thumbStmt, 1, idStr)
                    if sqlite3_step(thumbStmt) == SQLITE_ROW, let p = columnText(thumbStmt, 0) {
                        let resolved = decPrivateOnly(p)
                        if !resolved.isEmpty { removedThumbs.append(resolved) }
                    }

                    sqlite3_reset(subStmt)
                    sqlite3_clear_bindings(subStmt)
                    bindText(subStmt, 1, idStr)
                    while sqlite3_step(subStmt) == SQLITE_ROW {
                        if let p = columnText(subStmt, 0) {
                            let resolved = decPrivateOnly(p)
                            if !resolved.isEmpty { removedSubPaths.append(resolved) }
                        }
                    }

                    sqlite3_reset(delStmt)
                    sqlite3_clear_bindings(delStmt)
                    bindText(delStmt, 1, idStr)
                    try stepWrite(delStmt)
                }
            }
            guard committed else { return [] }

            for p in removedThumbs {
                try? fm.removeItem(atPath: p)
            }
            for p in removedSubPaths {
                try? fm.removeItem(atPath: p)
            }
            removeSubtitleDirectories(ids)
            return removedThumbs
        }
    }

    private func fetchItemIdsUnsafe(sourceId: UUID) -> [UUID] {
        var ids: [UUID] = []
        let sql = "SELECT id FROM media_items WHERE source_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return ids }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sourceId.uuidString)
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let s = columnText(stmt, 0), let uuid = UUID(uuidString: s) {
                ids.append(uuid)
            }
        }
        return ids
    }

    private func fetchSubtitlePathsUnsafe(sourceId: UUID) -> [String] {
        var paths: [String] = []
        let sql = """
        SELECT s.local_path FROM saved_subtitles s
        INNER JOIN media_items m ON s.item_id = m.id
        WHERE m.source_id = ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return paths }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sourceId.uuidString)
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let path = columnText(stmt, 0) {
                paths.append(path)
            }
        }
        return paths
    }

    private func fetchThumbnailPathsUnsafe(sourceId: UUID) -> [String] {
        var paths: [String] = []
        let sql = "SELECT thumbnail_path FROM media_items WHERE source_id = ? AND thumbnail_path IS NOT NULL;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return paths }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sourceId.uuidString)
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let path = columnText(stmt, 0) {
                paths.append(path)
            }
        }
        return paths
    }

    // MARK: - Media Items (Incremental Fingerprint & Versioned Cache)

    private static let itemSelectColumns = """
        id, source_id, relative_path, file_name, file_size, modified_at,
        title, secondary_title, year, media_kind, series_name, series_key,
        season_number, episode_number, quality_tags,
        duration, width, height, video_codec, audio_codec, frame_rate,
        hdr_type, thumbnail_path, probe_status,
        playback_position, is_watched, last_played_at, added_at,
        scraper_version, thumbnail_version, file_fingerprint, encrypted_playback,
        needs_timeline_fix, timeline_issue, captured_at, camera_model
    """

    func fetchAllItems() -> [MediaItem] {
        queue.sync { fetchAllItemsUnsafe() }
    }

    func pendingItems(sourceId: UUID) -> [MediaItem] {
        queue.sync { fetchAllItemsUnsafe(pendingSource: sourceId) }
    }

    func itemCount(sourceId: UUID) -> Int {
        queue.sync {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = "SELECT count(*) FROM media_items WHERE source_id = ?"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            bindText(stmt, 1, sourceId.uuidString)
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }
    }

    private func fetchAllItemsUnsafe(pendingSource: UUID? = nil, outdated: Bool = false) -> [MediaItem] {
        var results: [MediaItem] = []
        var sql = "SELECT \(Self.itemSelectColumns) FROM media_items"
        if outdated { sql += " WHERE scraper_version < ?" }
        else if pendingSource != nil { sql += " WHERE source_id = ? AND probe_status = 'pending'" }
        if !outdated { sql += " ORDER BY added_at DESC" }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return results }
        defer { sqlite3_finalize(stmt) }
        if outdated { sqlite3_bind_int(stmt, 1, Int32(AppVersions.scraperVersion)) }
        else if let pendingSource { bindText(stmt, 1, pendingSource.uuidString) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = decodeItem(stmt) {
                results.append(item)
            }
        }
        return results
    }

    /// A failed or interrupted read must never be interpreted as an empty library.
    func allReferencedThumbnailPaths() -> Set<String>? {
        queue.sync {
            guard let db, let file = sqlite3_db_filename(db, "main"), file.pointee != 0 else { return nil }
            if isPrivate {
                guard let privateGeneration, PrivateSpaceManager.shared.isSessionValid(generation: privateGeneration)
                else { return nil }
            }
            var paths = Set<String>()
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = "SELECT thumbnail_path FROM media_items WHERE thumbnail_path IS NOT NULL;"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return paths }
                guard result == SQLITE_ROW, let path = columnText(stmt, 0) else { return nil }
                paths.insert(path)
            }
        }
    }

    func allSavedSubtitlePaths() -> Set<String> {
        queue.sync {
            var set: Set<String> = []
            let sql = "SELECT local_path FROM saved_subtitles;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return set }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let path = columnText(stmt, 0) {
                    set.insert(path)
                }
            }
            return set
        }
    }

    @discardableResult
    func clearAllThumbnailReferences() -> Bool {
        queue.sync {
            transactionUnsafe {
                let sql = """
                UPDATE media_items SET thumbnail_path = NULL, thumbnail_version = 0,
                    probe_status = CASE WHEN probe_status = 'downloading' THEN 'downloading' ELSE 'pending' END
                """
                guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            }
        }
    }

    static let clearHistorySQL = "UPDATE media_items SET playback_position = 0, is_watched = 0, last_played_at = NULL, encrypted_playback = NULL;"

    func clearAllPlaybackHistory() -> Bool {
        queue.sync {
            (try? authorizedWrite {
                sqlite3_exec(db, Self.clearHistorySQL, nil, nil, nil) == SQLITE_OK
            }) ?? false
        }
    }

    /// Reclaims unused SQLite pages without causing SSD write amplification.
    /// Full `VACUUM` rewrites the entire database (~2x DB size in WAL mode), so automatic maintenance uses
    /// lightweight `PRAGMA incremental_vacuum` + passive WAL checkpoint; full `VACUUM` runs only when `force == true`.
    func vacuumDatabase(force: Bool = false) {
        queue.sync {
            vacuumDatabaseIfNeededUnsafe(force: force)
        }
    }

    private func vacuumDatabaseIfNeededUnsafe(force: Bool) {
        guard db != nil else { return }
        execute("PRAGMA wal_checkpoint(PASSIVE);")
        if !force {
            if scalarInt64Unsafe("PRAGMA auto_vacuum;") == 2 && scalarInt64Unsafe("PRAGMA freelist_count;") > 0 {
                execute("PRAGMA incremental_vacuum(256);")
            }
            return
        }
        execute("PRAGMA wal_checkpoint(TRUNCATE);")
        execute("VACUUM;")
    }

    private func scalarInt64Unsafe(_ sql: String) -> Int64 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
    }

    /// Monotonic SQLite version combining `PRAGMA data_version` (external writers) and `sqlite3_total_changes` (local writes)
    /// for O(1) RAM snapshot cache validation without full-table scans.
    func currentDataVersion() -> Int64 {
        queue.sync {
            let dv = scalarInt64Unsafe("PRAGMA data_version;")
            let localChanges = db.map { Int64(sqlite3_total_changes($0)) } ?? 0
            return (dv << 32) ^ localChanges
        }
    }

    /// Re-parses filename metadata offline for items built with an older `scraper_version`.
    /// Never touches NAS or re-extracts thumbnails. Returns number of upgraded rows.
    @discardableResult
    func upgradeOutdatedScraperMetadata() -> Int {
        queue.sync {
            let items = fetchAllItemsUnsafe(outdated: true)
            guard !items.isEmpty else { return 0 }

            let sourceTypes = Dictionary(uniqueKeysWithValues: fetchSourcesUnsafe().map { ($0.id, $0.contentType) })

            let committed = transactionUnsafe {
                guard let saveStmt = prepareSaveItemStatementUnsafe() else { throw CocoaError(.fileWriteUnknown) }
                defer { sqlite3_finalize(saveStmt) }

                for var item in items {
                    let ct = sourceTypes[item.sourceId] ?? .mixed
                    let parsed = FilenameParser.parse(relativePath: item.relativePath, contentType: ct)
                    item.title = parsed.title
                    item.secondaryTitle = parsed.secondaryTitle
                    item.year = parsed.year
                    item.mediaKind = parsed.mediaKind
                    item.seriesName = parsed.seriesName
                    item.seriesKey = parsed.seriesKey
                    item.seasonNumber = parsed.seasonNumber
                    item.episodeNumber = parsed.episodeNumber
                    item.qualityTags = parsed.qualityTags
                    item.scraperVersion = AppVersions.scraperVersion
                    try executeSaveItemUnsafe(item, stmt: saveStmt)
                }
            }
            return committed ? items.count : 0
        }
    }

    @discardableResult
    func upsertScannedItems(sourceId: UUID, items: [MediaItem], scannedAt: Date? = nil,
                            saving source: MediaSource? = nil, expected: MediaSource? = nil,
                            skipped: Set<String> = [], forceRefresh: Bool = false,
                            retryFailed: Bool = false, onReplaced: ([UUID]) -> Void = { _ in }) -> Bool {
        queue.sync {
            var retiredIDs: [UUID] = []
            var obsoleteThumbnails: [String] = []
            let committed = transactionUnsafe {
                try validateSourceUnsafe(expected, id: sourceId, editing: source != nil)
                if let source {
                    guard source.id == sourceId else { throw CocoaError(.fileWriteUnknown) }
                    try saveSourceUnsafe(source)
                }
                let replacingRoot = source.map { expected?.hasSameLocation(as: $0) == false } ?? false
                let changed = try reconcileUnsafe(sourceId: sourceId, items: items, skipped: skipped, obsoleteThumbnails: &obsoleteThumbnails,
                                                  replacingRoot: replacingRoot, retiredIDs: &retiredIDs,
                                                  forceRefresh: forceRefresh, retryFailed: retryFailed)
                if let scannedAt {
                    let shouldPersistScanTime: Bool = {
                        if changed || source != nil || replacingRoot { return true }
                        var checkStmt: OpaquePointer?
                        defer { sqlite3_finalize(checkStmt) }
                        guard sqlite3_prepare_v2(db, "SELECT last_scanned_at FROM media_sources WHERE id = ?;", -1, &checkStmt, nil) == SQLITE_OK else {
                            return true
                        }
                        bindText(checkStmt, 1, sourceId.uuidString)
                        guard sqlite3_step(checkStmt) == SQLITE_ROW,
                              sqlite3_column_type(checkStmt, 0) != SQLITE_NULL else {
                            return true
                        }
                        return scannedAt.timeIntervalSince1970 - sqlite3_column_double(checkStmt, 0) >= 3600
                    }()
                    if shouldPersistScanTime {
                        var stmt: OpaquePointer?
                        defer { sqlite3_finalize(stmt) }
                        let sql = "UPDATE media_sources SET last_scanned_at = ? WHERE id = ?"
                        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        sqlite3_bind_double(stmt, 1, scannedAt.timeIntervalSince1970)
                        bindText(stmt, 2, sourceId.uuidString)
                        try stepWrite(stmt)
                        guard sqlite3_changes(db) == 1 else { throw CocoaError(.fileWriteUnknown) }
                    }
                }
            }
            if committed {
                for path in obsoleteThumbnails { try? FileManager.default.removeItem(atPath: path) }
                if !retiredIDs.isEmpty {
                    removeSubtitleDirectories(retiredIDs)
                    onReplaced(retiredIDs)
                }
            }
            return committed
        }
    }

    private func reconcileUnsafe(sourceId: UUID, items: [MediaItem], skipped: Set<String>, obsoleteThumbnails: inout [String],
                                 replacingRoot: Bool, retiredIDs: inout [UUID], forceRefresh: Bool, retryFailed: Bool) throws -> Bool {
        var changed = false
        try Task.checkCancellation()
        let generation = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        guard !isPrivate || generation != nil else { throw CocoaError(.fileWriteUnknown) }
        var existingMap: [String: MediaItem] = [:]
        let fetchSQL = "SELECT \(Self.itemSelectColumns) FROM media_items WHERE source_id = ?;"
        var fetchStmt: OpaquePointer?
        defer { sqlite3_finalize(fetchStmt) }
        guard sqlite3_prepare_v2(db, fetchSQL, -1, &fetchStmt, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
        bindText(fetchStmt, 1, sourceId.uuidString)
        while true {
            let rc = sqlite3_step(fetchStmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW, let item = decodeItem(fetchStmt), !item.relativePath.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            existingMap[item.relativePath] = item
        }

        // A different root is a new namespace. Remove its predecessor's index
        // inside the transaction and keep the freshly scanned IDs, even for identical paths.
        if replacingRoot {
            guard skipped.isEmpty, Set(existingMap.values.map(\.id)).isDisjoint(with: items.map(\.id))
            else { throw CocoaError(.fileWriteUnknown) }
        }
        let incomingPaths = Set(items.map(\.relativePath))
        guard incomingPaths.count == items.count, items.allSatisfy({ $0.sourceId == sourceId }) else { throw CocoaError(.fileWriteUnknown) }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "DELETE FROM media_items WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        for (path, old) in existingMap where replacingRoot || !incomingPaths.contains(path) {
            try Task.checkCancellation()
            if ScanSnapshot.protects(path, skipped: skipped) { continue }
            sqlite3_reset(stmt)
            bindText(stmt, 1, old.id.uuidString)
            try stepWrite(stmt)
            changed = true
            retiredIDs.append(old.id)
            if let thumb = old.thumbnailPath { obsoleteThumbnails.append(thumb) }
        }

        guard let saveStmt = prepareSaveItemStatementUnsafe() else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_finalize(saveStmt) }
        for var item in items {
            try Task.checkCancellation()
            let fp = MediaItem.makeFingerprint(size: item.fileSize, modifiedAt: item.modifiedAt)
            if !replacingRoot, let old = existingMap[item.relativePath] {
                let oldFp = old.fileFingerprint.isEmpty
                    ? MediaItem.makeFingerprint(size: old.fileSize, modifiedAt: old.modifiedAt)
                    : old.fileFingerprint
                let unchanged = (oldFp == fp)
                // A successful metadata probe can legitimately have no cover.
                // Retry absent covers on manual refresh, deleted covers on any scan.
                let thumbStillExists = old.thumbnailPath.map { FileManager.default.fileExists(atPath: $0) } ?? !retryFailed
                let isMarkedDownloading = (item.probeStatus == .downloading)
                let keepProbe = !forceRefresh && !isMarkedDownloading && unchanged && old.probeStatus == .done && thumbStillExists && old.thumbnailVersion >= AppVersions.thumbnailVersion
                // Keep `.failed` terminal for unchanged files so broken/unsupported media does NOT get re-probed & rewritten on every scan!
                let keepFailed = !forceRefresh && !retryFailed && !isMarkedDownloading && unchanged && old.probeStatus == .failed
                let nextStatus: ProbeStatus = isMarkedDownloading ? .downloading : (keepProbe ? .done : (keepFailed ? .failed : .pending))
                // Zero-write fast path: skip SQLite UPDATE entirely when file fingerprint, probe cache,
                // and parsed metadata are all identical (eliminates scan SSD write amplification!).
                let metadataIdentical = !forceRefresh && unchanged
                    && old.fileFingerprint == fp
                    && old.scraperVersion == AppVersions.scraperVersion
                    && old.probeStatus == nextStatus
                    && (keepProbe || keepFailed || (isMarkedDownloading && old.probeStatus == .downloading))
                    && old.fileName == item.fileName
                    && old.title == item.title
                    && old.secondaryTitle == item.secondaryTitle
                    && old.year == item.year
                    && old.mediaKind == item.mediaKind
                    && old.seriesName == item.seriesName
                    && old.seriesKey == item.seriesKey
                    && old.seasonNumber == item.seasonNumber
                    && old.episodeNumber == item.episodeNumber
                    && old.qualityTags == item.qualityTags
                if metadataIdentical {
                    continue
                }
                if !keepProbe, let thumb = old.thumbnailPath { obsoleteThumbnails.append(thumb) }
                item = MediaItem(
                    id: old.id,
                    sourceId: item.sourceId,
                    relativePath: item.relativePath,
                    fileName: item.fileName,
                    fileSize: item.fileSize,
                    modifiedAt: item.modifiedAt,
                    title: item.title,
                    secondaryTitle: item.secondaryTitle,
                    year: item.year,
                    mediaKind: item.mediaKind,
                    seriesName: item.seriesName,
                    seriesKey: item.seriesKey,
                    seasonNumber: item.seasonNumber,
                    episodeNumber: item.episodeNumber,
                    qualityTags: item.qualityTags,
                    duration: keepProbe ? old.duration : (unchanged && !isMarkedDownloading ? old.duration : 0),
                    width: keepProbe ? old.width : (unchanged && !isMarkedDownloading ? old.width : 0),
                    height: keepProbe ? old.height : (unchanged && !isMarkedDownloading ? old.height : 0),
                    videoCodec: keepProbe ? old.videoCodec : (unchanged && !isMarkedDownloading ? old.videoCodec : nil),
                    audioCodec: keepProbe ? old.audioCodec : (unchanged && !isMarkedDownloading ? old.audioCodec : nil),
                    frameRate: keepProbe ? old.frameRate : (unchanged && !isMarkedDownloading ? old.frameRate : nil),
                    hdrType: keepProbe ? old.hdrType : (unchanged && !isMarkedDownloading ? old.hdrType : nil),
                    thumbnailPath: keepProbe ? old.thumbnailPath : nil,
                    probeStatus: nextStatus,
                    needsTimelineFix: keepProbe ? old.needsTimelineFix : false,
                    timelineIssue: keepProbe ? old.timelineIssue : nil,
                    capturedAt: keepProbe ? old.capturedAt : item.capturedAt,
                    cameraModel: keepProbe ? old.cameraModel : item.cameraModel,
                    scraperVersion: AppVersions.scraperVersion,
                    thumbnailVersion: keepProbe ? old.thumbnailVersion : 0,
                    fileFingerprint: fp,
                    playbackPosition: old.playbackPosition,
                    isWatched: old.isWatched,
                    lastPlayedAt: old.lastPlayedAt,
                    addedAt: old.addedAt
                )
            } else {
                item.fileFingerprint = fp
                item.scraperVersion = AppVersions.scraperVersion
                item.thumbnailVersion = 0
            }
            try executeSaveItemUnsafe(item, stmt: saveStmt)
            changed = true
        }
        try Task.checkCancellation()
        if isPrivate && generation != PrivateSpaceManager.shared.currentSessionGeneration() {
            throw CancellationError()
        }
        return changed
    }

    /// Commits a batch of probe updates inside a single SQLite `BEGIN IMMEDIATE ... COMMIT` transaction
    /// to eliminate per-item WAL fsync write amplification during large library scans.
    @discardableResult
    func batchUpdateProbeResults(_ updates: [ProbeUpdateBatchItem]) -> Set<UUID>? {
        guard !updates.isEmpty else { return [] }
        return queue.sync {
            var written = Set<UUID>()
            let committed = transactionUnsafe {
                try Task.checkCancellation()
                let sql = """
                UPDATE media_items
                SET duration = ?, width = ?, height = ?, video_codec = ?, audio_codec = ?,
                    frame_rate = ?, hdr_type = ?, thumbnail_path = ?, probe_status = ?, thumbnail_version = ?,
                    needs_timeline_fix = ?, timeline_issue = ?, captured_at = ?, camera_model = ?
                WHERE id = ? AND file_fingerprint = ?;
                """
                let failedSQL = """
                UPDATE media_items SET probe_status = 'failed', thumbnail_version = 0
                WHERE id = ? AND file_fingerprint = ?;
                """
                var stmt: OpaquePointer?
                var failure: OpaquePointer?
                defer { sqlite3_finalize(stmt); sqlite3_finalize(failure) }
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
                      sqlite3_prepare_v2(db, failedSQL, -1, &failure, nil) == SQLITE_OK else {
                    throw CocoaError(.fileWriteUnknown)
                }
                for u in updates {
                    try Task.checkCancellation()
                    if u.status == .failed {
                        sqlite3_reset(failure)
                        bindText(failure, 1, u.itemId.uuidString)
                        bindText(failure, 2, u.fingerprint)
                        try stepWrite(failure)
                        if sqlite3_changes(db) == 1 { written.insert(u.itemId) }
                        continue
                    }
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_double(stmt, 1, u.duration)
                    sqlite3_bind_int(stmt, 2, Int32(u.width))
                    sqlite3_bind_int(stmt, 3, Int32(u.height))
                    bindOptionalText(stmt, 4, u.videoCodec)
                    bindOptionalText(stmt, 5, u.audioCodec)
                    if let fps = u.frameRate {
                        sqlite3_bind_double(stmt, 6, fps)
                    } else {
                        sqlite3_bind_null(stmt, 6)
                    }
                    bindOptionalText(stmt, 7, u.hdrType)
                    bindOptionalText(stmt, 8, u.thumbnailPath)
                    bindText(stmt, 9, u.status.rawValue)
                    sqlite3_bind_int(stmt, 10, Int32(u.status == .done ? AppVersions.thumbnailVersion : 0))
                    sqlite3_bind_int(stmt, 11, u.needsTimelineFix ? 1 : 0)
                    bindOptionalText(stmt, 12, try encOptPrivateOnly(u.timelineIssue))
                    if let capturedAt = u.capturedAt {
                        sqlite3_bind_double(stmt, 13, capturedAt.timeIntervalSince1970)
                    } else {
                        sqlite3_bind_null(stmt, 13)
                    }
                    bindOptionalText(stmt, 14, try encOptPrivateOnly(u.cameraModel))
                    bindText(stmt, 15, u.itemId.uuidString)
                    bindText(stmt, 16, u.fingerprint)
                    try stepWrite(stmt)
                    if sqlite3_changes(db) == 1 { written.insert(u.itemId) }
                }
                sqlite3_reset(stmt)
            }
            guard committed else { return nil }
            // Covers have per-attempt UUIDs. Only retire old paths after a successful switch.
            for update in updates where update.status != .failed {
                let unused = written.contains(update.itemId) ? update.previousThumbnailPath : update.thumbnailPath
                guard let unused, update.previousThumbnailPath != update.thumbnailPath else { continue }
                let url = URL(fileURLWithPath: unused)
                guard url.deletingLastPathComponent().standardizedFileURL.path == thumbnailsDirectory.standardizedFileURL.path,
                      UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                      url.pathExtension == (isPrivate ? "enc" : "jpg") else { continue }
                try? FileManager.default.removeItem(at: url)
            }
            return written
        }
    }

    /// Resets only `.failed` probe rows back to `.pending` for a source so manual "一键刮削" retries
    /// transient failures without wiping healthy `.done` thumbnails.
    func resetFailedProbeStatus(sourceId: UUID) {
        try? queue.sync {
            let sql = "UPDATE media_items SET probe_status = 'pending' WHERE source_id = ? AND probe_status = 'failed';"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, sourceId.uuidString)
            try authorizedWrite { try stepWrite(stmt) }
        }
    }

    @discardableResult
    func updateTimelineFix(itemId: UUID, fingerprint: String, needsFix: Bool, issue: String?) -> Bool {
        (try? queue.sync {
            let sql = "UPDATE media_items SET needs_timeline_fix = ?, timeline_issue = ? WHERE id = ? AND file_fingerprint = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, needsFix ? 1 : 0)
            bindOptionalText(stmt, 2, try encOptPrivateOnly(issue))
            bindText(stmt, 3, itemId.uuidString)
            bindText(stmt, 4, fingerprint)
            try authorizedWrite { try stepWrite(stmt) }
            return sqlite3_changes(db) == 1
        }) ?? false
    }

    // MARK: - Saved Subtitles

    func saveSubtitle(_ sub: SavedSubtitle) {
        try? queue.sync {
            let sql = """
            INSERT OR REPLACE INTO saved_subtitles (id, item_id, file_name, local_path, language, provider, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            bindText(stmt, 1, sub.id.uuidString)
            bindText(stmt, 2, sub.itemId.uuidString)
            bindText(stmt, 3, sub.fileName)
            bindText(stmt, 4, sub.localPath)
            bindText(stmt, 5, sub.language)
            bindText(stmt, 6, sub.provider)
            sqlite3_bind_double(stmt, 7, sub.createdAt.timeIntervalSince1970)
            try authorizedWrite { try stepWrite(stmt) }
        }
    }

    func fetchSavedSubtitles(itemId: UUID) -> [SavedSubtitle] {
        queue.sync {
            var out: [SavedSubtitle] = []
            let sql = "SELECT id, item_id, file_name, local_path, language, provider, created_at FROM saved_subtitles WHERE item_id = ? ORDER BY created_at DESC;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, itemId.uuidString)
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr),
                      let itemStr = columnText(stmt, 1), let iid = UUID(uuidString: itemStr),
                      let name = columnText(stmt, 2),
                      let path = columnText(stmt, 3) else { continue }
                if FileManager.default.fileExists(atPath: path) {
                    out.append(SavedSubtitle(
                        id: id,
                        itemId: iid,
                        fileName: name,
                        localPath: path,
                        language: columnText(stmt, 4) ?? "",
                        provider: columnText(stmt, 5) ?? "local",
                        createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
                    ))
                }
            }
            return out
        }
    }

    func fetchResumePosition(itemId: UUID, fingerprint: String) -> Double? {
        queue.sync { () -> Double? in
            let sql = "SELECT duration, playback_position, is_watched, encrypted_playback FROM media_items WHERE id = ? AND file_fingerprint = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, itemId.uuidString)
            bindText(stmt, 2, fingerprint)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            let duration = sqlite3_column_double(stmt, 0)
            var position = sqlite3_column_double(stmt, 1)
            var isWatched = sqlite3_column_int(stmt, 2) != 0
            if let encRaw = columnText(stmt, 3), let payload = decodeEncryptedPlayback(encRaw) {
                position = payload.position
                isWatched = payload.isWatched
            }
            let inProgress = position >= 10 && !isWatched && (duration <= 0 || (position / duration) < 0.94)
            return inProgress ? position : 0
        }
    }

    @discardableResult
    func updatePlaybackProgress(itemId: UUID, fingerprint: String, position: Double, duration: Double?,
                                isWatched: Bool, playedAt: Date) -> Bool {
        (try? queue.sync {
            let encrypted = try encodeEncryptedPlayback(position: position, isWatched: isWatched, lastPlayedAt: playedAt)
            let sql = """
            UPDATE media_items
            SET playback_position = 0, is_watched = 0, last_played_at = NULL,
                encrypted_playback = ?, duration = COALESCE(?, duration)
            WHERE id = ? AND file_fingerprint = ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, encrypted)
            if let duration, duration.isFinite, duration > 1 {
                sqlite3_bind_double(stmt, 2, duration)
            } else {
                sqlite3_bind_null(stmt, 2)
            }
            bindText(stmt, 3, itemId.uuidString)
            bindText(stmt, 4, fingerprint)
            try authorizedWrite { try stepWrite(stmt) }
            return sqlite3_changes(db) == 1
        }) ?? false
    }

    private func encodeEncryptedPlayback(position: Double, isWatched: Bool, lastPlayedAt: Date?) throws -> String {
        let payload = EncryptedPlaybackPayload(
            position: position,
            isWatched: isWatched,
            lastPlayedAt: lastPlayedAt?.timeIntervalSince1970
        )
        let jsonStr = String(decoding: try jsonEncoder.encode(payload), as: UTF8.self)
        return try encSensitive(jsonStr)
    }

    private func decodeEncryptedPlayback(_ raw: String?) -> EncryptedPlaybackPayload? {
        guard let raw, !raw.isEmpty else { return nil }
        let plain = decSensitive(raw)
        guard !plain.isEmpty, let data = plain.data(using: .utf8) else { return nil }
        return try? jsonDecoder.decode(EncryptedPlaybackPayload.self, from: data)
    }

    private func prepareSaveItemStatementUnsafe() -> OpaquePointer? {
        // Use ON CONFLICT(id) DO UPDATE instead of INSERT OR REPLACE so SQLite updates in-place
        // without DELETE+INSERT index churn or triggering ON DELETE CASCADE on saved_subtitles!
        let sql = """
        INSERT INTO media_items (
            id, source_id, relative_path, file_name, file_size, modified_at,
            title, secondary_title, year, media_kind, series_name, series_key,
            season_number, episode_number, quality_tags,
            duration, width, height, video_codec, audio_codec, frame_rate,
            hdr_type, thumbnail_path, probe_status,
            playback_position, is_watched, last_played_at, added_at,
            scraper_version, thumbnail_version, file_fingerprint, encrypted_playback,
            needs_timeline_fix, timeline_issue, captured_at, camera_model
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            source_id = excluded.source_id,
            relative_path = excluded.relative_path,
            file_name = excluded.file_name,
            file_size = excluded.file_size,
            modified_at = excluded.modified_at,
            title = excluded.title,
            secondary_title = excluded.secondary_title,
            year = excluded.year,
            media_kind = excluded.media_kind,
            series_name = excluded.series_name,
            series_key = excluded.series_key,
            season_number = excluded.season_number,
            episode_number = excluded.episode_number,
            quality_tags = excluded.quality_tags,
            duration = excluded.duration,
            width = excluded.width,
            height = excluded.height,
            video_codec = excluded.video_codec,
            audio_codec = excluded.audio_codec,
            frame_rate = excluded.frame_rate,
            hdr_type = excluded.hdr_type,
            thumbnail_path = excluded.thumbnail_path,
            probe_status = excluded.probe_status,
            playback_position = excluded.playback_position,
            is_watched = excluded.is_watched,
            last_played_at = excluded.last_played_at,
            added_at = excluded.added_at,
            scraper_version = excluded.scraper_version,
            thumbnail_version = excluded.thumbnail_version,
            file_fingerprint = excluded.file_fingerprint,
            encrypted_playback = excluded.encrypted_playback,
            needs_timeline_fix = excluded.needs_timeline_fix,
            timeline_issue = excluded.timeline_issue,
            captured_at = excluded.captured_at,
            camera_model = excluded.camera_model;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        return stmt
    }

    private func saveItemUnsafe(_ item: MediaItem) throws {
        guard let stmt = prepareSaveItemStatementUnsafe() else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_finalize(stmt) }
        try executeSaveItemUnsafe(item, stmt: stmt)
    }

    private func executeSaveItemUnsafe(_ item: MediaItem, stmt: OpaquePointer?) throws {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)

        bindText(stmt, 1, item.id.uuidString)
        bindText(stmt, 2, item.sourceId.uuidString)
        bindText(stmt, 3, try encPrivateOnly(item.relativePath))
        bindText(stmt, 4, try encPrivateOnly(item.fileName))
        sqlite3_bind_int64(stmt, 5, item.fileSize)
        sqlite3_bind_double(stmt, 6, item.modifiedAt.timeIntervalSince1970)
        bindText(stmt, 7, try encPrivateOnly(item.title))
        bindOptionalText(stmt, 8, try encOptPrivateOnly(item.secondaryTitle))
        bindOptionalInt(stmt, 9, item.year)
        bindText(stmt, 10, item.mediaKind.rawValue)
        bindOptionalText(stmt, 11, try encOptPrivateOnly(item.seriesName))
        bindOptionalText(stmt, 12, try encOptPrivateOnly(item.seriesKey))
        bindOptionalInt(stmt, 13, item.seasonNumber)
        bindOptionalInt(stmt, 14, item.episodeNumber)
        let tagsJSON = item.qualityTags.isEmpty ? "[]" : ((try? String(data: jsonEncoder.encode(item.qualityTags), encoding: .utf8)) ?? "[]")
        bindText(stmt, 15, tagsJSON)
        sqlite3_bind_double(stmt, 16, item.duration)
        sqlite3_bind_int(stmt, 17, Int32(item.width))
        sqlite3_bind_int(stmt, 18, Int32(item.height))
        bindOptionalText(stmt, 19, item.videoCodec)
        bindOptionalText(stmt, 20, item.audioCodec)
        if let fps = item.frameRate {
            sqlite3_bind_double(stmt, 21, fps)
        } else {
            sqlite3_bind_null(stmt, 21)
        }
        bindOptionalText(stmt, 22, item.hdrType)
        bindOptionalText(stmt, 23, item.thumbnailPath)
        bindText(stmt, 24, item.probeStatus.rawValue)

        // Plaintext playback columns zeroed at rest; real playback data stored in encrypted_playback
        sqlite3_bind_double(stmt, 25, 0)
        sqlite3_bind_int(stmt, 26, 0)
        sqlite3_bind_null(stmt, 27)
        sqlite3_bind_double(stmt, 28, item.addedAt.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 29, Int32(item.scraperVersion))
        sqlite3_bind_int(stmt, 30, Int32(item.thumbnailVersion))
        bindText(stmt, 31, item.fileFingerprint)

        let hasPlayback = item.playbackPosition > 0 || item.isWatched || item.lastPlayedAt != nil
        if hasPlayback {
            let enc = try encodeEncryptedPlayback(
                position: item.playbackPosition,
                isWatched: item.isWatched,
                lastPlayedAt: item.lastPlayedAt
            )
            bindText(stmt, 32, enc)
        } else {
            sqlite3_bind_null(stmt, 32)
        }
        sqlite3_bind_int(stmt, 33, item.needsTimelineFix ? 1 : 0)
        bindOptionalText(stmt, 34, try encOptPrivateOnly(item.timelineIssue))
        if let cap = item.capturedAt {
            sqlite3_bind_double(stmt, 35, cap.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, 35)
        }
        bindOptionalText(stmt, 36, try encOptPrivateOnly(item.cameraModel))

        try stepWrite(stmt)
    }

    private func decodeItem(_ stmt: OpaquePointer?) -> MediaItem? {
        guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr),
              let srcStr = columnText(stmt, 1), let sourceId = UUID(uuidString: srcStr),
              let relPath = columnText(stmt, 2),
              let fileName = columnText(stmt, 3),
              let title = columnText(stmt, 6),
              let kindStr = columnText(stmt, 9), let mediaKind = MediaKind(rawValue: kindStr),
              let statusStr = columnText(stmt, 23), let probeStatus = ProbeStatus(rawValue: statusStr) else {
            return nil
        }

        let tagsRaw = columnText(stmt, 14) ?? "[]"
        let tags: [String] = (tagsRaw == "[]" || tagsRaw.isEmpty)
            ? []
            : ((try? jsonDecoder.decode([String].self, from: Data(tagsRaw.utf8))) ?? [])

        // Prefer encrypted_playback column; fall back gracefully to legacy v1 plaintext columns during migration
        let encPlayback = decodeEncryptedPlayback(columnText(stmt, 31))
        let pos = encPlayback?.position ?? sqlite3_column_double(stmt, 24)
        let watched = encPlayback?.isWatched ?? (sqlite3_column_int(stmt, 25) != 0)
        let playedAt: Date?
        if let encTs = encPlayback?.lastPlayedAt {
            playedAt = Date(timeIntervalSince1970: encTs)
        } else if encPlayback == nil, sqlite3_column_type(stmt, 26) != SQLITE_NULL {
            playedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 26))
        } else {
            playedAt = nil
        }

        return MediaItem(
            id: id,
            sourceId: sourceId,
            relativePath: decPrivateOnly(relPath),
            fileName: decPrivateOnly(fileName),
            fileSize: sqlite3_column_int64(stmt, 4),
            modifiedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
            title: decPrivateOnly(title),
            secondaryTitle: decOptPrivateOnly(columnText(stmt, 7)),
            year: columnOptionalInt(stmt, 8),
            mediaKind: mediaKind,
            seriesName: decOptPrivateOnly(columnText(stmt, 10)),
            seriesKey: decOptPrivateOnly(columnText(stmt, 11)),
            seasonNumber: columnOptionalInt(stmt, 12),
            episodeNumber: columnOptionalInt(stmt, 13),
            qualityTags: tags,
            duration: sqlite3_column_double(stmt, 15),
            width: Int(sqlite3_column_int(stmt, 16)),
            height: Int(sqlite3_column_int(stmt, 17)),
            videoCodec: columnText(stmt, 18),
            audioCodec: columnText(stmt, 19),
            frameRate: sqlite3_column_type(stmt, 20) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 20),
            hdrType: columnText(stmt, 21),
            thumbnailPath: columnText(stmt, 22),
            probeStatus: probeStatus,
            needsTimelineFix: sqlite3_column_int(stmt, 32) != 0,
            timelineIssue: decOptPrivateOnly(columnText(stmt, 33)),
            capturedAt: sqlite3_column_type(stmt, 34) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 34)),
            cameraModel: decOptPrivateOnly(columnText(stmt, 35)),
            scraperVersion: Int(sqlite3_column_int(stmt, 28)),
            thumbnailVersion: Int(sqlite3_column_int(stmt, 29)),
            fileFingerprint: columnText(stmt, 30) ?? "",
            playbackPosition: pos,
            isWatched: watched,
            lastPlayedAt: playedAt,
            addedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 27))
        )
    }

    // MARK: - SQLite Helpers

    private let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, transientDestructor)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            bindText(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer?, _ index: Int32, _ value: Int?) {
        if let value {
            sqlite3_bind_int(stmt, index, Int32(value))
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalBlob(_ stmt: OpaquePointer?, _ index: Int32, _ data: Data?) {
        if let data {
            _ = data.withUnsafeBytes { bytes in
                sqlite3_bind_blob(stmt, index, bytes.baseAddress, Int32(data.count), transientDestructor)
            }
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cStr)
    }

    private func columnOptionalInt(_ stmt: OpaquePointer?, _ index: Int32) -> Int? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int(stmt, index))
    }

    private func columnBlob(_ stmt: OpaquePointer?, _ index: Int32) -> Data? {
        guard let ptr = sqlite3_column_blob(stmt, index) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, index))
        return Data(bytes: ptr, count: len)
    }
}

/// nil means the transaction rolled back. A committed transaction can still miss
/// a row if its media was removed while probing. Never retry a committed batch.
struct ProbeWriteReport {
    typealias Update = DatabaseManager.ProbeUpdateBatchItem
    private(set) var saved = 0
    private(set) var probeFailures = 0
    private(set) var unsaved = 0
    var skipped = 0
    var failed: Int { probeFailures + unsaved + skipped }
    var detail: String {
        var message = "已保存 \(saved) 项"
        if probeFailures > 0 { message += "，解析失败 \(probeFailures) 项" }
        if skipped > 0 { message += "，跳过 \(skipped) 项" }
        if unsaved > 0 { message += "，未写入 \(unsaved) 项" }
        return message
    }

    mutating func record(_ batch: [Update], written: Set<UUID>) {
        for update in batch {
            if !written.contains(update.itemId) { unsaved += 1 }
            else if update.status == .failed { probeFailures += 1 }
            else { saved += 1 }
        }
    }

    static func write(_ attempt: () throws -> Set<UUID>?) async throws -> Set<UUID> {
        for delay in [0, 100, 300] {
            if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
            try Task.checkCancellation()
            if let ids = try attempt() { return ids }
        }
        return []
    }
}
