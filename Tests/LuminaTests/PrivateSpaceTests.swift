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
        XCTAssertFalse(reopened.clearAllPlaybackHistory())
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
        state.syncConfig(allowWebPrivateAccess: true, activePort: 8096, lanAddresses: [])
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

    func testPrivateWriteAllowsCacheReadsButSerializesRevocation() throws {
        let mgr = PrivateSpaceManager.shared
        mgr.resetAndEraseSpace()
        try mgr.setupNewSpace(pin: "4826")
        let gen = try XCTUnwrap(mgr.currentSessionGeneration())
        let state = RemoteAPIStateStore()
        state.syncConfig(allowWebPrivateAccess: true, activePort: 8096, lanAddresses: [])
        state.insertPrivateToken("writer")
        let db = try XCTUnwrap(state.resolvePrivateDatabase(privateGen: gen))
        defer { db.close() }
        let session = WebSourceSession(database: db, token: "writer", generation: gen)
        let read = DispatchSemaphore(value: 0)
        let revoked = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        try state.withSourceSession(session) {
            DispatchQueue.global().async {
                started.signal()
                _ = state.removePrivateToken("writer")
                revoked.signal()
            }
            XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
            DispatchQueue.global().async {
                _ = state.cachedSnapshot(isPrivate: false, expectedVersion: 1)
                read.signal()
            }
            XCTAssertEqual(read.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(revoked.wait(timeout: .now()), .timedOut)
        }
        XCTAssertEqual(revoked.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(state.isCurrent(session))
    }

    func testStreamTargetCannotSurviveLockOrBeCreatedWhileLocked() throws {
        let mgr = PrivateSpaceManager.shared
        mgr.resetAndEraseSpace()
        try mgr.setupNewSpace(pin: "4826")
        func target() -> SMBStreamingServer.StreamTarget {
            .init(localPath: "/test.mp4", fileName: "test.mp4", isPrivate: true)
        }
        let old = target()
        let key = old.cacheKey("test")
        XCTAssertTrue(key.isCurrent)
        mgr.lock()
        let locked = target()
        XCTAssertFalse(old.isCurrent)
        XCTAssertFalse(key.isCurrent)
        XCTAssertNil(locked.privateGeneration)
        XCTAssertFalse(locked.isCurrent)
        try mgr.unlock(pin: "4826")
        XCTAssertFalse(key.isCurrent)
        XCTAssertFalse(locked.isCurrent)
        XCTAssertTrue(target().isCurrent)
        XCTAssertNotEqual(target().cacheKey("test"), key)
    }

    func testThumbnailLoadsCannotCrossPrivateSessions() async throws {
        let manager = PrivateSpaceManager.shared
        manager.resetAndEraseSpace()
        try manager.setupNewSpace(pin: "4826")
        let generation = try XCTUnwrap(manager.currentSessionGeneration())
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let path = try XCTUnwrap(manager.writeEncryptedThumbnail(png, itemId: UUID()))
        async let first = ThumbnailMemoryCache.load(path: path, generation: generation)
        async let second = ThumbnailMemoryCache.load(path: path, generation: generation)
        let (image, duplicate) = await (first, second)
        XCTAssertNotNil(image)
        XCTAssertTrue(image === duplicate)
        XCTAssertNil(ThumbnailMemoryCache.shared.image(for: path))
        manager.lock()
        XCTAssertNil(PrivateThumbnailCache.shared.image(forPath: path))
        try manager.unlock(pin: "4826")
        let stale = await ThumbnailMemoryCache.load(path: path, generation: generation)
        XCTAssertNil(stale)
        XCTAssertNil(PrivateThumbnailCache.shared.image(forPath: path))
        let fresh = await ThumbnailMemoryCache.load(path: path, generation: manager.currentSessionGeneration())
        XCTAssertNotNil(fresh)
    }

    func testPrivateSMBRescanRechecksUnchangedDownloadingItem() throws {
        let mgr = PrivateSpaceManager.shared
        mgr.resetAndEraseSpace()
        try mgr.setupNewSpace(pin: "4826")
        let db = DatabaseManager(baseDirectory: mgr.privateRootDirectory, dbFileName: "rescan.sqlite", isPrivate: true)
        defer { db.close() }
        let source = MediaSource(name: "NAS", kind: .smb, smbHost: "test", smbShare: "share")
        let entry = MediaFileEntry(relativePath: "Done.mkv", name: "Done.mkv", isDirectory: false,
                                 size: 2_000_000, modifiedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let scan = try LibraryManager.scannedItems(for: source, entries: [entry])
        var old = try XCTUnwrap(scan.first)
        old.probeStatus = .downloading
        old.playbackPosition = 120
        XCTAssertTrue(db.upsertScannedItems(sourceId: source.id, items: [old], saving: source))
        let before = try XCTUnwrap(db.fetchAllItems().first)
        XCTAssertEqual(before.probeStatus, .downloading)

        // Same size and mtime, ordinary scan, no force refresh.
        XCTAssertTrue(db.upsertScannedItems(sourceId: source.id, items: scan))
        let after = try XCTUnwrap(db.fetchAllItems().first)
        XCTAssertEqual(after.id, before.id)
        XCTAssertEqual(after.fileFingerprint, before.fileFingerprint)
        XCTAssertEqual(after.playbackPosition, 120)
        XCTAssertEqual(after.probeStatus, .pending)
        XCTAssertFalse(after.isIncompleteDownload)
    }

    func testLockedProbeAndFailedCredentialReplacement() async throws {
        let mgr = PrivateSpaceManager.shared
        mgr.resetAndEraseSpace()
        try mgr.setupNewSpace(pin: "4826")
        let root = mgr.privateRootDirectory
        let db = DatabaseManager(baseDirectory: root, dbFileName: "probe.sqlite", isPrivate: true)
        defer { db.close() }
        let src = MediaSource(name: "Test", kind: .smb, smbHost: "test", smbShare: "share")
        let saved = try db.persistRemoteSource(src, replacing: nil, password: "old").source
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
        let fingerprint = try XCTUnwrap(db.fetchAllItems().first?.fileFingerprint)
        mgr.lock()
        db.batchUpdateProbeResults([.init(itemId: item.id, fingerprint: fingerprint, duration: 240, width: 2, height: 2,
            videoCodec: nil, audioCodec: nil, frameRate: nil, hdrType: nil, thumbnailPath: "/tmp/test",
            status: .done, needsTimelineFix: false, timelineIssue: nil, capturedAt: nil, cameraModel: nil)])
        db.updateTimelineFix(itemId: item.id, fingerprint: fingerprint, needsFix: true, issue: nil)
        try mgr.unlock(pin: "4826")
        db.updateTimelineFix(itemId: item.id, fingerprint: fingerprint, needsFix: true, issue: nil)
        let unchanged = try XCTUnwrap(db.fetchAllItems().first)
        XCTAssertEqual(unchanged.duration, 0)
        XCTAssertEqual(unchanged.probeStatus, .pending)
        XCTAssertNil(unchanged.thumbnailPath)
        XCTAssertFalse(unchanged.needsTimelineFix)
    }

    func testPrivateCleanupPreservesLiveAndRecentCoversAndSkipsClosedDB() throws {
        let mgr = PrivateSpaceManager.shared
        mgr.resetAndEraseSpace()
        try mgr.setupNewSpace(pin: "4826")
        let db = DatabaseManager(baseDirectory: mgr.privateRootDirectory, dbFileName: "cleanup.sqlite", isPrivate: true)
        defer { db.close() }
        let fm = FileManager.default
        func cover(_ name: String, old: Bool) throws -> URL {
            let url = db.thumbnailsDirectory.appendingPathComponent(name)
            try Data([1]).write(to: url)
            if old { try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: url.path) }
            return url
        }
        let live = try cover("live.enc", old: true)
        let stale = try cover("stale.enc", old: true)
        let recent = try cover("recent.enc", old: false)
        let src = MediaSource(name: "Test", kind: .local)
        let item = MediaItem(id: UUID(), sourceId: src.id, relativePath: "a.mp4", fileName: "a.mp4", fileSize: 100000,
            modifiedAt: Date(), title: "A", secondaryTitle: nil, year: nil, mediaKind: .movie, seriesName: nil,
            seriesKey: nil, seasonNumber: nil, episodeNumber: nil, qualityTags: [], duration: 100, width: 100,
            height: 100, videoCodec: nil, audioCodec: nil, frameRate: nil, hdrType: nil, thumbnailPath: live.path,
            probeStatus: .done, playbackPosition: 0, isWatched: false, lastPlayedAt: nil, addedAt: Date())
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [item], saving: src))
        let result = StorageManager.pruneOrphansAndOptimize(clearSubtitles: false, minOrphanAgeSeconds: 600, database: db)
        XCTAssertEqual(result.removedFiles, 1)
        XCTAssertFalse(fm.fileExists(atPath: stale.path))
        XCTAssertTrue(fm.fileExists(atPath: recent.path))
        db.close()
        XCTAssertEqual(StorageManager.pruneOrphansAndOptimize(clearSubtitles: false, database: db).removedFiles, 0)
        XCTAssertTrue(fm.fileExists(atPath: live.path))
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
        let storedFingerprint = try XCTUnwrap(privDB.fetchAllItems().first?.fileFingerprint)
        privDB.updatePlaybackProgress(itemId: itemId, fingerprint: storedFingerprint, position: 777, duration: 3600, isWatched: false, playedAt: Date())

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
        privDB.updatePlaybackProgress(itemId: itemId, fingerprint: storedFingerprint, position: 888, duration: 3600, isWatched: false, playedAt: Date())
        privDB.close()
        mgr.lock()
        XCTAssertFalse(mgr.isUnlocked)

        XCTAssertTrue(StorageManager.clearPrivatePlaybackHistoryEvenWhileLocked())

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
