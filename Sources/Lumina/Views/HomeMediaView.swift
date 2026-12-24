import SwiftUI

struct HomeMediaView: View {
    @EnvironmentObject private var library: LibraryManager

    var sourceId: UUID? = nil
    let onPlayVideo: (MediaItem) -> Void
    let onOpenPhoto: (MediaItem, [MediaItem]) -> Void

    enum BrowseMode: String, CaseIterable {
        case timeline = "时间轴"
        case albums = "相册文件夹"
    }

    @State private var browseMode: BrowseMode = .timeline

    private var homeItems: [MediaItem] {
        library.homeMediaItems(for: sourceId)
    }

    private var allPhotos: [MediaItem] {
        homeItems.filter { $0.mediaKind == .photo }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("本地隐私空间 · 不联网刮削")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: $browseMode) {
                        ForEach(BrowseMode.allCases, id: \.self) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
                .padding(.horizontal, 28)

                if homeItems.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 46, weight: .light))
                            .foregroundStyle(.white.opacity(0.32))
                        Text("还没有家庭视频或照片")
                            .font(.headline)
                        Text("点击右上角「添加媒体库」，将分类选为「家庭视频与照片」即可按时间轴和相册浏览，全程绝不联网刮削")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 110)
                } else if browseMode == .timeline {
                    ForEach(groupedByMonth, id: \.key) { section in
                        mediaSection(title: section.key, items: section.items)
                    }
                } else {
                    ForEach(groupedByAlbum, id: \.key) { section in
                        mediaSection(title: section.key, items: section.items)
                    }
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 48)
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

    private var groupedByAlbum: [SectionGroup] {
        var buckets: [String: [MediaItem]] = [:]
        for item in homeItems {
            let folder = (item.relativePath as NSString).deletingLastPathComponent
            let label = folder.isEmpty ? "根目录" : folder
            buckets[label, default: []].append(item)
        }
        return buckets.keys.sorted().map { key in
            let sorted = (buckets[key] ?? []).sorted { ($0.capturedAt ?? $0.modifiedAt) > ($1.capturedAt ?? $1.modifiedAt) }
            return SectionGroup(key: key, items: sorted)
        }
    }

    private func mediaSection(title: String, items: [MediaItem]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 18, weight: .bold))
                Text("\(items.count)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 28)

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 190, maximum: 240), spacing: 14)],
                spacing: 16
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
    let item: MediaItem
    let onTap: () -> Void
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                LocalThumbnailImage(path: item.thumbnailPath)
                    .frame(height: 145)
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
            .frame(height: 145)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(isHovered ? Color.white.opacity(0.45) : Color.white.opacity(0.1), lineWidth: isHovered ? 1.4 : 0.7)
            )
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.85), value: isHovered)

            Text(item.title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { onTap() }
    }
}
