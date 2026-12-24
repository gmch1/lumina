import Foundation
import AppKit

/// Optional self-verification driver, ONLY activated when LUMINA_VERIFY_DIR is set in the environment.
/// Exercises the live SwiftUI app, user-space SMB scanning, smart thumbnailing, and libmpv VideoToolbox playback.
@MainActor
final class VerificationRunner {
    static let shared = VerificationRunner()
    weak var activePlayer: MPVPlayerController?
    private var hasRun = false

    func runIfRequested(
        library: LibraryManager,
        openSeries: @escaping (SeriesGroup) -> Void,
        closeSeries: @escaping () -> Void,
        playItem: @escaping (MediaItem, Bool) -> Void,
        closePlayer: @escaping () -> Void
    ) async {
        let env = ProcessInfo.processInfo.environment
        guard !hasRun, let outDir = env["LUMINA_VERIFY_DIR"], !outDir.isEmpty else { return }
        hasRun = true

        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        var report: [String: Any] = ["startedAt": ISO8601DateFormatter().string(from: Date())]

        // Resize window to crisp 1360x860 for consistent UI inspection
        try? await Task.sleep(nanoseconds: 600_000_000)
        if let win = NSApp.windows.first {
            win.setContentSize(NSSize(width: 1360, height: 860))
            win.center()
            win.makeKeyAndOrderFront(nil)
        }

        // 1. Add SMB source from env if not already added
        if let host = env["LUMINA_VERIFY_SMB_HOST"],
           let share = env["LUMINA_VERIFY_SMB_SHARE"],
           !host.isEmpty, !share.isEmpty {
            let exists = library.sources.contains { $0.kind == .smb && $0.smbHost == host && $0.smbShare == share }
            if !exists {
                do {
                    try await library.addSMBSource(
                        name: "客厅 NAS · download",
                        host: host,
                        port: Int(env["LUMINA_VERIFY_SMB_PORT"] ?? "445") ?? 445,
                        share: share,
                        subpath: env["LUMINA_VERIFY_SMB_SUBPATH"] ?? "",
                        username: env["LUMINA_VERIFY_SMB_USER"] ?? "",
                        password: env["LUMINA_VERIFY_SMB_PASS"] ?? ""
                    )
                    report["smbSourceAdded"] = true
                } catch {
                    report["smbAddError"] = error.localizedDescription
                }
            } else {
                report["smbSourceAdded"] = "already_exists"
                if let existing = library.sources.first(where: { $0.kind == .smb && $0.smbHost == host && $0.smbShare == share }) {
                    if let acc = existing.keychainAccount, let pass = env["LUMINA_VERIFY_SMB_PASS"], !pass.isEmpty {
                        try? KeychainService.savePassword(pass, account: acc)
                    }
                    await library.scanSource(existing)
                }
            }
        }

        // 2. Wait for Stage-2 probing & smart thumbnail extraction (up to 45s)
        let probeDeadline = Date().addingTimeInterval(45)
        while Date() < probeDeadline {
            let pending = library.items.filter { $0.probeStatus == .pending }
            if pending.isEmpty && !library.items.isEmpty {
                break
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        try? await Task.sleep(nanoseconds: 800_000_000)

        let probedCount = library.items.filter { $0.probeStatus == .done }.count
        let thumbCount = library.items.filter { $0.thumbnailPath != nil }.count
        report["totalItems"] = library.items.count
        report["probedCount"] = probedCount
        report["thumbnailCount"] = thumbCount
        report["movieCount"] = library.movieItems.count
        report["seriesCount"] = library.seriesGroups.count
        report["seriesTitles"] = library.seriesGroups.map { "\($0.title) (\($0.episodes.count)集)" }
        report["movieTitles"] = library.movieItems.map { "\($0.title) [\($0.technicalBadges.joined(separator: ","))]" }

        // Capture Home Apple TV Media Wall
        captureWindowPNG(to: "\(outDir)/01_home_wall.png")

        // 3. Open Series Detail View and capture
        if let series = library.seriesGroups.first(where: { $0.episodes.count >= 2 }) ?? library.seriesGroups.first {
            openSeries(series)
            try? await Task.sleep(nanoseconds: 900_000_000)
            captureWindowPNG(to: "\(outDir)/02_series_detail.png")
            closeSeries()
            try? await Task.sleep(nanoseconds: 300_000_000)
        }

        // 4. Test RESUME playback ("继续播放", fromStart: false), hot SW decode switch, and 1080p 6M bitrate transcode!
        let testMovie = library.movieItems.first(where: { $0.title.contains("捕风追影") })
            ?? library.movieItems.first
            ?? library.items.first

        if let target = testMovie {
            report["playbackTarget"] = target.title
            report["resumeInputPosition"] = target.playbackPosition
            playItem(target, false)

            // Wait for resume playback to start and advance past 1s (or past resume position)
            let expectedMinPos = target.isInProgress ? max(1.0, target.playbackPosition - 5.0) : 1.0
            let startDeadline = Date().addingTimeInterval(20)
            while Date() < startDeadline {
                if let p = activePlayer, p.errorMessage != nil { break }
                if let p = activePlayer, p.duration > 10 && p.currentTime >= expectedMinPos && p.isPlaying && !p.isBuffering {
                    break
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }

            if let p = activePlayer {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let resumedTime = p.currentTime
                let hwStats = [
                    "hwdec": p.stats.hwdecCurrent,
                    "resolution": p.stats.resolution,
                    "fps": p.stats.fps,
                    "bitrate": p.stats.videoBitrate,
                    "cacheSeconds": p.stats.cacheSeconds
                ] as [String: Any]

                // Test hot-switching to CPU Software Decoding mid-playback!
                p.setDecodeMode(.software)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                let swTime = p.currentTime
                let swStats = [
                    "hwdec": p.stats.hwdecCurrent,
                    "resolution": p.stats.resolution,
                    "fps": p.stats.fps,
                    "isPlaying": p.isPlaying
                ] as [String: Any]

                // Test local real-time bitrate transcode (1080p · 6 Mbps) at current position!
                var transcodeInfo: [String: Any] = [:]
                if let transcodeURL = library.mediaInputString(for: target, quality: .q1080, startSeconds: swTime, preferSoftwareEncoder: false) {
                    p.load(itemId: target.id, url: transcodeURL, startPosition: swTime, isTranscoded: true, knownDuration: target.duration) { _, _ in }
                    let tcDeadline = Date().addingTimeInterval(15)
                    while Date() < tcDeadline {
                        if p.errorMessage != nil { break }
                        if p.currentTime > swTime + 1.5 && p.transcodeUntil > p.currentTime {
                            break
                        }
                        try? await Task.sleep(nanoseconds: 300_000_000)
                    }
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    let tcFramePath = "\(outDir)/05_transcoded_1080p_frame.jpg"
                    p.captureVideoFrame(to: tcFramePath)
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    transcodeInfo = [
                        "quality": PlaybackQuality.q1080.label,
                        "resolution": p.stats.resolution,
                        "videoCodec": p.stats.videoCodec,
                        "fps": p.stats.fps,
                        "bitrate": p.stats.videoBitrate,
                        "audioCodec": p.stats.audioCodec,
                        "time": p.currentTime,
                        "bufferedUntil": p.bufferedUntil,
                        "transcodeUntil": p.transcodeUntil,
                        "transcodeSpeed": p.transcodeSpeed,
                        "transferBytesPerSec": p.cacheSpeedBytesPerSec,
                        "error": p.errorMessage ?? "",
                        "frameCaptured": FileManager.default.fileExists(atPath: tcFramePath)
                    ]
                }

                captureWindowPNG(to: "\(outDir)/04_player_hud.png")

                report["playback"] = [
                    "duration": p.duration,
                    "resumedTime": resumedTime,
                    "swTime": swTime,
                    "error": p.errorMessage ?? "",
                    "autoHWStats": hwStats,
                    "softwareDecodeStats": swStats,
                    "transcode1080p6M": transcodeInfo
                ]
            }

            closePlayer()
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        if let jsonData = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? jsonData.write(to: URL(fileURLWithPath: "\(outDir)/verify_report.json"))
        }

        if env["LUMINA_VERIFY_EXIT"] == "1" {
            NSApp.terminate(nil)
        }
    }

    private func captureWindowPNG(to path: String) {
        guard let window = NSApp.windows.first,
              let contentView = window.contentView else { return }
        contentView.layoutSubtreeIfNeeded()
        let bounds = contentView.bounds
        guard let rep = contentView.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        contentView.cacheDisplay(in: bounds, to: rep)
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return }
        try? pngData.write(to: URL(fileURLWithPath: path))
    }
}
