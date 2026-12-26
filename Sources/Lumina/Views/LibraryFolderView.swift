import SwiftUI

/// Represents a virtual subfolder derived from indexed `MediaItem.relativePath` entries.
/// - Uses the first sorted media file's thumbnail inside this folder (recursively) as its cover image.
/// - Tracks `singleItem` when the folder contains exactly 1 file and 0 subfolders so clicking plays directly.
/// - Tracks `downloadingCount` strictly for direct child files (never bubbles up to ancestor folders).
struct MediaFolderEntry: Identifiable, Hashable {
    let path: String
    let name: String
    let itemCount: Int
    let subfolderCount: Int
    let downloadingCount: Int
    let coverThumbnailPath: String?
    let singleItem: MediaItem?
    var items: [MediaItem] = []

    var id: String { path }
    var isAllDownloading: Bool { subfolderCount == 0 && itemCount > 0 && downloadingCount >= itemCount }
    var hasPartialDownloading: Bool { downloadingCount > 0 && !isAllDownloading }
}

struct MediaFolderListing {
    let folders: [MediaFolderEntry]
    let files: [MediaItem]

    static func build(items: [MediaItem], currentPath: String) -> MediaFolderListing {
        let prefix = currentPath.isEmpty ? "" : (currentPath.hasSuffix("/") ? currentPath : "\(currentPath)/")
        let sortedItems = items.sorted {
            $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }

        var folderItemsMap: [String: [MediaItem]] = [:]
        var folderSubdirsMap: [String: Set<String>] = [:]
        var folderDirectDownloadingMap: [String: Int] = [:]
        var directFiles: [MediaItem] = []

        for item in sortedItems {
            let normPath = item.relativePath
                .replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !prefix.isEmpty {
                guard normPath.hasPrefix(prefix) else { continue }
            }
            let remainder = prefix.isEmpty ? normPath : String(normPath.dropFirst(prefix.count))
            let parts = remainder.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard !parts.isEmpty else { continue }

            if parts.count == 1 {
                directFiles.append(item)
            } else {
                let childName = parts[0]
                let childPath = prefix.isEmpty ? childName : "\(prefix)\(childName)"
                folderItemsMap[childPath, default: []].append(item)
                if parts.count == 2 && item.isIncompleteDownload {
                    // Only mark the immediate parent folder directly containing the downloading file
                    folderDirectDownloadingMap[childPath, default: 0] += 1
                } else if parts.count > 2 {
                    folderSubdirsMap[childPath, default: []].insert(parts[1])
                }
            }
        }

        let folders: [MediaFolderEntry] = folderItemsMap.keys
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { folderPath in
                let list = folderItemsMap[folderPath] ?? []
                let subCount = folderSubdirsMap[folderPath]?.count ?? 0
                let name = (folderPath as NSString).lastPathComponent
                let firstCover = list.first(where: { $0.thumbnailPath != nil && !$0.isIncompleteDownload })?.thumbnailPath
                    ?? list.first(where: { $0.thumbnailPath != nil })?.thumbnailPath
                let dlCount = folderDirectDownloadingMap[folderPath] ?? 0
                let single = (list.count == 1 && subCount == 0) ? list.first : nil
                return MediaFolderEntry(
                    path: folderPath,
                    name: name,
                    itemCount: list.count,
                    subfolderCount: subCount,
                    downloadingCount: dlCount,
                    coverThumbnailPath: firstCover,
                    singleItem: single,
                    items: list
                )
            }

        return MediaFolderListing(folders: folders, files: directFiles)
    }
}

/// 16:9 widescreen folder card whose cover is automatically rendered from its first media file.
/// - Single-file folders (no subfolders) play directly on click when `onPlaySingleItem` is provided.
/// - Folders with downloading files display an orange `下载中` status pill.
struct FolderCardView: View {
    @EnvironmentObject private var library: LibraryManager
    let folder: MediaFolderEntry
    let onOpen: () -> Void
    var onPlaySingleItem: ((MediaItem) -> Void)? = nil
    @State private var isHovered = false
    @State private var confirmPlayIncomplete = false

