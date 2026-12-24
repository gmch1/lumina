import SwiftUI

struct MediaDetailView: View {
    let item: MediaItem
    let source: MediaSource?
    let onPlay: (Bool) -> Void
    let onToggleWatched: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            // Backdrop header
            ZStack(alignment: .topTrailing) {
                ZStack(alignment: .bottomLeading) {
                    LocalThumbnailImage(path: item.thumbnailPath)
                        .frame(height: 260)
                        .frame(maxWidth: .infinity)
                        .clipped()

                    LinearGradient(
                        colors: [.clear, Color(red: 0.08, green: 0.085, blue: 0.105)],
                        startPoint: .center,
                        endPoint: .bottom
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            ForEach(item.technicalBadges, id: \.self) { badge in
                                TechPill(text: badge, accent: badge == "4K" || badge == "HDR10" || badge == "DV")
                            }
                        }
                        Text(item.title)
                            .font(.title.weight(.bold))
                            .foregroundStyle(.white)
                        if let sec = item.secondaryTitle {
                            Text(sec)
                                .font(.callout)
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }
                    .padding(22)
                }

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(14)
                }
                .buttonStyle(.plain)
            }

            // Actions & technical metadata
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 12) {
                    Button {
                        onPlay(false)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "play.fill")
                            Text(item.isInProgress ? "继续播放 (\(formatTime(item.playbackPosition)))" : "立即播放")
                                .fontWeight(.semibold)
                        }
                        .foregroundStyle(.black)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 10)
                        .background(.white, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    if item.isInProgress {
                        Button {
                            onPlay(true)
                        } label: {
                            Label("从头播放", systemImage: "arrow.counterclockwise")
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .background(.white.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        onToggleWatched()
                    } label: {
                        Label(item.isWatched ? "标为未看" : "标为已看", systemImage: item.isWatched ? "checkmark.circle.fill" : "checkmark.circle")
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.white.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                // Technical specs grid
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 14) {
                    specCell("时长", item.formattedDuration.isEmpty ? "解析中..." : item.formattedDuration)
                    specCell("分辨率", item.width > 0 ? "\(item.width) × \(item.height)" : (item.resolutionBadge ?? "—"))
                    specCell("视频编码", item.videoCodec ?? "—")
                    specCell("音频编码", item.audioCodec ?? "—")
                    specCell("帧率", item.frameRate.map { String(format: "%.2f fps", $0) } ?? "—")
                    specCell("文件大小", item.formattedFileSize)
                }
                .padding(16)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                if item.needsTimelineFix {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform.path.ecg")
                            .foregroundStyle(.cyan)
                        Text(item.timelineIssue ?? "检测到 MP4 时间轴异常（缺 ctts），播放时将自动走本地时间轴修复流")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.cyan.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("文件来源")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if let source {
                            Text(source.kind.shortBadge)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(.white.opacity(0.12), in: Capsule())
                        }
                    }
                    Text("\(source?.name ?? "") · \(item.relativePath)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.white.opacity(0.72))
                        .textSelection(.enabled)
                }
            }
            .padding(22)
        }
        .frame(width: 600)
        .background(Color(red: 0.08, green: 0.085, blue: 0.105))
    }

    private func specCell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
