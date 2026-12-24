import XCTest
@testable import Lumina

final class PrivateSpaceTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        PrivateSpaceManager.shared.resetAndEraseSpace()
    }

    func testPinValidationAndSetupUnlockChangeAndLock() throws {
        let mgr = PrivateSpaceManager.shared
        mgr.resetAndEraseSpace()
        XCTAssertFalse(mgr.isConfigured)
        XCTAssertFalse(mgr.isUnlocked)

        XCTAssertThrowsError(try mgr.setupNewSpace(pin: "123"))
        XCTAssertThrowsError(try mgr.setupNewSpace(pin: "12ab"))

        try mgr.setupNewSpace(pin: "2580")
        XCTAssertTrue(mgr.isConfigured)
        XCTAssertTrue(mgr.isUnlocked)

        let secret = "TopSecretTitle-2026"
        let enc = mgr.encryptString(secret)
        XCTAssertTrue(enc.hasPrefix("prv:v1:"))
        XCTAssertFalse(enc.contains(secret))
        XCTAssertEqual(mgr.decryptString(enc), secret)

        // Lock clears RAM master key -> decryption returns empty
        mgr.lock()
        XCTAssertFalse(mgr.isUnlocked)
        XCTAssertEqual(mgr.decryptString(enc), "")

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

        // Verify 1-click clear private playback progress works cleanly
        StorageManager.clearPlaybackHistory(database: privDB)
        let afterClear = privDB.fetchAllItems().first(where: { $0.id == itemId })
        XCTAssertEqual(afterClear?.playbackPosition ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(afterClear?.isWatched, false)
        XCTAssertNil(afterClear?.lastPlayedAt)
    }
}
