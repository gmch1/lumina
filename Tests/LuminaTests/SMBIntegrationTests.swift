import XCTest
@testable import Lumina

final class SMBIntegrationTests: XCTestCase {
    /// Read-only benchmark through the same loopback HTTP bridge used by mpv.
    func testLiveSMBPlaybackRanges() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["LUMINA_TEST_SMB_HOST"], !host.isEmpty,
              let share = env["LUMINA_TEST_SMB_SHARE"], !share.isEmpty,
              let path = env["LUMINA_TEST_SMB_FILE"], !path.isEmpty else {
            throw XCTSkip("Set LUMINA_TEST_SMB_HOST, LUMINA_TEST_SMB_SHARE and LUMINA_TEST_SMB_FILE")
        }
        let config = SMBConfig(host: host, port: Int(env["LUMINA_TEST_SMB_PORT"] ?? "445") ?? 445,
                               share: share, subpath: env["LUMINA_TEST_SMB_SUBPATH"] ?? "",
                               username: env["LUMINA_TEST_SMB_USER"], password: env["LUMINA_TEST_SMB_PASS"])
        let itemId = UUID()
        let bridge = SMBStreamingServer.shared
        let target = SMBStreamingServer.StreamTarget(config: config, relativePath: path,
            fileName: (path as NSString).lastPathComponent, fileSize: 0)
        let url = try XCTUnwrap(bridge.register(itemId: itemId, target: target))
        defer { bridge.unregister(itemIds: [itemId]) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        let (_, metadata) = try await session.data(for: head)
        let size = metadata.expectedContentLength
        let mib: Int64 = 1024 * 1024
        guard size >= 128 * mib else { throw XCTSkip("Choose a file of at least 128 MiB") }

        func read(_ offset: Int64, _ count: Int64) async throws -> Double {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            let end = offset + count - 1
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            let start = DispatchTime.now().uptimeNanoseconds
            let (data, response) = try await session.data(for: request)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 206)
            XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Range"), "bytes \(offset)-\(end)/\(size)")
            XCTAssertEqual(data.count, Int(count))
            return elapsed
        }

