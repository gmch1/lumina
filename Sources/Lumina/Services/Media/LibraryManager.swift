import Foundation
import AppKit
import Darwin

struct LibraryScanQueue {
    var workers: [UUID: Task<ScanSnapshot, Error>] = [:]
    var pending: [(source: MediaSource, kind: LuminaTaskRecord.Kind, taskId: UUID, isPrivate: Bool)] = []

    mutating func cancel(_ id: UUID) {
        pending.removeAll { $0.taskId == id }
        workers[id]?.cancel()
    }
}

@MainActor
final class LibraryManager: ObservableObject {
    @Published var sources: [MediaSource] = []
    @Published var items: [MediaItem] = []
    @Published var isScanning = false
    @Published var statusBanner: String?
    @Published var errorBanner: String?
    @Published private(set) var isPrivateMode = false
    @Published var pendingDeleteRequest: MediaDeleteRequest?

    func requestDeleteMedia(
        items: [MediaItem],
        title: String? = nil,
        onCompleted: (([UUID]) -> Void)? = nil
    ) {
        guard !items.isEmpty else { return }
        let resolvedTitle: String
        if let title {
            resolvedTitle = title
        } else if items.count == 1, let first = items.first {
            resolvedTitle = "删除「\(first.title)」"
        } else {
            resolvedTitle = "删除 \(items.count) 个媒体文件"
        }
        pendingDeleteRequest = MediaDeleteRequest(
            title: resolvedTitle,
            items: items,
            onCompleted: onCompleted
        )
    }

    // Cached derived shelves rebuilt only when `sources` or `items` mutate (O(1) SwiftUI reads!)
    private(set) var cinemaItems: [MediaItem] = []
    private(set) var homeMediaItems: [MediaItem] = []
    private(set) var continueWatchingItems: [MediaItem] = []
    private(set) var recentlyAddedItems: [MediaItem] = []
    private(set) var movieItems: [MediaItem] = []
    private(set) var seriesGroups: [SeriesGroup] = []
    private(set) var heroItem: MediaItem? = nil
    private var sourcesById: [UUID: MediaSource] = [:]
    private var itemsBySourceId: [UUID: [MediaItem]] = [:]
    private var homeItemsBySourceId: [UUID: [MediaItem]] = [:]
    private var coverPathBySourceId: [UUID: String] = [:]

    private var probeTask: Task<Void, Never>?
    private var activeProbeTaskId: UUID?
    private var spaceRevision = UUID()
    private var scans = LibraryScanQueue()
    private var scanQueueTask: Task<Void, Never>?
    private var activeSecurityScopedURLs: [UUID: URL] = [:]
    private var privateDatabase: DatabaseManager?
    private var prewarmTask: Task<Void, Never>?

    var activeDatabase: DatabaseManager {
        if isPrivateMode, let privateDatabase {
            return privateDatabase
        }
        return DatabaseManager.shared
    }

    init() {
        SMBStreamingServer.shared.startIfNeeded()
        // Instant local startup: zero NAS connections. Only runs offline re-parse if scraperVersion bumped.
        _ = DatabaseManager.shared.upgradeOutdatedScraperMetadata()
        reloadFromDatabase()
        restoreLocalBookmarks()
        // Silently prune orphan thumbnails in the background without blocking startup (zero disk writes if clean)
        Task.detached(priority: .background) {
            StorageManager.pruneOrphansAndOptimize(clearSubtitles: false, compactIfClean: false, minOrphanAgeSeconds: 600)
        }
        // Only probes items that are still pending or missing a cached thumbnail
        startBackgroundProbing()
        // Attach IPv4-only LAN Remote Web Server (auto-starts only if user previously enabled it)
        RemoteWebServer.shared.attach(library: self)
        BackgroundTaskCenter.shared.attach(library: self)
    }

    // MARK: - Private Space Dual-Space Switching

    private func invalidateSpace() {
        spaceRevision = UUID()
        for worker in scans.workers.values { worker.cancel() }
        scans.workers.removeAll()
        isScanning = false
    }

    func enterPrivateMode() {
        guard PrivateSpaceManager.shared.isUnlocked else { return }
        invalidateSpace()
        probeTask?.cancel()
        prewarmTask?.cancel()
        pendingDeleteRequest = nil
        statusBanner = nil
        errorBanner = nil

        if privateDatabase == nil {
            let db = DatabaseManager(
                baseDirectory: PrivateSpaceManager.shared.privateRootDirectory,
                dbFileName: "private.sqlite",
                isPrivate: true
            )
            _ = db.upgradeOutdatedScraperMetadata()
            privateDatabase = db
        }

        isPrivateMode = true
        reloadFromDatabase()
        restoreLocalBookmarks()
        startBackgroundProbing()
    }

    func exitPrivateMode() {
        invalidateSpace()
        probeTask?.cancel()
        prewarmTask?.cancel()
        pendingDeleteRequest = nil
        scans.pending.removeAll { $0.isPrivate }
        BackgroundTaskCenter.shared.purgePrivateTasks()
        statusBanner = nil
        errorBanner = nil

        RemoteWebServer.shared.revokeAllPrivateSessions()
        SMBStreamingServer.shared.purgePrivateTargets()
        privateDatabase?.close()
        privateDatabase = nil
        PrivateSpaceManager.shared.lock()

        isPrivateMode = false
        reloadFromDatabase()
        startBackgroundProbing()
    }

    func clearActivePlaybackHistory(includeLockedPrivate: Bool = false) {
        StorageManager.clearPlaybackHistory(database: activeDatabase)
        if includeLockedPrivate && !isPrivateMode {
            StorageManager.clearPrivatePlaybackHistoryEvenWhileLocked()
        }
        reloadFromDatabase()
    }

    func resetPrivateSpaceCompletely() {
        if isPrivateMode {
            invalidateSpace()
            probeTask?.cancel()
            prewarmTask?.cancel()
            pendingDeleteRequest = nil
        }
        scans.pending.removeAll { $0.isPrivate }
        BackgroundTaskCenter.shared.purgePrivateTasks()
        RemoteWebServer.shared.revokeAllPrivateSessions()
        SMBStreamingServer.shared.purgePrivateTargets()
        privateDatabase?.close()
        privateDatabase = nil
        PrivateSpaceManager.shared.resetAndEraseSpace()
        if isPrivateMode {
            isPrivateMode = false
            reloadFromDatabase()
            startBackgroundProbing()
        }
    }

    func reloadFromDatabase() {
        sources = activeDatabase.fetchSources()
        items = activeDatabase.fetchAllItems()
        rebuildDerivedShelves()
        prewarmInitialThumbnails()
    }

