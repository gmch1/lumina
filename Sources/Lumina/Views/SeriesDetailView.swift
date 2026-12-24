import SwiftUI

struct SeriesDetailView: View {
    @EnvironmentObject private var library: LibraryManager
    let series: SeriesGroup
    let onBack: () -> Void
    let onPlay: (MediaItem, Bool) -> Void
    let onInspect: (MediaItem) -> Void

    @State private var selectedSeason: Int = 1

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

                        if let sec = series.secondaryTitle {
                            Text(sec)
                                .font(.callout)
                                .foregroundStyle(.white.opacity(0.75))
                        }

                        if let nextUp = series.nextUpEpisode {
                            Button {
                                onPlay(nextUp, false)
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
                            .padding(.top, 4)
                        }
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
                        columns: [GridItem(.adaptive(minimum: 270, maximum: 340), spacing: 20)],
                        spacing: 22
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
    }
}
