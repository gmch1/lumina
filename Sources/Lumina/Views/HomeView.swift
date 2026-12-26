import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var library: LibraryManager

    let onAddSource: () -> Void
    let onOpenHomeMedia: () -> Void
    let onOpenSource: (MediaSource) -> Void
    let onPlay: (MediaItem, Bool) -> Void
    let onInspect: (MediaItem) -> Void
    let onOpenSeries: (SeriesGroup) -> Void

    @State private var confirmHeroIncomplete = false
    @State private var pendingHeroPlay: (item: MediaItem, fromStart: Bool)?

    var body: some View {
        if library.sources.isEmpty {
            onboardingView
        } else if library.cinemaItems.isEmpty && !library.homeMediaItems.isEmpty {
            homeMediaOnlyEmptyState
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 34) {
                    if let hero = library.heroItem {
                        heroBanner(for: hero)
                            .padding(.horizontal, 28)
                    }

                    if !library.sources.isEmpty {
                        myMediaShelf
                    }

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
                }
                .padding(.top, 10)
                .padding(.bottom, 48)
            }
            .luminaOverlayScrollbar()
        }
    }

    // MARK: - Apple TV Style Featured Hero Banner

    private func heroBanner(for item: MediaItem) -> some View {
        ZStack(alignment: .bottomLeading) {
            LocalThumbnailImage(path: item.thumbnailPath)
                .frame(height: 350)
                .frame(maxWidth: .infinity)
                .clipped()

            // Rich Apple TV multi-stop cinematic gradient
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .black.opacity(0.28), location: 0.45),
                    .init(color: .black.opacity(0.88), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            LinearGradient(
                colors: [.black.opacity(0.72), .clear],
                startPoint: .leading,
                endPoint: .center
            )

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    if item.isInProgress {
                        Text("继续观看")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(.white, in: Capsule())
                    }
                    ForEach(item.technicalBadges, id: \.self) { badge in
                        TechPill(text: badge, accent: badge == "4K" || badge == "HDR10" || badge == "DV")
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(LuminaUI.Font.heroTitle)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .shadow(color: .black.opacity(0.5), radius: 10)

                    HStack(spacing: 8) {
                        if let secondary = item.secondaryTitle {
                            Text(secondary)
                        }
                        if let year = item.year {
                            Text("· \(String(year))")
                        }
                        if !item.formattedDuration.isEmpty {
                            Text("· \(item.formattedDuration)")
                        }
                        Text("· \(item.formattedFileSize)")
                    }
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.76))
                }

                if item.isInProgress {
                    HStack(spacing: 10) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.white.opacity(0.28))
                                Capsule().fill(.white).frame(width: max(12, geo.size.width * item.progress))
                            }
                        }
                        .frame(width: 220, height: 4)
                        Text("已观看 \(Int(item.progress * 100))%")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }

                HStack(spacing: 12) {
                    if item.isTempDownloadFile {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.down.circle")
                            Text("文件下载中")
                                .fontWeight(.semibold)
                        }
                        .foregroundStyle(.white.opacity(0.65))
                        .padding(.horizontal, LuminaUI.Control.pillPadH)
                        .padding(.vertical, LuminaUI.Control.pillPadV)
                        .background(.white.opacity(0.12), in: Capsule())
                    } else {
                        Button {
                            triggerHeroPlay(item, fromStart: false)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "play.fill")
                                Text(item.isInProgress ? "继续播放" : "立即播放")
                                    .fontWeight(.semibold)
                            }
                            .foregroundStyle(.black)
                            .padding(.horizontal, LuminaUI.Control.pillPadH)
                            .padding(.vertical, LuminaUI.Control.pillPadV)
                            .background(.white, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()

                        if item.isInProgress {
                            Button {
                                triggerHeroPlay(item, fromStart: true)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.counterclockwise")
                                    Text("从头播放")
                                        .fontWeight(.medium)
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, LuminaUI.Control.secondaryPillPadH)
                                .padding(.vertical, LuminaUI.Control.secondaryPillPadV)
                                .background(.ultraThinMaterial, in: Capsule())
                                .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor()
                        }
                    }

                    Button {
                        onInspect(item)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle")
                            Text("媒体详情")
                                .fontWeight(.medium)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, LuminaUI.Control.secondaryPillPadH)
                        .padding(.vertical, LuminaUI.Control.secondaryPillPadV)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                }
                .padding(.top, 4)
            }
            .padding(32)
        }
        .frame(height: 350)
        .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.hero, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: LuminaUI.Radius.hero, style: .continuous)
                .stroke(.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.55), radius: 26, y: 12)
        .contextMenu {
            if !item.isTempDownloadFile {
                Button(item.isInProgress ? "继续播放" : "立即播放", systemImage: "play.fill") {
                    triggerHeroPlay(item, fromStart: false)
                }
                if item.isInProgress {
                    Button("从头播放", systemImage: "arrow.counterclockwise") {
                        triggerHeroPlay(item, fromStart: true)
                    }
                }
            }
            Button("媒体详情", systemImage: "info.circle") { onInspect(item) }
            Divider()
            if item.isInProgress {
                Button("移出继续观看", systemImage: "minus.circle") {
                    library.resetPlaybackProgress(item: item)
                }
            }
            Button(item.isWatched ? "标为未看" : "标为已看", systemImage: item.isWatched ? "eye.slash" : "checkmark.circle") {
                library.toggleWatched(item: item)
            }
            Divider()
            Button("删除文件...", systemImage: "trash", role: .destructive) {
                library.requestDeleteMedia(items: [item])
            }
        }
        .confirmationDialog(
            "该视频可能尚未下载完成",
            isPresented: $confirmHeroIncomplete
        ) {
            Button("继续播放") {
                if let p = pendingHeroPlay {
                    onPlay(p.item, p.fromStart)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("该文件可能尚未下载完成，播放容易中断。下载完成后刷新即可。")
        }
    }

    private func triggerHeroPlay(_ item: MediaItem, fromStart: Bool) {
        if item.isIncompleteDownload {
            pendingHeroPlay = (item, fromStart)
            confirmHeroIncomplete = true
        } else {
            onPlay(item, fromStart)
        }
    }

    // MARK: - My Media (Multi-Library Category Shelf)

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

    private var homeMediaOnlyEmptyState: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: LuminaUI.Icon.empty, weight: .light))
                .foregroundStyle(.white.opacity(0.45))
            VStack(spacing: 6) {
                Text("暂无影视内容")
                    .font(.title3.weight(.semibold))
                Text("家庭视频与照片在左侧独立浏览")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button {
                    onOpenHomeMedia()
                } label: {
                    Text("前往家庭视频与照片")
                        .fontWeight(.semibold)
                        .foregroundStyle(.black)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(.white, in: Capsule())
                }
                .buttonStyle(.plain)
                .pointingHandCursor()

                Button {
                    onAddSource()
                } label: {
                    Text("添加影视媒体库")
                        .fontWeight(.medium)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
            }
            .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
