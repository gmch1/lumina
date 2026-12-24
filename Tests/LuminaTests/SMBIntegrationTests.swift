import XCTest
@testable import Lumina

final class SMBIntegrationTests: XCTestCase {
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