        let headTime = try await read(0, mib / 4)
        let tailTime = try await read(size - 65536, 65536)
        var seeks = [Double]()
        for percent in [53, 17, 81, 35, 69, 23, 57, 91, 43, 75] {
            seeks.append(try await read(size / 100 * Int64(percent), mib / 4))
        }
        seeks.sort()
        // Use a large Range for first-body timing. A 256 KiB request alone
        // would truncate both old and new read windows to the same size.
        let start = 2 * mib
        let bytes = 64 * mib
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("bytes=\(start)-\(start + bytes - 1)", forHTTPHeaderField: "Range")
        let probe = SMBRangeTiming()
        let stream = URLSession(configuration: .ephemeral, delegate: probe, delegateQueue: nil)
        defer { stream.invalidateAndCancel() }
        let task = stream.dataTask(with: request)
        let began = DispatchTime.now().uptimeNanoseconds
        task.resume()
        await fulfillment(of: [probe.finished], timeout: 90)
        XCTAssertNil(task.error)
        XCTAssertEqual((task.response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(probe.received, Int(bytes))
        let first = Double(try XCTUnwrap(probe.first) - began) / 1e6
        let seconds = Double(try XCTUnwrap(probe.end) - began) / 1e9
        print(String(format: "SMB bridge: head %.1f ms, tail %.1f ms, 256 KiB seek median %.1f ms, max %.1f ms, first data %.1f ms, 64 MiB %.2f MB/s",
                     headTime * 1000, tailTime * 1000, (seeks[4] + seeks[5]) * 500, seeks[9] * 1000,
                     first, Double(bytes) / seconds / 1e6))
    }

    func testLiveSMBScanBridgeAndSmartThumbnail() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["LUMINA_TEST_SMB_HOST"],
              let share = env["LUMINA_TEST_SMB_SHARE"],
              !host.isEmpty, !share.isEmpty else {
            throw XCTSkip("Skipping live SMB test (set LUMINA_TEST_SMB_HOST and LUMINA_TEST_SMB_SHARE to run)")
        }

        let config = SMBConfig(
            host: host,
            port: Int(env["LUMINA_TEST_SMB_PORT"] ?? "445") ?? 445,
            share: share,
            subpath: env["LUMINA_TEST_SMB_SUBPATH"] ?? "",
            username: env["LUMINA_TEST_SMB_USER"],
            password: env["LUMINA_TEST_SMB_PASS"]
        )

        let files = try SMBClient.listFilesRecursive(config)
        let videos = files.filter { !$0.isDirectory && FilenameParser.isVideoFile($0.name) }
        XCTAssertGreaterThan(videos.count, 0, "Expected at least one video file on SMB share")

        print("=== Discovered \(videos.count) video(s) on smb://\(host)/\(share) ===")
        for v in videos {
            let parsed = FilenameParser.parse(relativePath: v.relativePath)
            print("  • [\(parsed.mediaKind.rawValue)] \(parsed.title) | sec=\(parsed.secondaryTitle ?? "-") | year=\(parsed.year.map(String.init) ?? "-") | series=\(parsed.seriesName ?? "-") S\(parsed.seasonNumber ?? 0)E\(parsed.episodeNumber ?? 0) | tags=\(parsed.qualityTags) | path=\(v.relativePath)")
        }

        // Verify local HTTP Range bridge + ffprobe + smart keyframe thumbnailing on movies (4K/120fps) and episodes
        let targets = [
            videos.first(where: { $0.relativePath.contains("戏台") }),
            videos.first(where: { $0.relativePath.contains("捕风追影") }),
            videos.first
        ].compactMap { $0 }

        for target in targets {
            let t0 = Date()
            let itemId = UUID()
            let url = SMBStreamingServer.shared.register(
                itemId: itemId,
                target: SMBStreamingServer.StreamTarget(
                    config: config,
                    relativePath: target.relativePath,
                    fileName: target.name,
                    fileSize: target.size
                )
            )
            XCTAssertNotNil(url, "Expected local HTTP bridge URL")

            let probe = MediaProbeService.probeAndThumbnail(input: url!.absoluteString, itemId: itemId)
            let elapsed = Date().timeIntervalSince(t0)
            print("=== Probe Result for \(target.name) in \(String(format: "%.2f", elapsed))s ===")
            XCTAssertNotNil(probe, "Expected ffprobe + smart thumbnail extraction to succeed for \(target.name)")
            if let probe {
                print("  duration=\(probe.duration)s, size=\(probe.width)x\(probe.height), vcodec=\(probe.videoCodec ?? "-"), acodec=\(probe.audioCodec ?? "-"), fps=\(probe.frameRate ?? 0), hdr=\(probe.hdrType ?? "SDR"), thumb=\(probe.thumbnailPath ?? "nil")")
                XCTAssertGreaterThan(probe.duration, 10)
                XCTAssertGreaterThan(probe.width, 0)
                XCTAssertNotNil(probe.thumbnailPath)
                if let thumb = probe.thumbnailPath {
                    XCTAssertTrue(FileManager.default.fileExists(atPath: thumb))
                    try? FileManager.default.removeItem(atPath: thumb)
                }
            }
        }
    }
}

/// URLSession delivers callbacks on a serial delegate queue. Discard the
/// bytes as they arrive so the benchmark does not buffer the entire movie.
private final class SMBRangeTiming: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let finished = XCTestExpectation(description: "Sequential SMB range")
    private(set) var first: UInt64?
    private(set) var end: UInt64?
    private(set) var received = 0

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if first == nil && !data.isEmpty { first = DispatchTime.now().uptimeNanoseconds }
        received += data.count
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        end = DispatchTime.now().uptimeNanoseconds
        finished.fulfill()
    }
}