    private var canDirectPlaySingle: Bool {
        folder.singleItem != nil && onPlaySingleItem != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(.white.opacity(isHovered ? 0.20 : 0.11))
                    .frame(height: LuminaUI.Card.folderTabHeight + 1)
                    .padding(.horizontal, 14)
                    .padding(.bottom, -1)

                ZStack {
                    if let cover = folder.coverThumbnailPath {
                        LocalThumbnailImage(path: cover)
                    } else {
                        LinearGradient(
                            colors: [
                                Color(red: 0.16, green: 0.19, blue: 0.27),
                                Color(red: 0.09, green: 0.11, blue: 0.16)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .overlay {
                            Image(systemName: folder.isAllDownloading ? "arrow.down.circle" : "folder.fill")
                                .font(.system(size: 32, weight: .light))
                                .foregroundStyle(folder.isAllDownloading ? Color(red: 0.98, green: 0.78, blue: 0.25).opacity(0.55) : .white.opacity(0.28))
                        }
                    }

                    LinearGradient(
                        colors: [.black.opacity(0.18), .clear, .black.opacity(0.72)],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    if isHovered && canDirectPlaySingle && folder.singleItem?.mediaKind != .photo && !folder.isAllDownloading {
                        ZStack {
                            Circle()
                                .fill(.ultraThinMaterial)
                                .frame(width: 44, height: 44)
                                .overlay(Circle().stroke(.white.opacity(0.38), lineWidth: 1))
                            Image(systemName: "play.fill")
                                .font(.system(size: LuminaUI.Icon.sm + 2, weight: .semibold))
                                .foregroundStyle(.white)
                                .offset(x: 1.5)
                        }
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    }

                    VStack {
                        HStack(spacing: 5) {
                            if folder.isAllDownloading {
                                DownloadingStatusPill()
                            } else {
                                HStack(spacing: 4) {
                                    Image(systemName: "folder.fill")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text("文件夹")
                                        .font(LuminaUI.Font.micro)
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.58), in: Capsule())
                                .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.6))

                                if folder.hasPartialDownloading {
                                    DownloadingStatusPill(text: folder.subfolderCount == 0 ? "下载中 \(folder.downloadingCount)/\(folder.itemCount)" : "下载中 \(folder.downloadingCount)")
                                }
                            }

                            Spacer()

                            if let single = folder.singleItem, !single.formattedDuration.isEmpty {
                                Text(single.formattedDuration)
                                    .font(LuminaUI.Font.micro.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(.black.opacity(0.62), in: Capsule())
                            } else {
                                Text("\(folder.itemCount) 项")
                                    .font(LuminaUI.Font.micro.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(.black.opacity(0.62), in: Capsule())
                            }
                        }
                        .padding(9)

                        Spacer()
                    }
                }
                .frame(height: LuminaUI.Card.folderThumbHeight)
                .frame(minWidth: 0, maxWidth: .infinity)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous)
                        .stroke(isHovered ? Color.white.opacity(0.55) : Color.white.opacity(0.14), lineWidth: isHovered ? 1.5 : 0.8)
                )
                .shadow(color: .black.opacity(isHovered ? 0.55 : 0.28), radius: isHovered ? 16 : 8, y: isHovered ? 8 : 4)
            }
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.82), value: isHovered)

            VStack(alignment: .leading, spacing: 2) {
                Text(folder.singleItem?.title ?? folder.name)
                    .font(LuminaUI.Font.cardTitle)
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                if folder.isAllDownloading {
                    Text(folder.itemCount == 1 ? "下载未完成" : "全部文件下载中（共 \(folder.itemCount) 项）")
                        .font(LuminaUI.Font.caption)
                        .foregroundStyle(Color(red: 0.98, green: 0.78, blue: 0.25).opacity(0.88))
                        .lineLimit(1)
                } else if folder.hasPartialDownloading {
                    Text("共 \(folder.itemCount) 个文件 · \(folder.downloadingCount) 个下载中")
                        .font(LuminaUI.Font.caption)
                        .foregroundStyle(Color(red: 0.98, green: 0.78, blue: 0.25).opacity(0.85))
                        .lineLimit(1)
                } else if let single = folder.singleItem {
                    let meta = [single.year.map(String.init), single.resolutionBadge, single.videoCodec].compactMap { $0 }.joined(separator: " · ")
                    Text(meta.isEmpty ? single.formattedFileSize : meta)
                        .font(LuminaUI.Font.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(folder.subfolderCount > 0 ? "\(folder.subfolderCount) 个子文件夹 · \(folder.itemCount) 个文件" : "共 \(folder.itemCount) 个文件")
                        .font(LuminaUI.Font.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 2)
        }
        .contentShape(Rectangle())
        .pointingHandCursor()
        .onHover { isHovered = $0 }
        .onTapGesture {
            if let single = folder.singleItem, let onPlaySingleItem {
                if single.isIncompleteDownload {
                    confirmPlayIncomplete = true
                } else {
                    onPlaySingleItem(single)
                }
            } else {
                onOpen()
            }
        }
        .confirmationDialog(
            (folder.singleItem?.isTempDownloadFile ?? false) ? "该文件正在下载中，暂无法播放" : "该视频可能尚未下载完成",
            isPresented: $confirmPlayIncomplete
        ) {
            if !(folder.singleItem?.isTempDownloadFile ?? false) {
                Button("继续播放") {
                    if let single = folder.singleItem {
                        onPlaySingleItem?(single)
                    }
                }
            }
            Button((folder.singleItem?.isTempDownloadFile ?? false) ? "知道了" : "取消", role: .cancel) {}
        } message: {
            Text((folder.singleItem?.isTempDownloadFile ?? false)
                 ? "检测到下载临时文件（如 .!qB / 空文件），请等待下载完成后刷新媒体库。"
                 : "该文件可能尚未下载完成，播放容易中断。下载完成后刷新即可。")
        }
        .contextMenu {
            if let single = folder.singleItem {
                if !single.isTempDownloadFile, let onPlaySingleItem {
                    Button("播放", systemImage: "play.fill") { onPlaySingleItem(single) }
                }
                Button("打开文件夹", systemImage: "folder", action: onOpen)
                Divider()
                Button("删除文件...", systemImage: "trash", role: .destructive) {
                    library.requestDeleteMedia(items: [single])
                }
            } else {
                Button("打开文件夹", systemImage: "folder", action: onOpen)
                if !folder.items.isEmpty {
                    Divider()
                    Button("删除文件夹内媒体 (\(folder.items.count))...", systemImage: "trash", role: .destructive) {
                        library.requestDeleteMedia(
                            items: folder.items,
                            title: "删除「\(folder.name)」中的全部媒体"
                        )
                    }
                }
            }
        }
    }
}

