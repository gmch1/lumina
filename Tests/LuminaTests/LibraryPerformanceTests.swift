import XCTest
import SQLite3
@testable import Lumina

final class LibraryPerformanceTests: XCTestCase {
    private func make(_ n: Int, source: MediaSource, kind: MediaKind = .movie) -> MediaItem {
        let date = Date(timeIntervalSince1970: Double(n % 9))
        let episode = kind == .episode
        return MediaItem(
            id: UUID(), sourceId: source.id, relativePath: "Folder/Film\(n).mp4",
            fileName: "Film\(n).mp4", fileSize: 2_000_000, modifiedAt: date,
            title: "Film \(n)", secondaryTitle: nil, year: nil, mediaKind: kind,
            seriesName: episode ? "Series" : nil, seriesKey: episode ? "series" : nil,
            seasonNumber: episode ? 1 : nil, episodeNumber: episode ? n : nil,
            qualityTags: [], duration: 1000, width: 0, height: 0, videoCodec: nil,
            audioCodec: nil, frameRate: nil, hdrType: nil, thumbnailPath: nil,
            probeStatus: .pending, playbackPosition: 0, isWatched: false, lastPlayedAt: nil, addedAt: date
        )
    }

    func testStreamVersionTracksReplacementAndCredentialRotation() throws {
        var src = MediaSource(name: "Movies", kind: .smb, smbHost: "test", smbShare: "share")
        let access = try XCTUnwrap(RemoteSourceAccess.make(for: src, passwordOverride: "not-in-key"))
        var item = make(1, source: src)
        func version() -> String {
            SMBStreamingServer.StreamTarget(access: access, source: src, item: item, isPrivate: false).version
        }
        let initial = version()
        XCTAssertEqual(initial, version())
        XCTAssertFalse(initial.contains("not-in-key"))
        src.keychainAccount = UUID().uuidString
        let rotated = version()
        XCTAssertNotEqual(initial, rotated)
        item.fileFingerprint = "new-version"
        XCTAssertNotEqual(rotated, version())
    }

