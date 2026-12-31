import XCTest
@testable import Lumina

final class RemoteWebServerTests: XCTestCase {

    func testActiveLANAddressesAreStrictlyIPv4() {
        let addrs = NetworkInterfaceHelper.activeLANIPv4Addresses()
        for addr in addrs {
            XCTAssertTrue(addr.ip.contains("."), "Expected dotted IPv4 address, got \(addr.ip)")
            XCTAssertFalse(addr.ip.contains(":"), "IPv6 must never be returned: \(addr.ip)")
            XCTAssertFalse(addr.ip.hasPrefix("127."), "Loopback should be excluded")
            XCTAssertFalse(addr.ip.hasPrefix("169.254."), "Link-local should be excluded")
        }
    }

    func testPowerStatePolicyBlocksSleepAssertionOnBatteryLowPowerAndSleep() {
        // AC power + normal mode + awake -> allowed
        XCTAssertTrue(PowerStateMonitor.shouldAllowPreventSleep(
            isServerRunning: true, userOptIn: true, isOnACPower: true, isLowPowerMode: false, isSystemSleeping: false
        ))
        // Battery power -> MUST release sleep assertion to avoid heat/battery drain
        XCTAssertFalse(PowerStateMonitor.shouldAllowPreventSleep(
            isServerRunning: true, userOptIn: true, isOnACPower: false, isLowPowerMode: false, isSystemSleeping: false
        ))
        // Low Power Mode -> MUST release sleep assertion
        XCTAssertFalse(PowerStateMonitor.shouldAllowPreventSleep(
            isServerRunning: true, userOptIn: true, isOnACPower: true, isLowPowerMode: true, isSystemSleeping: false
        ))
        // Actual system sleep releases the assertion, even if plugged in.
        XCTAssertFalse(PowerStateMonitor.shouldAllowPreventSleep(
            isServerRunning: true, userOptIn: true, isOnACPower: true, isLowPowerMode: false, isSystemSleeping: true
        ))
        // Background pre-warming policy: allowed only on AC + normal mode + awake
        XCTAssertTrue(PowerStateMonitor.shouldAllowBackgroundWork(isOnACPower: true, isLowPowerMode: false, isSystemSleeping: false))
        XCTAssertFalse(PowerStateMonitor.shouldAllowBackgroundWork(isOnACPower: false, isLowPowerMode: false, isSystemSleeping: false))
        XCTAssertFalse(PowerStateMonitor.shouldAllowBackgroundWork(isOnACPower: true, isLowPowerMode: true, isSystemSleeping: false))
    }