    /// Asynchronously pre-decodes the first screen's thumbnails into RAM on launch / space switch
    /// so the home shelf renders with zero flicker (~15ms off MainActor).
    private func prewarmInitialThumbnails() {
        prewarmTask?.cancel()
        let isPriv = isPrivateMode
        let privateGen: UInt64? = isPriv ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        if isPriv && privateGen == nil { return }

        var paths: [String] = []
        var seen: Set<String> = []
        func appendPath(_ p: String?) {
            guard let p, !p.isEmpty, !seen.contains(p), paths.count < 24 else { return }
            seen.insert(p)
            paths.append(p)
        }
        appendPath(heroItem?.thumbnailPath)
        for item in continueWatchingItems.prefix(8) { appendPath(item.thumbnailPath) }
        for item in recentlyAddedItems.prefix(16) { appendPath(item.thumbnailPath) }
        for item in movieItems.prefix(8) { appendPath(item.thumbnailPath) }
        guard !paths.isEmpty else { return }

        prewarmTask = Task.detached(priority: .utility) {
            for path in paths {
                if Task.isCancelled { break }
                if isPriv || path.hasSuffix(".enc") {
                    guard let gen = privateGen, PrivateSpaceManager.shared.isSessionValid(generation: gen) else { break }
                    if PrivateThumbnailCache.shared.image(forPath: path) != nil { continue }
                    _ = PrivateSpaceManager.shared.loadDecryptedThumbnail(at: path)
                } else {
                    if ThumbnailMemoryCache.shared.image(for: path) != nil { continue }
                    if let img = ThumbnailMemoryCache.decodeEagerly(fromFile: path) {
                        ThumbnailMemoryCache.shared.store(img, for: path)
                    }
                }
            }
        }
    }

    // MARK: - Cached Derived Shelves (Rebuilt only on data change, O(1) reads in SwiftUI)

    private func rebuildDerivedShelves() {
        let srcMap = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        let homeIds = Set(sources.filter { $0.contentType == .homeMedia }.map(\.id))

        var cinema: [MediaItem] = []
        var homeAll: [MediaItem] = []
        var bySource: [UUID: [MediaItem]] = [:]

        for item in items {
            bySource[item.sourceId, default: []].append(item)
            if homeIds.contains(item.sourceId) || item.mediaKind == .photo {
                homeAll.append(item)
            } else {
                cinema.append(item)
            }
        }

        var sortedBySource: [UUID: [MediaItem]] = [:]
        var homeBySource: [UUID: [MediaItem]] = [:]
        var coverBySource: [UUID: String] = [:]
        for (sid, list) in bySource {
            let sortedPath = list.sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
            sortedBySource[sid] = sortedPath
            if let cover = sortedPath.first(where: { $0.thumbnailPath != nil && !$0.isIncompleteDownload })?.thumbnailPath
                ?? sortedPath.first(where: { $0.thumbnailPath != nil })?.thumbnailPath {
                coverBySource[sid] = cover
            }
            if homeIds.contains(sid) {
                homeBySource[sid] = list.sorted { ($0.capturedAt ?? $0.modifiedAt) > ($1.capturedAt ?? $1.modifiedAt) }
            }
        }

        let sortedHome = homeAll.sorted { ($0.capturedAt ?? $0.modifiedAt) > ($1.capturedAt ?? $1.modifiedAt) }
        let sortedRecent = cinema.sorted { $0.modifiedAt > $1.modifiedAt }
        let sortedCW = cinema
            .filter(\.isInProgress)
            .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
        let sortedMovies = cinema
            .filter { $0.mediaKind != .episode }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

        let episodes = cinema.filter { $0.mediaKind == .episode }
        let grouped = Dictionary(grouping: episodes) { item in
            item.seriesKey ?? item.seriesName?.lowercased() ?? item.title.lowercased()
        }
        let sortedSeries: [SeriesGroup] = grouped.compactMap { key, eps -> SeriesGroup? in
            guard let first = eps.first else { return nil }
            let sortedEps = eps.sorted {
                ($0.seasonNumber ?? 1, $0.episodeNumber ?? 0, $0.fileName) <
                ($1.seasonNumber ?? 1, $1.episodeNumber ?? 0, $1.fileName)
            }
            let title = eps.compactMap(\.seriesName).first ?? first.title
            let secondary = eps.compactMap(\.secondaryTitle).first
            let year = eps.compactMap(\.year).first
            return SeriesGroup(id: key, title: title, secondaryTitle: secondary, year: year, episodes: sortedEps)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

        let hero: MediaItem?
        if let cw = sortedCW.first(where: { !$0.isIncompleteDownload }) {
            hero = cw
        } else if let withThumb = sortedRecent.first(where: { $0.thumbnailPath != nil && !$0.isIncompleteDownload }) {
            hero = withThumb
        } else {
            hero = sortedRecent.first(where: { !$0.isIncompleteDownload }) ?? sortedRecent.first
        }

        self.sourcesById = srcMap
        self.itemsBySourceId = sortedBySource
        self.homeItemsBySourceId = homeBySource
        self.coverPathBySourceId = coverBySource
        self.cinemaItems = cinema
        self.homeMediaItems = sortedHome
        self.continueWatchingItems = sortedCW
        self.recentlyAddedItems = sortedRecent
        self.movieItems = sortedMovies
        self.seriesGroups = sortedSeries
        self.heroItem = hero
    }

    func homeMediaItems(for sourceId: UUID?) -> [MediaItem] {
        guard let sourceId else { return homeMediaItems }
        if let cached = homeItemsBySourceId[sourceId] { return cached }
        return (itemsBySourceId[sourceId] ?? [])
            .sorted { ($0.capturedAt ?? $0.modifiedAt) > ($1.capturedAt ?? $1.modifiedAt) }
    }

    func items(for sourceId: UUID) -> [MediaItem] {
        itemsBySourceId[sourceId] ?? []
    }

    func source(for item: MediaItem) -> MediaSource? {
        sourcesById[item.sourceId]
    }

    // MARK: - Source Management

    func addLocalSource(url: URL, name: String = "", contentType: LibraryContentType = .mixed) {
        let didAccess = url.startAccessingSecurityScopedResource()
        let bookmark = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let customName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = MediaSource(
            name: customName.isEmpty ? url.lastPathComponent : customName,
            kind: .local,
            contentType: contentType,
            localPath: url.path,
            bookmarkData: bookmark
        )
        if didAccess {
            activeSecurityScopedURLs[source.id] = url
        }
        guard activeDatabase.saveSource(source) else {
            activeSecurityScopedURLs.removeValue(forKey: source.id)?.stopAccessingSecurityScopedResource()
            errorBanner = "保存媒体库失败"
            return
        }
        reloadFromDatabase()
        Task {
            await scanSource(source)
        }
    }

    func updateLocalSource(existing: MediaSource, name: String, contentType: LibraryContentType) {
        var updated = existing
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            updated.name = trimmed
        }
        let typeChanged = updated.contentType != contentType
        updated.contentType = contentType
        guard activeDatabase.saveSource(updated, expected: existing) else {
            errorBanner = "保存媒体库失败"
            return
        }
        reloadFromDatabase()
        if typeChanged {
            Task {
                await scanSource(updated)
            }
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
        try await addRemoteSource(
            kind: .smb,
            name: name,
            contentType: contentType,
            host: host,
            port: port,
            shareOrExport: share,
            subpath: subpath,
            username: username,
            password: password,
            useTLS: false,
            allowInsecureTLS: true
        )
    }

    func addRemoteSource(
        kind: SourceKind,
        name: String,
        contentType: LibraryContentType = .mixed,
        host: String,
        port: Int,
        shareOrExport: String = "",
        subpath: String = "",
        username: String = "",
        password: String = "",
        useTLS: Bool = true,
        allowInsecureTLS: Bool = true
    ) async throws {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanShareOrExport: String
        if kind == .nfs {
            let trimmed = shareOrExport.trimmingCharacters(in: .whitespacesAndNewlines)
            cleanShareOrExport = trimmed.isEmpty ? "/" : (trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)")
        } else {
            cleanShareOrExport = shareOrExport.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        }
        let cleanSubpath = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTLS = (kind == .ftps) ? true : ((kind == .webdav) ? useTLS : false)

        let sourceId = UUID()
        let displayName: String = {
            let custom = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty { return custom }
            if !cleanSubpath.isEmpty { return cleanSubpath.split(separator: "/").last.map(String.init) ?? cleanHost }
            if !cleanShareOrExport.isEmpty { return cleanShareOrExport.split(separator: "/").last.map(String.init) ?? cleanHost }
            return "\(kind.shortBadge) (\(cleanHost))"
        }()

        let candidate = MediaSource(
            id: sourceId,
            name: displayName,
            kind: kind,
            contentType: contentType,
            smbHost: cleanHost,
            smbPort: port > 0 ? port : kind.defaultPort,
            smbShare: cleanShareOrExport.isEmpty ? nil : cleanShareOrExport,
            smbSubpath: cleanSubpath,
            smbUsername: cleanUser.isEmpty ? nil : cleanUser,
            useTLS: effectiveTLS,
            allowInsecureTLS: allowInsecureTLS
        )

        guard let access = buildRemoteAccess(for: candidate, passwordOverride: password.isEmpty ? nil : password) else {
            throw NSError(domain: "Lumina", code: -1, userInfo: [NSLocalizedDescriptionKey: "连接配置不完整"])
        }

        try await verifyAndSave(candidate, replacing: nil, access: access, password: password)
    }

    private func verifyAndSave(_ source: MediaSource, replacing previous: MediaSource?, access: RemoteSourceAccess, password: String) async throws {
        let revision = spaceRevision
        let database = activeDatabase
        let generation = PrivateSpaceManager.shared.currentSessionGeneration()
        guard database.isPrivate == isPrivateMode else { throw CancellationError() }
        try Task.checkCancellation()
        _ = try await Task.detached(priority: .userInitiated) {
            try access.testConnection()
        }.value
        try Task.checkCancellation()
        guard revision == spaceRevision, database === activeDatabase,
              !database.isPrivate || (generation != nil && generation == PrivateSpaceManager.shared.currentSessionGeneration())
        else { throw CancellationError() }

        let saved = try database.persistRemoteSource(source, replacing: previous, password: password)
        reloadFromDatabase()
        await scanSource(saved)
    }

    func updateRemoteSource(
        existing: MediaSource,
        name: String,
        contentType: LibraryContentType? = nil,
        host: String,
        port: Int,
        shareOrExport: String = "",
        subpath: String = "",
        username: String = "",
        password: String = "",
        useTLS: Bool = true,
        allowInsecureTLS: Bool = true
    ) async throws {
        let kind = existing.kind
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanShareOrExport: String
        if kind == .nfs {
            let trimmed = shareOrExport.trimmingCharacters(in: .whitespacesAndNewlines)
            cleanShareOrExport = trimmed.isEmpty ? "/" : (trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)")
        } else {
            cleanShareOrExport = shareOrExport.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        }
        let cleanSubpath = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTLS = (kind == .ftps) ? true : ((kind == .webdav) ? useTLS : false)

        guard sourcesById[existing.id] != nil else { throw CancellationError() }
        let existingPassword = existing.keychainAccount.flatMap { loadSourcePassword(account: $0) } ?? ""
        let effectivePassword = password.isEmpty ? existingPassword : password

        var updated = existing
        if let contentType { updated.contentType = contentType }
        let customName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !customName.isEmpty {
            updated.name = customName
        }
        updated.smbHost = cleanHost
        updated.smbPort = port > 0 ? port : kind.defaultPort
        updated.smbShare = cleanShareOrExport.isEmpty ? nil : cleanShareOrExport
        updated.smbSubpath = cleanSubpath
        updated.smbUsername = cleanUser.isEmpty ? nil : cleanUser
        updated.useTLS = effectiveTLS
        updated.allowInsecureTLS = allowInsecureTLS

        guard let access = buildRemoteAccess(for: updated, passwordOverride: effectivePassword.isEmpty ? nil : effectivePassword) else {
            throw NSError(domain: "Lumina", code: -1, userInfo: [NSLocalizedDescriptionKey: "连接配置不完整"])
        }

        try await verifyAndSave(updated, replacing: existing, access: access, password: password)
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
        try await updateRemoteSource(
            existing: existing,
            name: name,
            contentType: contentType,
            host: host,
            port: port,
            shareOrExport: share,
            subpath: subpath,
            username: username,
            password: password,
            useTLS: false,
            allowInsecureTLS: true
        )
    }

    func removeSource(_ source: MediaSource) {
        guard let removed = activeDatabase.deleteSource(id: source.id, expected: source) else {
            errorBanner = "媒体库已变更或移除失败，请刷新后重试"
            return
        }
        finishSourceRemoval(source, removedItemIds: removed)
    }

    func finishSourceRemoval(_ source: MediaSource, removedItemIds: [UUID]) {
        probeTask?.cancel()
        if let url = activeSecurityScopedURLs.removeValue(forKey: source.id) {
            url.stopAccessingSecurityScopedResource()
        }
        SMBStreamingServer.shared.unregister(itemIds: removedItemIds)
        SeekThumbnailService.shared.purgeItems(removedItemIds, isPrivate: isPrivateMode)
        if isPrivateMode {
            PrivateThumbnailCache.shared.clear()
        } else {
            ThumbnailMemoryCache.shared.clear()
        }
        reloadFromDatabase()
        if !isPrivateMode {
            statusBanner = "已移除「\(source.name)」并清理关联缓存"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                if self?.statusBanner == "已移除「\(source.name)」并清理关联缓存" {
                    self?.statusBanner = nil
                }
            }
        }
    }