    func testUnavailableVolumeCannotBeTreatedAsMissingLeaf() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let access = RemoteSourceAccess.local(rootPath: root.path)
        let item = make(1, source: MediaSource(name: "Disk", kind: .local, localPath: root.path))
        XCTAssertThrowsError(try access.deleteMedia(item, isPrivate: false) { true })
        try Data([1]).write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try access.deleteMedia(item, isPrivate: false) { true })
        XCTAssertThrowsError(try access.deleteFile(relativePath: item.relativePath))
    }

    func testMissingDeletionChecksAuthorizationAndParentBoundary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let item = make(1, source: MediaSource(name: "Local", kind: .local, localPath: root.path))
        let access = RemoteSourceAccess.local(rootPath: root.path)
        XCTAssertThrowsError(try access.deleteMedia(item, isPrivate: true) { false })
        XCTAssertNoThrow(try access.deleteMedia(item, isPrivate: false) { true })
        let parent = root.appendingPathComponent("Folder")
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: root.deletingLastPathComponent())
        XCTAssertThrowsError(try access.deleteMedia(item, isPrivate: false) { true }) {
            XCTAssertEqual(($0 as NSError).code, 403)
        }
        try FileManager.default.removeItem(at: parent)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString))
        XCTAssertThrowsError(try access.deleteMedia(item, isPrivate: false) { true })
    }

    func testDeletionRejectsChangedFileAndAmbiguousPaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Folder"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let item = make(1, source: MediaSource(name: "Local", kind: .local, localPath: root.path))
        let url = root.appendingPathComponent(item.relativePath)
        try Data([42]).write(to: url)
        let access = RemoteSourceAccess.local(rootPath: root.path)
        XCTAssertThrowsError(try access.deleteMedia(item, isPrivate: false, authorized: { true }))
        XCTAssertEqual(try Data(contentsOf: url), Data([42]))
        for path in ["/a.mp4", "a//b.mp4", "a\\b.mp4", "a/../b.mp4", "a/"] {
            XCTAssertThrowsError(try RemoteSourceAccess.validateRelativeFilePath(path))
        }
    }

    func testCoverFailureDoesNotMarkDownloadedVideoIncomplete() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "cover.sqlite", isPrivate: false)
        defer { db.close() }
        let src = MediaSource(name: "Source", kind: .local)
        let item = make(1, source: src)
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [item], saving: src))
        let saved = try XCTUnwrap(db.fetchAllItems().first)
        let metadata = MediaProbeResult(duration: 120, width: 1920, height: 1080, videoCodec: "H264",
            audioCodec: nil, frameRate: nil, hdrType: nil, thumbnailPath: nil, needsTimelineFix: false,
            timelineIssue: nil, capturedAt: nil, cameraModel: nil)
        XCTAssertEqual(DatabaseManager.ProbeUpdateBatchItem(item: saved, result: nil).status, .failed)
        let update = DatabaseManager.ProbeUpdateBatchItem(item: saved, result: metadata)
        XCTAssertEqual(update.status, .done)
        XCTAssertEqual(db.batchUpdateProbeResults([update]), Set([item.id]))
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [item]))
        XCTAssertEqual(db.fetchAllItems().first?.probeStatus, .done)
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [item], retryFailed: true))
        XCTAssertEqual(db.fetchAllItems().first?.probeStatus, .pending)
    }

    func testFollowUpSkipsUnavailableEpisodesAndDoesNotLoop() {
        let src = MediaSource(name: "Show", kind: .local)
        var items = (1...3).map { make($0, source: src, kind: .episode) }
        items[0].isWatched = true
        items[0].lastPlayedAt = Date(timeIntervalSince1970: 1)
        items[1].probeStatus = .downloading
        var group = LibraryShelves(sources: [src], items: items).seriesGroups[0]
        XCTAssertEqual(group.followUp?.episode.id, items[2].id)
        group.episodes[2].isWatched = true
        group.episodes[2].lastPlayedAt = Date(timeIntervalSince1970: 2)
        XCTAssertNil(group.followUp)
    }

    func testSeriesFromDifferentSourcesStaySeparate() {
        let sources = ["A", "B"].map { MediaSource(name: $0, kind: .local) }
        let episodes = sources.map { make(1, source: $0, kind: .episode) }
        let shelves = LibraryShelves(sources: sources, items: episodes)
        let web = RemoteWebServer.NormalLibrarySnapshot(dataVersion: 1, sources: sources, items: episodes)
        XCTAssertEqual(shelves.seriesGroups.map { $0.episodes.count }, [1, 1])
        XCTAssertEqual(Set(web.mapSeries { $0.id }), Set(episodes.map { $0.seriesGroupID }))
    }

    func testPatchesMatchStableFullRebuild() {
        let films = MediaSource(name: "Cinema", kind: .local)
        let photos = MediaSource(name: "Home", kind: .local, contentType: .homeMedia)
        let sources = [films, photos]
        var items = (0..<64).map { i in
            make(i, source: i % 3 == 0 ? photos : films,
                 kind: i % 3 == 0 ? .photo : (i % 2 == 0 ? .movie : .episode))
        }
        var shelves = LibraryShelves(sources: sources, items: items)
        for round in 0..<12 {
            var changes: [MediaItem] = []
            for i in stride(from: round % 4, to: items.count, by: 4) {
                items[i].thumbnailPath = round >= 8 ? nil : "/thumb/\(i)"
                items[i].probeStatus = round >= 8 ? .downloading : .done
                items[i].capturedAt = Date(timeIntervalSince1970: Double((i + round) % 7))
                items[i].playbackPosition = round >= 4 ? 0 : 80
                items[i].lastPlayedAt = Date(timeIntervalSince1970: Double(round))
                changes.append(items[i])
            }
            shelves.apply(changes)
            let full = LibraryShelves(sources: sources, items: items)
            XCTAssertEqual(shelves.items, full.items)
            XCTAssertEqual(shelves.itemsBySourceId, full.itemsBySourceId)
            XCTAssertEqual(shelves.homeItemsBySourceId, full.homeItemsBySourceId)
            XCTAssertEqual(shelves.homeMediaItems, full.homeMediaItems)
            XCTAssertEqual(shelves.movieItems, full.movieItems)
            XCTAssertEqual(shelves.seriesGroups, full.seriesGroups)
            XCTAssertEqual(shelves.recentlyAddedItems, full.recentlyAddedItems)
            XCTAssertEqual(shelves.continueWatchingItems, full.continueWatchingItems)
            XCTAssertEqual(shelves.coverPathBySourceId, full.coverPathBySourceId)
            XCTAssertEqual(shelves.heroItem, full.heroItem)
        }
        let list = shelves.itemsBySourceId[films.id] ?? []
        let fast = MediaFolderListing.build(items: list, currentPath: "Folder", sortedByPath: true)
        XCTAssertEqual(fast.files, MediaFolderListing.build(items: list.reversed(), currentPath: "Folder").files)
    }

    func testCastContinuationStaysWithinSharedShow() {
        let src = MediaSource(name: "Episodes", kind: .local)
        let a = make(1, source: src, kind: .episode)
        var b = make(2, source: src, kind: .episode)
        let c = make(3, source: src, kind: .episode)
        let other = make(2, source: MediaSource(name: "Other", kind: .local), kind: .episode)
        XCTAssertEqual(CastContinuation.next(after: a, shared: [other,c,a,b])?.id, b.id)
        XCTAssertEqual(CastContinuation.next(after: b, shared: [c,b])?.id, c.id)
        b.probeStatus = .downloading
        XCTAssertEqual(CastContinuation.next(after: a, shared: [other,b,c])?.id, c.id)
        XCTAssertNil(CastContinuation.next(after: c, shared: [a,b,c]))
        XCTAssertTrue(CastContinuation.ended(position: 997, duration: 1000, age: 4, paused: false))
        XCTAssertFalse(CastContinuation.ended(position: 997, duration: 1000, age: 4, paused: true))
        XCTAssertFalse(CastContinuation.ended(position: 997, duration: 1000, age: 20, paused: false))
        XCTAssertFalse(CastContinuation.ended(position: 945, duration: 1000, age: 4, paused: false))
    }

    func testCastUsesLatestPlayableEpisodeAfterRescan() {
        let source = MediaSource(name: "Series", kind: .local)
        let first = make(1, source: source, kind: .episode)
        var second = make(2, source: source, kind: .episode)
        let third = make(3, source: source, kind: .episode)
        second.probeStatus = .downloading
        var catalog = [first.id: first, third.id: third]
        XCTAssertEqual(CastContinuation.next(playing: first, catalog: catalog)?.id, third.id)
        catalog[second.id] = second
        XCTAssertEqual(CastContinuation.next(playing: first, catalog: catalog)?.id, third.id)
        second.probeStatus = .done
        catalog[second.id] = second
        XCTAssertEqual(CastContinuation.next(playing: first, catalog: catalog)?.id, second.id)
        catalog[first.id]?.fileFingerprint = "replaced"
        XCTAssertNil(CastContinuation.next(playing: first, catalog: catalog))
        catalog[first.id] = nil
        XCTAssertNil(CastContinuation.next(playing: first, catalog: catalog))
    }

    func testWebProgressChangesEpisodeAndHeroWithoutMutatingPreviousSnapshot() throws {
        let src = MediaSource(name: "Episodes", kind: .local)
        let a = make(1, source: src, kind: .episode)
        let b = make(2, source: src, kind: .episode)
        let base = RemoteWebServer.NormalLibrarySnapshot(dataVersion: 1, sources: [src], items: [b, a])
        let playing = try XCTUnwrap(base.patchingProgress(itemId: b.id, position: 100, duration: nil,
                                                        isWatched: false, playedAt: Date(), newVersion: 2))
        XCTAssertEqual(base.mapSeries { $0.nextUpEpisode?.id }, [a.id])
        XCTAssertEqual(playing.mapSeries { $0.nextUpEpisode?.id }, [b.id])
        XCTAssertEqual(playing.mapItems { $0.playbackPosition }, [100, 0])
        XCTAssertEqual(playing.heroItem?.playbackPosition, 100)
        let done = try XCTUnwrap(playing.patchingProgress(itemId: b.id, position: 0, duration: nil,
                                                        isWatched: true, playedAt: Date(), newVersion: 3))
        XCTAssertTrue(done.continueWatchingItems.isEmpty)
        XCTAssertEqual(done.mapSeries { $0.nextUpEpisode?.id }, [a.id])
        XCTAssertEqual(playing.continueWatchingItems.first?.id, b.id)
        XCTAssertEqual(base.item(id: b.id)?.playbackPosition, 0)
    }

    func testLateProbeAndPendingEditsCannotOverwriteReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "replace.sqlite", isPrivate: false)
        defer { db.close() }
        let source = MediaSource(name: "Test", kind: .local)
        let original = make(1, source: source)
        XCTAssertTrue(db.upsertScannedItems(sourceId: source.id, items: [original], saving: source))
        let old = try XCTUnwrap(db.fetchAllItems().first)
        var replacement = original
        replacement.fileSize += 100
        XCTAssertTrue(db.upsertScannedItems(sourceId: source.id, items: [replacement]))
        let current = try XCTUnwrap(db.fetchAllItems().first)
        XCTAssertEqual(old.id, current.id)
        XCTAssertNotEqual(old.fileFingerprint, current.fileFingerprint)
        let fresh = DatabaseManager.ProbeUpdateBatchItem(itemId: current.id, fingerprint: current.fileFingerprint,
            duration: 75, width: 640, height: 360, videoCodec: "AV1", audioCodec: nil, frameRate: nil,
            hdrType: nil, thumbnailPath: "fresh.jpg", status: .done, needsTimelineFix: false,
            timelineIssue: nil, capturedAt: nil, cameraModel: nil)
        XCTAssertEqual(db.batchUpdateProbeResults([fresh]), [current.id])
        let stale = DatabaseManager.ProbeUpdateBatchItem(item: old, result: nil)
        XCTAssertEqual(db.batchUpdateProbeResults([stale]), [])
        XCTAssertFalse(db.updateTimelineFix(itemId: old.id, fingerprint: old.fileFingerprint, needsFix: true, issue: "stale"))
        var stored = try XCTUnwrap(db.fetchAllItems().first)
        stale.apply(to: &stored)
        var edits = PendingMediaEdits(fingerprint: old.fileFingerprint)
        edits.progress = (42, 1000, false, Date())
        edits.timeline = (true, "old")
        edits.apply(to: &stored)
        XCTAssertEqual(stored.duration, 75)
        XCTAssertEqual(stored.probeStatus, .done)
        XCTAssertEqual(stored.thumbnailPath, "fresh.jpg")
        XCTAssertEqual(stored.playbackPosition, 0)
        XCTAssertFalse(stored.needsTimelineFix)
    }

    func testRemoteMoveRequiresCompleteScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "move.sqlite", isPrivate: false)
        defer { db.close() }
        let old = MediaSource(name: "Test", kind: .smb, smbHost: "old", smbShare: "video")
        XCTAssertTrue(db.upsertScannedItems(sourceId: old.id, items: [make(1, source: old)], saving: old))
        var moved = old
        moved.smbHost = "new"
        let dir = root.appendingPathComponent("new")
        let access = RemoteSourceAccess.local(rootPath: dir.path)
        do {
            _ = try await LibraryManager.scanForSave(moved, replacing: old, password: "", access: access)
            XCTFail("Unavailable location must not return a snapshot")
        } catch {}
        XCTAssertThrowsError(try db.persistRemoteSource(moved, replacing: old, password: ""))
        let partial = ScanSnapshot(items: [], skipped: ["restricted"])
        XCTAssertThrowsError(try db.persistRemoteSource(moved, replacing: old, password: "", scan: partial))
        XCTAssertEqual(db.fetchSources().first?.smbHost, "old")
        XCTAssertEqual(db.fetchAllItems().first?.relativePath, "Folder/Film1.mp4")
        var renamed = old
        renamed.name = "Updated"
        let noScan = try await LibraryManager.scanForSave(renamed, replacing: old, password: "", access: access)
        XCTAssertNil(noScan)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(count: 32768).write(to: dir.appendingPathComponent("new.mp4"))
        let scan = try await LibraryManager.scanForSave(moved, replacing: old, password: "", access: access)
        _ = try db.persistRemoteSource(moved, replacing: old, password: "", scan: scan)
        XCTAssertEqual(db.fetchSources().first?.smbHost, "new")
        XCTAssertEqual(db.fetchAllItems().map(\.relativePath), ["new.mp4"])
    }

    func testSameRootEditRetiresOnlyMissingAccessibleFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "retired.sqlite", isPrivate: false)
        defer { db.close() }
        let source = MediaSource(name: "Test", kind: .smb, smbHost: "nas", smbShare: "media")
        let kept = make(1, source: source), removed = make(2, source: source)
        var restricted = make(3, source: source)
        restricted.relativePath = "restricted/hidden.mp4"
        XCTAssertTrue(db.upsertScannedItems(sourceId: source.id, items: [kept, removed, restricted], saving: source))
        var edit = source
        edit.contentType = .movies
        let saved = try db.persistRemoteSource(edit, replacing: source, password: "",
            scan: ScanSnapshot(items: [kept], skipped: ["restricted"]))
        XCTAssertEqual(saved.retiredIDs, [removed.id])
        XCTAssertEqual(Set(db.fetchAllItems().map(\.id)), [kept.id, restricted.id])
    }

    func testSamePathAcrossRootsDoesNotReuseMediaIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "roots.sqlite", isPrivate: false)
        defer { db.close() }
        let source = MediaSource(name: "Original", kind: .smb, smbHost: "nas-a", smbShare: "media")
        var old = make(1, source: source)
        old.playbackPosition = 123
        old.isWatched = true
        let thumb = db.thumbnailsDirectory.appendingPathComponent("old.jpg")
        try Data([1]).write(to: thumb)
        old.thumbnailPath = thumb.path
        XCTAssertTrue(db.upsertScannedItems(sourceId: source.id, items: [old], saving: source))
        var renamed = source
        renamed.name = "Renamed"
        let normal = ScanSnapshot(items: [make(1, source: source)], skipped: [])
        _ = try db.persistRemoteSource(renamed, replacing: source, password: "", scan: normal)
        let retained = try XCTUnwrap(db.fetchAllItems().first)
        XCTAssertEqual(retained.id, old.id)
        XCTAssertEqual(retained.playbackPosition, 123)
        var moved = renamed
        moved.smbHost = "nas-b"
        let fresh = make(1, source: moved)
        let oldSubs = db.subtitlesCacheDirectory.appendingPathComponent(old.id.uuidString)
        try FileManager.default.createDirectory(at: oldSubs, withIntermediateDirectories: true)
        try Data([1]).write(to: oldSubs.appendingPathComponent("cached.srt"))
        let commit = try db.persistRemoteSource(moved, replacing: renamed, password: "",
                                                scan: ScanSnapshot(items: [fresh], skipped: []))
        XCTAssertEqual(commit.retiredIDs, [old.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldSubs.path))
        let stored = try XCTUnwrap(db.fetchAllItems().first)
        XCTAssertEqual(stored.id, fresh.id)
        XCTAssertNotEqual(stored.id, old.id)
        XCTAssertEqual(stored.fileFingerprint, retained.fileFingerprint)
        XCTAssertEqual(stored.playbackPosition, 0)
        XCTAssertFalse(stored.isWatched)
        XCTAssertNil(stored.thumbnailPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: thumb.path))
        XCTAssertFalse(db.updatePlaybackProgress(itemId: old.id, fingerprint: retained.fileFingerprint,
            position: 222, duration: 400, isWatched: false, playedAt: Date()))
    }

    func testLatePlaybackRejectedAfterReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "progress.sqlite", isPrivate: false)
        defer { db.close() }
        let src = MediaSource(name: "Local", kind: .local)
        var item = make(1, source: src)
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [item], saving: src))
        let original = try XCTUnwrap(db.fetchAllItems().first)
        item.fileSize += 1
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [item]))
        let current = try XCTUnwrap(db.fetchAllItems().first)
        XCTAssertEqual(current.id, original.id)
        XCTAssertTrue(db.updatePlaybackProgress(itemId: current.id, fingerprint: current.fileFingerprint,
            position: 20, duration: 100, isWatched: false, playedAt: Date()))
        for duration in [400.0, nil] {
            XCTAssertFalse(db.updatePlaybackProgress(itemId: original.id, fingerprint: original.fileFingerprint,
                position: 0, duration: duration, isWatched: true, playedAt: Date()))
        }
        let saved = try XCTUnwrap(db.fetchAllItems().first)
        XCTAssertEqual(saved.duration, 100)
        XCTAssertEqual(saved.playbackPosition, 20)
        XCTAssertFalse(saved.isWatched)
    }

    func testCoverURLFollowsCoverIdentity() {
        var item = make(1, source: MediaSource(name: "Test", kind: .local))
        XCTAssertEqual(item.webThumbnailURL(privateToken: nil), "")
        item.thumbnailPath = "/sensitive/\(UUID().uuidString).jpg"
        let first = item.webThumbnailURL(privateToken: nil)
        XCTAssertTrue(first.contains("?v="))
        XCTAssertFalse(first.contains("sensitive"))
        let replacement = UUID()
        item.thumbnailPath = "/sensitive/\(replacement.uuidString).enc"
        XCTAssertNotEqual(first, item.webThumbnailURL(privateToken: nil))
        XCTAssertEqual(item.webThumbnailVersion, replacement)
        XCTAssertEqual(item.webThumbnailURL(privateToken: "abc"),
                       "/api/private/thumb/\(item.id.uuidString)?pt=abc&v=\(replacement.uuidString)")
    }

    func testOldHeadlessCompletionCannotEndReplacementProbe() {
        let state = RemoteAPIStateStore()
        let source = UUID()
        let old = AtomicFlag(), current = AtomicFlag()
        XCTAssertTrue(state.beginHeadlessProbe(sourceId: source, flag: old))
        state.cancelHeadlessProbe(sourceId: source)
        XCTAssertTrue(old.isSet)
        XCTAssertTrue(state.beginHeadlessProbe(sourceId: source, flag: current))
        state.endHeadlessProbe(sourceId: source, flag: old)
        XCTAssertFalse(state.beginHeadlessProbe(sourceId: source, flag: AtomicFlag()))
        state.cancelHeadlessProbe(sourceId: source)
        XCTAssertTrue(current.isSet)
    }

    func testPendingWatchedAndResetPreserveLastValidDuration() {
        var item = make(1, source: MediaSource(name: "Test", kind: .local))
        var edits = PendingMediaEdits(fingerprint: item.fileFingerprint)
        let date = Date()
        edits.recordProgress(position: 12, duration: 125, watched: false, date: date)
        for duration: Double? in [nil, .infinity, .nan, 0] {
            edits.recordProgress(position: 0, duration: duration, watched: true, date: date)
            edits.apply(to: &item)
            XCTAssertEqual(item.duration, 125)
            XCTAssertTrue(item.isWatched)
        }
        edits.recordProgress(position: 0, duration: nil, watched: false, date: date.addingTimeInterval(1))
        edits.apply(to: &item)
        XCTAssertFalse(item.isWatched)
        XCTAssertEqual(item.duration, 125)
    }

    func testFailedProbeDoesNotRestoreEarlierMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "failed.sqlite", isPrivate: false)
        defer { db.close() }
        let src = MediaSource(name: "Test", kind: .local)
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [make(2, source: src)], saving: src))
        let old = try XCTUnwrap(db.fetchAllItems().first)
        let failed = DatabaseManager.ProbeUpdateBatchItem(item: old, result: nil)
        XCTAssertTrue(db.updatePlaybackProgress(itemId: old.id, fingerprint: old.fileFingerprint,
            position: 77, duration: 2100, isWatched: false, playedAt: Date()))
        XCTAssertTrue(db.updateTimelineFix(itemId: old.id, fingerprint: old.fileFingerprint,
                                           needsFix: true, issue: "new"))
        var inMemory = try XCTUnwrap(db.fetchAllItems().first)
        failed.apply(to: &inMemory)
        XCTAssertEqual(db.batchUpdateProbeResults([failed]), [old.id])
        let stored = try XCTUnwrap(db.fetchAllItems().first)
        XCTAssertEqual(stored, inMemory)
        XCTAssertEqual(stored.probeStatus, .failed)
        XCTAssertEqual(stored.duration, 2100)
        XCTAssertTrue(stored.needsTimelineFix)
        XCTAssertEqual(stored.timelineIssue, "new")
    }

    func testProbeRetiresOnlyTheUnusedCoverAfterCommit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "covers.sqlite", isPrivate: false)
        defer { db.close() }
        let src = MediaSource(name: "Test", kind: .local)
        func cover() throws -> String {
            let url = db.thumbnailsDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
            try Data([1]).write(to: url)
            return url.path
        }
        var item = make(1, source: src)
        item.thumbnailPath = try cover()
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [item], saving: src))
        let old = try XCTUnwrap(db.fetchAllItems().first)
        let replacement = try cover()
        let result = MediaProbeResult(duration: 50, width: 100, height: 100, videoCodec: nil,
            audioCodec: nil, frameRate: nil, hdrType: nil, thumbnailPath: replacement,
            needsTimelineFix: false, timelineIssue: nil, capturedAt: nil, cameraModel: nil)
        XCTAssertEqual(db.batchUpdateProbeResults([.init(item: old, result: result)]), [old.id])
        XCTAssertFalse(fm.fileExists(atPath: try XCTUnwrap(old.thumbnailPath)))
        XCTAssertTrue(fm.fileExists(atPath: replacement))
        var stale = old
        stale.fileFingerprint = "stale"
        stale.thumbnailPath = replacement
        let late = try cover()
        let outdated = MediaProbeResult(duration: 99, width: 200, height: 100, videoCodec: nil,
            audioCodec: nil, frameRate: nil, hdrType: nil, thumbnailPath: late,
            needsTimelineFix: false, timelineIssue: nil, capturedAt: nil, cameraModel: nil)
        XCTAssertEqual(db.batchUpdateProbeResults([.init(item: stale, result: outdated)]), [])
        XCTAssertFalse(fm.fileExists(atPath: late))
        XCTAssertTrue(fm.fileExists(atPath: replacement))
    }

    func testScopedDatabaseReads() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "scoped.sqlite", isPrivate: false)
        defer { db.close() }
        for i in 0..<2 {
            let src = MediaSource(name: "Source \(i)", kind: .local)
            let pending = make(1, source: src)
            var done = make(2, source: src)
            done.probeStatus = .done
            XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [pending, done], saving: src))
            XCTAssertEqual(db.itemCount(sourceId: src.id), 2)
            XCTAssertEqual(db.pendingItems(sourceId: src.id).map(\.id), [pending.id])
        }
        XCTAssertEqual(db.upgradeOutdatedScraperMetadata(), 0)
    }

    func testBatchTimelineSortAndSourceRename() {
        let a = MediaSource(name: "Home A", kind: .local, contentType: .homeMedia)
        let b = MediaSource(name: "Home B", kind: .local, contentType: .homeMedia)
        var items = (0..<2048).map { make($0, source: $0 % 2 == 0 ? a : b, kind: .photo) }
        var shelves = LibraryShelves(sources: [a, b], items: items)
        shelves.renameSource(id: a.id, name: "New name")
        XCTAssertEqual(shelves.sources.first?.name, "New name")
        XCTAssertEqual(shelves.sourcesById[a.id]?.name, "New name")
        var changes: [MediaItem] = []
        for i in stride(from: 0, to: items.count, by: 3) {
            if i % 5 != 0 { items[i].capturedAt = Date(timeIntervalSince1970: Double(i % 11)) }
            items[i].thumbnailPath = "/tmp/\(i)"
            changes.append(items[i])
        }
        shelves.apply(changes.reversed())
        let rebuilt = LibraryShelves(sources: [a, b], items: items)
        XCTAssertEqual(shelves.homeMediaItems, rebuilt.homeMediaItems)
        XCTAssertEqual(shelves.homeItemsBySourceId, rebuilt.homeItemsBySourceId)
    }

    @MainActor
    func testCancellationSurvivesScanToProbeGapAndSleep() async {
        let tasks = BackgroundTaskCenter.shared
        let normal = tasks.cancellationFlag(isPrivate: false)
        let hidden = tasks.cancellationFlag(isPrivate: true)
        tasks.cancelActiveTasks(isPrivate: false)
        XCTAssertTrue(normal.isSet)
        XCTAssertFalse(hidden.isSet)
        let next = tasks.cancellationFlag(isPrivate: false)
        XCTAssertFalse(next.isSet)
        tasks.handleSystemWillSleep()
        XCTAssertTrue(next.isSet)
        XCTAssertTrue(hidden.isSet)
        XCTAssertFalse(tasks.cancellationFlag(isPrivate: true).isSet)
    }

    func testCancelledWriteDoesNotRetry() async {
        var attempts = 0
        do {
            _ = try await ProbeWriteReport.write {
                attempts += 1
                throw CancellationError()
            }
            XCTFail("Cancelled write returned success")
        } catch is CancellationError {
            XCTAssertEqual(attempts, 1)
        } catch {
            XCTFail(error.localizedDescription)
        }
    }

    func testProbeWriteRollbackRetryAndReporting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "probe.sqlite", isPrivate: false)
        defer { db.close() }
        let source = MediaSource(name: "A", kind: .local)
        let first = make(1, source: source), second = make(2, source: source)
        XCTAssertTrue(db.upsertScannedItems(sourceId: source.id, items: [first, second], saving: source))
        let batch = db.fetchAllItems().sorted { $0.title < $1.title }.map { item in
            DatabaseManager.ProbeUpdateBatchItem(itemId: item.id, fingerprint: item.fileFingerprint, duration: 99, width: 640, height: 360,
                videoCodec: nil, audioCodec: nil, frameRate: nil, hdrType: nil, thumbnailPath: nil,
                status: .done, needsTimelineFix: false, timelineIssue: nil, capturedAt: nil, cameraModel: nil)
        }
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("probe.sqlite").path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let trigger = "CREATE TRIGGER fail_probe BEFORE UPDATE ON media_items WHEN OLD.id = '\(second.id.uuidString)' BEGIN SELECT RAISE(ABORT, 'write failure'); END"
        XCTAssertEqual(sqlite3_exec(handle, trigger, nil, nil, nil), SQLITE_OK)
        var attempts = 0
        let rejected = try await ProbeWriteReport.write {
            attempts += 1
            return db.batchUpdateProbeResults(batch)
        }
        XCTAssertEqual(attempts, 3)
        XCTAssertTrue(rejected.isEmpty)
        XCTAssertEqual(db.pendingItems(sourceId: source.id).count, 2)
        var report = ProbeWriteReport()
        report.record(batch, written: rejected)
        XCTAssertEqual(report.saved, 0)
        XCTAssertEqual(report.unsaved, 2)
        XCTAssertEqual(report.failed, 2)
        attempts = 0
        let accepted = try await ProbeWriteReport.write {
            attempts += 1
            if attempts == 2 { XCTAssertEqual(sqlite3_exec(handle, "DROP TRIGGER fail_probe", nil, nil, nil), SQLITE_OK) }
            return db.batchUpdateProbeResults(batch)
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(accepted, [first.id, second.id])
        XCTAssertTrue(db.pendingItems(sourceId: source.id).isEmpty)
        db.deleteItems(ids: [second.id])
        XCTAssertEqual(db.batchUpdateProbeResults(batch), [first.id])
    }
}