/// Jellyfin-style "My Media" widescreen category card for each configured media library on the Home page.
struct LibraryCategoryCardView: View {
    let source: MediaSource
    let itemCount: Int
    let coverPath: String?
    let onOpen: () -> Void
    @State private var isHovered = false

    private var accentColor: Color {
        switch source.contentType {
        case .movies: return .cyan
        case .shows: return .indigo
        case .homeMedia: return .green
        case .mixed: return .blue
        }
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let coverPath {
                LocalThumbnailImage(path: coverPath)
            } else {
                LinearGradient(
                    colors: [accentColor.opacity(0.32), Color(red: 0.09, green: 0.11, blue: 0.16)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }

            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.22), location: 0.0),
                    .init(color: .black.opacity(0.45), location: 0.5),
                    .init(color: .black.opacity(0.88), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(source.contentType.label)
                        .font(LuminaUI.Font.micro)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(accentColor.opacity(0.75), in: Capsule())

                    Spacer()

                    Text(source.kind.shortBadge)
                        .font(LuminaUI.Font.micro)
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(.black.opacity(0.55), in: Capsule())
                }

                Spacer()

                Text(source.name)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text("\(itemCount) 项内容")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.72))
                    .padding(.top, 2)
            }
            .padding(14)
        }
        .frame(width: 248, height: 138)
        .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous)
                .stroke(isHovered ? Color.white.opacity(0.55) : Color.white.opacity(0.14), lineWidth: isHovered ? 1.5 : 0.8)
        )
        .shadow(color: .black.opacity(isHovered ? 0.55 : 0.28), radius: isHovered ? 16 : 8, y: isHovered ? 8 : 4)
        .scaleEffect(isHovered ? 1.03 : 1.0)
        .animation(.spring(response: 0.25, dampingFraction: 0.82), value: isHovered)
        .contentShape(Rectangle())
        .pointingHandCursor()
        .onHover { isHovered = $0 }
        .onTapGesture { onOpen() }
    }
}

/// Dedicated per-library browser supporting Flat view, Hierarchical Folder view (first file as folder cover),
/// and direct one-click scraping.
struct LibrarySourceView: View {
    @EnvironmentObject private var library: LibraryManager
    let source: MediaSource
    let onPlay: (MediaItem, Bool) -> Void
    let onInspect: (MediaItem) -> Void
    let onOpenPhoto: (MediaItem, [MediaItem]) -> Void

