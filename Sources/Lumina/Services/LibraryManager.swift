import Foundation
import AppKit

@MainActor
final class LibraryManager: ObservableObject {
    @Published var sources: [MediaSource] = []
    @Published var items: [MediaItem] = []
    @Published var isScanning = false
    @Published var statusBanner: String?
    @Published var errorBanner: String?

    private var probeTask: Task<Void, Never>?
    private var activeSecurityScopedURLs: [UUID: URL] = [:]

    init() {
        SMBStreamingServer.shared.startIfNeeded()
        // Instant local startup: zero NAS connections. Only runs offline re-parse if scraperVersion bumped.
        _ = DatabaseManager.shared.upgradeOutdatedScraperMetadata()
        reloadFromDatabase()
        restoreLocalBookmarks()
        // Silently prune orphan thumbnails in the background without blocking startup
        Task.detached(priority: .background) {
            StorageManager.pruneOrphansAndOptimize(clearSubtitles: false)
        }
        // Only probes items that are still pending or missing a cached thumbnail
        startBackgroundProbing()
    }

    func reloadFromDatabase() {
        sources = DatabaseManager.shared.fetchSources()
        items = DatabaseManager.shared.fetchAllItems()
    }

    // MARK: - Computed Shelves (Apple TV Layout)

    private var homeMediaSourceIds: Set<UUID> {
        Set(sources.filter { $0.contentType == .homeMedia }.map(\.id))
    }

    /// Cinema items (Movies, TV Shows, Mixed) — strictly excludes Home Videos & Photos.
    var cinemaItems: [MediaItem] {
        let homeIds = homeMediaSourceIds
        return items.filter { !homeIds.contains($0.sourceId) && $0.mediaKind != .photo }
    }

    /// Private Home Videos & Photos — strictly isolated from cinema scraping & online lookups.
    var homeMediaItems: [MediaItem] {
        let homeIds = homeMediaSourceIds
        return items
            .filter { homeIds.contains($0.sourceId) || $0.mediaKind == .photo }
            .sorted { ($0.capturedAt ?? $0.modifiedAt) > ($1.capturedAt ?? $1.modifiedAt) }
    }

    var continueWatchingItems: [MediaItem] {
        cinemaItems
            .filter { $0.isInProgress }
            .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
    }

