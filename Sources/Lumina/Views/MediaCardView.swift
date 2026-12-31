import SwiftUI
import AppKit
import ImageIO

/// Bounded in-memory LRU cache for Normal Space thumbnails so LazyVGrid scrolling
/// never re-reads or re-decodes JPEGs from SSD (0ms, zero flicker).
final class ThumbnailMemoryCache: @unchecked Sendable {
    static let shared = ThumbnailMemoryCache()
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 400
        cache.totalCostLimit = 128 * 1024 * 1024 // 128 MB RAM cap for pre-decoded RGBA thumbnails
    }

    /// Eagerly decodes and scales a thumbnail JPEG off-main-thread via ImageIO so SwiftUI scrolling
    /// never triggers synchronous JPEG decompression on the main thread.
    static func decodeEagerly(fromFile path: String, maxPixelSize: Int = 560) -> NSImage? {
        let url = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return NSImage(contentsOfFile: path)
        }
        return decodeEagerly(fromSource: src, maxPixelSize: maxPixelSize) ?? NSImage(contentsOfFile: path)
    }

    static func decodeEagerly(fromData data: Data, maxPixelSize: Int = 560) -> NSImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return NSImage(data: data)
        }
        return decodeEagerly(fromSource: src, maxPixelSize: maxPixelSize) ?? NSImage(data: data)
    }

    private static func decodeEagerly(fromSource src: CGImageSource, maxPixelSize: Int) -> NSImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    func image(for path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    static func load(path: String, generation: UInt64?) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        let cancelled = AtomicFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                ThumbnailWork.enqueue(path: path) {
                    guard !cancelled.isSet else { continuation.resume(returning: nil); return }
                    if let generation {
                        let image = PrivateSpaceManager.shared.loadDecryptedThumbnail(at: path, generation: generation)
                        continuation.resume(returning: image)
                        return
                    }
                    guard !path.hasSuffix(".enc") else { continuation.resume(returning: nil); return }
                    if let hit = shared.image(for: path) {
                        continuation.resume(returning: hit)
                        return
                    }
                    let image = decodeEagerly(fromFile: path)
                    if let image, !cancelled.isSet { shared.store(image, for: path) }
                    continuation.resume(returning: image)
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    func store(_ image: NSImage, for path: String) {
        let rep = image.representations.first
        let cost = max(1, (rep?.pixelsWide ?? Int(image.size.width)) * (rep?.pixelsHigh ?? Int(image.size.height)) * 4)
        cache.setObject(image, forKey: path as NSString, cost: cost)
    }

    func remove(for path: String) {
        cache.removeObject(forKey: path as NSString)
        WebThumbnailByteCache.shared.remove(forPath: path, isPrivate: false)
    }

    func clear() {
        cache.removeAllObjects()
        WebThumbnailByteCache.shared.clear(isPrivate: false)
    }
}

/// Async disk image view with bounded RAM cache and smooth fade-in for cached smart-extracted thumbnails.
struct LocalThumbnailImage: View {
    let path: String?
    private struct Key: Equatable {
        let path: String
        let generation: UInt64?
    }
    @State private var rendered: (key: Key, image: NSImage)?

    private var key: Key? {
        guard let path, !path.isEmpty else { return nil }
        if !path.hasSuffix(".enc") { return Key(path: path, generation: nil) }
        guard let generation = PrivateSpaceManager.shared.currentSessionGeneration() else { return nil }
        return Key(path: path, generation: generation)
    }

    var body: some View {
        let request = key
        let activeImage = request.flatMap { key -> NSImage? in
            if let rendered, rendered.key == key { return rendered.image }
            return key.generation == nil ? ThumbnailMemoryCache.shared.image(for: key.path) : nil
        }
        Group {
            if let activeImage {
                // Always size to parent bounds via Color.clear + overlay so ultrawide (2.39:1) or
                // portrait images never push ZStacks or LazyVGrid columns beyond their allocated width.
                Color.clear
                    .overlay {
                        Image(nsImage: activeImage)
                            .resizable()
                            .scaledToFill()
                    }
                    .clipped()
                    .transition(.opacity.animation(.easeOut(duration: 0.2)))
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.14, green: 0.16, blue: 0.22),
                        Color(red: 0.08, green: 0.09, blue: 0.13)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay {
                    Image(systemName: "film")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.white.opacity(0.22))
                }
            }
        }
        .task(id: request) {
            guard let request else { rendered = nil; return }
            if let activeImage { rendered = (request, activeImage); return }
            rendered = nil
            guard let image = await ThumbnailMemoryCache.load(path: request.path, generation: request.generation),
                  !Task.isCancelled, key == request else { return }
            rendered = (request, image)
        }
        .onDisappear { rendered = nil }
    }
}