    enum ViewMode: String, CaseIterable {
        case flat = "平铺"
        case folders = "文件夹"
    }

    @AppStorage("lumina.library.viewMode") private var viewModeRaw: String = ViewMode.flat.rawValue
    @State private var currentFolderPath: String = ""

    private var viewMode: Binding<ViewMode> {
        Binding(
            get: { ViewMode(rawValue: viewModeRaw) ?? .flat },
            set: { viewModeRaw = $0.rawValue }
        )
    }

    private var sourceItems: [MediaItem] {
        library.items(for: source.id)
    }

    private var allPhotos: [MediaItem] {
        sourceItems.filter { $0.mediaKind == .photo }
    }

    private var breadcrumbs: [(title: String, path: String)] {
        var list: [(String, String)] = [(source.name, "")]
        let segs = currentFolderPath.split(separator: "/").map(String.init)
        var acc = ""
        for seg in segs {
            acc = acc.isEmpty ? seg : "\(acc)/\(seg)"
            list.append((seg, acc))
        }
        return list
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Header toolbar: metadata + View switcher + One-Click Scrape
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(source.contentType.label)
                                .font(LuminaUI.Font.micro)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2.5)
                                .background(.white.opacity(0.14), in: Capsule())
                            Text("\(sourceItems.count) 项")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !source.displaySubtitle.isEmpty {
                            Text(source.displaySubtitle)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer()

                    Picker("", selection: viewMode) {
                        ForEach(ViewMode.allCases, id: \.self) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 156)

                    Button {
                        library.scrapeSource(source, forceRefresh: false)
                    } label: {
                        Label("一键刮削", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(.white.opacity(0.12), in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .help("一键刮削（右键强制重刮）")
                    .contextMenu {
                        Button("增量刮削", systemImage: "sparkles") {
                            library.scrapeSource(source, forceRefresh: false)
                        }
                        Button("强制全部重刮", systemImage: "arrow.triangle.2.circlepath") {
                            library.scrapeSource(source, forceRefresh: true)
                        }
                    }
                }
                .padding(.horizontal, 28)

                if sourceItems.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "folder")
                            .font(.system(size: LuminaUI.Icon.empty, weight: .light))
                            .foregroundStyle(.white.opacity(0.3))
                        Text("该媒体库为空")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 110)
                } else if viewMode.wrappedValue == .folders {
                    // Breadcrumbs
                    if !currentFolderPath.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(Array(breadcrumbs.enumerated()), id: \.offset) { idx, crumb in
                                if idx > 0 {
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Button {
                                    currentFolderPath = crumb.path
                                } label: {
                                    Text(crumb.title)
                                        .font(.caption.weight(idx == breadcrumbs.count - 1 ? .semibold : .regular))
                                        .foregroundStyle(idx == breadcrumbs.count - 1 ? .white : .secondary)
                                }
                                .buttonStyle(.plain)
                                .pointingHandCursor()
                            }
                        }
                        .padding(.horizontal, 28)
                    }

                    let listing = MediaFolderListing.build(items: sourceItems, currentPath: currentFolderPath)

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
                                            onPlay(single, false)
                                        }
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 28)
                    }

                    if !listing.files.isEmpty {
                        if !listing.folders.isEmpty {
                            Text("文件 (\(listing.files.count))")
                                .font(LuminaUI.Font.sectionTitle)
                                .padding(.horizontal, 28)
                                .padding(.top, 6)
                        }
                        itemsGrid(listing.files)
                    }
                } else {
                    itemsGrid(sourceItems)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)
            .padding(.bottom, 48)
        }
        .luminaOverlayScrollbar()
        .onChange(of: source.id) { _, _ in
            currentFolderPath = ""
        }
    }

    private func itemsGrid(_ list: [MediaItem]) -> some View {
        LazyVGrid(
            columns: LuminaUI.Grid.cardColumns,
            spacing: LuminaUI.Grid.rowSpacing
        ) {
            ForEach(list) { item in
                if item.mediaKind == .photo {
                    VStack(alignment: .leading, spacing: 6) {
                        LocalThumbnailImage(path: item.thumbnailPath)
                            .frame(height: LuminaUI.Card.thumbHeight)
                            .frame(minWidth: 0, maxWidth: .infinity)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.8))
                        Text(item.title)
                            .font(LuminaUI.Font.cardTitle)
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                    .pointingHandCursor()
                    .onTapGesture { onOpenPhoto(item, allPhotos) }
                    .contextMenu {
                        Button("查看原图", systemImage: "photo") { onOpenPhoto(item, allPhotos) }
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
                }
            }
        }
        .padding(.horizontal, 28)
    }
}

