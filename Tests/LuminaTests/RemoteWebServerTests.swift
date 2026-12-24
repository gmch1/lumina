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
        // Lid closed / entering sleep -> MUST release sleep assertion
        XCTAssertFalse(PowerStateMonitor.shouldAllowPreventSleep(
            isServerRunning: true, userOptIn: true, isOnACPower: true, isLowPowerMode: false, isSystemSleeping: true
        ))
        // Background pre-warming policy: allowed only on AC + normal mode + awake
        XCTAssertTrue(PowerStateMonitor.shouldAllowBackgroundWork(isOnACPower: true, isLowPowerMode: false, isSystemSleeping: false))
        XCTAssertFalse(PowerStateMonitor.shouldAllowBackgroundWork(isOnACPower: false, isLowPowerMode: false, isSystemSleeping: false))
        XCTAssertFalse(PowerStateMonitor.shouldAllowBackgroundWork(isOnACPower: true, isLowPowerMode: true, isSystemSleeping: false))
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
        let expectedSleepAssertion = PowerStateMonitor.shared.isOnACPower && !PowerStateMonitor.shared.isLowPowerMode
        XCTAssertEqual(server.isPreventingSleep, expectedSleepAssertion, "Sleep assertion should match AC/normal power policy")
        server.preventSystemSleep = false
        XCTAssertFalse(server.isPreventingSleep, "Disabling preventSystemSleep should immediately release IOPMAssertion")
        server.preventSystemSleep = true
        XCTAssertEqual(server.isPreventingSleep, expectedSleepAssertion)

        let cfg = URLSessionConfiguration.ephemeral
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
    }
}
