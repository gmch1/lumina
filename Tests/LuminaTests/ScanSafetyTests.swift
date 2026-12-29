import XCTest
import SQLite3
@testable import Lumina

final class ScanSafetyTests: XCTestCase {
    func testTrashFailureLeavesLocalFileIntact() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("keep.mkv")
        try Data([42]).write(to: file)
        let access = RemoteSourceAccess.local(rootPath: root.path)
        var attempted = false
        XCTAssertThrowsError(try access.deleteFile(relativePath: "keep.mkv") { _ in
            attempted = true
            throw CocoaError(.fileWriteNoPermission)
        })
        XCTAssertTrue(attempted)
        XCTAssertEqual(try Data(contentsOf: file), Data([42]))
        XCTAssertThrowsError(try access.deleteFile(relativePath: "keep.mkv") { _ in
            throw CocoaError(.fileNoSuchFile)
        }) { XCTAssertTrue($0.localizedDescription.contains("废纸篓")) }
        try access.deleteFile(relativePath: "keep.mkv") { url in
            try FileManager.default.removeItem(at: url)
            throw CocoaError(.fileNoSuchFile)
        }
    }

    func testWalkDoesNotReturnPartialResults() throws {
        var visited: [String] = []
        XCTAssertThrowsError(try RemoteDirectoryWalk.collect { path in
            visited.append(path)
            if path == "offline" { throw CocoaError(.fileReadNoPermission) }
            return (path.isEmpty ? ["ok", "offline"] : [], [])
        })
        XCTAssertEqual(visited, ["", "ok", "offline"])
        XCTAssertThrowsError(try RemoteDirectoryWalk.collect(maxDepth: 1) { path in
            ([path.isEmpty ? "nested" : path + "/nested"], [])
        })
    }

    func testDeepWalkAndCancellation() async throws {
        var count = 0
        _ = try RemoteDirectoryWalk.collect { path in
            count += 1
            return (count < 12 ? [path.isEmpty ? "nested" : path + "/nested"] : [], [])
        }
        XCTAssertEqual(count, 12)
        let worker = Task {
            try RemoteDirectoryWalk.collect { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return ([], [])
            }
        }
        do {
            _ = try await worker.value
            XCTFail("Cancelled walk returned a snapshot")
        } catch is CancellationError {}
    }

    func testLibraryTypeChangeRequiresRescanAndIndexesPhotos() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data([1]).write(to: root.appendingPathComponent("pic.jpg"))
        let ignored = root.appendingPathComponent("#recycle")
        try fm.createDirectory(at: ignored, withIntermediateDirectories: true)
        try Data([1]).write(to: ignored.appendingPathComponent("ignored.mkv"))
        let original = MediaSource(name: "A", kind: .local, localPath: root.path)
        var edited = original
        edited.name = "B"
        XCTAssertTrue(original.hasSameScanConfiguration(as: edited))
        XCTAssertFalse(edited.needsScan(replacing: original, password: ""))
        edited.contentType = .homeMedia
        XCTAssertTrue(edited.needsScan(replacing: original, password: ""))
        XCTAssertFalse(original.hasSameScanConfiguration(as: edited))
        let access = RemoteSourceAccess.local(rootPath: root.path)
        let movies = try await LibraryManager.scanItems(for: original, access: access)
        let photos = try await LibraryManager.scanItems(for: edited, access: access)
        XCTAssertTrue(movies.items.isEmpty)
        XCTAssertEqual(photos.items.map(\.mediaKind), [.photo])
        try fm.removeItem(at: root)
        do {
            _ = try await LibraryManager.scanItems(for: edited, access: access)
            XCTFail("Missing root returned an empty snapshot")
        } catch {}
    }

    func testRestrictedSubtreeKeepsOnlyItsOwnRows() async throws {
        var skipped = Set<String>()
        var visited: [String] = []
        _ = try RemoteDirectoryWalk.collect(onSkipped: { skipped.insert($0) }) { path in
            visited.append(path)
            if path == "vault" { throw CocoaError(.fileReadNoPermission) }
            return (path.isEmpty ? ["vault", "#snapshot", "open", "@Recycle", "open"] : [""], [])
        }
        XCTAssertEqual(visited, ["", "vault", "open"])
        XCTAssertEqual(skipped, ["vault"])
        XCTAssertThrowsError(try RemoteDirectoryWalk.collect(onSkipped: { _ in XCTFail() }) { _ in
            throw CocoaError(.fileReadNoPermission)
        })
        XCTAssertThrowsError(try RemoteDirectoryWalk.collect(onSkipped: { _ in XCTFail() }) { path in
            if !path.isEmpty { throw URLError(.networkConnectionLost) }
            return (["offline"], [])
        })
        XCTAssertThrowsError(try RemoteDirectoryWalk.collect(maxDirectories: 1) { _ in (["child"], []) })

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "partial.sqlite", isPrivate: false)
        defer { db.close() }
        let source = MediaSource(name: "Test", kind: .local, localPath: root.path)
        for name in ["vault", "vault2"] {
            let dir = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(count: 32768).write(to: dir.appendingPathComponent("old.mkv"))
        }
        var items = try await LibraryManager.scanItems(for: source, access: .local(rootPath: root.path)).items
        XCTAssertEqual(items.count, 2)
        for i in items.indices { items[i].playbackPosition = 42 }
        XCTAssertTrue(db.upsertScannedItems(sourceId: source.id, items: items, saving: source))
        XCTAssertTrue(db.upsertScannedItems(sourceId: source.id, items: [], expected: source,
                                            skipped: skipped, forceRefresh: true))
        XCTAssertEqual(db.fetchAllItems().map(\.relativePath), ["vault/old.mkv"])
        XCTAssertEqual(db.fetchAllItems().first?.playbackPosition, 42)
    }

    func testCancellingOneScanKeepsSibling() async {
        var queue = LibraryScanQueue()
        let source = MediaSource(name: "Test", kind: .local)
        let first = UUID(), sibling = UUID()
        queue.pending = [(source, .scan, first, false), (source, .scan, sibling, false)]
        queue.cancel(first)
        XCTAssertEqual(queue.pending.map { $0.taskId }, [sibling])
        let worker = Task<ScanSnapshot, Error> {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return ScanSnapshot(items: [], skipped: [])
        }
        queue.workers[first] = worker
        queue.cancel(first)
        XCTAssertTrue(worker.isCancelled)
        XCTAssertEqual(queue.pending.map { $0.taskId }, [sibling])
        _ = await worker.result
    }

    func testStaleSourceCannotBeReinsertedOrReconciled() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "edit.sqlite", isPrivate: false)
        defer { db.close() }
        let source = MediaSource(name: "Test", kind: .smb, smbHost: "test", smbShare: "share")
        XCTAssertTrue(db.saveSource(source))
        var updated = source
        updated.contentType = .homeMedia
        XCTAssertTrue(db.saveSource(updated, expected: source))
        XCTAssertFalse(db.upsertScannedItems(sourceId: source.id, items: [], expected: source))
        db.deleteSource(id: source.id)
        XCTAssertThrowsError(try db.persistRemoteSource(updated, replacing: updated, password: ""))
        XCTAssertTrue(db.fetchSources().isEmpty)
    }

    func testSharedDownloadMarkersAcrossProtocols() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = ["Done.mkv", "Partial.mkv.!qB", "Busy.mp4", "Busy.mp4.!qB", "incomplete/Test.mkv"].map {
            MediaFileEntry(relativePath: $0, name: ($0 as NSString).lastPathComponent,
                         isDirectory: false, size: 8_000_000, modifiedAt: date, allocatedSize: 32_768)
        }
        for kind in [SourceKind.local, .smb, .webdav, .nfs, .ftp, .ftps] {
            let source = MediaSource(name: "NAS", kind: kind)
            let items = try LibraryManager.scannedItems(for: source, entries: entries)
            let states = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0.probeStatus) })
            XCTAssertEqual(states, ["Done.mkv": .pending, "Partial.mkv.!qB": .downloading,
                                    "Busy.mp4": .downloading, "incomplete/Test.mkv": .downloading])
        }
    }

    func testForceRefreshClearsDownloadingThumbnailReference() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "download.sqlite", isPrivate: false)
        defer { db.close() }
        let src = MediaSource(name: "A", kind: .local, localPath: root.path)
        try Data([1]).write(to: root.appendingPathComponent("short.mkv"))
        let scan = try await LibraryManager.scanItems(for: src, access: .local(rootPath: root.path))
        var item = try XCTUnwrap(scan.items.first)
        XCTAssertEqual(item.probeStatus, .downloading)
        let thumb = db.thumbnailsDirectory.appendingPathComponent("cover.jpg")
        try Data([1]).write(to: thumb)
        item.thumbnailPath = thumb.path
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [item], saving: src))
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: scan.items, forceRefresh: true))
        let refreshed = try XCTUnwrap(db.fetchAllItems().first)
        XCTAssertEqual(refreshed.probeStatus, .downloading)
        XCTAssertNil(refreshed.thumbnailPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: thumb.path))
    }

    func testFailedReconciliationRollsBackRowsTimestampAndThumbnail() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(baseDirectory: root, dbFileName: "test.sqlite", isPrivate: false)
        defer { db.close() }
        let src = MediaSource(name: "A", kind: .local, localPath: root.path)
        let thumb = db.thumbnailsDirectory.appendingPathComponent("cover.jpg")
        try Data([1]).write(to: thumb)
        try Data(count: 32768).write(to: root.appendingPathComponent("old.mkv"))
        let items = try await LibraryManager.scanItems(for: src, access: .local(rootPath: root.path))
        var item = try XCTUnwrap(items.items.first)
        item.thumbnailPath = thumb.path
        item.playbackPosition = 42
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [item], saving: src))

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("test.sqlite").path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = "CREATE TRIGGER fail_insert BEFORE INSERT ON media_items BEGIN SELECT RAISE(ABORT, 'fail'); END"
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        var replacement = item
        replacement.relativePath = "new.mkv"
        var edited = src
        edited.name = "B"
        XCTAssertFalse(db.upsertScannedItems(sourceId: src.id, items: [replacement], scannedAt: Date(), saving: edited))
        XCTAssertEqual(db.fetchAllItems().first?.relativePath, "old.mkv")
        XCTAssertEqual(db.fetchAllItems().first?.playbackPosition, 42)
        XCTAssertEqual(db.fetchSources().first?.name, "A")
        XCTAssertNil(db.fetchSources().first?.lastScannedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: thumb.path))
        XCTAssertTrue(db.upsertScannedItems(sourceId: src.id, items: [], scannedAt: Date()))
        XCTAssertNotNil(db.fetchSources().first?.lastScannedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: thumb.path))
    }
}