/// Apple TV style 16:9 widescreen card for movies/videos/episodes.
/// Single click plays immediately with zero double-tap lag; hover info button opens details.
private struct SavedVideoActions: View {
    let id: UUID
    @ObservedObject private var saved = SavedVideos.shared
    var body: some View {
        ForEach(SavedVideos.labels, id: \.0) { entry in
            let included = saved.lists[entry.0]?.contains(id.uuidString) == true
            Button((included ? "移出" : "加入") + entry.1, systemImage: entry.0 == "favorites" ? "heart" : "clock") {
                saved.set(id, list: entry.0, saved: !included)
            }
        }
    }
}

struct MediaCardView: View {
    @EnvironmentObject private var library: LibraryManager
    let item: MediaItem
    let onPlay: () -> Void
    let onInspect: () -> Void
    var onPlayFromStart: (() -> Void)? = nil
    var onToggleWatched: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var featured = false

    @State private var isHovered = false
    @State private var confirmPlayIncomplete = false
    @State private var pendingPlayFromStart = false
    @State private var showCast = false

    private var accent: Color { LuminaUI.accent(isPrivate: library.isPrivateMode) }

    private var resumeBanner: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label(item.isInProgress ? "上次播放" : "最近入库", systemImage: item.isInProgress ? "play.circle.fill" : "sparkles")
                    .foregroundStyle(accent)
                if let code = item.displayEpisodeCode { Text(code) }
                if item.isInProgress, let minutes = Int(exactly: ceil((item.duration - item.playbackPosition) / 60)), minutes > 0 {
                    Text("还剩 \(minutes) 分钟")
                }
            }
            .font(.callout.weight(.medium))
            Text(item.title)
                .font(.system(size: 28, weight: .bold))
                .lineLimit(2)
                .truncationMode(.middle)
                .help(item.title)
            HStack(spacing: 10) {
                if let source = library.source(for: item) {
                    Label(source.name, systemImage: source.kind.iconName).lineLimit(1)
                }
                if let resolution = item.resolutionBadge { Text(resolution) }
                if item.duration > 1 { Text(item.formattedDuration).monospacedDigit() }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            if item.progress > 0 {
                ProgressView(value: item.progress)
                    .tint(accent)
                    .frame(maxWidth: 260)
            }
            HStack(spacing: 12) {
                Button { onPlay() } label: {
                    Label(item.isInProgress ? "继续播放" : "立即播放", systemImage: "play.fill")
                        .foregroundStyle(LuminaUI.canvas)
                        .luminaActionLabel()
                        .background(accent, in: Capsule())
                }
                Button { onInspect() } label: {
                    Text("查看详情")
                        .luminaActionLabel()
                        .background(.white.opacity(0.13), in: Capsule())
                }
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
        }
        .padding(26)
        .frame(maxWidth: 540, alignment: .leading)
        .frame(maxWidth: .infinity, minHeight: 250, alignment: .leading)
        .background {
            ZStack {
                LuminaUI.canvas
                LocalThumbnailImage(path: item.thumbnailPath)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .mask(LinearGradient(colors: [.clear, .white], startPoint: .leading, endPoint: .trailing))
                LinearGradient(colors: [LuminaUI.canvas.opacity(0.96), LuminaUI.canvas.opacity(0.72), .clear],
                               startPoint: .leading, endPoint: .trailing)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.1)))
    }

    private var tile: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                LocalThumbnailImage(path: item.thumbnailPath)
                    .frame(height: LuminaUI.Card.thumbHeight)
                    .frame(maxWidth: .infinity)
                    .clipped()

                // Subtle bottom vignette for legibility
                LinearGradient(
                    colors: [.clear, .black.opacity(0.68)],
                    startPoint: .center,
                    endPoint: .bottom
                )

                // Top row: resolution / HDR pills + subtle hover info icon
                VStack {
                    HStack(spacing: 5) {
                        if item.isIncompleteDownload {
                            DownloadingStatusPill()
                        }
                        if let res = item.resolutionBadge {
                            TechPill(text: res, accent: res == "4K")
                        }
                        if let hdr = item.hdrType {
                            TechPill(text: hdr, accent: true)
                        }
                        Spacer()
                        if isHovered {
                            Button {
                                onInspect()
                            } label: {
                                Image(systemName: "info.circle.fill")
                                    .font(.system(size: LuminaUI.Icon.sm + 2))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .shadow(radius: 4)
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor()
                            .help("查看影片详情")
                            .transition(.opacity)
                        } else if item.isWatched {
                            Text("已看")
                                .font(LuminaUI.Font.micro)
                                .foregroundStyle(.black)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Color.green.opacity(0.86), in: RoundedRectangle(cornerRadius: LuminaUI.Radius.xs, style: .continuous))
                        }
                    }
                    .padding(10)
                    Spacer()
                }

                // Hover play indicator (hidden for downloading/temp files so they never pretend to be playable)
                if isHovered && !item.isIncompleteDownload {
                    ZStack {
                        Circle()
                            .fill(.ultraThinMaterial)
                            .frame(width: 48, height: 48)
                            .overlay(Circle().stroke(.white.opacity(0.38), lineWidth: 1))
                        Image(systemName: "play.fill")
                            .font(.system(size: LuminaUI.Icon.md, weight: .semibold))
                            .foregroundStyle(.white)
                            .offset(x: 1.5)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }

                // Bottom-right duration pill
                VStack {
                    Spacer()
                    HStack {
                        if let epCode = item.displayEpisodeCode {
                            Text(epCode)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(.black.opacity(0.62), in: Capsule())
                        }
                        Spacer()
                        if !item.formattedDuration.isEmpty {
                            Text(item.formattedDuration)
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(.black.opacity(0.65), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, item.isInProgress ? 10 : 8)
                }

                // Apple TV style bottom playback progress bar
                if item.isInProgress {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.28))
                            Capsule()
                                .fill(LuminaUI.accent(isPrivate: library.isPrivateMode))
                                .frame(width: max(8, geo.size.width * item.progress))
                        }
                    }
                    .frame(height: 3.5)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
                }
            }
            .frame(height: LuminaUI.Card.thumbHeight)
            .frame(minWidth: 0, maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous)
                    .stroke(isHovered ? Color.white.opacity(0.45) : Color.white.opacity(0.11), lineWidth: isHovered ? 1.5 : 0.8)
            )
            .shadow(color: .black.opacity(isHovered ? 0.55 : 0.28), radius: isHovered ? 18 : 8, y: isHovered ? 10 : 4)
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .animation(.spring(response: 0.26, dampingFraction: 0.84), value: isHovered)

            // Title & metadata row
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(LuminaUI.Font.cardTitle)
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)

                HStack(spacing: 5) {
                    if item.isIncompleteDownload {
                        Text("下载未完成")
                            .foregroundStyle(Color(red: 0.98, green: 0.78, blue: 0.25).opacity(0.88))
                    } else {
                        if let year = item.year {
                            Text(String(year))
                        }
                        if let secondary = item.secondaryTitle {
                            Text("· \(secondary)")
                        } else if let codec = item.videoCodec {
                            Text("· \(codec)")
                        } else if !item.qualityTags.isEmpty {
                            Text("· \(item.qualityTags.prefix(2).joined(separator: " "))")
                        }
                    }
                }
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
            }
            .padding(.horizontal, 2)
        }
        .contentShape(Rectangle())
        .pointingHandCursor()
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture {
            triggerPlay(fromStart: false)
        }
    }

    var body: some View {
        Group {
            if featured { resumeBanner } else { tile }
        }
        .sheet(isPresented: $showCast) {
            DLNACastView(item: item, position: item.isInProgress ? item.playbackPosition : 0)
        }
        .confirmationDialog(
            item.isTempDownloadFile ? "该文件正在下载中，暂无法播放" : "该视频可能尚未下载完成",
            isPresented: $confirmPlayIncomplete
        ) {
            if !item.isTempDownloadFile {
                Button("继续播放") {
                    if pendingPlayFromStart, let onPlayFromStart {
                        onPlayFromStart()
                    } else {
                        onPlay()
                    }
                }
            }
            Button(item.isTempDownloadFile ? "知道了" : "取消", role: .cancel) {}
        } message: {
            Text(item.isTempDownloadFile
                 ? "检测到下载临时文件（如 .!qB / 空文件），请等待下载完成后刷新媒体库。"
                 : "该文件可能尚未下载完成，播放容易中断。下载完成后刷新即可。")
        }
        .contextMenu {
            if !item.isTempDownloadFile {
                Button(item.isInProgress ? "继续播放" : "立即播放", systemImage: "play.fill") {
                    triggerPlay(fromStart: false)
                }
                if item.isInProgress, onPlayFromStart != nil {
                    Button("从头播放", systemImage: "arrow.counterclockwise") {
                        triggerPlay(fromStart: true)
                    }
                }
            }
            if !library.isPrivateMode && item.mediaKind != .photo && !item.isIncompleteDownload {
                Button("投屏…", systemImage: "airplayvideo") { showCast = true }
            }
            if !library.isPrivateMode && item.mediaKind != .photo {
                SavedVideoActions(id: item.id)
            }
            Button("查看详情", systemImage: "info.circle", action: onInspect)
            if item.isInProgress || onToggleWatched != nil {
                Divider()
                if item.isInProgress {
                    Button("移出继续观看", systemImage: "minus.circle") {
                        library.resetPlaybackProgress(item: item)
                    }
                }
                if let onToggleWatched {
                    Button(item.isWatched ? "标为未看" : "标为已看", systemImage: item.isWatched ? "eye.slash" : "checkmark.circle", action: onToggleWatched)
                }
            }
            Divider()
            Button("删除文件...", systemImage: "trash", role: .destructive) {
                if let onDelete {
                    onDelete()
                } else {
                    library.requestDeleteMedia(items: [item])
                }
            }
        }
    }

    private func triggerPlay(fromStart: Bool) {
        if item.isIncompleteDownload {
            pendingPlayFromStart = fromStart
            confirmPlayIncomplete = true
        } else if fromStart, let onPlayFromStart {
            onPlayFromStart()
        } else {
            onPlay()
        }
    }
}

