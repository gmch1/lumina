import SwiftUI

struct HomeMediaView: View {
    @EnvironmentObject private var library: LibraryManager

    var sourceId: UUID? = nil
    let onPlayVideo: (MediaItem) -> Void
    let onOpenPhoto: (MediaItem, [MediaItem]) -> Void

    enum BrowseMode: String, CaseIterable {
        case timeline = "时间轴"
        case folders = "文件夹"
    }

    @State private var browseMode: BrowseMode = .timeline
    @State private var currentFolderPath: String = ""

    private var homeItems: [MediaItem] {
        library.homeMediaItems(for: sourceId)
    }

    private var allPhotos: [MediaItem] {
        homeItems.filter { $0.mediaKind == .photo }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 12) {
                    if browseMode == .folders && !currentFolderPath.isEmpty {
                        Button {
                            let parent = (currentFolderPath as NSString).deletingLastPathComponent
                            currentFolderPath = (parent == "." || parent == "/") ? "" : parent
                        } label: {
                            Label("上一级", systemImage: "chevron.left")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .frame(height: LuminaUI.Control.topBarButton)
                                .background(.white.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()

                        Text(currentFolderPath)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Picker("", selection: $browseMode) {
                        ForEach(BrowseMode.allCases, id: \.self) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)

                    Button {
                        if let srcId = sourceId, let src = library.sources.first(where: { $0.id == srcId }) {
                            library.scrapeSource(src, forceRefresh: false)
                        } else {
                            for src in library.sources where src.contentType == .homeMedia {
                                library.scrapeSource(src, forceRefresh: false)
                            }
                        }
                    } label: {
                        Label("更新媒体信息", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 11)
                            .frame(height: LuminaUI.Control.topBarButton)
                            .background(.white.opacity(0.12), in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .help("在本机提取封面和拍摄信息")
                }
                .padding(.horizontal, 28)

                if homeItems.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: LuminaUI.Icon.empty, weight: .light))
                            .foregroundStyle(.white.opacity(0.32))
                        Text("暂无家庭视频或照片")
                            .font(.headline)
                        Text("添加「家庭视频与照片」媒体库后在此显示")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 110)
                } else if browseMode == .timeline {
                    ForEach(groupedByMonth, id: \.key) { section in
                        mediaSection(title: section.key, items: section.items)
                    }
                } else {
                    let folderItems = sourceId.map { library.items(for: $0) } ?? homeItems
                    let listing = MediaFolderListing.build(items: folderItems, currentPath: currentFolderPath,
                                                           sortedByPath: sourceId != nil)
                    if !listing.folders.isEmpty {
                        LazyVGrid(
                            columns: LuminaUI.Grid.cardColumns,
                            spacing: LuminaUI.Grid.rowSpacing
                        ) {
                            ForEach(listing.folders) { folder in
                                FolderCardView(
                                    folder: folder,
                                    onOpen: { currentFolderPath = folder.path },
                                    onPlaySingleItem: { single in
                                        if single.mediaKind == .photo {
                                            onOpenPhoto(single, allPhotos)
                                        } else {
                                            onPlayVideo(single)
                                        }
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 28)
                    }
                    if !listing.files.isEmpty {
                        mediaSection(title: currentFolderPath.isEmpty ? "根目录文件" : (currentFolderPath as NSString).lastPathComponent, items: listing.files)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
            .padding(.bottom, 48)
        }
        .luminaOverlayScrollbar()
        .onChange(of: sourceId) { _, _ in
            currentFolderPath = ""
        }
    }

    private struct SectionGroup {
        let key: String
        let items: [MediaItem]
    }

    private static let monthFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy 年 MM 月"
        return df
    }()

    private var groupedByMonth: [SectionGroup] {
        let sorted = homeItems.sorted { ($0.capturedAt ?? $0.modifiedAt) > ($1.capturedAt ?? $1.modifiedAt) }
        var buckets: [String: [MediaItem]] = [:]
        var order: [String] = []
        for item in sorted {
            let date = item.capturedAt ?? item.modifiedAt
            let label = Self.monthFormatter.string(from: date)
            if buckets[label] == nil { order.append(label) }
            buckets[label, default: []].append(item)
        }
        return order.map { SectionGroup(key: $0, items: buckets[$0] ?? []) }
    }

    private func mediaSection(title: String, items: [MediaItem]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(title)
                    .font(LuminaUI.Font.sectionTitle)
                Text("\(items.count)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 28)

            LazyVGrid(
                columns: LuminaUI.Grid.cardColumns,
                spacing: LuminaUI.Grid.rowSpacing
            ) {
                ForEach(items) { item in
                    HomeMediaTile(item: item) {
                        if item.mediaKind == .photo {
                            onOpenPhoto(item, allPhotos)
                        } else {
                            onPlayVideo(item)
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
        }
    }
}

private struct HomeMediaTile: View {
    @EnvironmentObject private var library: LibraryManager
    let item: MediaItem
    let onTap: () -> Void
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                LocalThumbnailImage(path: item.thumbnailPath)
                    .frame(height: LuminaUI.Card.thumbHeight)
                    .frame(maxWidth: .infinity)
                    .clipped()

                LinearGradient(
                    colors: [.clear, .black.opacity(0.55)],
                    startPoint: .center,
                    endPoint: .bottom
                )

                if item.mediaKind != .photo {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9))
                        Text(item.formattedDuration.isEmpty ? "视频" : item.formattedDuration)
                            .font(.caption2.monospacedDigit().weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.65), in: Capsule())
                    .padding(8)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(6)
                        .background(.black.opacity(0.45), in: Circle())
                        .padding(8)
                }
            }
            .frame(height: LuminaUI.Card.thumbHeight)
            .frame(minWidth: 0, maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous)
                    .stroke(isHovered ? Color.white.opacity(0.45) : Color.white.opacity(0.1), lineWidth: isHovered ? 1.4 : 0.7)
            )
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.85), value: isHovered)

            Text(item.title)
                .font(LuminaUI.Font.captionMedium)
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .pointingHandCursor()
        .onHover { isHovered = $0 }
        .onTapGesture { onTap() }
        .contextMenu {
            Button(item.mediaKind == .photo ? "查看原图" : "立即播放", systemImage: item.mediaKind == .photo ? "photo" : "play.fill", action: onTap)
            Divider()
            Button(item.mediaKind == .photo ? "删除照片..." : "删除视频...", systemImage: "trash", role: .destructive) {
                library.requestDeleteMedia(
                    items: [item],
                    title: item.mediaKind == .photo ? "删除照片「\(item.title)」" : "删除视频「\(item.title)」"
                )
            }
        }
    }
}