    @MainActor
    func testWebListenerRecoversAfterRapidSleepWakeAndRespectsStop() async throws {
        let server = RemoteWebServer.shared
        defer { server.stop() }
        let port: UInt16 = 18097
        server.start(port: port)
        // Simulate docking while the initial listener is still starting.
        server.handleSystemWillSleep()
        XCTAssertFalse(server.isRunning)
        server.handleSystemDidWake()
        server.handleSystemWillSleep()
        server.handleSystemDidWake()
        for _ in 0..<100 {
            if server.isRunning { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(server.isRunning)
        XCTAssertEqual(server.activePort, port)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/info"))
        let (_, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        server.handleSystemWillSleep()
        server.stop()
        server.handleSystemDidWake()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(server.isRunning)
    }

    func testTimelineFixHiddenFromUserQualityMenu() {
        XCTAssertFalse(PlaybackQuality.userSelectableCases.contains(.timelineFix))
        XCTAssertTrue(PlaybackQuality.userSelectableCases.contains(.original))
        XCTAssertTrue(PlaybackQuality.userSelectableCases.contains(.q1080))
    }

    func testWebVTTConversionForSRTAndASS() {
        let srt = "1\n00:00:01,250 --> 00:00:04,500\n你好 Lumina\n"
        let vttFromSRT = RemoteWebServer.convertToWebVTT(srt, ext: "srt")
        XCTAssertTrue(vttFromSRT.hasPrefix("WEBVTT"))
        XCTAssertTrue(vttFromSRT.contains("00:00:01.250 --> 00:00:04.500"))
        XCTAssertTrue(vttFromSRT.contains("你好 Lumina"))

        let ass = "Dialogue: 0,0:01:02.34,0:01:05.67,Default,,0,0,0,,{\\an8}第一行\\N第二行"
        let vttFromASS = RemoteWebServer.convertToWebVTT(ass, ext: "ass")
        XCTAssertTrue(vttFromASS.hasPrefix("WEBVTT"))
        XCTAssertTrue(vttFromASS.contains("00:01:02.340 --> 00:01:05.670"))
        XCTAssertTrue(vttFromASS.contains("第一行\n第二行"))
        XCTAssertFalse(vttFromASS.contains("\\an8"))
    }

    func testWebVTTShiftDropsPassedCuesClampsOverlapAndPreservesSettings() {
        let vtt = """
        WEBVTT

        1
        00:00:10.000 --> 00:00:25.000
        早已过去的一句

        2
        00:00:55.000 --> 00:01:05.500 align:center
        跨界台词第一行
        跨界台词第二行

        3
        01:30.250 --> 01:35.750
        后续正常台词
        """
        let shifted = RemoteWebServer.shiftWebVTT(vtt, offsetSeconds: 60.0)
        XCTAssertTrue(shifted.hasPrefix("WEBVTT"))
        XCTAssertFalse(shifted.contains("早已过去的一句"), "Cues ending before seek offset must be dropped")
        XCTAssertTrue(shifted.contains("00:00:00.000 --> 00:00:05.500 align:center"), "Overlapping cue start should clamp to 00:00:00.000 and preserve cue settings")
        XCTAssertTrue(shifted.contains("跨界台词第一行\n跨界台词第二行"))
        XCTAssertTrue(shifted.contains("00:00:30.250 --> 00:00:35.750"), "MM:SS.mmm cues should shift accurately")
        XCTAssertTrue(shifted.contains("后续正常台词"))

        // Zero offset returns original untouched
        XCTAssertEqual(RemoteWebServer.shiftWebVTT(vtt, offsetSeconds: 0), vtt)
    }

    func testSeriesNextUpEpisodeSkipsDownloadingEpisodes() {
        let srcId = UUID()
        func makeEp(_ ep: Int, fileName: String, status: ProbeStatus, watched: Bool = false) -> MediaItem {
            MediaItem(
                id: UUID(), sourceId: srcId, relativePath: fileName, fileName: fileName,
                fileSize: 500_000_000, modifiedAt: Date(), title: "Show S01E0\(ep)", secondaryTitle: nil, year: 2026,
                mediaKind: .episode, seriesName: "Show", seriesKey: "show", seasonNumber: 1, episodeNumber: ep,
                qualityTags: [], duration: 2400, width: 1920, height: 1080, videoCodec: "H.264", audioCodec: "AAC",
                frameRate: 24, hdrType: nil, thumbnailPath: nil, probeStatus: status,
                playbackPosition: 0, isWatched: watched, lastPlayedAt: nil, addedAt: Date()
            )
        }
        let ep1 = makeEp(1, fileName: "Show.S01E01.mkv", status: .done, watched: true)
        let ep2Downloading = makeEp(2, fileName: "Show.S01E02.mkv.!qB", status: .downloading, watched: false)
        let ep3Ready = makeEp(3, fileName: "Show.S01E03.mkv", status: .done, watched: false)
        let group = SeriesGroup(id: "show", title: "Show", secondaryTitle: nil, year: 2026, episodes: [ep1, ep2Downloading, ep3Ready])
        XCTAssertEqual(group.nextUpEpisode?.id, ep3Ready.id, "nextUpEpisode must skip downloading/temp episodes")
    }

    func testSnapshotInPlaceProgressPatchAdvancesVersionAndUpdatesContinueWatching() throws {
        let srcId = UUID()
        let src = MediaSource(id: srcId, name: "Movies", kind: .local, contentType: .movies, localPath: "/tmp")
        let itemId = UUID()
        let item = MediaItem(
            id: itemId, sourceId: srcId, relativePath: "Film.mp4", fileName: "Film.mp4",
            fileSize: 2_000_000_000, modifiedAt: Date(), title: "Film", secondaryTitle: nil, year: 2026,
            mediaKind: .movie, seriesName: nil, seriesKey: nil, seasonNumber: nil, episodeNumber: nil,
            qualityTags: [], duration: 7200, width: 3840, height: 2160, videoCodec: "HEVC", audioCodec: "AAC",
            frameRate: 24, hdrType: "HDR10", thumbnailPath: nil, probeStatus: .done,
            playbackPosition: 0, isWatched: false, lastPlayedAt: nil, addedAt: Date()
        )
        let snap1 = RemoteWebServer.NormalLibrarySnapshot(dataVersion: 10, sources: [src], items: [item])
        XCTAssertTrue(snap1.continueWatchingItems.isEmpty)

        let now = Date()
        let snap2 = snap1.patchingProgress(itemId: itemId, position: 1200, duration: nil, isWatched: false, playedAt: now, newVersion: 11)
        XCTAssertNotNil(snap2)
        let updated = try XCTUnwrap(snap2)
        let changes = try XCTUnwrap(updated.changes(since: snap1.libraryETag))
        let delta = RemoteWebServer.buildLibraryPayload(snap: updated, changes: changes)
        let full = RemoteWebServer.buildLibraryPayload(snap: updated)
        XCTAssertNil(delta["allItems"])
        XCTAssertNil(delta["sources"])
        XCTAssertEqual(delta["heroId"] as? String, itemId.uuidString)
        XCTAssertEqual(delta["continueWatchingIds"] as? [String], [itemId.uuidString])
        XCTAssertEqual(delta["progressItems"] as? NSArray, full["allItems"] as? NSArray)
        XCTAssertEqual(snap2?.dataVersion, 11)
        XCTAssertEqual(snap2?.changes(since: snap1.libraryETag)?.first?.playbackPosition, 1200)
        let rebuilt = RemoteWebServer.NormalLibrarySnapshot(dataVersion: 10, sources: [src], items: [item])
        XCTAssertNotEqual(rebuilt.libraryETag, snap1.libraryETag)
        XCTAssertNil(snap2?.changes(since: rebuilt.libraryETag))
        XCTAssertNil(snap2?.changes(since: "invalid"))
        XCTAssertEqual(updated.changes(since: " W/\(snap1.libraryETag) ")?.first?.id, itemId)
        XCTAssertEqual(updated.changes(since: "\(rebuilt.libraryETag), W/\(snap1.libraryETag)")?.count, 1)
        XCTAssertNil(snap1.changes(since: snap1.libraryETag))
        XCTAssertEqual(snap2?.continueWatchingItems.count, 1)
        XCTAssertEqual(snap2?.item(id: itemId)?.playbackPosition, 1200)
    }

    func testBatchUpdateProbeResultsCommitsAtomicallyInIsolatedDB() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("lumina-batch-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let db = DatabaseManager(baseDirectory: tmpDir, dbFileName: "batch.sqlite", isPrivate: false)
        defer { db.close() }

        let srcId = UUID()
        let id1 = UUID()
        let id2 = UUID()
        db.saveSource(MediaSource(id: srcId, name: "Test", kind: .local, localPath: tmpDir.path))
        db.upsertScannedItems(sourceId: srcId, items: [
            MediaItem(
                id: id1, sourceId: srcId, relativePath: "A.mkv", fileName: "A.mkv",
                fileSize: 1000, modifiedAt: Date(), title: "A", secondaryTitle: nil, year: nil,
                mediaKind: .movie, seriesName: nil, seriesKey: nil, seasonNumber: nil, episodeNumber: nil,
                qualityTags: [], duration: 0, width: 0, height: 0, videoCodec: nil, audioCodec: nil,
                frameRate: nil, hdrType: nil, thumbnailPath: nil, probeStatus: .pending,
                playbackPosition: 0, isWatched: false, lastPlayedAt: nil, addedAt: Date()
            ),
            MediaItem(
                id: id2, sourceId: srcId, relativePath: "B.mkv", fileName: "B.mkv",
                fileSize: 2000, modifiedAt: Date(), title: "B", secondaryTitle: nil, year: nil,
                mediaKind: .movie, seriesName: nil, seriesKey: nil, seasonNumber: nil, episodeNumber: nil,
                qualityTags: [], duration: 0, width: 0, height: 0, videoCodec: nil, audioCodec: nil,
                frameRate: nil, hdrType: nil, thumbnailPath: nil, probeStatus: .pending,
                playbackPosition: 0, isWatched: false, lastPlayedAt: nil, addedAt: Date()
            )
        ])

        let fingerprints = Dictionary(uniqueKeysWithValues: db.fetchAllItems().map { ($0.id, $0.fileFingerprint) })
        db.batchUpdateProbeResults([
            DatabaseManager.ProbeUpdateBatchItem(
                itemId: id1, fingerprint: try XCTUnwrap(fingerprints[id1]), duration: 3600, width: 3840, height: 2160, videoCodec: "HEVC", audioCodec: "AAC",
                frameRate: 24, hdrType: "HDR10", thumbnailPath: nil, status: .done,
                needsTimelineFix: false, timelineIssue: nil, capturedAt: nil, cameraModel: nil
            ),
            DatabaseManager.ProbeUpdateBatchItem(
                itemId: id2, fingerprint: try XCTUnwrap(fingerprints[id2]), duration: 0, width: 0, height: 0, videoCodec: nil, audioCodec: nil,
                frameRate: nil, hdrType: nil, thumbnailPath: nil, status: .downloading,
                needsTimelineFix: false, timelineIssue: nil, capturedAt: nil, cameraModel: nil
            )
        ])

        let fetched = Dictionary(uniqueKeysWithValues: db.fetchAllItems().map { ($0.id, $0) })
        XCTAssertEqual(fetched[id1]?.probeStatus, .done)
        XCTAssertEqual(fetched[id1]?.width, 3840)
        XCTAssertEqual(fetched[id1]?.hdrType, "HDR10")
        XCTAssertEqual(fetched[id2]?.probeStatus, .downloading)
    }

    @MainActor
    func testRemoteServerIPv4EndpointsAndPrivacyIsolation() async throws {
        // Seed a private item to verify Remote API NEVER leaks Private Space data
        let privMgr = PrivateSpaceManager.shared
        privMgr.resetAndEraseSpace()
        try privMgr.setupNewSpace(pin: "7410")
        let privDB = DatabaseManager(
            baseDirectory: privMgr.privateRootDirectory,
            dbFileName: "private.sqlite",
            isPrivate: true
        )
        let secretMarker = "PRIVATE_LEAK_GUARD_\(UUID().uuidString.prefix(8))"
        let privSrcId = UUID()
        let coverID = UUID()
        let coverData = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let cover = try XCTUnwrap(privMgr.writeEncryptedThumbnail(coverData, itemId: coverID))
        privDB.saveSource(MediaSource(id: privSrcId, name: secretMarker, kind: .local, localPath: "/tmp/\(secretMarker)"))
        privDB.upsertScannedItems(sourceId: privSrcId, items: [
            MediaItem(
                id: UUID(), sourceId: privSrcId, relativePath: "\(secretMarker).mkv", fileName: "\(secretMarker).mkv",
                fileSize: 1000, modifiedAt: Date(), title: secretMarker, secondaryTitle: nil, year: 2026,
                mediaKind: .movie, seriesName: nil, seriesKey: nil, seasonNumber: nil, episodeNumber: nil,
                qualityTags: [], duration: 100, width: 1920, height: 1080, videoCodec: "H.264", audioCodec: "AAC",
                frameRate: 24, hdrType: nil, thumbnailPath: cover, probeStatus: .done,
                playbackPosition: 0, isWatched: false, lastPlayedAt: nil, addedAt: Date()
            )
        ])
        defer {
            privDB.close()
            privMgr.resetAndEraseSpace()
        }

        let server = RemoteWebServer.shared
        let prevSleepPref = server.preventSystemSleep
        let prevWebPrivatePref = server.allowWebPrivateAccess
        server.preventSystemSleep = true
        server.allowWebPrivateAccess = true
        let testPort: UInt16 = 18096
        server.start(port: testPort)
        defer {
            server.stop()
            server.preventSystemSleep = prevSleepPref
            server.allowWebPrivateAccess = prevWebPrivatePref
        }

        // Wait briefly for NWListener .ready
        for _ in 0..<20 {
            if server.isRunning { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(server.isRunning)
        let expectedSleepAssertion = PowerStateMonitor.shared.isOnACPower && !PowerStateMonitor.shared.isLowPowerMode
        XCTAssertEqual(server.isPreventingSleep, expectedSleepAssertion, "Sleep assertion should match AC/normal power policy")
        server.preventSystemSleep = false
        XCTAssertFalse(server.isPreventingSleep, "Disabling preventSystemSleep should immediately release IOPMAssertion")
        server.preventSystemSleep = true
        XCTAssertEqual(server.isPreventingSleep, expectedSleepAssertion)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        // 1. HTML SPA page & static Web assets (/assets/app.css, /assets/app.js)
        let (htmlData, htmlResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(testPort)/")!)
        XCTAssertEqual((htmlResp as? HTTPURLResponse)?.statusCode, 200)
        let html = String(data: htmlData, encoding: .utf8) ?? ""
        XCTAssertTrue(html.contains("Lumina"))
        XCTAssertTrue(html.contains("/assets/app.js"))

        let (cssData, cssResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(testPort)/assets/app.css")!)
        XCTAssertEqual((cssResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue((String(data: cssData, encoding: .utf8) ?? "").contains("--fs-hero"))

        let (jsData, jsResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(testPort)/assets/app.js")!)
        XCTAssertEqual((jsResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue((String(data: jsData, encoding: .utf8) ?? "").contains("/api/library"))

        // 2. /api/info
        let (infoData, infoResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(testPort)/api/info")!)
        XCTAssertEqual((infoResp as? HTTPURLResponse)?.statusCode, 200)
        let infoJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: infoData) as? [String: Any])
        XCTAssertEqual(infoJSON["name"] as? String, "Lumina")

        // 3. /api/library — MUST NOT contain private space secretMarker!
        let (libData, libResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(testPort)/api/library")!)
        XCTAssertEqual((libResp as? HTTPURLResponse)?.statusCode, 200)
        let libStr = String(data: libData, encoding: .utf8) ?? ""
        XCTAssertFalse(libStr.contains(secretMarker), "Normal Remote Web API must NEVER expose Private Space data")

        // 4. /api/private/library without token -> 401 Unauthorized
        let (_, unauthResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(testPort)/api/private/library")!)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // 5. Wrong PIN on /api/private/unlock -> 401
        var wrongReq = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/api/private/unlock")!)
        wrongReq.httpMethod = "POST"
        wrongReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        wrongReq.httpBody = Data(#"{"pin":"0000"}"#.utf8)
        let (_, wrongResp) = try await session.data(for: wrongReq)
        XCTAssertEqual((wrongResp as? HTTPURLResponse)?.statusCode, 401)

        // 6. Valid PIN -> returns token, unlocks /api/private/library cleanly
        var unlockReq = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/api/private/unlock")!)
        unlockReq.httpMethod = "POST"
        unlockReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        unlockReq.httpBody = Data(#"{"pin":"7410"}"#.utf8)
        let (unlockData, unlockResp) = try await session.data(for: unlockReq)
        XCTAssertEqual((unlockResp as? HTTPURLResponse)?.statusCode, 200)
        let unlockJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: unlockData) as? [String: Any])
        let token = try XCTUnwrap(unlockJSON["token"] as? String)
        XCTAssertFalse(token.isEmpty)

        var privLibReq = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/api/private/library")!)
        privLibReq.setValue(token, forHTTPHeaderField: "X-Lumina-Private-Token")
        let (privLibData, privLibResp) = try await session.data(for: privLibReq)
        XCTAssertEqual((privLibResp as? HTTPURLResponse)?.statusCode, 200)
        let privLibStr = String(data: privLibData, encoding: .utf8) ?? ""
        XCTAssertTrue(privLibStr.contains(secretMarker), "Authenticated private web session should see private items")

        let libraryJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: privLibData) as? [String: Any])
        let records = try XCTUnwrap(libraryJSON["allItems"] as? [[String: Any]])
        let record = try XCTUnwrap(records.first { ($0["title"] as? String) == secretMarker })
        let recordID = try XCTUnwrap(record["id"] as? String)
        let coverBase = "http://127.0.0.1:\(testPort)/api/private/thumb/\(recordID)"
        for suffix in ["?v=invalid", "?v", "?v=\(UUID().uuidString)", "?v=\(coverID.uuidString)&v=invalid"] {
            var request = URLRequest(url: URL(string: coverBase + suffix)!)
            request.setValue(token, forHTTPHeaderField: "X-Lumina-Private-Token")
            let (_, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        }
        var coverRequest = URLRequest(url: URL(string: coverBase + "?v=\(coverID.uuidString)")!)
        coverRequest.setValue(token, forHTTPHeaderField: "X-Lumina-Private-Token")
        let coverURL = URL(fileURLWithPath: cover)
        let encrypted = try Data(contentsOf: coverURL)
        try Data([0]).write(to: coverURL, options: .atomic)
        let (_, corruptResponse) = try await session.data(for: coverRequest)
        XCTAssertEqual((corruptResponse as? HTTPURLResponse)?.statusCode, 404)
        try encrypted.write(to: coverURL, options: .atomic)
        let (repaired, repairedResponse) = try await session.data(for: coverRequest)
        XCTAssertEqual((repairedResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(repaired, coverData)
        let fingerprint = try XCTUnwrap(record["fingerprint"] as? String)
        for action in ["progress", "watched", "reset-progress"] {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/api/private/items/\(recordID)/\(action)")!)
            request.httpMethod = "POST"
            request.setValue(token, forHTTPHeaderField: "X-Lumina-Private-Token")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for fp in ["stale", fingerprint] {
                request.httpBody = try JSONSerialization.data(withJSONObject: ["fingerprint": fp, "position": 30])
                let (_, response) = try await session.data(for: request)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, fp == fingerprint ? 200 : 409)
            }
        }

        func postPlayback(_ action: String, _ fields: [String: Any]) async throws -> [String: Any] {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/api/private/items/\(recordID)/\(action)")!)
            request.httpMethod = "POST"
            request.setValue(token, forHTTPHeaderField: "X-Lumina-Private-Token")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var body = fields
            body["fingerprint"] = fingerprint
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let firstSession = try await postPlayback("session", ["request": "first"])
        let oldTicket = try XCTUnwrap(firstSession["ticket"] as? String)
        let firstSave = try await postPlayback("progress", ["ticket": oldTicket, "sequence": 1, "position": 30])
        XCTAssertEqual(firstSave["ok"] as? Bool, true)
        let duplicate = try await postPlayback("progress", ["ticket": oldTicket, "sequence": 1, "position": 40])
        XCTAssertEqual(duplicate["superseded"] as? Bool, false)
        let nextSession = try await postPlayback("session", ["request": "next"])
        XCTAssertEqual(nextSession["resume"] as? Double, 30)
        let earlyExit = try await postPlayback("progress", ["request": "next", "sequence": 1, "position": 20])
        XCTAssertEqual(earlyExit["ok"] as? Bool, true)
        let stale = try await postPlayback("progress", ["ticket": oldTicket, "sequence": 2, "position": 60])
        XCTAssertEqual(stale["superseded"] as? Bool, true)
        let legacy = try await postPlayback("progress", ["position": 80])
        XCTAssertEqual(legacy["superseded"] as? Bool, true)
        let resume = try await postPlayback("session", ["request": "third"])
        XCTAssertEqual(resume["resume"] as? Double, 20)

        XCTAssertNotNil(record["addedAt"] as? Double)
        var mark = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/api/private/items/\(recordID)/watched")!)
        mark.httpMethod = "POST"
        mark.setValue(token, forHTTPHeaderField: "X-Lumina-Private-Token")
        mark.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for watched in [true, true, false, false] {
            mark.httpBody = try JSONSerialization.data(withJSONObject: ["fingerprint": fingerprint, "watched": watched])
            let (result, response) = try await session.data(for: mark)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: result) as? [String: Any])
            XCTAssertEqual(json["isWatched"] as? Bool, watched)
        }

        var staleDelete = mark
        staleDelete.url = URL(string: "http://127.0.0.1:\(testPort)/api/private/items/delete")
        staleDelete.httpBody = try JSONSerialization.data(withJSONObject: [
            "itemIds": [recordID], "fingerprints": [recordID: fingerprint + "-stale"]
        ] as [String: Any])
        let deleteKey = "lumina.remote.allowFileDeletion"
        let priorDeletion = UserDefaults.standard.object(forKey: deleteKey)
        defer { UserDefaults.standard.set(priorDeletion, forKey: deleteKey) }
        UserDefaults.standard.set(false, forKey: deleteKey)
        let (_, forbidden) = try await session.data(for: staleDelete)
        XCTAssertEqual((forbidden as? HTTPURLResponse)?.statusCode, 403)
        UserDefaults.standard.set(true, forKey: deleteKey)
        let (_, conflict) = try await session.data(for: staleDelete)
        XCTAssertEqual((conflict as? HTTPURLResponse)?.statusCode, 409)

        // 7. Lock revokes token immediately -> subsequent access returns 401
        var lockReq = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/api/private/lock")!)
        lockReq.httpMethod = "POST"
        lockReq.setValue(token, forHTTPHeaderField: "X-Lumina-Private-Token")
        let (_, lockResp) = try await session.data(for: lockReq)
        XCTAssertEqual((lockResp as? HTTPURLResponse)?.statusCode, 200)

        let (_, afterLockResp) = try await session.data(for: privLibReq)
        XCTAssertEqual((afterLockResp as? HTTPURLResponse)?.statusCode, 401, "Revoked token must be rejected immediately")

        // 8. /api/console returns valid app memory telemetry and NEVER leaks Private Space tasks
        let tc = BackgroundTaskCenter.shared
        let privTaskId = tc.registerTask(kind: .scrape, title: "PRIV_TASK_\(secretMarker)", isPrivate: true, totalUnits: 5)
        let normTaskId = tc.registerTask(kind: .scan, title: "扫描普通库", isPrivate: false, totalUnits: 3)
        defer {
            tc.finishTask(id: normTaskId, isPrivate: false)
            tc.clearCompletedHistory(isPrivate: false)
            tc.purgePrivateTasks()
        }
        XCTAssertGreaterThan(BackgroundTaskCenter.currentAppFootprintBytes(), 0)
        let (consoleData, consoleResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(testPort)/api/console")!)
        XCTAssertEqual((consoleResp as? HTTPURLResponse)?.statusCode, 200)
        let consoleStr = String(data: consoleData, encoding: .utf8) ?? ""
        XCTAssertTrue(consoleStr.contains("扫描普通库"))
        XCTAssertFalse(consoleStr.contains(secretMarker), "Normal /api/console must NEVER leak Private Space task titles")
        tc.purgePrivateTasks()
        XCTAssertTrue(tc.tasks(isPrivate: true).isEmpty)
        _ = privTaskId

        // 9. Verify ETag 304 Not Modified, HEAD empty body, & Gzip compression on /api/library
        let libETag = (libResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
        XCTAssertNotNil(libETag, "/api/library should return an ETag header")
        if let libETag {
            var revalReq = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/api/library")!)
            revalReq.cachePolicy = .reloadIgnoringLocalCacheData
            revalReq.setValue("W/\(libETag)", forHTTPHeaderField: "If-None-Match")
            let (notModData, notModResp) = try await session.data(for: revalReq)
            XCTAssertEqual((notModResp as? HTTPURLResponse)?.statusCode, 304)
            XCTAssertTrue(notModData.isEmpty)
        }
        var headReq = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/assets/app.js")!)
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await session.data(for: headReq)
        XCTAssertEqual((headResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(headData.isEmpty, "HEAD response must omit body bytes")
        XCTAssertNil((headResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), "Wildcard ACAO must not be emitted")

        // 10. Verify Web security boundaries: block cross-site CSRF & block adding Mac local directories via Web
        var csrfReq = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/api/clear-progress")!)
        csrfReq.httpMethod = "POST"
        csrfReq.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        let (_, csrfResp) = try await session.data(for: csrfReq)
        XCTAssertEqual((csrfResp as? HTTPURLResponse)?.statusCode, 403, "Cross-site POST must be blocked with 403")

        var localAddReq = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/api/sources")!)
        localAddReq.httpMethod = "POST"
        localAddReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        localAddReq.setValue("http://127.0.0.1:\(testPort)", forHTTPHeaderField: "Origin")
        localAddReq.httpBody = Data(#"{"kind":"local","localPath":"/etc","name":"Root"}"#.utf8)
        let (_, localAddResp) = try await session.data(for: localAddReq)
        XCTAssertEqual((localAddResp as? HTTPURLResponse)?.statusCode, 403, "Adding Mac local directories from Web must be blocked with 403")
    }

    func testGzipCompressorRFC1952RoundTripAndSizeCheck() {
        let sample = Data(String(repeating: #"{"title":"Lumina 4K Movie","codec":"HEVC","size":123456789},"#, count: 60).utf8)
        let gz = GzipCompressor.compress(sample)
        XCTAssertNotNil(gz)
        if let gz {
            XCTAssertEqual(gz[0], 0x1F)
            XCTAssertEqual(gz[1], 0x8B)
            XCTAssertEqual(gz[2], 0x08)
            XCTAssertLessThan(gz.count, sample.count / 3, "Repetitive JSON should compress >65%")
            let restored = GzipCompressor.decompress(gz)
            XCTAssertEqual(restored, sample)
            // Verify non-zero startIndex Data slice safety
            var padded = Data([0xAA, 0xBB, 0xCC])
            padded.append(gz)
            let sliced = padded[3...]
            XCTAssertEqual(GzipCompressor.decompress(sliced), sample)
        }
        // Empty data returns nil
        XCTAssertNil(GzipCompressor.compress(Data()))
    }

    @MainActor
    func testHEVCDirectPlayAndRemuxSafetyGuardsDolbyVision() {
        func makeItem(fileName: String, codec: String, audio: String, hdr: String? = nil, needsFix: Bool = false) -> MediaItem {
            MediaItem(
                id: UUID(), sourceId: UUID(), relativePath: fileName, fileName: fileName,
                fileSize: 10_000_000, modifiedAt: Date(), title: "Test", secondaryTitle: nil, year: 2026,
                mediaKind: .movie, seriesName: nil, seriesKey: nil, seasonNumber: nil, episodeNumber: nil,
                qualityTags: [], duration: 6000, width: 3840, height: 2160,
                videoCodec: codec, audioCodec: audio, frameRate: 24, hdrType: hdr,
                thumbnailPath: nil, probeStatus: .done, needsTimelineFix: needsFix, playbackPosition: 0, isWatched: false,
                lastPlayedAt: nil, addedAt: Date()
            )
        }

        let hevcMP4 = makeItem(fileName: "Movie.mp4", codec: "HEVC", audio: "AAC")
        XCTAssertFalse(RemoteWebServer.isBrowserDirectPlayable(item: hevcMP4, supportsHEVC: false))
        XCTAssertTrue(RemoteWebServer.isBrowserDirectPlayable(item: hevcMP4, supportsHEVC: true))

        let hevcHDR10MKV = makeItem(fileName: "Movie.mkv", codec: "HEVC", audio: "DTS", hdr: "HDR10")
        XCTAssertFalse(RemoteWebServer.isBrowserVideoRemuxable(item: hevcHDR10MKV, supportsHEVC: false))
        XCTAssertTrue(RemoteWebServer.isBrowserVideoRemuxable(item: hevcHDR10MKV, supportsHEVC: true))

        // Dolby Vision MUST NEVER be direct-played or raw-remuxed (prevents purple/green tint in Chrome/Edge)
        let hevcDVMP4 = makeItem(fileName: "DV.mp4", codec: "HEVC", audio: "AAC", hdr: "DV")
        XCTAssertFalse(RemoteWebServer.isBrowserDirectPlayable(item: hevcDVMP4, supportsHEVC: true))
        XCTAssertFalse(RemoteWebServer.isBrowserVideoRemuxable(item: hevcDVMP4, supportsHEVC: true))

        // Annex-B TS HEVC must not raw-remux (prevents broken empty_moov fMP4)
        let hevcTS = makeItem(fileName: "Broadcast.ts", codec: "HEVC", audio: "AC3")
        XCTAssertFalse(RemoteWebServer.isBrowserVideoRemuxable(item: hevcTS, supportsHEVC: true))

        // Timeline-broken files must NEVER bypass transcode
        let brokenHEVC = makeItem(fileName: "Broken.mp4", codec: "HEVC", audio: "AAC", needsFix: true)
        XCTAssertFalse(RemoteWebServer.isBrowserDirectPlayable(item: brokenHEVC, supportsHEVC: true))
        XCTAssertFalse(RemoteWebServer.isBrowserVideoRemuxable(item: brokenHEVC, supportsHEVC: true))
    }

    func testMediaEdgeReadsStayWithinClientRange() {
        let size: Int64 = 8_000_000_000
        XCTAssertNil(MediaEdgeRead.length(start: 0, end: 1, size: size))
        XCTAssertNil(MediaEdgeRead.length(start: 42, end: 900, size: size))
        XCTAssertEqual(MediaEdgeRead.length(start: 0, end: size-1, size: size), 256*1024)
        XCTAssertEqual(MediaEdgeRead.length(start: 0, end: 63, size: 64), 64)
        XCTAssertEqual(MediaEdgeRead.length(start: size-4096, end: size-1, size: size), 4096)
        XCTAssertNil(MediaEdgeRead.length(start: size-4096, end: size-2, size: size))
        XCTAssertNil(MediaEdgeRead.length(start: size-500000, end: size-1, size: size))
        XCTAssertNil(MediaEdgeRead.length(start: -1, end: 0, size: size))
    }

    func testSMBReadWindowRampsUpAndBacksOff() {
        let mib: UInt64 = 1024 * 1024
        let limit = SMBReadWindow.limit(slice: 1_048_576)
        XCTAssertEqual(limit, 8 * mib)
        XCTAssertEqual(SMBReadWindow.limit(slice: 65_536), 512 * 1024)
        var size = SMBReadWindow.initial
        XCTAssertEqual(size, mib / 4)
        size = SMBReadWindow.next(size: size, elapsedNS: 4_000_000, limit: limit)
        XCTAssertEqual(size + SMBReadWindow.initial, mib)
        for (ms, expected) in [(15, 4), (55, 8), (100, 8), (180, 4), (95, 4)] {
            size = SMBReadWindow.next(size: size, elapsedNS: UInt64(ms) * 1_000_000, limit: limit)
            XCTAssertEqual(size, UInt64(expected) * mib)
        }
    }

    func testSMBReadAheadClampsRangeAndRecoversFromShortRead() {
        let start: UInt64 = 5_000_000_000
        let length = 1_600_003
        let end = start + UInt64(length) - 1
        let done = expectation(description: "Read range")
        let releases = AtomicCounter()
        var cursor = start
        var received = 0
        let pipeline = ReadAheadPipeline(
            startOffset: start, endInclusive: end,
            firstChunkSize: SMBReadWindow.initial, steadyChunkSize: 8 * 1024 * 1024,
            adaptiveSMB: true, deliveryQueue: .main,
            readChunk: { offset, size in
                XCTAssertEqual(offset, cursor)
                XCTAssertLessThanOrEqual(offset + UInt64(size) - 1, end)
                if offset == start || offset == start + 17 { XCTAssertEqual(size, 256 * 1024) }
                let count = offset == start ? 17 : size
                cursor += UInt64(count)
                return Data(repeating: 1, count: count)
            }, onRelease: { healthy in
                XCTAssertTrue(healthy)
                releases.increment()
            })
        func pull() {
            pipeline.nextChunk { chunk in
                guard let chunk else { done.fulfill(); return }
                received += chunk.count
                pull()
            }
        }
        pull()
        wait(for: [done], timeout: 3)
        XCTAssertTrue(pipeline.didFinishCleanly)
        XCTAssertEqual(received, length)
        XCTAssertEqual(releases.value, 1)
    }

    func testReadAheadPipelineOrderingAndThreadSafeSingleReleaseOnCancel() {
        // 1. Complete streaming verifies exact byte ordering and single clean release
        let totalBytes = 100_000
        let sourceData = Data((0..<totalBytes).map { UInt8($0 & 0xFF) })
        let releaseCount = AtomicCounter()
        let releaseHealthy = AtomicFlag()
        let activeReaders = AtomicCounter()
        let concurrentReadDetected = AtomicFlag()

        let doneExp = expectation(description: "Complete read-ahead stream")
        let deliveryQueue = DispatchQueue(label: "test.readahead.delivery")
        let pipeline = ReadAheadPipeline(
            startOffset: 0,
            endInclusive: UInt64(totalBytes - 1),
            firstChunkSize: 8_192,
            steadyChunkSize: 16_384,
            deliveryQueue: deliveryQueue,
            readChunk: { offset, length in
                if activeReaders.increment() > 1 { concurrentReadDetected.set() }
                defer { activeReaders.decrement() }
                let s = Int(offset)
                let e = min(totalBytes, s + length)
                return sourceData.subdata(in: s..<e)
            },
            onRelease: { healthy in
                releaseCount.increment()
                if healthy { releaseHealthy.set() }
            }
        )

        var received = Data()
        func pullNext() {
            pipeline.nextChunk { chunk in
                if let chunk {
                    received.append(chunk)
                    pullNext()
                } else {
                    doneExp.fulfill()
                }
            }
        }
        pullNext()
        wait(for: [doneExp], timeout: 5.0)
        XCTAssertEqual(received, sourceData)
        XCTAssertTrue(pipeline.didFinishCleanly)
        XCTAssertEqual(releaseCount.value, 1, "Handle must be released strictly once")
        XCTAssertTrue(releaseHealthy.isSet)
        XCTAssertFalse(concurrentReadDetected.isSet, "readChunk must never execute concurrently")

        // 2. Mid-stream cancellation waits for in-flight read and releases strictly once
        let cancelReleaseExp = expectation(description: "Single release on mid-read cancel")
        let cancelReleaseCount = AtomicCounter()
        let cancelOverlap = AtomicFlag()
        let cancelActive = AtomicCounter()

        let slowPipeline = ReadAheadPipeline(
            startOffset: 0,
            endInclusive: 1_000_000,
            firstChunkSize: 4_096,
            steadyChunkSize: 4_096,
            deliveryQueue: deliveryQueue,
            readChunk: { _, length in
                if cancelActive.increment() > 1 { cancelOverlap.set() }
                Thread.sleep(forTimeInterval: 0.04)
                cancelActive.decrement()
                return Data(repeating: 0xAB, count: length)
            },
            onRelease: { _ in
                if cancelActive.value > 0 { cancelOverlap.set() }
                if cancelReleaseCount.increment() == 1 {
                    cancelReleaseExp.fulfill()
                }
            }
        )
        // Cancel immediately while first read is sleeping in-flight
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) {
            slowPipeline.cancel()
            slowPipeline.cancel() // Idempotent double-cancel
        }
        wait(for: [cancelReleaseExp], timeout: 3.0)
        XCTAssertEqual(cancelReleaseCount.value, 1)
        XCTAssertFalse(cancelOverlap.isSet, "onRelease must NEVER overlap an in-flight readChunk")
    }

    func testCLibAVPersistentPreviewExtractorExtractsValidJPEGs() throws {
        let ffmpeg = FFmpegLocator.ffmpegPath
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else {
            throw XCTSkip("ffmpeg not found for synthetic test video generation")
        }
        let tmpMP4 = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumina_clibav_test_\(UUID().uuidString.prefix(8)).mp4")
        defer { try? FileManager.default.removeItem(at: tmpMP4) }

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpeg)
        gen.arguments = [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc=duration=3:size=320x180:rate=10",
            "-c:v", "libx264", "-g", "10", "-pix_fmt", "yuv420p",
            tmpMP4.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0, "Failed to generate synthetic test MP4")

        let session = PersistentAVPreviewSession(inputURL: tmpMP4.path, maxWidth: 240, jpegQuality: 0.7, idleTimeout: 0)
        defer { session.close() }

        let frame1 = session.extractFrameSync(at: 0.5)
        let frame2 = session.extractFrameSync(at: 2.0)
        XCTAssertNotNil(frame1, "CLibAV should decode first keyframe")
        XCTAssertNotNil(frame2, "CLibAV should reuse persistent AVFormatContext for second keyframe")
        if let f1 = frame1, let f2 = frame2 {
            XCTAssertGreaterThan(f1.count, 512)
            XCTAssertGreaterThan(f2.count, 512)
            // Verify JPEG SOI magic bytes (0xFF 0xD8)
            XCTAssertEqual(f1[0], 0xFF)
            XCTAssertEqual(f1[1], 0xD8)
            XCTAssertEqual(f2[0], 0xFF)
            XCTAssertEqual(f2[1], 0xD8)
        }
    }

    func testWebThumbnailByteCacheWebDAVPoolAndNFSVersionCacheIsolation() {
        // 1. WebThumbnailByteCache normal vs private isolation & eviction
        let fakePath = "/tmp/test_thumb_\(UUID().uuidString).jpg"
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let normEntry = WebThumbnailByteCache.shared.store(jpegBytes, forPath: fakePath, isPrivate: false)
        XCTAssertEqual(WebThumbnailByteCache.shared.entry(forPath: fakePath, isPrivate: false)?.etag, normEntry.etag)
        XCTAssertNil(WebThumbnailByteCache.shared.entry(forPath: fakePath, isPrivate: true))
        WebThumbnailByteCache.shared.remove(forPath: fakePath, isPrivate: false)
        XCTAssertNil(WebThumbnailByteCache.shared.entry(forPath: fakePath, isPrivate: false))

        // 2. WebDAVSessionPool key strictly isolates Private/Normal, TLS policy, and password changes
        let cfg1 = WebDAVConfig(host: "10.0.0.1", port: 5006, subpath: "", username: "u", password: "p1", useTLS: true, allowInsecureTLS: true)
        let cfg2 = WebDAVConfig(host: "10.0.0.1", port: 5006, subpath: "", username: "u", password: "p2", useTLS: true, allowInsecureTLS: true)
        let cfgStrict = WebDAVConfig(host: "10.0.0.1", port: 5006, subpath: "", username: "u", password: "p1", useTLS: true, allowInsecureTLS: false)
        let kNorm = WebDAVSessionPool.poolKey(config: cfg1, isPrivate: false)
        let kPriv = WebDAVSessionPool.poolKey(config: cfg1, isPrivate: true)
        let kPass2 = WebDAVSessionPool.poolKey(config: cfg2, isPrivate: false)
        let kStrict = WebDAVSessionPool.poolKey(config: cfgStrict, isPrivate: false)
        XCTAssertNotEqual(kNorm, kPriv)
        XCTAssertNotEqual(kNorm, kPass2)
        XCTAssertNotEqual(kNorm, kStrict)
        XCTAssertFalse(kNorm.contains("p1"), "Pool key must hash password, never store plaintext")

        // 3. NFS negotiated version cache roundtrip & eviction
        let nfsCfg = NFSConfig(host: "10.0.0.9", port: 2049, exportPath: "/export/media")
        NFSClient.setCachedVersion(4, for: nfsCfg)
        XCTAssertEqual(NFSClient.cachedVersion(for: nfsCfg), 4)
        NFSClient.setCachedVersion(nil, for: nfsCfg)
        XCTAssertNil(NFSClient.cachedVersion(for: nfsCfg))

        // 4. Loopback preview tagging only tags 127.0.0.1 bridge URLs (and preserves fragments via URLComponents)
        XCTAssertEqual(
            SeekThumbnailService.previewTaggedInput("http://127.0.0.1:50000/stream/tok/id.mkv"),
            "http://127.0.0.1:50000/stream/tok/id.mkv?preview=1"
        )
        XCTAssertEqual(
            SeekThumbnailService.previewTaggedInput("http://127.0.0.1:50000/stream/tok/id.mkv?a=1#frag"),
            "http://127.0.0.1:50000/stream/tok/id.mkv?a=1&preview=1#frag"
        )
        XCTAssertEqual(
            SeekThumbnailService.previewTaggedInput("/Users/test/movie.mp4"),
            "/Users/test/movie.mp4"
        )

        // 5. Non-finite / unbounded timestamps must never overflow-trap `quantizedBucket`
        XCTAssertEqual(SeekThumbnailService.quantizedBucket(seconds: .infinity, duration: 0), 0)
        XCTAssertEqual(SeekThumbnailService.quantizedBucket(seconds: .nan, duration: 100), 0)
        XCTAssertGreaterThanOrEqual(SeekThumbnailService.quantizedBucket(seconds: 1e30, duration: 0), 0)
    }

    func testCLibAVRotatesPortraitDisplayMatrixUpright() throws {
        let ffmpegPath = FFmpegLocator.ffmpegPath
        guard FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            throw XCTSkip("ffmpeg not installed in test environment")
        }
        let tmpDir = FileManager.default.temporaryDirectory
        let rawMP4 = tmpDir.appendingPathComponent("lumina_clibav_raw_\(UUID().uuidString).mp4")
        let tmpMP4 = tmpDir.appendingPathComponent("lumina_clibav_rot_\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: rawMP4)
            try? FileManager.default.removeItem(at: tmpMP4)
        }

        // Encode landscape 320x180 pixels, then tag with DisplayMatrix rotation=-90 (standard iPhone portrait MP4!)
        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc=duration=2:size=320x180:rate=10",
            "-c:v", "libx264", "-g", "10", "-pix_fmt", "yuv420p",
            rawMP4.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0)

        let remux = Process()
        remux.executableURL = URL(fileURLWithPath: ffmpegPath)
        remux.arguments = [
            "-y", "-hide_banner", "-loglevel", "error",
            "-display_rotation:v:0", "-90",
            "-i", rawMP4.path,
            "-c", "copy",
            tmpMP4.path
        ]
        try remux.run()
        remux.waitUntilExit()
        XCTAssertEqual(remux.terminationStatus, 0)

        let session = PersistentAVPreviewSession(inputURL: tmpMP4.path, maxWidth: 240, jpegQuality: 0.75, idleTimeout: 0)
        defer { session.close() }

        let jpeg = try XCTUnwrap(session.extractFrameSync(at: 0.5))
        let img = try XCTUnwrap(NSImage(data: jpeg))
        XCTAssertGreaterThan(img.size.height, img.size.width, "90°-rotated portrait video must decode upright (height > width), got \(img.size)")
    }

    func testWebSecurityHostValidationAndCSRFGuards() {
        let lan = [LocalIPv4Address(interfaceName: "en0", displayLabel: "Wi-Fi", ip: "192.168.50.10")]

        // Allowed hosts (loopback, LAN private IPv4, CGNAT/Tailscale, Bonjour .local)
        XCTAssertTrue(RemoteWebServer.isAllowedHostHeader("localhost:8096", activePort: 8096, lanAddresses: lan))
        XCTAssertTrue(RemoteWebServer.isAllowedHostHeader("127.0.0.1:8096", activePort: 8096, lanAddresses: lan))
        XCTAssertTrue(RemoteWebServer.isAllowedHostHeader("192.168.50.10:8096", activePort: 8096, lanAddresses: lan))
        XCTAssertTrue(RemoteWebServer.isAllowedHostHeader("10.0.0.5:8096", activePort: 8096, lanAddresses: lan))
        XCTAssertTrue(RemoteWebServer.isAllowedHostHeader("100.64.1.2:8096", activePort: 8096, lanAddresses: lan))
        XCTAssertTrue(RemoteWebServer.isAllowedHostHeader("my-macbook.local:8096", activePort: 8096, lanAddresses: lan))

        // Blocked hosts (DNS rebinding external domains, public IPs, mismatched ports, empty)
        XCTAssertFalse(RemoteWebServer.isAllowedHostHeader("evil.com:8096", activePort: 8096, lanAddresses: lan))
        XCTAssertFalse(RemoteWebServer.isAllowedHostHeader("8.8.8.8:8096", activePort: 8096, lanAddresses: lan))
        XCTAssertFalse(RemoteWebServer.isAllowedHostHeader("127.0.0.1:9999", activePort: 8096, lanAddresses: lan))
        XCTAssertFalse(RemoteWebServer.isAllowedHostHeader(nil, activePort: 8096, lanAddresses: lan))

        // Same-origin CSRF checks on state-mutating methods
        XCTAssertTrue(RemoteWebServer.isSameOriginMutation(
            method: "POST",
            hostHeader: "192.168.50.10:8096",
            originHeader: "http://192.168.50.10:8096",
            refererHeader: nil
        ))
        XCTAssertFalse(RemoteWebServer.isSameOriginMutation(
            method: "DELETE",
            hostHeader: "192.168.50.10:8096",
            originHeader: "https://evil.example",
            refererHeader: nil
        ))
        XCTAssertFalse(RemoteWebServer.isSameOriginMutation(
            method: "POST",
            hostHeader: "192.168.50.10:8096",
            originHeader: "null",
            refererHeader: nil
        ))
        XCTAssertFalse(RemoteWebServer.isSameOriginMutation(
            method: "POST",
            hostHeader: "192.168.50.10:8096",
            originHeader: nil,
            refererHeader: "http://attacker.local:8096/pwn"
        ))
        XCTAssertFalse(RemoteWebServer.isSameOriginMutation(
            method: "POST",
            hostHeader: "192.168.50.10:8096",
            originHeader: nil,
            refererHeader: nil,
            secFetchSiteHeader: "cross-site"
        ))
        // Safe read methods remain unaffected
        XCTAssertTrue(RemoteWebServer.isSameOriginMutation(
            method: "GET",
            hostHeader: "192.168.50.10:8096",
            originHeader: "https://other.site",
            refererHeader: nil
        ))
    }

    func testFailedProbeRemainsTerminalUntilFileFingerprintChanges() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumina_failed_probe_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let db = DatabaseManager(baseDirectory: tmpDir, dbFileName: "test.sqlite", isPrivate: false)
        defer { db.close() }

        let src = MediaSource(id: UUID(), name: "Test", kind: .local, localPath: tmpDir.path)
        db.saveSource(src)
        let modDate = Date(timeIntervalSince1970: 1_700_000_000)
        let broken = MediaItem(
            id: UUID(), sourceId: src.id, relativePath: "corrupt.mkv", fileName: "corrupt.mkv",
            fileSize: 4096, modifiedAt: modDate, title: "Corrupt", secondaryTitle: nil, year: nil,
            mediaKind: .video, seriesName: nil, seriesKey: nil, seasonNumber: nil, episodeNumber: nil,
            qualityTags: [], duration: 0, width: 0, height: 0,
            videoCodec: nil, audioCodec: nil, frameRate: nil, hdrType: nil,
            thumbnailPath: nil, probeStatus: .pending, playbackPosition: 0, isWatched: false,
            lastPlayedAt: nil, addedAt: modDate
        )
        db.upsertScannedItems(sourceId: src.id, items: [broken])
        db.batchUpdateProbeResults([.init(item: try XCTUnwrap(db.fetchAllItems().first), result: nil)])

        // Rescan with identical size & mtime must keep `.failed` (0 write amplification!)
        let verBefore = db.currentDataVersion()
        db.upsertScannedItems(sourceId: src.id, items: [broken])
        XCTAssertEqual(db.fetchAllItems().first?.probeStatus, .failed)
        XCTAssertEqual(db.currentDataVersion(), verBefore, "Unchanged failed item must hit zero-write fast path")

        // Manual "一键刮削" resetFailedProbeStatus retries `.failed` without wiping healthy `.done` items
        db.resetFailedProbeStatus(sourceId: src.id)
        XCTAssertEqual(db.fetchAllItems().first?.probeStatus, .pending)

        // Put back to `.failed` and verify file change (fingerprint change) also resets to `.pending`
        db.batchUpdateProbeResults([.init(item: try XCTUnwrap(db.fetchAllItems().first), result: nil)])
        var repaired = broken
        repaired.fileSize = 8192
        db.upsertScannedItems(sourceId: src.id, items: [repaired])
        XCTAssertEqual(db.fetchAllItems().first?.probeStatus, .pending)
    }

    func testOrphanPruneRespectsGraceAgeWindow() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumina_orphan_age_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let db = DatabaseManager(baseDirectory: tmpDir, dbFileName: "test.sqlite", isPrivate: false)
        defer { db.close() }

        let freshThumb = db.thumbnailsDirectory.appendingPathComponent("fresh.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: freshThumb)

        // With 600s grace window, newly written thumbnail must NOT be deleted (protects concurrent probing!)
        let resProtected = StorageManager.pruneOrphansAndOptimize(
            clearSubtitles: false,
            compactIfClean: false,
            minOrphanAgeSeconds: 600,
            database: db
        )
        XCTAssertEqual(resProtected.removedFiles, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshThumb.path))

        // With 0s grace window (manual cleanup), it IS deleted
        let resManual = StorageManager.pruneOrphansAndOptimize(
            clearSubtitles: false,
            compactIfClean: false,
            minOrphanAgeSeconds: 0,
            database: db
        )
        XCTAssertEqual(resManual.removedFiles, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshThumb.path))
    }

    func testPhotoLightboxDecoderDownsamplesOversizedImage() throws {
        // Generate a 2000x1000 PNG in memory and verify downsampling to maxPixelSize=512
        let width = 2000, height = 1000
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )
        let pngData = try XCTUnwrap(rep?.representation(using: .png, properties: [:]))
        let downsampled = try XCTUnwrap(PhotoLightboxDecoder.decodeDownsampledImage(from: pngData, maxPixelSize: 512))
        XCTAssertLessThanOrEqual(Int(downsampled.size.width), 512)
        XCTAssertLessThanOrEqual(Int(downsampled.size.height), 512)
        XCTAssertGreaterThan(Int(downsampled.size.width), 200)
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _val = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return _val }
    @discardableResult func increment() -> Int { lock.lock(); defer { lock.unlock() }; _val += 1; return _val }
    @discardableResult func decrement() -> Int { lock.lock(); defer { lock.unlock() }; _val -= 1; return _val }
}
