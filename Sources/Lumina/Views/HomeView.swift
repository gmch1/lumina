import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var library: LibraryManager

    let onAddSource: () -> Void
    let onOpenSource: (MediaSource) -> Void
    let onPlay: (MediaItem, Bool) -> Void
    let onInspect: (MediaItem) -> Void
    let onOpenSeries: (SeriesGroup) -> Void
    let onOpenPhoto: (MediaItem, [MediaItem]) -> Void

    var body: some View {
        if library.sources.isEmpty {
            onboardingView
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    // Jellyfin-style top row: My Media (all configured libraries right at the top)
                    myMediaShelf

                    if !library.continueWatchingItems.isEmpty {
                        horizontalMediaShelf(title: "继续观看", items: library.continueWatchingItems)
                    }

                    if !library.seriesGroups.isEmpty {
                        horizontalSeriesShelf(title: "剧集", groups: library.seriesGroups)
                    }

                    if !library.movieItems.isEmpty {
                        horizontalMediaShelf(title: "电影", items: library.movieItems)
                    }

                    if !library.recentlyAddedItems.isEmpty {
                        horizontalMediaShelf(title: "最近添加", items: Array(library.recentlyAddedItems.prefix(16)))
                    }

                    if !library.homeMediaItems.isEmpty {
                        horizontalHomeMediaShelf(items: Array(library.homeMediaItems.prefix(16)))
                    }
                }
                .padding(.top, 10)
                .padding(.bottom, 48)
            }
            .luminaOverlayScrollbar()
        }
    }

    // MARK: - My Media (Top-of-Home Library Shelf)

    private var myMediaShelf: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("我的媒体")
                    .font(LuminaUI.Font.sectionTitle)
                    .foregroundStyle(.white.opacity(0.95))
                Text("\(library.sources.count)")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.4))
                Spacer()
            }
            .padding(.horizontal, 28)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(library.sources) { src in
                        LibraryCategoryCardView(
                            source: src,
                            itemCount: library.items(for: src.id).count,
                            coverPath: library.representativeThumbnailPath(for: src.id)
                        ) {
                            onOpenSource(src)
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Horizontal Shelves

    private func horizontalMediaShelf(title: String, items: [MediaItem]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title)
                    .font(LuminaUI.Font.sectionTitle)
                    .foregroundStyle(.white.opacity(0.95))
                Text("\(items.count)")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.4))
                Spacer()
            }
            .padding(.horizontal, 28)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 18) {
                    ForEach(items) { item in
                        MediaCardView(
                            item: item,
                            onPlay: { onPlay(item, false) },
                            onInspect: { onInspect(item) },
                            onPlayFromStart: { onPlay(item, true) },
                            onToggleWatched: { library.toggleWatched(item: item) }
                        )
                        .frame(width: 280)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 6)
            }
        }
    }

    private func horizontalSeriesShelf(title: String, groups: [SeriesGroup]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title)
                    .font(LuminaUI.Font.sectionTitle)
                    .foregroundStyle(.white.opacity(0.95))
                Text("\(groups.count)")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.4))
                Spacer()
            }
            .padding(.horizontal, 28)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 18) {
                    ForEach(groups) { group in
                        SeriesCardView(series: group) {
                            onOpenSeries(group)
                        }
                        .frame(width: 280)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 6)
            }
        }
    }

    private func horizontalHomeMediaShelf(items: [MediaItem]) -> some View {
        func allPhotos() -> [MediaItem] { library.homeMediaItems.filter { $0.mediaKind == .photo } }
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("家庭视频与照片")
                    .font(LuminaUI.Font.sectionTitle)
                    .foregroundStyle(.white.opacity(0.95))
                Text("\(library.homeMediaItems.count)")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.4))
                Spacer()
            }
            .padding(.horizontal, 28)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 18) {
                    ForEach(items) { item in
                        if item.mediaKind == .photo {
                            VStack(alignment: .leading, spacing: 6) {
                                LocalThumbnailImage(path: item.thumbnailPath)
                                    .frame(width: 240, height: 142)
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous)
                                            .stroke(.white.opacity(0.12), lineWidth: 0.8)
                                    )
                                Text(item.title)
                                    .font(LuminaUI.Font.cardTitle)
                                    .foregroundStyle(.white.opacity(0.94))
                                    .lineLimit(1)
                            }
                            .frame(width: 240)
                            .contentShape(Rectangle())
                            .pointingHandCursor()
                            .onTapGesture { onOpenPhoto(item, allPhotos()) }
                            .contextMenu {
                                Button("查看原图", systemImage: "photo") { onOpenPhoto(item, allPhotos()) }
                                Divider()
                                Button("删除照片...", systemImage: "trash", role: .destructive) {
                                    library.requestDeleteMedia(items: [item], title: "删除照片「\(item.title)」")
                                }
                            }
                        } else {
                            MediaCardView(
                                item: item,
                                onPlay: { onPlay(item, false) },
                                onInspect: { onInspect(item) },
                                onPlayFromStart: { onPlay(item, true) },
                                onToggleWatched: { library.toggleWatched(item: item) }
                            )
                            .frame(width: 280)
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 6)
            }
        }
    }

    // MARK: - Empty Onboarding

    private var onboardingView: some View {
        VStack(spacing: 24) {
            Spacer()
            LuminaBrandMark(size: 84)
                .shadow(color: Color.cyan.opacity(0.28), radius: 28, y: 10)

            VStack(spacing: 8) {
                Text(library.isPrivateMode ? "隐私空间" : "Lumina")
                    .font(LuminaUI.Font.heroTitle)
                Text(library.isPrivateMode
                     ? "添加独立加密的隐私媒体库"
                     : "添加本地或 NAS 媒体库开始观影")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Button {
                onAddSource()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus.circle.fill")
                    Text(library.isPrivateMode ? "添加隐私媒体库" : "添加第一个媒体库")
                        .fontWeight(.semibold)
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .background(.white, in: Capsule())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .padding(.top, 6)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