/// Apple TV style 16:9 card for an aggregated TV Series.
struct SeriesCardView: View {
    @EnvironmentObject private var library: LibraryManager
    let series: SeriesGroup
    let onOpen: () -> Void
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                LocalThumbnailImage(path: series.representativeThumbnailPath)
                    .frame(height: LuminaUI.Card.thumbHeight)
                    .frame(maxWidth: .infinity)
                    .clipped()

                LinearGradient(
                    colors: [.clear, .black.opacity(0.7)],
                    startPoint: .center,
                    endPoint: .bottom
                )

                VStack {
                    HStack {
                        if let res = series.resolutionBadge {
                            TechPill(text: res, accent: res == "4K")
                        }
                        Spacer()
                        Text(series.episodeCountText)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(10)
                    Spacer()
                }
            }
            .frame(height: LuminaUI.Card.thumbHeight)
            .frame(minWidth: 0, maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous)
                    .stroke(isHovered ? Color.white.opacity(0.45) : Color.white.opacity(0.11), lineWidth: isHovered ? 1.5 : 0.8)
            )
            .shadow(color: .black.opacity(isHovered ? 0.55 : 0.28), radius: isHovered ? 18 : 8, y: isHovered ? 10 : 4)
            .scaleEffect(isHovered ? 1.035 : 1.0)
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: isHovered)

            VStack(alignment: .leading, spacing: 2) {
                Text(series.title)
                    .font(LuminaUI.Font.cardTitle)
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)

                let metaParts: [String] = [
                    series.episodes.first.flatMap { library.source(for: $0)?.name },
                    series.year.map(String.init),
                    series.secondaryTitle ?? "剧集"
                ].compactMap { $0 }
                Text(metaParts.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
            }
            .padding(.horizontal, 2)
        }
        .contentShape(Rectangle())
        .pointingHandCursor()
        .onHover { isHovered = $0 }
        .onTapGesture { onOpen() }
        .contextMenu {
            Button("打开剧集", systemImage: "play.rectangle.on.rectangle", action: onOpen)
            Divider()
            Button("删除整部剧集...", systemImage: "trash", role: .destructive) {
                library.requestDeleteMedia(
                    items: series.episodes,
                    title: "删除整部剧集「\(series.title)」"
                )
            }
        }
    }
}