/// Reusable collection view for "电影" / "全部视频" supporting Flat (平铺) & Folder (文件夹) modes.
struct MediaCollectionBrowseView: View {
    @EnvironmentObject private var library: LibraryManager
    let items: [MediaItem]
    let emptyMessage: String
    let onPlay: (MediaItem, Bool) -> Void
    let onInspect: (MediaItem) -> Void

    @AppStorage("lumina.collection.viewMode") private var viewModeRaw: String = LibrarySourceView.ViewMode.flat.rawValue
    @State private var currentFolderPath: String = ""

    private var viewMode: Binding<LibrarySourceView.ViewMode> {
        Binding(
            get: { LibrarySourceView.ViewMode(rawValue: viewModeRaw) ?? .flat },
            set: { viewModeRaw = $0.rawValue }
        )
    }

    private var breadcrumbs: [(title: String, path: String)] {
        var list: [(String, String)] = [("全部文件夹", "")]
        let segs = currentFolderPath.split(separator: "/").map(String.init)
        var acc = ""
        for seg in segs {
            acc = acc.isEmpty ? seg : "\(acc)/\(seg)"
            list.append((seg, acc))
        }
        return list
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    if viewMode.wrappedValue == .folders && !currentFolderPath.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(Array(breadcrumbs.enumerated()), id: \.offset) { idx, crumb in
                                if idx > 0 {
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Button {
                                    currentFolderPath = crumb.path
                                } label: {
                                    Text(crumb.title)
                                        .font(.caption.weight(idx == breadcrumbs.count - 1 ? .semibold : .regular))
                                        .foregroundStyle(idx == breadcrumbs.count - 1 ? .white : .secondary)
                                }
                                .buttonStyle(.plain)
                                .pointingHandCursor()
                            }
                        }
                    } else {
                        Text("共 \(items.count) 项")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Picker("", selection: viewMode) {
                        ForEach(LibrarySourceView.ViewMode.allCases, id: \.self) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 156)
                }
                .padding(.horizontal, 28)

                if items.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "film.stack")
                            .font(.system(size: LuminaUI.Icon.empty, weight: .light))
                            .foregroundStyle(.white.opacity(0.3))
                        Text(emptyMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 110)
                } else if viewMode.wrappedValue == .folders {
                    let listing = MediaFolderListing.build(items: items, currentPath: currentFolderPath)
                    if !listing.folders.isEmpty {
                        LazyVGrid(
                            columns: LuminaUI.Grid.cardColumns,
                            spacing: LuminaUI.Grid.rowSpacing
                        ) {
                            ForEach(listing.folders) { folder in
                                FolderCardView(
                                    folder: folder,
                                    onOpen: { currentFolderPath = folder.path },
                                    onPlaySingleItem: { single in onPlay(single, false) }
                                )
                            }
                        }
                        .padding(.horizontal, 28)
                    }
                    if !listing.files.isEmpty {
                        if !listing.folders.isEmpty {
                            Text("文件 (\(listing.files.count))")
                                .font(LuminaUI.Font.sectionTitle)
                                .padding(.horizontal, 28)
                                .padding(.top, 6)
                        }
                        flatGrid(listing.files)
                    }
                } else {
                    flatGrid(items)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)
            .padding(.bottom, 48)
        }
        .luminaOverlayScrollbar()
    }

    private func flatGrid(_ list: [MediaItem]) -> some View {
        LazyVGrid(
            columns: LuminaUI.Grid.cardColumns,
            spacing: LuminaUI.Grid.rowSpacing
        ) {
            ForEach(list) { item in
                MediaCardView(
                    item: item,
                    onPlay: { onPlay(item, false) },
                    onInspect: { onInspect(item) },
                    onPlayFromStart: { onPlay(item, true) },
                    onToggleWatched: { library.toggleWatched(item: item) }
                )
            }
        }
        .padding(.horizontal, 28)
    }
}

/// Top-level "文件夹" browser across all libraries: shows each library as a root folder,
/// drilling cleanly into its real directory tree with first-file folder covers.
struct AllFoldersBrowseView: View {
    @EnvironmentObject private var library: LibraryManager
    let onPlay: (MediaItem, Bool) -> Void
    let onInspect: (MediaItem) -> Void
    let onOpenPhoto: (MediaItem, [MediaItem]) -> Void

