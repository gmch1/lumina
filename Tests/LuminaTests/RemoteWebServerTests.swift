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
        privDB.saveSource(MediaSource(id: privSrcId, name: secretMarker, kind: .local, localPath: "/tmp/\(secretMarker)"))
        privDB.upsertScannedItems(sourceId: privSrcId, items: [
            MediaItem(
                id: UUID(), sourceId: privSrcId, relativePath: "\(secretMarker).mkv", fileName: "\(secretMarker).mkv",
                fileSize: 1000, modifiedAt: Date(), title: secretMarker, secondaryTitle: nil, year: 2026,
                mediaKind: .movie, seriesName: nil, seriesKey: nil, seasonNumber: nil, episodeNumber: nil,
                qualityTags: [], duration: 100, width: 1920, height: 1080, videoCodec: "H.264", audioCodec: "AAC",
                frameRate: 24, hdrType: nil, thumbnailPath: nil, probeStatus: .done,
                playbackPosition: 0, isWatched: false, lastPlayedAt: nil, addedAt: Date()
            )
        ])
        defer {
            privDB.close()
            privMgr.resetAndEraseSpace()
        }

        let server = RemoteWebServer.shared
        let prevSleepPref = server.preventSystemSleep
        server.preventSystemSleep = true
        let testPort: UInt16 = 18096
        server.start(port: testPort)
        defer {
            server.stop()
            server.preventSystemSleep = prevSleepPref
        }

        // Wait briefly for NWListener .ready
        for _ in 0..<20 {
            if server.isRunning { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(server.isRunning)
        XCTAssertTrue(server.isPreventingSleep, "PreventUserIdleSystemSleep assertion should be active when running & enabled")
        server.preventSystemSleep = false
        XCTAssertFalse(server.isPreventingSleep, "Disabling preventSystemSleep should immediately release IOPMAssertion")
        server.preventSystemSleep = true
        XCTAssertTrue(server.isPreventingSleep)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        // 1. HTML SPA page
        let (htmlData, htmlResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(testPort)/")!)
        XCTAssertEqual((htmlResp as? HTTPURLResponse)?.statusCode, 200)
        let html = String(data: htmlData, encoding: .utf8) ?? ""
        XCTAssertTrue(html.contains("Lumina"))
        XCTAssertTrue(html.contains("/api/library"))

        // 2. /api/info
        let (infoData, infoResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(testPort)/api/info")!)
        XCTAssertEqual((infoResp as? HTTPURLResponse)?.statusCode, 200)
        let infoJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: infoData) as? [String: Any])
        XCTAssertEqual(infoJSON["name"] as? String, "Lumina")

        // 3. /api/library — MUST NOT contain private space secretMarker!
        let (libData, libResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(testPort)/api/library")!)
        XCTAssertEqual((libResp as? HTTPURLResponse)?.statusCode, 200)
        let libStr = String(data: libData, encoding: .utf8) ?? ""
        XCTAssertFalse(libStr.contains(secretMarker), "Remote Web API must strictly isolate and never expose Private Space data")
    }
}
