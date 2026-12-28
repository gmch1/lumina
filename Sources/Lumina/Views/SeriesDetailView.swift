import SwiftUI

struct SeriesDetailView: View {
    @EnvironmentObject private var library: LibraryManager
    let series: SeriesGroup
    let onBack: () -> Void
    let onPlay: (MediaItem, Bool) -> Void
    let onInspect: (MediaItem) -> Void

    @State private var selectedSeason: Int = 1
    @State private var confirmPlayIncomplete = false
    @State private var pendingIncompleteEp: MediaItem?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                // Hero header
                ZStack(alignment: .bottomLeading) {
                    LocalThumbnailImage(path: series.representativeThumbnailPath)
                        .frame(height: 290)
                        .frame(maxWidth: .infinity)
                        .clipped()
                        .overlay(.black.opacity(0.32))

                    LinearGradient(
                        colors: [.clear, .black.opacity(0.9)],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text("剧集")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.white.opacity(0.92), in: Capsule())
                            if let res = series.resolutionBadge {
                                TechPill(text: res, accent: res == "4K")
                            }
                            Text(series.episodeCountText)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.8))
                        }

                        Text(series.title)
                            .font(LuminaUI.Font.heroTitle)
                            .foregroundStyle(.white)

                        if let first = series.episodes.first, let source = library.source(for: first) {
                            Text(source.name).font(.callout).foregroundStyle(.secondary)
                        }
                        if let sec = series.secondaryTitle {
                            Text(sec)
                                .font(.callout)
                                .foregroundStyle(.white.opacity(0.75))
                        }

                        HStack(spacing: 12) {
                            if let nextUp = series.nextUpEpisode {
                                if nextUp.isTempDownloadFile {
                                    HStack(spacing: 8) {
                                        Image(systemName: "arrow.down.circle")
                                        Text("剧集下载中")
                                            .fontWeight(.semibold)
                                    }
                                    .foregroundStyle(.white.opacity(0.65))
                                    .padding(.horizontal, LuminaUI.Control.pillPadH)
                                    .padding(.vertical, LuminaUI.Control.pillPadV)
                                    .background(.white.opacity(0.12), in: Capsule())
                                } else {
                                    Button {
                                        if nextUp.isIncompleteDownload {
                                            pendingIncompleteEp = nextUp
                                            confirmPlayIncomplete = true
                                        } else {
                                            onPlay(nextUp, false)
                                        }
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: "play.fill")
                                            let label = nextUp.displayEpisodeCode ?? ""
                                            Text(nextUp.isInProgress ? "继续播放 \(label)" : "播放 \(label)")
                                                .fontWeight(.semibold)
                                        }
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, LuminaUI.Control.pillPadH)
                                        .padding(.vertical, LuminaUI.Control.pillPadV)
                                        .background(.white, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .pointingHandCursor()
                                }
                            }

                            Button {
                                library.requestDeleteMedia(
                                    items: series.episodes,
                                    title: "删除整部剧集「\(series.title)」"
                                ) { deletedIds in
                                    let delSet = Set(deletedIds)
                                    if series.episodes.allSatisfy({ delSet.contains($0.id) }) {
                                        onBack()
                                    }
                                }
                            } label: {
                                Label("删除剧集", systemImage: "trash")
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.43))
                                    .padding(.horizontal, LuminaUI.Control.secondaryPillPadH)
                                    .padding(.vertical, LuminaUI.Control.secondaryPillPadV)
                                    .background(Color.red.opacity(0.16), in: Capsule())
                                    .overlay(Capsule().stroke(Color.red.opacity(0.32), lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor()
                        }
                        .padding(.top, 4)
                    }
                    .padding(28)
                }
                .frame(height: 290)
                .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.hero, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: LuminaUI.Radius.hero, style: .continuous).stroke(.white.opacity(0.14), lineWidth: 1))
                .padding(.horizontal, 28)

                // Season selector pills
                if series.seasons.count > 1 {
                    HStack(spacing: 10) {
                        ForEach(series.seasons, id: \.self) { season in
                            Button {
                                selectedSeason = season
                            } label: {
                                Text("第 \(season) 季")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(selectedSeason == season ? .black : .white.opacity(0.85))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 7)
                                    .background(
                                        selectedSeason == season ? Color.white : Color.white.opacity(0.12),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor()
                        }
                    }
                    .padding(.horizontal, 28)
                }

                // Episode list (Apple TV horizontal wide cards)
                let episodes = series.episodes(for: selectedSeason)
                VStack(alignment: .leading, spacing: 14) {
                    Text("第 \(selectedSeason) 季 · 共 \(episodes.count) 集")
                        .font(LuminaUI.Font.sectionTitle)
                        .padding(.horizontal, 28)

                    LazyVGrid(
                        columns: LuminaUI.Grid.cardColumns,
                        spacing: LuminaUI.Grid.rowSpacing
                    ) {
                        ForEach(episodes) { ep in
                            MediaCardView(
                                item: ep,
                                onPlay: { onPlay(ep, false) },
                                onInspect: { onInspect(ep) },
                                onPlayFromStart: { onPlay(ep, true) },
                                onToggleWatched: { library.toggleWatched(item: ep) }
                            )
                        }
                    }
                    .padding(.horizontal, 28)
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 48)
        }
        .luminaOverlayScrollbar()
        .onExitCommand {
            onBack()
        }
        .onAppear {
            selectedSeason = series.nextUpEpisode?.seasonNumber ?? series.seasons.first ?? 1
        }
        .onChange(of: series.seasons) { _, seasons in
            if !seasons.isEmpty && !seasons.contains(selectedSeason) {
                selectedSeason = seasons.first ?? 1
            }
        }
        .confirmationDialog(
            "该剧集可能尚未下载完成",
            isPresented: $confirmPlayIncomplete
        ) {
            Button("继续播放") {
                if let ep = pendingIncompleteEp {
                    onPlay(ep, false)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("该文件可能尚未下载完成，播放容易中断。下载完成后刷新即可。")
        }
    }
}