    // MARK: - Jellyfin-Style Permanent Media File Deletion

    struct MediaDeleteFailure: Identifiable, Sendable {
        let id: UUID
        let title: String
        let reason: String
    }

    struct MediaDeleteReport: Sendable {
        let deletedIds: [UUID]
        let failures: [MediaDeleteFailure]
    }

    /// Permanently deletes media file(s) from Local Disk (Trash) or NAS (SMB / WebDAV / NFS / FTPS / FTP),
    /// then removes succeeded records from SQLite and purges all associated thumbnails, subtitles, and stream caches.
    func deleteMediaItems(_ itemsToDelete: [MediaItem]) async -> MediaDeleteReport {
        guard !itemsToDelete.isEmpty else { return MediaDeleteReport(deletedIds: [], failures: []) }
        let capturedPrivate = isPrivateMode
        let privateGen: UInt64? = capturedPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        if capturedPrivate && privateGen == nil {
            let fails = itemsToDelete.map { MediaDeleteFailure(id: $0.id, title: $0.title, reason: "隐私空间已锁定") }
            return MediaDeleteReport(deletedIds: [], failures: fails)
        }

        let targetDB = activeDatabase
        var accessBySource: [UUID: RemoteSourceAccess] = [:]
        for src in sources {
            if let acc = remoteAccess(for: src) {
                accessBySource[src.id] = acc
            }
        }

        let allIds = itemsToDelete.map(\.id)
        RemoteWebServer.shared.terminateTranscoders(itemIds: allIds, isPrivate: capturedPrivate)
        SMBStreamingServer.shared.prepareForFileDeletion(itemIds: allIds, isPrivate: capturedPrivate)
        SeekThumbnailService.shared.purgeItems(allIds, isPrivate: capturedPrivate)

        let workOutcome = await Task.detached(priority: .userInitiated) { () -> (deleted: [UUID], failures: [MediaDeleteFailure]) in
            var succeeded: [UUID] = []
            var pendingDBDeleteItems: [MediaItem] = []
            var failures: [MediaDeleteFailure] = []
            // In Private Space commit immediately per deleted file so a mid-batch auto-lock can never leave ghost rows
            let batchLimit = capturedPrivate ? 1 : 16

            func flushDeletedBatchToDB() {
                guard !pendingDBDeleteItems.isEmpty else { return }
                guard privateGen == nil || PrivateSpaceManager.shared.isSessionValid(generation: privateGen!) else {
                    for dropped in pendingDBDeleteItems {
                        failures.append(MediaDeleteFailure(id: dropped.id, title: dropped.title, reason: "隐私空间已锁定"))
                    }
                    pendingDBDeleteItems.removeAll()
                    return
                }
                let batchIds = pendingDBDeleteItems.map(\.id)
                pendingDBDeleteItems.removeAll(keepingCapacity: true)
                let removedThumbs = targetDB.deleteItems(ids: batchIds)
                for id in batchIds {
                    SubtitleService.purgeItemCache(itemId: id)
                }
                for tp in removedThumbs {
                    if capturedPrivate {
                        PrivateThumbnailCache.shared.remove(forPath: tp)
                    } else {
                        ThumbnailMemoryCache.shared.remove(for: tp)
                    }
                }
                succeeded.append(contentsOf: batchIds)
            }

            for item in itemsToDelete {
                if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                    failures.append(MediaDeleteFailure(id: item.id, title: item.title, reason: "隐私空间已锁定"))
                    continue
                }
                guard let access = accessBySource[item.sourceId] else {
                    failures.append(MediaDeleteFailure(id: item.id, title: item.title, reason: "找不到对应的媒体库连接配置"))
                    continue
                }
                do {
                    try access.deleteFile(relativePath: item.relativePath, isPrivate: capturedPrivate)
                    pendingDBDeleteItems.append(item)
                    if pendingDBDeleteItems.count >= batchLimit {
                        flushDeletedBatchToDB()
                    }
                } catch {
                    failures.append(MediaDeleteFailure(id: item.id, title: item.title, reason: error.localizedDescription))
                }
            }
            flushDeletedBatchToDB()
            return (succeeded, failures)
        }.value

