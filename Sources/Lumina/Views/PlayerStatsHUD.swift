import SwiftUI
import AppKit

/// YouTube / Jellyfin "Stats for Nerds" playback diagnostics panel (toggled via right-click or `I` key).
struct PlayerStatsHUD: View {
    let item: MediaItem
    let sourceStreamDescription: String
    @ObservedObject var player: MPVPlayerController
    @ObservedObject var telemetry: PlaybackTelemetryModel
    let selectedQuality: PlaybackQuality
    let transcodeReason: String
    let onCopyFeedback: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Circle()
                    .fill(selectedQuality.isTranscoded ? Color.cyan : Color.green)
                    .frame(width: 7, height: 7)
                Text("播放统计信息")
                    .font(LuminaUI.Font.captionMedium.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    copyStatsToClipboard()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: LuminaUI.Icon.xs))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("复制诊断信息")

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: LuminaUI.Icon.xs, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("关闭 (I)")
            }

            Divider().opacity(0.22)

            statRow("播放模式", selectedQuality.isTranscoded ? "本地实时转码 (Transcode)" : "原画直解 (Direct Play)")
            if selectedQuality.isTranscoded {
                statRow("转码原因", transcodeReason)
                statRow("转码管线", player.decodeMode == .software ? "libx264 (CPU) + AAC" : "VideoToolbox H.264 + AAC")
                statRow("转码进度", "\(TimeFormatHelper.format(max(telemetry.transcodeUntil, telemetry.bufferedUntil))) · \(telemetry.transcodeSpeed.isEmpty ? "预热中" : telemetry.transcodeSpeed)")
                statRow("内存秒跳窗", "\(TimeFormatHelper.format(telemetry.bufferedFrom)) – \(TimeFormatHelper.format(telemetry.bufferedUntil)) (0写盘)")
            }

            Divider().opacity(0.14)

            statRow("容器 / 来源", "\(telemetry.stats.containerFormat) · \(sourceStreamDescription)")
            statRow("分辨率 / 帧率", "\(telemetry.stats.resolution) @ \(telemetry.stats.fps)")
            statRow("视频编码", "\(telemetry.stats.videoCodec) (\(telemetry.stats.pixelFormat))")
            statRow("解码引擎", "\(player.decodeMode.shortLabel) → \(telemetry.stats.hwdecCurrent)")
            statRow("视频码率 / 丢帧", "\(telemetry.stats.videoBitrate) · 丢帧 \(telemetry.stats.droppedFrames)")
            statRow("音频流", "\(telemetry.stats.audioCodec) · \(telemetry.stats.audioChannels) · \(telemetry.stats.audioSampleRate)")

            Divider().opacity(0.14)

            statRow("已缓冲位置", "\(TimeFormatHelper.format(telemetry.bufferedUntil)) (+\(String(format: "%.1f", telemetry.stats.cacheSeconds))s)")
            statRow("实时加载速度", Self.formatSpeed(telemetry.cacheSpeedBytesPerSec) ?? "空闲")

            if telemetry.speedHistoryMBps.count >= 2 {
                throughputSparkline(samples: telemetry.speedHistoryMBps)
                    .frame(height: 26)
                    .padding(.top, 2)
            }
        }
        .font(LuminaUI.Font.mono)
        .foregroundStyle(.white.opacity(0.9))
        .padding(14)
        .frame(width: 348, alignment: .leading)
        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous).stroke(.white.opacity(0.16), lineWidth: 0.8))
        .shadow(color: .black.opacity(0.55), radius: 18, y: 8)
    }

    private func statRow(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(.white.opacity(0.55))
            Spacer()
            Text(v).lineLimit(1)
        }
    }

    private func throughputSparkline(samples: [Double]) -> some View {
        let peak = max(samples.max() ?? 1.0, 1.0)
        return GeometryReader { geo in
            let step = geo.size.width / CGFloat(max(1, samples.count - 1))
            ZStack(alignment: .bottomLeading) {
                Path { path in
                    for (idx, val) in samples.enumerated() {
                        let x = CGFloat(idx) * step
                        let y = geo.size.height * (1.0 - CGFloat(min(val / peak, 1.0)))
                        if idx == 0 {
                            path.move(to: CGPoint(x: x, y: geo.size.height))
                            path.addLine(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                    path.addLine(to: CGPoint(x: CGFloat(samples.count - 1) * step, y: geo.size.height))
                    path.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [
                            (selectedQuality.isTranscoded ? Color.cyan : Color.green).opacity(0.32),
                            .clear
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                Path { path in
                    for (idx, val) in samples.enumerated() {
                        let x = CGFloat(idx) * step
                        let y = geo.size.height * (1.0 - CGFloat(min(val / peak, 1.0)))
                        if idx == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                }
                .stroke(selectedQuality.isTranscoded ? Color.cyan : Color.green, lineWidth: 1.4)
            }
        }
    }

    private func copyStatsToClipboard() {
        Self.copyDiagnostics(
            item: item,
            player: player,
            selectedQuality: selectedQuality,
            transcodeReason: transcodeReason
        )
        onCopyFeedback()
    }

    @MainActor
    static func copyDiagnostics(
        item: MediaItem,
        player: MPVPlayerController,
        selectedQuality: PlaybackQuality,
        transcodeReason: String
    ) {
        let lines = [
            "Lumina Playback Diagnostics",
            "Title: \(item.title)",
            "Mode: \(selectedQuality.isTranscoded ? "Transcode (\(selectedQuality.label))" : "Direct Play")",
            "Reason: \(transcodeReason)",
            "Container: \(player.stats.containerFormat)",
            "Video: \(player.stats.resolution) @ \(player.stats.fps), \(player.stats.videoCodec) (\(player.stats.pixelFormat)), \(player.stats.videoBitrate)",
            "Decoder: \(player.decodeMode.shortLabel) -> \(player.stats.hwdecCurrent), Dropped: \(player.stats.droppedFrames)",
            "Audio: \(player.stats.audioCodec), \(player.stats.audioChannels), \(player.stats.audioSampleRate)",
            "Buffer: +\(String(format: "%.1f", player.stats.cacheSeconds))s (until \(TimeFormatHelper.format(player.bufferedUntil))), Speed: \(Self.formatSpeed(player.cacheSpeedBytesPerSec) ?? "0 KB/s")",
            selectedQuality.isTranscoded ? "Transcode: until \(TimeFormatHelper.format(player.transcodeUntil)) (\(player.transcodeSpeed))" : nil
        ].compactMap { $0 }.joined(separator: "\n")

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines, forType: .string)
    }

    static func formatSpeed(_ bytesPerSec: Double) -> String? {
        guard bytesPerSec >= 1024 else { return nil }
        if bytesPerSec >= 1024 * 1024 {
            return String(format: "%.1f MB/s", bytesPerSec / (1024 * 1024))
        }
        return String(format: "%.0f KB/s", bytesPerSec / 1024)
    }
}
