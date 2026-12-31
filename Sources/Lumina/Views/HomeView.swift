import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var library: LibraryManager

    @ObservedObject private var saved = SavedVideos.shared
    let onCollection: (LibraryCollection) -> Void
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
                LazyVStack(alignment: .leading, spacing: 28) {
                    let queue = library.continueWatchingItems
                    let resume = queue.first { !$0.isIncompleteDownload }
                        ?? library.heroItem.flatMap { !$0.isIncompleteDownload && !$0.isWatched ? $0 : nil }
                    let resumeID = resume?.id
                    if let item = resume {
                        mediaCard(item, featured: true)
                            .id(item.id)
                            .padding(.horizontal, 28)
                    }
                    let remaining = queue.filter { $0.id != resumeID }
                    if !remaining.isEmpty {
                        horizontalMediaShelf(title: "继续观看", items: remaining, section: .watching)
                    }

                    let upcoming = library.seriesGroups.compactMap { $0.followUp }.sorted { $0.date > $1.date }
                    if !upcoming.isEmpty {
                        horizontalMediaShelf(title: "继续追剧", items: upcoming.map { $0.episode }, section: .upcoming)
                    }
                    if !library.isPrivateMode {
                        ForEach(SavedVideos.labels, id: \.0) { entry in
                            let items = (saved.lists[entry.0] ?? []).compactMap { raw in
                                UUID(uuidString: raw).flatMap { library.item(id: $0) }
                            }
                            if !items.isEmpty {
                                horizontalMediaShelf(title: entry.1, items: items, section: entry.0 == "favorites" ? .favorites : .later)
                            }
                        }
                    }

                    if library.sources.count == 1, let source = library.sources.first {
                        Button { onOpenSource(source) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: source.kind.iconName)
                                    .foregroundStyle(accent)
                                    .font(.title2)
                                Text(source.name)
                                    .font(.headline)
                                    .lineLimit(1)
                                Text(source.kind.shortBadge)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(library.items(for: source.id).count) 项")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(.secondary)
                            }
                            .padding(16)
                            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()
                        .padding(.horizontal, 28)
                    } else {
                        myMediaShelf
                    }

                    if !library.seriesGroups.isEmpty {
                        horizontalSeriesShelf(title: "剧集", groups: library.seriesGroups)
                    }

                    let movies = library.movieItems
                    let featuredMovie = resume?.mediaKind == .episode ? nil : resumeID
                    if movies.count > (featuredMovie == nil ? 0 : 1) {
                        horizontalMediaShelf(title: "电影", items: movies, excluding: featuredMovie, section: .movies)
                    }

                    let recent = library.recentlyAddedItems.prefix(17).filter { $0.id != resumeID }
                    if !recent.isEmpty {
                        horizontalMediaShelf(title: "最近添加", items: Array(recent.prefix(16)))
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

    private var accent: Color { LuminaUI.accent(isPrivate: library.isPrivateMode) }

    private func mediaCard(_ item: MediaItem, featured: Bool = false) -> some View {
        MediaCardView(
            item: item,
            onPlay: { onPlay(item, false) },
            onInspect: { onInspect(item) },
            onPlayFromStart: { onPlay(item, true) },
            onToggleWatched: { library.toggleWatched(item: item) },
            featured: featured
        )
    }

    private var myMediaShelf: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("媒体库")
                    .font(LuminaUI.Font.sectionTitle)
                    .foregroundStyle(.white.opacity(0.95))
                Text("\(library.sources.count)")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.65))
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

    private func horizontalMediaShelf(title: String, items: [MediaItem], excluding: UUID? = nil, section: LibraryCollection? = nil) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title)
                    .font(LuminaUI.Font.sectionTitle)
                    .foregroundStyle(.white.opacity(0.95))
                Text("\(items.count - (excluding == nil ? 0 : 1))")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.65))
                if let section {
                    Spacer()
                    Button { onCollection(section) } label: {
                        HStack(spacing: 5) {
                            Text("查看全部")
                            Image(systemName: "chevron.right").font(.caption.bold())
                        }
                        .foregroundStyle(accent)
                        .padding(.horizontal, 12)
                        .frame(height: LuminaUI.Control.topBarButton)
                        .background(accent.opacity(0.10), in: Capsule())
                        .contentShape(Capsule())
                    }.buttonStyle(.plain).pointingHandCursor()
                } else { Spacer() }

            }
            .padding(.horizontal, 28)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 18) {
                    ForEach(items) { item in
                        if item.id != excluding {
                            mediaCard(item).frame(width: 280)
                        }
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
                    .foregroundStyle(.white.opacity(0.65))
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
                    .foregroundStyle(.white.opacity(0.65))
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
                     ? "在这里添加的媒体库只在解锁后显示。"
                     : "选择 Mac、外接硬盘或 NAS 上的文件夹，开始整理影片和照片。")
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
                .background(accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .padding(.top, 6)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