        if !workOutcome.deleted.isEmpty {
            if privateGen == nil || PrivateSpaceManager.shared.isSessionValid(generation: privateGen!) {
                RemoteWebServer.shared.invalidateSnapshotCache(isPrivate: capturedPrivate)
            }
            if self.isPrivateMode == capturedPrivate {
                let delSet = Set(workOutcome.deleted)
                self.items.removeAll { delSet.contains($0.id) }
                self.rebuildDerivedShelves()
                if !capturedPrivate {
                    let count = workOutcome.deleted.count
                    let msg = count == 1 ? "已删除文件并清理缓存" : "已删除 \(count) 个文件并清理缓存"
                    statusBanner = msg
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                        if self?.statusBanner == msg { self?.statusBanner = nil }
                    }
                }
            }
        }

        return MediaDeleteReport(deletedIds: workOutcome.deleted, failures: workOutcome.failures)
    }

    /// Synchronizes Mac UI immediately when media items are deleted from the LAN Web interface.
    func applyExternalItemDeletion(ids: [UUID], isPrivate: Bool) {
        guard !ids.isEmpty, self.isPrivateMode == isPrivate else { return }
        let delSet = Set(ids)
        self.items.removeAll { delSet.contains($0.id) }
        self.rebuildDerivedShelves()
    }

    func forceRescrapeSource(_ source: MediaSource) {
        scrapeSource(source, forceRefresh: true)
    }

    /// One-click scrape for a single library: scans new/changed files, parses offline metadata
    /// (zero online lookups for Home Media), and extracts video frames / photo EXIF & thumbnails.
    func scrapeSource(_ source: MediaSource, forceRefresh: Bool = false) {
        enqueueScan(
            sources: [source],
            kind: forceRefresh ? .forceScrape : .scrape
        )
    }

    /// Global one-click scrape across all libraries in the current space.
    func scrapeAll(forceRefresh: Bool = false) {
        enqueueScan(
            sources: sources,
            kind: forceRefresh ? .forceScrape : .scrape
        )
    }

    /// Returns the cover thumbnail of the first media file (with a thumbnail) in the given library.
    func representativeThumbnailPath(for sourceId: UUID) -> String? {
        coverPathBySourceId[sourceId]
    }

    func rescanAll() {
        enqueueScan(sources: sources, kind: .scan)
    }

    /// Deduplicated, cancellable serial scan queue backed by `BackgroundTaskCenter`.
    private func enqueueScan(sources targetSources: [MediaSource], kind: LuminaTaskRecord.Kind) {
        guard !targetSources.isEmpty else { return }
        let capturedPrivate = isPrivateMode
        for src in targetSources {
            // Skip duplicate queued scan for the same source in the same space
            if scans.pending.contains(where: { $0.source.id == src.id && $0.isPrivate == capturedPrivate }) {
                continue
            }
            let title = "\(kind.shortLabel)「\(src.name)」"
            let taskId = UUID()
            _ = BackgroundTaskCenter.shared.registerTask(
                id: taskId, kind: kind, title: title, isPrivate: capturedPrivate,
                status: .queued, detail: "等待扫描..."
            ) { [weak self] in
                self?.scans.cancel(taskId)
            }
            scans.pending.append((src, kind, taskId, capturedPrivate))
        }

        guard scanQueueTask == nil else { return }
        scanQueueTask = Task { [weak self] in
            guard let self else { return }
            while !self.scans.pending.isEmpty {
                if Task.isCancelled { break }
                let req = self.scans.pending.removeFirst()
                if req.isPrivate != self.isPrivateMode {
                    BackgroundTaskCenter.shared.finishTask(id: req.taskId, isPrivate: req.isPrivate, status: .cancelled, detail: "已切换空间")
                    continue
                }
                BackgroundTaskCenter.shared.updateTask(id: req.taskId, isPrivate: req.isPrivate, status: .running, detail: "正在扫描目录...")
                await self.scanSource(req.source, existingTaskId: req.taskId, kind: req.kind)
            }
            self.scanQueueTask = nil
        }
    }

    func scanSource(_ source: MediaSource, existingTaskId: UUID? = nil, kind: LuminaTaskRecord.Kind = .scan) async {
        let targetDB = activeDatabase
        let revision = spaceRevision
        let capturedPrivate = isPrivateMode
        let taskId = existingTaskId ?? UUID()
        let center = BackgroundTaskCenter.shared
        if existingTaskId == nil {
            _ = center.registerTask(
                id: taskId, kind: kind, title: "扫描「\(source.name)」",
                isPrivate: capturedPrivate, detail: "正在扫描目录..."
            ) { [weak self] in
                self?.scans.cancel(taskId)
            }
        }
        defer {
            scans.workers[taskId] = nil
            isScanning = !scans.workers.isEmpty
        }
        do {
            try Task.checkCancellation()
            guard sourcesById[source.id]?.hasSameScanConfiguration(as: source) == true else { throw CancellationError() }
            guard let access = remoteAccess(for: source) else { throw CocoaError(.fileReadNoSuchFile) }
            isScanning = true
            errorBanner = nil
            statusBanner = "正在扫描「\(source.name)」..."
            let worker = Task(priority: .userInitiated) {
                try await Self.scanItems(for: source, access: access)
            }
            scans.workers[taskId] = worker
            let scannedItems = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            try Task.checkCancellation()
            guard !worker.isCancelled, revision == spaceRevision, sourcesById[source.id]?.hasSameScanConfiguration(as: source) == true else {
                throw CancellationError()
            }
            guard targetDB.upsertScannedItems(sourceId: source.id, items: scannedItems.items, scannedAt: Date(),
                                               expected: source, skipped: scannedItems.skipped,
                                               forceRefresh: kind == .forceScrape, retryFailed: kind == .scrape)
            else { throw CocoaError(.fileWriteUnknown) }
            if kind == .forceScrape {
                if capturedPrivate { PrivateThumbnailCache.shared.clear() }
                else { ThumbnailMemoryCache.shared.clear() }
            }
            reloadFromDatabase()
            let unit = source.contentType == .homeMedia ? "个文件" : "个视频"
            let summary = "共索引 \(scannedItems.items.count) \(unit)" + scannedItems.summarySuffix
            center.finishTask(id: taskId, isPrivate: capturedPrivate, status: .completed, detail: summary)
            statusBanner = "「\(source.name)」\(summary)"
            startBackgroundProbing()
        } catch {
            let cancelled = error is CancellationError || Task.isCancelled || scans.workers[taskId]?.isCancelled == true || revision != spaceRevision
            center.finishTask(id: taskId, isPrivate: capturedPrivate, status: cancelled ? .cancelled : .failed,
                              detail: cancelled ? "已取消" : error.localizedDescription)
            guard revision == spaceRevision else { return }
            statusBanner = nil
            if !cancelled { errorBanner = "扫描「\(source.name)」失败：\(error.localizedDescription)" }
        }
    }

    /// Space-agnostic scanner shared by Mac UI (`LibraryManager`) and Web API (`RemoteWebServer`).
    /// Also detects BitTorrent / download-manager companion marker files (`.aria2`, `.!qB`, `.part`, `.xltd`, etc.)
    /// in the same pass with zero extra I/O and tags matching items as `.downloading`.
    nonisolated static func scanItems(for source: MediaSource, access: RemoteSourceAccess) async throws -> ScanSnapshot {
        try Task.checkCancellation()
        var skipped = Set<String>()
        let items: [MediaItem]
        let includePhotos = (source.contentType == .homeMedia)
        switch access {
        case .local(let rootPath):
            guard let resolvedCStr = realpath(rootPath, nil) else {
                let code = errno
                if code == ENOENT || code == ENOTDIR {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            let canonicalRootPath = String(cString: resolvedCStr)
            free(resolvedCStr)
            var rootStat = stat()
            guard stat(canonicalRootPath, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            let rootURL = URL(fileURLWithPath: canonicalRootPath, isDirectory: true)
            let fm = FileManager.default
            var enumerationError: Error?
            let basePrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey,
                                             .fileAllocatedSizeKey, .totalFileAllocatedSizeKey, .contentModificationDateKey]
            guard let enumerator = fm.enumerator(
                at: rootURL, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { url, error in
                    if url.path.hasPrefix(basePrefix), url.path != canonicalRootPath {
                        if ScanSnapshot.isMissing(error) { return true }
                        if ScanSnapshot.isDenied(error) {
                            let rel = String(url.path.dropFirst(basePrefix.count))
                            if !DownloadCompletenessDetector.isIgnoredDirectory(url.lastPathComponent)
                                && !DownloadCompletenessDetector.isIgnoredPath(rel) {
                                skipped.insert(rel)
                            }
                            return true
                        }
                    }
                    enumerationError = error
                    return false
                }
            ) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            var allLowerPaths: Set<String> = []
            var mediaCandidates: [(relPath: String, name: String, parsePath: String, size: Int64, allocatedSize: Int64?, modifiedAt: Date, isTempExt: Bool)] = []
            while let fileURL = enumerator.nextObject() as? URL {
                try Task.checkCancellation()
                guard fileURL.path.hasPrefix(basePrefix) else { throw CocoaError(.fileReadCorruptFile) }
                let name = fileURL.lastPathComponent
                let relPath = String(fileURL.path.dropFirst(basePrefix.count))
                if DownloadCompletenessDetector.isIgnoredDirectory(name) {
                    enumerator.skipDescendants()
                    continue
                }
                let values: URLResourceValues
                do {
                    values = try fileURL.resourceValues(forKeys: keys)
                } catch {
                    if ScanSnapshot.isMissing(error) { continue }
                    if ScanSnapshot.isDenied(error) {
                        skipped.insert(relPath)
                        enumerator.skipDescendants()
                        continue
                    }
                    throw error
                }
                guard values.isRegularFile == true else { continue }
                if DownloadCompletenessDetector.isIgnoredPath(relPath) { continue }
                allLowerPaths.insert(relPath.lowercased())
                let alloc: Int64? = (values.fileAllocatedSize ?? values.totalFileAllocatedSize).map(Int64.init)
                if FilenameParser.isVideoFile(name) || (includePhotos && FilenameParser.isPhotoFile(name)) {
                    mediaCandidates.append((relPath, name, relPath, Int64(values.fileSize ?? 0), alloc, values.contentModificationDate ?? Date(), false))
                } else if let strippedRel = DownloadCompletenessDetector.stripTempDownloadExtension(from: relPath) {
                    mediaCandidates.append((relPath, name, strippedRel, Int64(values.fileSize ?? 0), alloc, values.contentModificationDate ?? Date(), true))
                }
            }
            if let enumerationError { throw enumerationError }
            items = try mediaCandidates.compactMap { c in
                try Task.checkCancellation()
                // Skip sidecar temp file (e.g. `foo.mkv.aria2`) if the real `foo.mkv` already exists
                if c.isTempExt && allLowerPaths.contains(c.parsePath.lowercased()) {
                    return nil
                }
                let parsed = FilenameParser.parse(relativePath: c.parsePath, contentType: source.contentType)
                let isVideo = parsed.mediaKind != .photo
                let isDownloading = c.isTempExt
                    || DownloadCompletenessDetector.isInIncompleteDirectory(c.relPath)
                    || (isVideo && c.size < 16 * 1024)
                    || (isVideo && DownloadCompletenessDetector.isSparseIncomplete(logicalSize: c.size, allocatedSize: c.allocatedSize))
                    || DownloadCompletenessDetector.hasDownloadingCompanion(relativePath: c.relPath, allLowercasePaths: allLowerPaths)
                return MediaItem(
                    id: UUID(), sourceId: source.id, relativePath: c.relPath, fileName: c.name,
                    fileSize: c.size, modifiedAt: c.modifiedAt,
                    title: parsed.title, secondaryTitle: parsed.secondaryTitle, year: parsed.year,
                    mediaKind: parsed.mediaKind, seriesName: parsed.seriesName, seriesKey: parsed.seriesKey,
                    seasonNumber: parsed.seasonNumber, episodeNumber: parsed.episodeNumber,
                    qualityTags: parsed.qualityTags, duration: 0, width: 0, height: 0,
                    videoCodec: nil, audioCodec: nil, frameRate: nil, hdrType: nil,
                    thumbnailPath: nil, probeStatus: isDownloading ? .downloading : .pending, playbackPosition: 0,
                    isWatched: false, lastPlayedAt: nil, addedAt: Date()
                )
            }
        case .smb, .webdav, .ftp, .nfs:
            let entries = try access.listFilesRecursive { skipped.insert($0) }
            var allLowerPaths: Set<String> = []
            var mediaEntries: [(entry: SMBFileEntry, parsePath: String, isTempExt: Bool)] = []
            for entry in entries where !entry.isDirectory {
                try Task.checkCancellation()
                let normRel = entry.relativePath.replacingOccurrences(of: "\\", with: "/")
                if DownloadCompletenessDetector.isIgnoredPath(normRel) { continue }
                allLowerPaths.insert(normRel.lowercased())
                if FilenameParser.isVideoFile(entry.name) || (includePhotos && FilenameParser.isPhotoFile(entry.name)) {
                    mediaEntries.append((entry, normRel, false))
                } else if let strippedRel = DownloadCompletenessDetector.stripTempDownloadExtension(from: normRel) {
                    mediaEntries.append((entry, strippedRel, true))
                }
            }
            items = try mediaEntries.compactMap { m in
                try Task.checkCancellation()
                let entry = m.entry
                if m.isTempExt && allLowerPaths.contains(m.parsePath.lowercased()) {
                    return nil
                }
                let parsed = FilenameParser.parse(relativePath: m.parsePath, contentType: source.contentType)
                let isVideo = parsed.mediaKind != .photo
                let isDownloading = m.isTempExt
                    || DownloadCompletenessDetector.isInIncompleteDirectory(entry.relativePath)
                    || (isVideo && entry.size < 16 * 1024)
                    || (isVideo && entry.isSparse)
                    || (isVideo && DownloadCompletenessDetector.isSparseIncomplete(logicalSize: entry.size, allocatedSize: entry.allocatedSize))
                    || DownloadCompletenessDetector.hasDownloadingCompanion(relativePath: entry.relativePath, allLowercasePaths: allLowerPaths)
                return MediaItem(
                    id: UUID(), sourceId: source.id, relativePath: entry.relativePath, fileName: entry.name,
                    fileSize: entry.size, modifiedAt: entry.modifiedAt,
                    title: parsed.title, secondaryTitle: parsed.secondaryTitle, year: parsed.year,
                    mediaKind: parsed.mediaKind, seriesName: parsed.seriesName, seriesKey: parsed.seriesKey,
                    seasonNumber: parsed.seasonNumber, episodeNumber: parsed.episodeNumber,
                    qualityTags: parsed.qualityTags, duration: 0, width: 0, height: 0,
                    videoCodec: nil, audioCodec: nil, frameRate: nil, hdrType: nil,
                    thumbnailPath: nil, probeStatus: isDownloading ? .downloading : .pending, playbackPosition: 0,
                    isWatched: false, lastPlayedAt: nil, addedAt: Date()
                )
            }
        }
        try Task.checkCancellation()
        return ScanSnapshot(items: items, skipped: skipped)
    }

    // MARK: - Stage 2: Background Throttled Metadata Probe & Smart Thumbnailing

    func startBackgroundProbing() {
        probeTask?.cancel()
        if let prevId = activeProbeTaskId {
            BackgroundTaskCenter.shared.finishTask(id: prevId, isPrivate: isPrivateMode, status: .cancelled, detail: "已合并到新任务")
            activeProbeTaskId = nil
        }
        let snapshotItems = items
        guard !snapshotItems.isEmpty else { return }

        let targetDB = activeDatabase
        let capturedPrivate = isPrivateMode

        probeTask = Task { [weak self] in
            guard let self else { return }
            // Check thumbnail existence off MainActor to avoid synchronous disk stat() on UI thread
            let pending: [MediaItem] = await Task.detached(priority: .utility) {
                let fm = FileManager.default
                return snapshotItems.filter { item in
                    // Skip downloading and previously failed items (failed only retries when file fingerprint changes or user clicks manual scrape)
                    if item.probeStatus == .downloading || item.probeStatus == .failed { return false }
                    if item.probeStatus == .pending || item.thumbnailVersion < AppVersions.thumbnailVersion {
                        return true
                    }
                    if item.probeStatus == .done {
                        let thumbExists = item.thumbnailPath.map { fm.fileExists(atPath: $0) } ?? false
                        return !thumbExists
                    }
                    return false
                }
            }.value

            guard !Task.isCancelled, self.isPrivateMode == capturedPrivate, !pending.isEmpty else { return }

            // Pre-resolve inputs & remote access for MP4 box-level timeline check & photo EXIF
            let workItems: [(MediaItem, String, RemoteSourceAccess?)] = pending.compactMap { item in
                guard let input = self.mediaInputString(for: item) else { return nil }
                let access = self.source(for: item).flatMap { self.remoteAccess(for: $0) }
                return (item, input, access)
            }
            guard !workItems.isEmpty else { return }

            let total = workItems.count
            let maxConcurrency = PowerStateMonitor.canRunBackgroundWorkNow ? 3 : 1
            let privateGen: UInt64? = capturedPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
            if capturedPrivate && privateGen == nil { return }
            let blockingQueue = DispatchQueue(label: "com.lumina.library.probe", qos: .utility, attributes: .concurrent)

            var completed = 0
            var failed = 0
            var pendingDBUpdates: [DatabaseManager.ProbeUpdateBatchItem] = []
            var pendingUIModified = false
            var lastFlushAt = CFAbsoluteTimeGetCurrent()

            @MainActor
            func flushProbeBatch(force: Bool) {
                let now = CFAbsoluteTimeGetCurrent()
                guard force || pendingDBUpdates.count >= 8 || (now - lastFlushAt >= 1.2 && !pendingDBUpdates.isEmpty) else {
                    return
                }
                guard !pendingDBUpdates.isEmpty else {
                    if pendingUIModified {
                        pendingUIModified = false
                        self.rebuildDerivedShelves()
                    }
                    return
                }
                // CRITICAL Private Space guard: never write encrypted fields if Private Space locked mid-batch!
                if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                    pendingDBUpdates.removeAll()
                    pendingUIModified = false
                    return
                }
                let batch = pendingDBUpdates
                pendingDBUpdates.removeAll(keepingCapacity: true)
                lastFlushAt = now
                targetDB.batchUpdateProbeResults(batch)
                if pendingUIModified {
                    pendingUIModified = false
                    self.rebuildDerivedShelves()
                }
            }

            let probeTaskId = BackgroundTaskCenter.shared.registerTask(
                kind: .probe,
                title: "媒体解析与封面生成",
                isPrivate: capturedPrivate,
                status: .running,
                totalUnits: total,
                detail: "待处理 \(total) 项"
            ) { [weak self] in
                self?.probeTask?.cancel()
                self?.statusBanner = nil
            }
            self.activeProbeTaskId = probeTaskId

            await withTaskGroup(of: (MediaItem, MediaProbeResult?).self) { group in
                var nextIdx = 0

                func enqueueNext() {
                    guard nextIdx < workItems.count, !Task.isCancelled else { return }
                    if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { return }
                    let (item, inputTarget, access) = workItems[nextIdx]
                    nextIdx += 1
                    group.addTask(priority: .utility) {
                        // Offload blocking C/SMB/ffmpeg probe I/O to GCD utility queue so Swift's cooperative pool never starves!
                        let probed: MediaProbeResult? = await withCheckedContinuation { cont in
                            blockingQueue.async {
                                if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                                    cont.resume(returning: nil)
                                    return
                                }
                                if item.mediaKind == .photo {
                                    let photoRes: PhotoProbeResult?
                                    if let access {
                                        photoRes = PhotoProbeService.probe(access: access, relativePath: item.relativePath, itemId: item.id, isPrivate: capturedPrivate)
                                    } else {
                                        photoRes = PhotoProbeService.probeLocal(path: inputTarget, itemId: item.id, isPrivate: capturedPrivate)
                                    }
                                    if let pr = photoRes {
                                        cont.resume(returning: MediaProbeResult(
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
                                        ))
                                    } else {
                                        cont.resume(returning: nil)
                                    }
                                    return
                                }
                                let remoteInfo: (RemoteSourceAccess, String, Int64)? = access.map { ($0, item.relativePath, item.fileSize) }
                                let result = MediaProbeService.probeAndThumbnail(
                                    input: inputTarget,
                                    itemId: item.id,
                                    fileName: item.fileName,
                                    remoteAccess: remoteInfo,
                                    isPrivate: capturedPrivate
                                )
                                cont.resume(returning: result)
                            }
                        }
                        return (item, probed)
                    }
                }

                for _ in 0..<min(maxConcurrency, total) {
                    enqueueNext()
                }

                for await (item, probeResult) in group {
                    if Task.isCancelled || self.isPrivateMode != capturedPrivate { break }
                    if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { break }
                    completed += 1
                    self.statusBanner = "正在解析媒体与生成封面 (\(completed)/\(total))：\(item.title)"

                    if let result = probeResult {
                        let status: ProbeStatus = result.isIncompleteDownload ? .downloading : .done
                        pendingDBUpdates.append(DatabaseManager.ProbeUpdateBatchItem(
                            itemId: item.id,
                            duration: result.duration,
                            width: result.width,
                            height: result.height,
                            videoCodec: result.videoCodec,
                            audioCodec: result.audioCodec,
                            frameRate: result.frameRate,
                            hdrType: result.hdrType,
                            thumbnailPath: result.thumbnailPath,
                            status: status,
                            needsTimelineFix: result.needsTimelineFix,
                            timelineIssue: result.timelineIssue,
                            capturedAt: result.capturedAt,
                            cameraModel: result.cameraModel
                        ))
                        // Evict old cached thumbnail bytes/image in case deterministic `<id>.jpg` was overwritten
                        if let tp = result.thumbnailPath {
                            if capturedPrivate {
                                PrivateThumbnailCache.shared.remove(forPath: tp)
                            } else {
                                ThumbnailMemoryCache.shared.remove(for: tp)
                            }
                        }
                        if let idx = self.items.firstIndex(where: { $0.id == item.id }) {
                            self.items[idx].duration = result.duration
                            self.items[idx].width = result.width
                            self.items[idx].height = result.height
                            self.items[idx].videoCodec = result.videoCodec
                            self.items[idx].audioCodec = result.audioCodec
                            self.items[idx].frameRate = result.frameRate
                            self.items[idx].hdrType = result.hdrType
                            self.items[idx].thumbnailPath = result.thumbnailPath
                            self.items[idx].probeStatus = status
                            self.items[idx].thumbnailVersion = (status == .done) ? AppVersions.thumbnailVersion : 0
                            self.items[idx].needsTimelineFix = result.needsTimelineFix
                            self.items[idx].timelineIssue = result.timelineIssue
                            self.items[idx].capturedAt = result.capturedAt
                            self.items[idx].cameraModel = result.cameraModel
                            pendingUIModified = true
                        }
                    } else {
                        failed += 1
                        pendingDBUpdates.append(DatabaseManager.ProbeUpdateBatchItem(
                            itemId: item.id,
                            duration: item.duration,
                            width: item.width,
                            height: item.height,
                            videoCodec: item.videoCodec,
                            audioCodec: item.audioCodec,
                            frameRate: item.frameRate,
                            hdrType: item.hdrType,
                            thumbnailPath: item.thumbnailPath,
                            status: .failed,
                            needsTimelineFix: item.needsTimelineFix,
                            timelineIssue: item.timelineIssue,
                            capturedAt: item.capturedAt,
                            cameraModel: item.cameraModel
                        ))
                        if let idx = self.items.firstIndex(where: { $0.id == item.id }) {
                            self.items[idx].probeStatus = .failed
                            pendingUIModified = true
                        }
                    }

                    flushProbeBatch(force: false)
                    BackgroundTaskCenter.shared.updateTask(
                        id: probeTaskId,
                        isPrivate: capturedPrivate,
                        completedUnits: completed,
                        totalUnits: total,
                        failedUnits: failed,
                        detail: item.title
                    )
                    enqueueNext()
                }
            }
            // Final flush for any trailing items (guarded against Private Space lock/switch)
            if !Task.isCancelled && self.isPrivateMode == capturedPrivate {
                flushProbeBatch(force: true)
            }

            if self.activeProbeTaskId == probeTaskId {
                self.activeProbeTaskId = nil
            }
            if Task.isCancelled || self.isPrivateMode != capturedPrivate {
                BackgroundTaskCenter.shared.finishTask(id: probeTaskId, isPrivate: capturedPrivate, status: .cancelled, detail: "已取消")
            } else {
                let doneDetail = failed > 0 ? "完成 \(completed - failed) 项，\(failed) 项失败" : "已处理 \(completed) 项"
                BackgroundTaskCenter.shared.finishTask(id: probeTaskId, isPrivate: capturedPrivate, status: .completed, detail: doneDetail)
                self.statusBanner = nil
            }
        }
    }

    // MARK: - Playback URL & Sidecar Subtitles

    private func loadSourcePassword(account: String) -> String? {
        if isPrivateMode {
            return PrivateSpaceManager.shared.loadPrivatePassword(account: account)
        }
        return KeychainService.loadPassword(account: account)
    }

    func smbConfig(for source: MediaSource) -> SMBConfig? {
        guard source.kind == .smb,
              let host = source.smbHost,
              let share = source.smbShare else { return nil }
        let password = source.keychainAccount.flatMap { loadSourcePassword(account: $0) }
        return SMBConfig(
            host: host,
            port: source.smbPort,
            share: share,
            subpath: source.smbSubpath,
            username: source.smbUsername,
            password: password
        )
    }

    func remoteAccess(for source: MediaSource) -> RemoteSourceAccess? {
        let password = source.keychainAccount.flatMap { loadSourcePassword(account: $0) }
        return buildRemoteAccess(for: source, passwordOverride: password)
    }

    private func buildRemoteAccess(for source: MediaSource, passwordOverride: String?) -> RemoteSourceAccess? {
        switch source.kind {
        case .local:
            guard let path = source.localPath else { return nil }
            return .local(rootPath: path)
        case .smb:
            guard let host = source.smbHost, let share = source.smbShare else { return nil }
            return .smb(SMBConfig(
                host: host,
                port: source.smbPort > 0 ? source.smbPort : 445,
                share: share,
                subpath: source.smbSubpath,
                username: source.smbUsername,
                password: passwordOverride
            ))
        case .webdav:
            guard let host = source.smbHost else { return nil }
            return .webdav(WebDAVConfig(
                host: host,
                port: source.smbPort > 0 ? source.smbPort : (source.useTLS ? 443 : 80),
                subpath: source.smbSubpath,
                username: source.smbUsername,
                password: passwordOverride,
                useTLS: source.useTLS,
                allowInsecureTLS: source.allowInsecureTLS
            ))
        case .ftps, .ftp:
            guard let host = source.smbHost else { return nil }
            return .ftp(FTPConfig(
                host: host,
                port: source.smbPort > 0 ? source.smbPort : 21,
                subpath: source.smbSubpath,
                username: source.smbUsername,
                password: passwordOverride,
                useTLS: source.kind == .ftps || source.useTLS,
                allowInsecureTLS: source.allowInsecureTLS
            ))
        case .nfs:
            guard let host = source.smbHost else { return nil }
            let exportPath = source.smbShare ?? "/"
            return .nfs(NFSConfig(
                host: host,
                port: source.smbPort > 0 ? source.smbPort : 2049,
                exportPath: exportPath,
                subpath: source.smbSubpath
            ))
        }
    }

    func streamTarget(for item: MediaItem) -> SMBStreamingServer.StreamTarget? {
        guard let src = source(for: item),
              let access = remoteAccess(for: src) else { return nil }
        let priv = isPrivateMode
        switch access {
        case .local(let base):
            let full = URL(fileURLWithPath: base).appendingPathComponent(item.relativePath).path
            return SMBStreamingServer.StreamTarget(localPath: full, fileName: item.fileName, isPrivate: priv)
        case .smb(let config):
            return SMBStreamingServer.StreamTarget(
                config: config,
                relativePath: item.relativePath,
                fileName: item.fileName,
                fileSize: item.fileSize,
                isPrivate: priv
            )
        case .webdav(let config):
            return SMBStreamingServer.StreamTarget(
                webdavConfig: config,
                relativePath: item.relativePath,
                fileName: item.fileName,
                fileSize: item.fileSize,
                isPrivate: priv
            )
        case .ftp(let config):
            return SMBStreamingServer.StreamTarget(
                ftpConfig: config,
                relativePath: item.relativePath,
                fileName: item.fileName,
                fileSize: item.fileSize,
                isPrivate: priv
            )
        case .nfs(let config):
            return SMBStreamingServer.StreamTarget(
                nfsConfig: config,
                relativePath: item.relativePath,
                fileName: item.fileName,
                fileSize: item.fileSize,
                isPrivate: priv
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
                preferSoftwareEncoder: preferSoftwareEncoder,
                sourceWidth: item.width,
                sourceHeight: item.height,
                sourceFPS: item.frameRate ?? 0
            )?.absoluteString
        }
        switch src.kind {
        case .local:
            guard let base = src.localPath else { return nil }
            return URL(fileURLWithPath: base).appendingPathComponent(item.relativePath).path
        case .smb, .webdav, .ftps, .ftp, .nfs:
            guard let target = streamTarget(for: item) else { return nil }
            return SMBStreamingServer.shared.register(itemId: item.id, target: target)?.absoluteString
        }
    }

    func findExternalSubtitles(for item: MediaItem) async -> [URL] {
        guard let src = source(for: item) else { return [] }
        let access = remoteAccess(for: src)
        let prefix = src.kind.rawValue
        let db = activeDatabase
        let priv = isPrivateMode
        return await Task.detached(priority: .utility) {
            SubtitleService.discoverSidecarSubtitles(item: item, access: access, prefix: prefix, database: db, isPrivate: priv)
        }.value
    }

    // MARK: - Playback Progress & Episode Queue

    /// Dedicated serial queue for async playback progress writes so earlier 25s heartbeats can never
    /// race and overwrite a newer seek/close write in SQLite.
    private let progressWriteQueue = DispatchQueue(label: "com.lumina.library.progressWrite", qos: .utility)

    func savePlaybackProgress(
        itemId: UUID,
        position: Double,
        duration: Double,
        refreshShelves: Bool = false,
        synchronousDB: Bool = false
    ) {
        let watched = duration > 10 && (position / duration) >= 0.94
        let storedPos = watched ? 0 : position
        let now = Date()
        let targetDB = activeDatabase
        let capturedPrivate = isPrivateMode
        let privateGen: UInt64? = capturedPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        if capturedPrivate && privateGen == nil { return }

        let writeDB: @Sendable () -> Void = {
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                return
            }
            targetDB.updatePlaybackProgress(
                itemId: itemId,
                position: storedPos,
                duration: duration > 1 ? duration : nil,
                isWatched: watched,
                playedAt: now
            )
        }
        if synchronousDB {
            progressWriteQueue.sync(execute: writeDB)
        } else {
            progressWriteQueue.async(execute: writeDB)
        }

        // Only mutate `@Published items` & rebuild derived shelves when closing player or switching episodes
        // (avoids synchronous DB I/O + full SwiftUI view-tree diffing on every seek / 25s heartbeat!)
        if refreshShelves, let idx = items.firstIndex(where: { $0.id == itemId }) {
            items[idx].playbackPosition = storedPos
            if duration > 1 { items[idx].duration = duration }
            items[idx].isWatched = watched
            items[idx].lastPlayedAt = now
            rebuildDerivedShelves()
        }
    }

    func cacheTimelineFixDetection(itemId: UUID, needsFix: Bool, issue: String?) {
        activeDatabase.updateTimelineFix(itemId: itemId, needsFix: needsFix, issue: issue)
        if let idx = items.firstIndex(where: { $0.id == itemId }) {
            items[idx].needsTimelineFix = needsFix
            items[idx].timelineIssue = issue
            rebuildDerivedShelves()
        }
    }

    /// Updates a single item's playback progress in-place (used by RemoteWebServer) without full DB reload.
    func applyExternalPlaybackProgress(itemId: UUID, position: Double, duration: Double?, isWatched: Bool, playedAt: Date) {
        if let idx = items.firstIndex(where: { $0.id == itemId }) {
            items[idx].playbackPosition = position
            if let duration, duration > 1 { items[idx].duration = duration }
            items[idx].isWatched = isWatched
            items[idx].lastPlayedAt = playedAt
            rebuildDerivedShelves()
        }
    }

    func toggleWatched(item: MediaItem) {
        let newWatched = !item.isWatched
        let newPos = newWatched ? 0 : item.playbackPosition
        let now = Date()
        activeDatabase.updatePlaybackProgress(
            itemId: item.id,
            position: newPos,
            duration: nil,
            isWatched: newWatched,
            playedAt: now
        )
        applyExternalPlaybackProgress(itemId: item.id, position: newPos, duration: nil, isWatched: newWatched, playedAt: now)
    }

    /// Resets a single item's playback progress without marking it watched (cleanly removes it from Continue Watching).
    func resetPlaybackProgress(item: MediaItem) {
        let now = Date()
        activeDatabase.updatePlaybackProgress(
            itemId: item.id,
            position: 0,
            duration: nil,
            isWatched: false,
            playedAt: now
        )
        applyExternalPlaybackProgress(itemId: item.id, position: 0, duration: nil, isWatched: false, playedAt: now)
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
        guard let idx = ordered.firstIndex(where: { $0.id == item.id }) else {
            return nil
        }
        // Skip incomplete / temp-downloading episodes so Up Next & Next Episode never auto-crash into broken files
        return ordered[(idx + 1)...].first(where: { !$0.isIncompleteDownload })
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