    var recentlyAddedItems: [MediaItem] {
        cinemaItems.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    var movieItems: [MediaItem] {
        cinemaItems
            .filter { $0.mediaKind != .episode }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var seriesGroups: [SeriesGroup] {
        let episodes = cinemaItems.filter { $0.mediaKind == .episode }
        let grouped = Dictionary(grouping: episodes) { item in
            item.seriesKey ?? item.seriesName?.lowercased() ?? item.title.lowercased()
        }
        return grouped.compactMap { key, eps -> SeriesGroup? in
            guard let first = eps.first else { return nil }
            let sortedEps = eps.sorted {
                ($0.seasonNumber ?? 1, $0.episodeNumber ?? 0, $0.fileName) <
                ($1.seasonNumber ?? 1, $1.episodeNumber ?? 0, $1.fileName)
            }
            let title = eps.compactMap(\.seriesName).first ?? first.title
            let secondary = eps.compactMap(\.secondaryTitle).first
            let year = eps.compactMap(\.year).first
            return SeriesGroup(
                id: key,
                title: title,
                secondaryTitle: secondary,
                year: year,
                episodes: sortedEps
            )
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var heroItem: MediaItem? {
        if let cw = continueWatchingItems.first { return cw }
        if let withThumb = recentlyAddedItems.first(where: { $0.thumbnailPath != nil }) {
            return withThumb
        }
        return recentlyAddedItems.first
    }

    func items(for sourceId: UUID) -> [MediaItem] {
        items
            .filter { $0.sourceId == sourceId }
            .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    func source(for item: MediaItem) -> MediaSource? {
        sources.first(where: { $0.id == item.sourceId })
    }

    // MARK: - Source Management

    func addLocalSource(url: URL, contentType: LibraryContentType = .mixed) {
        let didAccess = url.startAccessingSecurityScopedResource()
        let bookmark = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let source = MediaSource(
            name: url.lastPathComponent,
            kind: .local,
            contentType: contentType,
            localPath: url.path,
            bookmarkData: bookmark
        )
        if didAccess {
            activeSecurityScopedURLs[source.id] = url
        }
        DatabaseManager.shared.saveSource(source)
        reloadFromDatabase()
        Task {
            await scanSource(source)
        }
    }

    func addSMBSource(
        name: String,
        contentType: LibraryContentType = .mixed,
        host: String,
        port: Int = 445,
        share: String,
        subpath: String = "",
        username: String,
        password: String
    ) async throws {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanShare = share.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        let cleanSubpath = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)

        let config = SMBConfig(
            host: cleanHost,
            port: port,
            share: cleanShare,
            subpath: cleanSubpath,
            username: cleanUser.isEmpty ? nil : cleanUser,
            password: password.isEmpty ? nil : password
        )

        // Verify connectivity in background before saving
        _ = try await Task.detached(priority: .userInitiated) {
            try SMBClient.testConnection(config)
        }.value

        let sourceId = UUID()
        let keychainAccount = "smb-\(sourceId.uuidString)"
        if !password.isEmpty {
            try KeychainService.savePassword(password, account: keychainAccount)
        }

        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "\(cleanHost)/\(cleanShare)"
            : name.trimmingCharacters(in: .whitespacesAndNewlines)

        let source = MediaSource(
            id: sourceId,
            name: displayName,
            kind: .smb,
            contentType: contentType,
            smbHost: cleanHost,
            smbPort: port,
            smbShare: cleanShare,
            smbSubpath: cleanSubpath,
            smbUsername: cleanUser.isEmpty ? nil : cleanUser,
            keychainAccount: password.isEmpty ? nil : keychainAccount
        )

        DatabaseManager.shared.saveSource(source)
        reloadFromDatabase()
        await scanSource(source)
    }

    func updateSMBSource(
        existing: MediaSource,
        name: String,
        contentType: LibraryContentType? = nil,
        host: String,
        port: Int = 445,
        share: String,
        subpath: String = "",
        username: String,
        password: String
    ) async throws {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanShare = share.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        let cleanSubpath = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)

        let existingPassword = existing.keychainAccount.flatMap { KeychainService.loadPassword(account: $0) } ?? ""
        let effectivePassword = password.isEmpty ? existingPassword : password

        let config = SMBConfig(
            host: cleanHost,
            port: port,
            share: cleanShare,
            subpath: cleanSubpath,
            username: cleanUser.isEmpty ? nil : cleanUser,
            password: effectivePassword.isEmpty ? nil : effectivePassword
        )

        _ = try await Task.detached(priority: .userInitiated) {
            try SMBClient.testConnection(config)
        }.value

        let account = existing.keychainAccount ?? "smb-\(existing.id.uuidString)"
        if !effectivePassword.isEmpty {
            try KeychainService.savePassword(effectivePassword, account: account)
        }

        var updated = existing
        if let contentType { updated.contentType = contentType }
        updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "\(cleanHost)/\(cleanShare)"
            : name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.smbHost = cleanHost
        updated.smbPort = port
        updated.smbShare = cleanShare
        updated.smbSubpath = cleanSubpath
        updated.smbUsername = cleanUser.isEmpty ? nil : cleanUser
        updated.keychainAccount = effectivePassword.isEmpty ? nil : account

        DatabaseManager.shared.saveSource(updated)
        reloadFromDatabase()
        await scanSource(updated)
    }

    func removeSource(_ source: MediaSource) {
        if let account = source.keychainAccount {
            KeychainService.deletePassword(account: account)
        }
        if let url = activeSecurityScopedURLs.removeValue(forKey: source.id) {
            url.stopAccessingSecurityScopedResource()
        }
        DatabaseManager.shared.deleteSource(id: source.id)
        reloadFromDatabase()
    }

    func forceRescrapeSource(_ source: MediaSource) {
        DatabaseManager.shared.resetProbeCache(sourceId: source.id)
        reloadFromDatabase()
        Task {
            await scanSource(source)
        }
    }

    func rescanAll() {
        Task {
            for src in sources {
                await scanSource(src)
            }
        }
    }

    func scanSource(_ source: MediaSource) async {
        isScanning = true
        errorBanner = nil
        statusBanner = "正在扫描「\(source.name)」..."

        do {
            let scannedItems: [MediaItem]
            switch source.kind {
            case .local:
                scannedItems = try await scanLocalSource(source)
            case .smb:
                scannedItems = try await scanSMBSource(source)
            }

            var updatedSource = source
            updatedSource.lastScannedAt = Date()
            DatabaseManager.shared.saveSource(updatedSource)
            DatabaseManager.shared.upsertScannedItems(sourceId: source.id, items: scannedItems)

            reloadFromDatabase()
            statusBanner = "「\(source.name)」已索引 \(scannedItems.count) 个视频"
            isScanning = false
            startBackgroundProbing()
        } catch {
            isScanning = false
            statusBanner = nil
            errorBanner = "扫描「\(source.name)」失败：\(error.localizedDescription)"
        }
    }

    private func scanLocalSource(_ source: MediaSource) async throws -> [MediaItem] {
        guard let rootPath = source.localPath else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                return []
            }

            var results: [MediaItem] = []
            let basePrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"

            let includePhotos = (source.contentType == .homeMedia)
            while let fileURL = enumerator.nextObject() as? URL {
                guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      values.isRegularFile == true else { continue }
                let name = fileURL.lastPathComponent
                let isSupported = FilenameParser.isVideoFile(name) || (includePhotos && FilenameParser.isPhotoFile(name))
                guard isSupported else { continue }

                let relPath = fileURL.path.hasPrefix(basePrefix)
                    ? String(fileURL.path.dropFirst(basePrefix.count))
                    : name
                let parsed = FilenameParser.parse(relativePath: relPath, contentType: source.contentType)

                results.append(
                    MediaItem(
                        id: UUID(),
                        sourceId: source.id,
                        relativePath: relPath,
                        fileName: name,
                        fileSize: Int64(values.fileSize ?? 0),
                        modifiedAt: values.contentModificationDate ?? Date(),
                        title: parsed.title,
                        secondaryTitle: parsed.secondaryTitle,
                        year: parsed.year,
                        mediaKind: parsed.mediaKind,
                        seriesName: parsed.seriesName,
                        seriesKey: parsed.seriesKey,
                        seasonNumber: parsed.seasonNumber,
                        episodeNumber: parsed.episodeNumber,
                        qualityTags: parsed.qualityTags,
                        duration: 0,
                        width: 0,
                        height: 0,
                        videoCodec: nil,
                        audioCodec: nil,
                        frameRate: nil,
                        hdrType: nil,
                        thumbnailPath: nil,
                        probeStatus: .pending,
                        playbackPosition: 0,
                        isWatched: false,
                        lastPlayedAt: nil,
                        addedAt: Date()
                    )
                )
            }
            return results
        }.value
    }

    private func scanSMBSource(_ source: MediaSource) async throws -> [MediaItem] {
        guard let config = smbConfig(for: source) else { return [] }
        return try await Task.detached(priority: .userInitiated) {
            let entries = try SMBClient.listFilesRecursive(config)
            let includePhotos = (source.contentType == .homeMedia)
            var results: [MediaItem] = []
            for entry in entries where !entry.isDirectory {
                let isSupported = FilenameParser.isVideoFile(entry.name) || (includePhotos && FilenameParser.isPhotoFile(entry.name))
                guard isSupported else { continue }
                let parsed = FilenameParser.parse(relativePath: entry.relativePath, contentType: source.contentType)
                results.append(
                    MediaItem(
                        id: UUID(),
                        sourceId: source.id,
                        relativePath: entry.relativePath,
                        fileName: entry.name,
                        fileSize: entry.size,
                        modifiedAt: entry.modifiedAt,
                        title: parsed.title,
                        secondaryTitle: parsed.secondaryTitle,
                        year: parsed.year,
                        mediaKind: parsed.mediaKind,
                        seriesName: parsed.seriesName,
                        seriesKey: parsed.seriesKey,
                        seasonNumber: parsed.seasonNumber,
                        episodeNumber: parsed.episodeNumber,
                        qualityTags: parsed.qualityTags,
                        duration: 0,
                        width: 0,
                        height: 0,
                        videoCodec: nil,
                        audioCodec: nil,
                        frameRate: nil,
                        hdrType: nil,
                        thumbnailPath: nil,
                        probeStatus: .pending,
                        playbackPosition: 0,
                        isWatched: false,
                        lastPlayedAt: nil,
                        addedAt: Date()
                    )
                )
            }
            return results
        }.value
    }

    // MARK: - Stage 2: Background Throttled Metadata Probe & Smart Thumbnailing

    func startBackgroundProbing() {
        probeTask?.cancel()
        let pending = items.filter { item in
            let thumbExists = item.thumbnailPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
            return item.probeStatus == .pending
                || item.thumbnailVersion < AppVersions.thumbnailVersion
                || (item.probeStatus == .done && !thumbExists)
        }
        guard !pending.isEmpty else { return }

        // Pre-resolve inputs & optional SMB config for MP4 box-level timeline check
        let workItems: [(MediaItem, String, (SMBConfig, String)?)] = pending.compactMap { item in
            guard let input = mediaInputString(for: item) else { return nil }
            let smbInfo: (SMBConfig, String)?
            if let src = source(for: item), src.kind == .smb, let cfg = smbConfig(for: src) {
                smbInfo = (cfg, item.relativePath)
            } else {
                smbInfo = nil
            }
            return (item, input, smbInfo)
        }
        guard !workItems.isEmpty else { return }

        probeTask = Task { [weak self] in
            guard let self else { return }
            let total = workItems.count
            let maxConcurrency = 3
            var completed = 0

            await withTaskGroup(of: (MediaItem, MediaProbeResult?).self) { group in
                var nextIdx = 0

                func enqueueNext() {
                    guard nextIdx < workItems.count, !Task.isCancelled else { return }
                    let (item, inputTarget, smbInfo) = workItems[nextIdx]
                    nextIdx += 1
                    group.addTask(priority: .utility) {
                        if item.mediaKind == .photo {
                            let photoRes: PhotoProbeResult?
                            if let (cfg, rel) = smbInfo {
                                photoRes = PhotoProbeService.probeSMB(config: cfg, relativePath: rel, itemId: item.id)
                            } else {
                                photoRes = PhotoProbeService.probeLocal(path: inputTarget, itemId: item.id)
                            }
                            if let pr = photoRes {
                                let mapped = MediaProbeResult(
                                    duration: 0,
                                    width: pr.width,
                                    height: pr.height,
                                    videoCodec: "PHOTO",
                                    audioCodec: nil,
                                    frameRate: nil,
                                    hdrType: nil,
                                    thumbnailPath: pr.thumbnailPath,
                                    needsTimelineFix: false,
                                    timelineIssue: nil,
                                    capturedAt: pr.capturedAt,
                                    cameraModel: pr.cameraModel
                                )
                                return (item, mapped)
                            }
                            return (item, nil)
                        }
                        let result = MediaProbeService.probeAndThumbnail(
                            input: inputTarget,
                            itemId: item.id,
                            fileName: item.fileName,
                            smbCheck: smbInfo
                        )
                        return (item, result)
                    }
                }

                for _ in 0..<min(maxConcurrency, total) {
                    enqueueNext()
                }

                for await (item, probeResult) in group {
                    if Task.isCancelled { break }
                    completed += 1
                    self.statusBanner = "正在智能抽帧与解析视频参数 (\(completed)/\(total))：\(item.title)"

                    if let result = probeResult {
                        DatabaseManager.shared.updateProbeResult(
                            itemId: item.id,
                            duration: result.duration,
                            width: result.width,
                            height: result.height,
                            videoCodec: result.videoCodec,
                            audioCodec: result.audioCodec,
                            frameRate: result.frameRate,
                            hdrType: result.hdrType,
                            thumbnailPath: result.thumbnailPath,
                            status: .done,
                            needsTimelineFix: result.needsTimelineFix,
                            timelineIssue: result.timelineIssue,
                            capturedAt: result.capturedAt,
                            cameraModel: result.cameraModel
                        )
                    } else {
                        DatabaseManager.shared.updateProbeResult(
                            itemId: item.id,
                            duration: item.duration,
                            width: item.width,
                            height: item.height,
                            videoCodec: item.videoCodec,
                            audioCodec: item.audioCodec,
                            frameRate: item.frameRate,
                            hdrType: item.hdrType,
                            thumbnailPath: item.thumbnailPath,
                            status: .failed
                        )
                    }
                    self.reloadFromDatabase()
                    enqueueNext()
                }
            }

            if !Task.isCancelled {
                self.statusBanner = nil
            }
        }
    }

    // MARK: - Playback URL & Sidecar Subtitles

    func smbConfig(for source: MediaSource) -> SMBConfig? {
        guard source.kind == .smb,
              let host = source.smbHost,
              let share = source.smbShare else { return nil }
        let password = source.keychainAccount.flatMap { KeychainService.loadPassword(account: $0) }
        return SMBConfig(
            host: host,
            port: source.smbPort,
            share: share,
            subpath: source.smbSubpath,
            username: source.smbUsername,
            password: password
        )
    }

    func streamTarget(for item: MediaItem) -> SMBStreamingServer.StreamTarget? {
        guard let src = source(for: item) else { return nil }
        switch src.kind {
        case .local:
            guard let base = src.localPath else { return nil }
            let full = URL(fileURLWithPath: base).appendingPathComponent(item.relativePath).path
            return SMBStreamingServer.StreamTarget(localPath: full, fileName: item.fileName)
        case .smb:
            guard let config = smbConfig(for: src) else { return nil }
            return SMBStreamingServer.StreamTarget(
                config: config,
                relativePath: item.relativePath,
                fileName: item.fileName,
                fileSize: item.fileSize
            )
        }
    }

    func mediaInputString(
        for item: MediaItem,
        quality: PlaybackQuality = .original,
        startSeconds: Double = 0,
        preferSoftwareEncoder: Bool = false
    ) -> String? {
        guard let src = source(for: item) else { return nil }
        if quality.isTranscoded {
            guard let target = streamTarget(for: item) else { return nil }
            return SMBStreamingServer.shared.registerTranscodeURL(
                itemId: item.id,
                target: target,
                quality: quality,
                startSeconds: startSeconds,
                preferSoftwareEncoder: preferSoftwareEncoder
            )?.absoluteString
        }
        switch src.kind {
        case .local:
            guard let base = src.localPath else { return nil }
            return URL(fileURLWithPath: base).appendingPathComponent(item.relativePath).path
        case .smb:
            guard let target = streamTarget(for: item) else { return nil }
            return SMBStreamingServer.shared.register(itemId: item.id, target: target)?.absoluteString
        }
    }

    func findExternalSubtitles(for item: MediaItem) async -> [URL] {
        guard let src = source(for: item) else { return [] }
        let cfg = smbConfig(for: src)
        return await Task.detached(priority: .utility) {
            SubtitleService.discoverSidecarSubtitles(item: item, source: src, smbConfig: cfg)
        }.value
    }

    // MARK: - Playback Progress & Episode Queue

    func savePlaybackProgress(itemId: UUID, position: Double, duration: Double) {
        let watched = duration > 10 && (position / duration) >= 0.94
        let storedPos = watched ? 0 : position
        DatabaseManager.shared.updatePlaybackProgress(
            itemId: itemId,
            position: storedPos,
            duration: duration > 1 ? duration : nil,
            isWatched: watched,
            playedAt: Date()
        )
        if let idx = items.firstIndex(where: { $0.id == itemId }) {
            items[idx].playbackPosition = storedPos
            if duration > 1 { items[idx].duration = duration }
            items[idx].isWatched = watched
            items[idx].lastPlayedAt = Date()
        }
    }

    func toggleWatched(item: MediaItem) {
        let newWatched = !item.isWatched
        DatabaseManager.shared.updatePlaybackProgress(
            itemId: item.id,
            position: newWatched ? 0 : item.playbackPosition,
            duration: nil,
            isWatched: newWatched,
            playedAt: Date()
        )
        reloadFromDatabase()
    }

    func nextEpisode(after item: MediaItem) -> MediaItem? {
        guard item.mediaKind == .episode, let key = item.seriesKey,
              let group = seriesGroups.first(where: { $0.id == key }) else {
            return nil
        }
        let ordered = group.episodes.sorted {
            ($0.seasonNumber ?? 1, $0.episodeNumber ?? 0, $0.fileName) <
            ($1.seasonNumber ?? 1, $1.episodeNumber ?? 0, $1.fileName)
        }
        guard let idx = ordered.firstIndex(where: { $0.id == item.id }),
              idx + 1 < ordered.count else {
            return nil
        }
        return ordered[idx + 1]
    }

    private func restoreLocalBookmarks() {
        for src in sources where src.kind == .local {
            guard let data = src.bookmarkData else { continue }
            var stale = false
            if let url = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                if url.startAccessingSecurityScopedResource() {
                    activeSecurityScopedURLs[src.id] = url
                }
            }
        }
    }
}
