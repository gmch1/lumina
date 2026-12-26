import XCTest
import SQLite3
@testable import Lumina

final class PrivateSpaceTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        PrivateSpaceManager.shared.resetAndEraseSpace()
    }

    func testPinValidationAndSetupUnlockChangeAndLock() throws {
        let mgr = PrivateSpaceManager.shared
        XCTAssertTrue(AppDataPaths.isRunningUnitTests, "Unit tests must run in isolated test mode")
        XCTAssertFalse(
            mgr.privateRootDirectory.path.contains("/Library/Application Support/Lumina"),
            "Unit tests must NEVER touch the real user Application Support directory!"
        )
        mgr.resetAndEraseSpace()
        XCTAssertFalse(mgr.isConfigured)
        XCTAssertFalse(mgr.isUnlocked)

        XCTAssertThrowsError(try mgr.setupNewSpace(pin: "123"))
        XCTAssertThrowsError(try mgr.setupNewSpace(pin: "12ab"))

        try mgr.setupNewSpace(pin: "2580")
        XCTAssertTrue(mgr.isConfigured)
        XCTAssertTrue(mgr.isUnlocked)

        let secret = "TopSecretTitle-2026"
        let enc = try mgr.encryptString(secret)
        XCTAssertTrue(enc.hasPrefix("prv:v1:"))
        XCTAssertFalse(enc.contains(secret))
        XCTAssertEqual(mgr.decryptString(enc), secret)

        // Lock clears RAM master key -> decryption returns empty
        mgr.lock()
        XCTAssertFalse(mgr.isUnlocked)
        XCTAssertEqual(mgr.decryptString(enc), "")
        XCTAssertThrowsError(try mgr.encryptString(secret))

        // Unlock with correct 4-digit PIN restores access
        try mgr.unlock(pin: "2580")
        XCTAssertTrue(mgr.isUnlocked)
        XCTAssertEqual(mgr.decryptString(enc), secret)

        // Change PIN re-wraps master key without invalidating existing ciphertexts
        try mgr.changePin(oldPin: "2580", newPin: "9042")
        mgr.lock()
        XCTAssertThrowsError(try mgr.unlock(pin: "2580"))
        try mgr.unlock(pin: "9042")
        XCTAssertEqual(mgr.decryptString(enc), secret)
    }

    func testWrongPinTriggersProgressiveCooldown() throws {
        let mgr = PrivateSpaceManager.shared
        mgr.resetAndEraseSpace()
        try mgr.setupNewSpace(pin: "1357")
        mgr.lock()

        for attempt in 1...4 {
            do {
                try mgr.unlock(pin: "0000")
                XCTFail("Expected wrong PIN error on attempt \(attempt)")
            } catch let err as PrivatePinError {
                XCTAssertEqual(err, .wrongPin(remainingAttempts: 5 - attempt))
            }
        }

        // 5th wrong attempt triggers 30s lockout cooldown
        do {
            try mgr.unlock(pin: "0000")
            XCTFail("Expected cooldown lockout on 5th wrong attempt")
        } catch let err as PrivatePinError {
            if case .lockedOut(let secs) = err {
                XCTAssertGreaterThanOrEqual(secs, 25)
            } else {
                XCTFail("Expected lockedOut, got \(err)")
            }
        }

        XCTAssertGreaterThan(mgr.remainingCooldownSeconds(), 0)
        // Even the correct PIN is blocked during cooldown
        XCTAssertThrowsError(try mgr.unlock(pin: "1357"))
    }

    func testPrivateBookmarkMigrationAndLockedWrites() throws {
        let mgr = PrivateSpaceManager.shared
        mgr.resetAndEraseSpace()
        try mgr.setupNewSpace(pin: "4826")
        let root = mgr.privateRootDirectory
        let db = DatabaseManager(baseDirectory: root, dbFileName: "bookmark.sqlite", isPrivate: true)
        let marker = Data("private-bookmark-secret".utf8)
        let source = MediaSource(name: "Private", kind: .local, localPath: "/tmp/private", bookmarkData: marker)
        XCTAssertTrue(db.saveSource(source))
        XCTAssertEqual(db.fetchSources().first?.bookmarkData, marker)
        db.close()

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("bookmark.sqlite").path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        func rawBookmark() throws -> Data {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = "SELECT bookmark_data FROM media_sources"
            XCTAssertEqual(sqlite3_prepare_v2(handle, sql, -1, &stmt, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            let bytes = try XCTUnwrap(sqlite3_column_blob(stmt, 0))
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
        }
        XCTAssertNil(try rawBookmark().range(of: marker))
        let legacy = "UPDATE media_sources SET bookmark_data = CAST('private-bookmark-secret' AS BLOB)"
        XCTAssertEqual(sqlite3_exec(handle, legacy, nil, nil, nil), SQLITE_OK)
        let reopened = DatabaseManager(baseDirectory: root, dbFileName: "bookmark.sqlite", isPrivate: true)
        defer { reopened.close() }
        XCTAssertNil(try rawBookmark().range(of: marker))
        XCTAssertEqual(reopened.fetchSources().first?.bookmarkData, marker)
        let oldGeneration = try XCTUnwrap(mgr.currentSessionGeneration())
        mgr.lock()
        var edited = source
        edited.name = "Should not persist"
        XCTAssertFalse(reopened.saveSource(edited))
        XCTAssertFalse(reopened.upsertScannedItems(sourceId: source.id, items: []))
        try mgr.unlock(pin: "4826")
        XCTAssertThrowsError(try mgr.savePrivatePassword("stale", account: "test", generation: oldGeneration))
        XCTAssertNil(mgr.loadPrivatePassword(account: "test"))
        XCTAssertEqual(reopened.fetchSources().first?.name, source.name)
    }

    func testRevokedWebSessionCannotCommitWhileMacRemainsUnlocked() throws {
        let mgr = PrivateSpaceManager.shared
        mgr.resetAndEraseSpace()
        try mgr.setupNewSpace(pin: "4826")
        let generation = try XCTUnwrap(mgr.currentSessionGeneration())
        let state = RemoteAPIStateStore()
        state.insertPrivateToken("first")
        state.insertPrivateToken("second")
        let db = try XCTUnwrap(state.resolvePrivateDatabase(privateGen: generation))
        defer { state.revokeAllPrivateSessions()?.close() }
        let first = WebSourceSession(database: db, token: "first", generation: generation)
        XCTAssertTrue(state.isCurrent(first))
        _ = state.removePrivateToken("first")
        XCTAssertThrowsError(try state.withSourceSession(first) { XCTFail("Revoked token ran a write") })
        state.removePrivateToken("second").dbToClose?.close()
        XCTAssertTrue(mgr.isSessionValid(generation: generation))
        state.insertPrivateToken("first")
        _ = try XCTUnwrap(state.resolvePrivateDatabase(privateGen: generation))
        XCTAssertFalse(state.isCurrent(first))
    }

    func testLockedProbeAndFailedCredentialReplacement() async throws {
        let mgr = PrivateSpaceManager.shared
        mgr.resetAndEraseSpace()
        try mgr.setupNewSpace(pin: "4826")
        let root = mgr.privateRootDirectory
        let db = DatabaseManager(baseDirectory: root, dbFileName: "probe.sqlite", isPrivate: true)
        defer { db.close() }
        let src = MediaSource(name: "Test", kind: .smb, smbHost: "test", smbShare: "share")
        let saved = try db.persistRemoteSource(src, replacing: nil, password: "old")
        let account = try XCTUnwrap(saved.keychainAccount)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("probe.sqlite").path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = "CREATE TRIGGER fail_edit BEFORE UPDATE ON media_sources BEGIN SELECT RAISE(ABORT, 'fail'); END"
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try db.persistRemoteSource(saved, replacing: saved, password: "new"))
        XCTAssertEqual(mgr.loadPrivatePassword(account: account), "old")
        XCTAssertEqual(db.fetchSources().first?.keychainAccount, account)
        let blockDelete = "CREATE TRIGGER fail_delete BEFORE DELETE ON media_sources BEGIN SELECT RAISE(ABORT, 'fail'); END"
        XCTAssertEqual(sqlite3_exec(handle, blockDelete, nil, nil, nil), SQLITE_OK)
        XCTAssertNil(db.deleteSource(id: saved.id, expected: saved))
        XCTAssertEqual(mgr.loadPrivatePassword(account: account), "old")
        XCTAssertEqual(db.fetchSources().first?.keychainAccount, account)
        try Data(count: 32768).write(to: root.appendingPathComponent("example.mkv"))
        let scan = try await LibraryManager.scanItems(for: saved, access: .local(rootPath: root.path))
        let item = try XCTUnwrap(scan.items.first)
        XCTAssertTrue(db.upsertScannedItems(sourceId: saved.id, items: [item]))
        mgr.lock()
        db.updateProbeResult(itemId: item.id, duration: 120, width: 1, height: 1, videoCodec: nil,
                             audioCodec: nil, frameRate: nil, hdrType: nil, thumbnailPath: nil, status: .done)
        db.batchUpdateProbeResults([.init(itemId: item.id, duration: 240, width: 2, height: 2,
            videoCodec: nil, audioCodec: nil, frameRate: nil, hdrType: nil, thumbnailPath: "/tmp/test",
            status: .done, needsTimelineFix: false, timelineIssue: nil, capturedAt: nil, cameraModel: nil)])
        db.updateTimelineFix(itemId: item.id, needsFix: true, issue: nil)
        try mgr.unlock(pin: "4826")
        db.updateTimelineFix(itemId: item.id, needsFix: true, issue: nil)
        let unchanged = try XCTUnwrap(db.fetchAllItems().first)
        XCTAssertEqual(unchanged.duration, 0)
        XCTAssertEqual(unchanged.probeStatus, .pending)
        XCTAssertNil(unchanged.thumbnailPath)
        XCTAssertFalse(unchanged.needsTimelineFix)
    }

    func testPrivateDatabaseIsolationEncryptedThumbnailAndProgressCleanup() throws {
        let mgr = PrivateSpaceManager.shared
        mgr.resetAndEraseSpace()
        try mgr.setupNewSpace(pin: "4826")

        let privDB = DatabaseManager(
            baseDirectory: mgr.privateRootDirectory,
            dbFileName: "private.sqlite",
            isPrivate: true
        )
        defer { privDB.close() }

        let uniqueSecretTitle = "HiddenCinemaToken_\(UUID().uuidString.prefix(8))"
        let sourceId = UUID()
        let src = MediaSource(
            id: sourceId,
            name: "PrivateVault-\(uniqueSecretTitle)",
            kind: .local,
            localPath: "/tmp/\(uniqueSecretTitle)"
        )
        privDB.saveSource(src)

        // Write encrypted thumbnail (must not store raw JPEG bytes on disk)
        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])
        let itemId = UUID()
        let encThumbPath = try XCTUnwrap(mgr.writeEncryptedThumbnail(fakeJPEG, itemId: itemId))
        XCTAssertTrue(encThumbPath.hasSuffix(".enc"))
        let onDiskThumb = try Data(contentsOf: URL(fileURLWithPath: encThumbPath))
        XCTAssertFalse(onDiskThumb.starts(with: [0xFF, 0xD8]), "Private thumbnail on disk must be encrypted, never raw JPEG")
        XCTAssertEqual(mgr.decryptData(onDiskThumb), fakeJPEG)

        let item = MediaItem(
            id: itemId,
            sourceId: sourceId,
            relativePath: "\(uniqueSecretTitle).mkv",
            fileName: "\(uniqueSecretTitle).mkv",
            fileSize: 2_000_000,
            modifiedAt: Date(),
            title: uniqueSecretTitle,
            secondaryTitle: nil,
            year: 2026,
            mediaKind: .movie,
            seriesName: nil,
            seriesKey: nil,
            seasonNumber: nil,
            episodeNumber: nil,
            qualityTags: ["4K"],
            duration: 3600,
            width: 3840,
            height: 2160,
            videoCodec: "HEVC",
            audioCodec: "AAC",
            frameRate: 24,
            hdrType: nil,
            thumbnailPath: encThumbPath,
            probeStatus: .done,
            playbackPosition: 600,
            isWatched: false,
            lastPlayedAt: Date(),
            addedAt: Date()
        )
        privDB.upsertScannedItems(sourceId: sourceId, items: [item])
        privDB.updatePlaybackProgress(itemId: itemId, position: 777, duration: 3600, isWatched: false, playedAt: Date())

        // Verify full isolation from Normal DatabaseManager.shared
        XCTAssertFalse(DatabaseManager.shared.fetchSources().contains(where: { $0.id == sourceId }))
        XCTAssertFalse(DatabaseManager.shared.fetchAllItems().contains(where: { $0.id == itemId }))

        // Verify decrypted roundtrip from private DB
        let fetched = privDB.fetchAllItems().first(where: { $0.id == itemId })
        XCTAssertEqual(fetched?.title, uniqueSecretTitle)
        XCTAssertEqual(fetched?.playbackPosition ?? 0, 777, accuracy: 0.5)

        // Verify raw SQLite bytes on disk contain ZERO plaintext of the secret title!
        privDB.vacuumDatabase()
        let rawDBBytes = try Data(contentsOf: mgr.privateRootDirectory.appendingPathComponent("private.sqlite"))
        XCTAssertNil(rawDBBytes.range(of: Data(uniqueSecretTitle.utf8)), "private.sqlite must NOT contain plaintext movie titles or paths")

        // Verify 1-click clear private playback progress works even while Private Space is LOCKED (from outside!)
        privDB.updatePlaybackProgress(itemId: itemId, position: 888, duration: 3600, isWatched: false, playedAt: Date())
        privDB.close()
        mgr.lock()
        XCTAssertFalse(mgr.isUnlocked)

        StorageManager.clearPrivatePlaybackHistoryEvenWhileLocked()

        try mgr.unlock(pin: "4826")
        let privDB2 = DatabaseManager(baseDirectory: mgr.privateRootDirectory, dbFileName: "private.sqlite", isPrivate: true)
        defer { privDB2.close() }
        let afterLockedClear = privDB2.fetchAllItems().first(where: { $0.id == itemId })
        XCTAssertEqual(afterLockedClear?.playbackPosition ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(afterLockedClear?.isWatched, false)

        // Verify deleting source synchronously deletes encrypted thumbnail AND subtitle cache directory
        let subDir = privDB2.subtitlesCacheDirectory.appendingPathComponent(itemId.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let subFile = subDir.appendingPathComponent("test.srt")
        try Data("1\n00:00:01,000 --> 00:00:02,000\nHi\n".utf8).write(to: subFile)
        privDB2.saveSubtitle(SavedSubtitle(id: UUID(), itemId: itemId, fileName: "test.srt", localPath: subFile.path, language: "ZH", provider: "local", createdAt: Date()))

        let removedIds = privDB2.deleteSource(id: sourceId)
        XCTAssertEqual(removedIds, [itemId])
        XCTAssertFalse(FileManager.default.fileExists(atPath: encThumbPath), "Deleting source must remove thumbnails")
        XCTAssertFalse(FileManager.default.fileExists(atPath: subFile.path), "Deleting source must remove saved subtitle files")
        XCTAssertFalse(FileManager.default.fileExists(atPath: subDir.path), "Deleting source must remove per-item subtitle directory")
    }
}
