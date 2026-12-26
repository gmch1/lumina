import SwiftUI

struct MediaDetailView: View {
    let item: MediaItem
    let source: MediaSource?
    let onPlay: (Bool) -> Void
    let onToggleWatched: () -> Void
    var onResetProgress: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var confirmPlayIncomplete = false
    @State private var pendingPlayFromStart = false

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
                            if item.isIncompleteDownload {
                                DownloadingStatusPill()
                            }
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
                .pointingHandCursor()
                .keyboardShortcut(.cancelAction)
            }

            // Actions & technical metadata
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 12) {
                    if item.isTempDownloadFile {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.down.circle")
                            Text("文件下载中")
                                .fontWeight(.semibold)
                        }
                        .foregroundStyle(.white.opacity(0.62))
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(.white.opacity(0.10), in: Capsule())
                    } else {
                        Button {
                            triggerPlay(fromStart: false)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "play.fill")
                                Text(item.isInProgress ? "继续播放 (\(TimeFormatHelper.format(item.playbackPosition)))" : "立即播放")
                                    .fontWeight(.semibold)
                            }
                            .foregroundStyle(.black)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 10)
                            .background(.white, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()

                        if item.isInProgress {
                            Button {
                                triggerPlay(fromStart: true)
                            } label: {
                                Label("从头播放", systemImage: "arrow.counterclockwise")
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .background(.white.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor()

                            if let onResetProgress {
                                Button(action: onResetProgress) {
                                    Label("移出继续观看", systemImage: "minus.circle")
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 10)
                                        .background(.white.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .pointingHandCursor()
                            }
                        }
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
                    .pointingHandCursor()

                    if let onDelete {
                        Spacer(minLength: 4)
                        Button(action: onDelete) {
                            Label("删除", systemImage: "trash")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.40))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(Color.red.opacity(0.14), in: Capsule())
                                .overlay(Capsule().stroke(Color.red.opacity(0.28), lineWidth: 0.8))
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()
                        .help("从磁盘或 NAS 删除该媒体文件")
                    }
                }
                .confirmationDialog(
                    "该视频可能尚未下载完成",
                    isPresented: $confirmPlayIncomplete
                ) {
                    Button("继续播放") { onPlay(pendingPlayFromStart) }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("该文件可能尚未下载完成，播放容易中断。下载完成后刷新即可。")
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

    private func triggerPlay(fromStart: Bool) {
        if item.isIncompleteDownload {
            pendingPlayFromStart = fromStart
            confirmPlayIncomplete = true
        } else {
            onPlay(fromStart)
        }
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
}