    @State private var selectedSourceId: UUID? = nil
    @State private var currentFolderPath: String = ""

    private var activeSource: MediaSource? {
        if let id = selectedSourceId {
            return library.sources.first(where: { $0.id == id })
        }
        return nil
    }

    private var breadcrumbs: [(title: String, sourceId: UUID?, path: String)] {
        var list: [(String, UUID?, String)] = [("全部媒体库", nil, "")]
        if let src = activeSource {
            list.append((src.name, src.id, ""))
            let segs = currentFolderPath.split(separator: "/").map(String.init)
            var acc = ""
            for seg in segs {
                acc = acc.isEmpty ? seg : "\(acc)/\(seg)"
                list.append((seg, src.id, acc))
            }
        }
        return list
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if activeSource != nil {
                    HStack(spacing: 6) {
                        ForEach(Array(breadcrumbs.enumerated()), id: \.offset) { idx, crumb in
                            if idx > 0 {
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Button {
                                selectedSourceId = crumb.sourceId
                                currentFolderPath = crumb.path
                            } label: {
                                Text(crumb.title)
                                    .font(.caption.weight(idx == breadcrumbs.count - 1 ? .semibold : .regular))
                                    .foregroundStyle(idx == breadcrumbs.count - 1 ? .white : .secondary)
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor()
                        }
                    }
                    .padding(.horizontal, 28)
                }

                if library.sources.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "folder")
                            .font(.system(size: LuminaUI.Icon.empty, weight: .light))
                            .foregroundStyle(.white.opacity(0.3))
                        Text("还没有添加媒体库")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 110)
                } else if let src = activeSource {
                    let srcItems = library.items(for: src.id)
                    let photos = srcItems.filter { $0.mediaKind == .photo }
                    let listing = MediaFolderListing.build(items: srcItems, currentPath: currentFolderPath)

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
                                            onOpenPhoto(single, photos)
                                        } else {
                                            onPlay(single, false)
                                        }
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 28)
                    }

                    if !listing.files.isEmpty {
                        if !listing.folders.isEmpty {
                            Text("文件 (\(listing.files.count))")
                                .font(LuminaUI.Font.sectionTitle)
                                .padding(.horizontal, 28)
                                .padding(.top, 6)
                        }
                        LazyVGrid(
                            columns: LuminaUI.Grid.cardColumns,
                            spacing: LuminaUI.Grid.rowSpacing
                        ) {
                            ForEach(listing.files) { item in
                                if item.mediaKind == .photo {
                                    VStack(alignment: .leading, spacing: 6) {
                                        LocalThumbnailImage(path: item.thumbnailPath)
                                            .frame(height: LuminaUI.Card.thumbHeight)
                                            .frame(minWidth: 0, maxWidth: .infinity)
                                            .clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous))
                                        Text(item.title)
                                            .font(LuminaUI.Font.cardTitle)
                                            .foregroundStyle(.white.opacity(0.95))
                                            .lineLimit(1)
                                    }
                                    .contentShape(Rectangle())
                                    .pointingHandCursor()
                                    .onTapGesture { onOpenPhoto(item, photos) }
                                    .contextMenu {
                                        Button("查看原图", systemImage: "photo") { onOpenPhoto(item, photos) }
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
                                }
                            }
                        }
                        .padding(.horizontal, 28)
                    }
                } else {
                    LazyVGrid(
                        columns: LuminaUI.Grid.cardColumns,
                        spacing: LuminaUI.Grid.rowSpacing
                    ) {
                        ForEach(library.sources) { src in
                            let srcItems = library.items(for: src.id)
                            let rootListing = MediaFolderListing.build(items: srcItems, currentPath: "")
                            let dlCount = rootListing.files.filter(\.isIncompleteDownload).count
                            let entry = MediaFolderEntry(
                                path: src.id.uuidString,
                                name: src.name,
                                itemCount: srcItems.count,
                                subfolderCount: rootListing.folders.count,
                                downloadingCount: dlCount,
                                coverThumbnailPath: library.representativeThumbnailPath(for: src.id),
                                singleItem: nil
                            )
                            FolderCardView(folder: entry) {
                                selectedSourceId = src.id
                                currentFolderPath = ""
                            }
                        }
                    }
                    .padding(.horizontal, 28)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)
            .padding(.bottom, 48)
        }
        .luminaOverlayScrollbar()
    }
}