struct DownloadingStatusPill: View {
    var text: String = "下载中"

    private let amberDot = Color(red: 0.98, green: 0.75, blue: 0.15)
    private let amberText = Color(red: 0.99, green: 0.90, blue: 0.56)

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(amberDot)
                .frame(width: 6, height: 6)
                .shadow(color: amberDot.opacity(0.85), radius: 3)
            Text(text)
                .font(LuminaUI.Font.micro.monospacedDigit())
                .foregroundStyle(amberText)
        }
        .padding(.leading, 7)
        .padding(.trailing, 9)
        .padding(.vertical, 3.5)
        .background {
            Capsule()
                .fill(Color(red: 0.06, green: 0.07, blue: 0.10).opacity(0.76))
                .background(.ultraThinMaterial, in: Capsule())
        }
        .overlay(
            Capsule()
                .stroke(amberDot.opacity(0.36), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.28), radius: 4, y: 1.5)
    }
}

struct TechPill: View {
    let text: String
    var accent: Bool = false

    var body: some View {
        Text(text)
            .font(LuminaUI.Font.badge)
            .foregroundStyle(accent ? .black : .white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(
                accent ? Color.white.opacity(0.92) : Color.black.opacity(0.58),
                in: RoundedRectangle(cornerRadius: LuminaUI.Radius.xs, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: LuminaUI.Radius.xs, style: .continuous)
                    .stroke(.white.opacity(accent ? 0 : 0.2), lineWidth: 0.6)
            )
    }
}
