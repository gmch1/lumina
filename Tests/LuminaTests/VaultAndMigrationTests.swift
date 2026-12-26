import XCTest
@testable import Lumina

final class VaultAndMigrationTests: XCTestCase {
    func testHardwareBoundFieldEncryptionRoundTripAndRandomNonce() {
        let secret = "192.168.1.100"
        let enc1 = KeychainService.encryptField(secret)
        let enc2 = KeychainService.encryptField(secret)

        XCTAssertTrue(enc1.hasPrefix("enc:v2:"))
        XCTAssertFalse(enc1.contains(secret))
        XCTAssertNotEqual(enc1, enc2, "AES-GCM must use a fresh random nonce per encryption")
        XCTAssertEqual(KeychainService.decryptField(enc1), secret)
        XCTAssertEqual(KeychainService.decryptField(enc2), secret)
    }

    func testCredentialVaultRoundTripWithoutPlaintextKeyFile() throws {
        let testAccount = "unit-test-\(UUID().uuidString)"
        defer { KeychainService.deletePassword(account: testAccount) }

        try KeychainService.savePassword("s3cr3t!Pass", account: testAccount)
        XCTAssertEqual(KeychainService.loadPassword(account: testAccount), "s3cr3t!Pass")

        let legacyKeyPath = DatabaseManager.shared.appSupportDirectory
            .appendingPathComponent(".vault.key").path
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: legacyKeyPath),
            "No raw symmetric key file should remain on disk in vault v2"
        )
    }

    func testDatabaseSchemaVersionAndIncrementalUpsertPreservation() {
        XCTAssertEqual(DatabaseManager.shared.currentSchemaVersion, AppVersions.databaseSchemaVersion)

        let sourceId = UUID()
        let src = MediaSource(
            id: sourceId,
            name: "UnitTest-Temp",
            kind: .local,
            localPath: "/tmp/lumina-unit-test"
        )
        DatabaseManager.shared.saveSource(src)
        defer { DatabaseManager.shared.deleteSource(id: sourceId) }

        let modDate = Date(timeIntervalSince1970: 1_760_000_000)
        let dummyThumb = DatabaseManager.shared.thumbnailsDirectory
            .appendingPathComponent("unit-test-\(sourceId.uuidString).jpg")
        try? Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: dummyThumb)
        defer { try? FileManager.default.removeItem(at: dummyThumb) }

        let initialItem = MediaItem(
            id: UUID(),
            sourceId: sourceId,
            relativePath: "Test.Movie.2025.2160p.mkv",
            fileName: "Test.Movie.2025.2160p.mkv",
            fileSize: 123_456_789,
            modifiedAt: modDate,
            title: "Test Movie",
            secondaryTitle: nil,
            year: 2025,
            mediaKind: .movie,
            seriesName: nil,
            seriesKey: nil,
            seasonNumber: nil,
            episodeNumber: nil,
            qualityTags: ["4K"],
            duration: 0,
            width: 0,
            height: 0,
            videoCodec: nil,
            audioCodec: nil,
            frameRate: nil,
            hdrType: nil,
            thumbnailPath: nil,
            probeStatus: .pending,
            playbackPosition: 0,
            isWatched: false,
            lastPlayedAt: nil,
            addedAt: Date()
        )

        DatabaseManager.shared.upsertScannedItems(sourceId: sourceId, items: [initialItem])
        guard let inserted = DatabaseManager.shared.fetchAllItems().first(where: { $0.sourceId == sourceId }) else {
            XCTFail("Expected item to be inserted")
            return
        }

        // Simulate Stage-2 probe completion & playback progress
        DatabaseManager.shared.batchUpdateProbeResults([.init(
            itemId: inserted.id, fingerprint: inserted.fileFingerprint,
            duration: 5400,
            width: 3840,
            height: 2160,
            videoCodec: "HEVC",
            audioCodec: "DTS",
            frameRate: 24,
            hdrType: "HDR10",
            thumbnailPath: dummyThumb.path,
            status: .done, needsTimelineFix: false, timelineIssue: nil, capturedAt: nil, cameraModel: nil
        )])
        DatabaseManager.shared.updatePlaybackProgress(
            itemId: inserted.id, fingerprint: inserted.fileFingerprint,
            position: 1234.5,
            duration: 5400,
            isWatched: false,
            playedAt: Date()
        )

        // Attach a saved subtitle to verify rescans never trigger ON DELETE CASCADE
        let subFile = DatabaseManager.shared.subtitlesCacheDirectory
            .appendingPathComponent("unit-test-\(inserted.id.uuidString).srt")
        try? Data("1\n00:00:01,000 --> 00:00:02,000\nHello\n".utf8).write(to: subFile)
        defer { try? FileManager.default.removeItem(at: subFile) }
        DatabaseManager.shared.saveSubtitle(SavedSubtitle(
            id: UUID(),
            itemId: inserted.id,
            fileName: "test.srt",
            localPath: subFile.path,
            language: "ZH",
            provider: "local",
            createdAt: Date()
        ))

        // Simulate incremental rescan with unchanged file size & mtime -> MUST perform ZERO SQLite writes!
        let versionBeforeUnchangedRescan = DatabaseManager.shared.currentDataVersion()
        DatabaseManager.shared.upsertScannedItems(sourceId: sourceId, items: [initialItem])
        let versionAfterUnchangedRescan = DatabaseManager.shared.currentDataVersion()
        XCTAssertEqual(
            versionAfterUnchangedRescan,
            versionBeforeUnchangedRescan,
            "Unchanged incremental rescan must skip SQLite writes to avoid SSD write amplification"
        )

        guard let afterRescan = DatabaseManager.shared.fetchAllItems().first(where: { $0.sourceId == sourceId }) else {
            XCTFail("Expected item to survive incremental rescan")
            return
        }

        XCTAssertEqual(afterRescan.id, inserted.id)
        XCTAssertEqual(afterRescan.probeStatus, .done, "Unchanged file must NOT re-trigger Stage-2 probing")
        XCTAssertEqual(afterRescan.thumbnailPath, dummyThumb.path)
        XCTAssertEqual(afterRescan.duration, 5400, accuracy: 0.1)
        XCTAssertEqual(afterRescan.playbackPosition, 1234.5, accuracy: 0.1, "Encrypted watch progress must survive incremental rescan")
        XCTAssertEqual(DatabaseManager.shared.fetchSavedSubtitles(itemId: inserted.id).count, 1, "Saved subtitles must survive unchanged rescan")

        // Simulate modified file size rescan -> ON CONFLICT DO UPDATE must STILL preserve saved_subtitles!
        var modifiedItem = initialItem
        modifiedItem.fileSize = 123_456_999
        DatabaseManager.shared.upsertScannedItems(sourceId: sourceId, items: [modifiedItem])
        XCTAssertEqual(
            DatabaseManager.shared.fetchSavedSubtitles(itemId: inserted.id).count,
            1,
            "Updating an existing item via ON CONFLICT DO UPDATE must NOT cascade-delete saved_subtitles"
        )
    }

    func testOrphanThumbnailDetectionAndPruning() {
        let orphanURL = DatabaseManager.shared.thumbnailsDirectory
            .appendingPathComponent("orphan-\(UUID().uuidString).jpg")
        try? Data(repeating: 0xAA, count: 4096).write(to: orphanURL)

        let before = StorageManager.inspectStorage()
        XCTAssertGreaterThanOrEqual(before.orphanThumbnailCount, 1)

        let result = StorageManager.pruneOrphansAndOptimize(clearSubtitles: false)
        XCTAssertGreaterThanOrEqual(result.removedFiles, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))

        let after = StorageManager.inspectStorage()
        XCTAssertEqual(after.orphanThumbnailCount, 0)
    }

    func testSubtitleCleanupPreservesSavedSubtitlesAndPrunesTempCache() throws {
        let sourceId = UUID()
        let src = MediaSource(id: sourceId, name: "SubCleanupTest", kind: .local, localPath: "/tmp/lumina-sub-test")
        DatabaseManager.shared.saveSource(src)
        defer { DatabaseManager.shared.deleteSource(id: sourceId) }

        let itemId = UUID()
        let item = MediaItem(
            id: itemId,
            sourceId: sourceId,
            relativePath: "Demo.2025.mkv",
            fileName: "Demo.2025.mkv",
            fileSize: 1000,
            modifiedAt: Date(),
            title: "Demo",
            secondaryTitle: nil,
            year: 2025,
            mediaKind: .movie,
            seriesName: nil,
            seriesKey: nil,
            seasonNumber: nil,
            episodeNumber: nil,
            qualityTags: [],
            duration: 60,
            width: 1920,
            height: 1080,
            videoCodec: "H.264",
            audioCodec: "AAC",
            frameRate: 24,
            hdrType: nil,
            thumbnailPath: nil,
            probeStatus: .done,
            playbackPosition: 0,
            isWatched: false,
            lastPlayedAt: nil,
            addedAt: Date()
        )
        DatabaseManager.shared.upsertScannedItems(sourceId: sourceId, items: [item])

        let subDir = DatabaseManager.shared.subtitlesCacheDirectory.appendingPathComponent(itemId.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: subDir) }

        let savedFile = subDir.appendingPathComponent("saved-demo.srt")
        let tempFile = subDir.appendingPathComponent("smb-temp.srt")
        try Data("1\n00:00:01,000 --> 00:00:02,000\nSaved\n".utf8).write(to: savedFile)
        try Data("1\n00:00:01,000 --> 00:00:02,000\nTemp\n".utf8).write(to: tempFile)

        let savedRecord = SavedSubtitle(
            id: UUID(),
            itemId: itemId,
            fileName: "saved-demo.srt",
            localPath: savedFile.path,
            language: "ZH",
            provider: "OpenSubtitles",
            createdAt: Date()
        )
        DatabaseManager.shared.saveSubtitle(savedRecord)

        let before = StorageManager.inspectStorage()
        XCTAssertGreaterThanOrEqual(before.savedSubtitleCount, 1)
        XCTAssertGreaterThanOrEqual(before.tempSubtitleCount, 1)

        _ = StorageManager.pruneOrphansAndOptimize(clearSubtitles: true)

        XCTAssertTrue(FileManager.default.fileExists(atPath: savedFile.path), "Saved user subtitles must survive cache cleanup")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempFile.path), "Temporary sidecar subtitle caches should be pruned")
    }

    func testDeleteItemsCleansDatabaseThumbnailsSubtitlesAndGuardsLocalPathTraversal() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("lumina-del-test-\(UUID().uuidString)", isDirectory: true)
        let dbDir = tmpRoot.appendingPathComponent("db", isDirectory: true)
        let mediaDir = tmpRoot.appendingPathComponent("media", isDirectory: true)
        try fm.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        // 1. Local file deletion + idempotency + path traversal guard
        let targetVideo = mediaDir.appendingPathComponent("DeleteMe.mkv")
        let outsideFile = tmpRoot.appendingPathComponent("KeepOutside.mkv")
        try Data("video-bytes".utf8).write(to: targetVideo)
        try Data("outside-bytes".utf8).write(to: outsideFile)

        let access = RemoteSourceAccess.local(rootPath: mediaDir.path)
        XCTAssertThrowsError(try access.deleteFile(relativePath: "../KeepOutside.mkv"))
        XCTAssertThrowsError(try access.deleteFile(relativePath: ""))
        XCTAssertThrowsError(try access.deleteFile(relativePath: "."))
        XCTAssertThrowsError(try access.deleteFile(relativePath: "sub/../../KeepOutside.mkv"))
        XCTAssertTrue(fm.fileExists(atPath: outsideFile.path), "Path traversal delete must be blocked")

        // Intermediate directory symlink pointing outside library root must also be blocked!
        let symlinkSubdir = mediaDir.appendingPathComponent("linked_outside")
        try fm.createSymbolicLink(at: symlinkSubdir, withDestinationURL: tmpRoot)
        XCTAssertThrowsError(try access.deleteFile(relativePath: "linked_outside/KeepOutside.mkv"))
        XCTAssertTrue(fm.fileExists(atPath: outsideFile.path), "Intermediate symlink traversal delete must be blocked")

        // Directory itself must never be deleted by single-file delete API
        let subFolder = mediaDir.appendingPathComponent("Season1", isDirectory: true)
        try fm.createDirectory(at: subFolder, withIntermediateDirectories: true)
        XCTAssertThrowsError(try access.deleteFile(relativePath: "Season1"))
        XCTAssertTrue(fm.fileExists(atPath: subFolder.path), "Single-file delete must refuse directories")

        try access.deleteFile(relativePath: "DeleteMe.mkv")
        XCTAssertFalse(fm.fileExists(atPath: targetVideo.path), "Local media file should be removed/trashed")
        // Second call must succeed idempotently when file is already absent
        XCTAssertNoThrow(try access.deleteFile(relativePath: "DeleteMe.mkv"))

        // 2. DatabaseManager.deleteItems removes target item, thumbnail & subtitles while preserving sibling items
        let db = DatabaseManager(baseDirectory: dbDir, dbFileName: "test_del.sqlite", isPrivate: false)
        defer { db.close() }

        let sourceId = UUID()
        db.saveSource(MediaSource(id: sourceId, name: "LocalTest", kind: .local, localPath: mediaDir.path))

        let deleteId = UUID()
        let keepId = UUID()
        let thumbToDelete = db.thumbnailsDirectory.appendingPathComponent("\(deleteId.uuidString).jpg")
        let thumbToKeep = db.thumbnailsDirectory.appendingPathComponent("\(keepId.uuidString).jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: thumbToDelete)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: thumbToKeep)

        let subDir = db.subtitlesCacheDirectory.appendingPathComponent(deleteId.uuidString, isDirectory: true)
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        let savedSub = subDir.appendingPathComponent("saved.srt")
        try Data("1\n00:00:00,000 --> 00:00:01,000\nHi\n".utf8).write(to: savedSub)

        let mkItem: (UUID, String, String) -> MediaItem = { id, name, thumb in
            MediaItem(
                id: id, sourceId: sourceId, relativePath: name, fileName: name, fileSize: 1234,
                modifiedAt: Date(), title: name, secondaryTitle: nil, year: 2025, mediaKind: .movie,
                seriesName: nil, seriesKey: nil, seasonNumber: nil, episodeNumber: nil, qualityTags: [],
                duration: 60, width: 1920, height: 1080, videoCodec: "H.264", audioCodec: "AAC",
                frameRate: 24, hdrType: nil, thumbnailPath: thumb, probeStatus: .done,
                playbackPosition: 0, isWatched: false, lastPlayedAt: nil, addedAt: Date()
            )
        }
        db.upsertScannedItems(sourceId: sourceId, items: [
            mkItem(deleteId, "DeleteMe.mkv", thumbToDelete.path),
            mkItem(keepId, "KeepMe.mkv", thumbToKeep.path)
        ])
        db.saveSubtitle(SavedSubtitle(id: UUID(), itemId: deleteId, fileName: "saved.srt", localPath: savedSub.path, language: "ZH", provider: "Local", createdAt: Date()))

        let removedThumbs = db.deleteItems(ids: [deleteId])
        XCTAssertEqual(removedThumbs, [thumbToDelete.path])
        XCTAssertFalse(fm.fileExists(atPath: thumbToDelete.path), "Deleted item thumbnail must be removed")
        XCTAssertFalse(fm.fileExists(atPath: subDir.path), "Deleted item subtitle cache dir must be removed")
        XCTAssertTrue(fm.fileExists(atPath: thumbToKeep.path), "Sibling item thumbnail must remain intact")

        let remaining = db.fetchAllItems()
        XCTAssertEqual(remaining.map(\.id), [keepId])
    }
}
