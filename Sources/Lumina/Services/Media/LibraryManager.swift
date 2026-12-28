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
    private var shelves = LibraryShelves(sources: [], items: [])
    private(set) var membershipRevision: UInt64 = 0
    var sources: [MediaSource] { shelves.sources }
    var items: [MediaItem] { shelves.items }
    func item(id: UUID) -> MediaItem? { shelves.item(id) }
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

    var homeMediaItems: [MediaItem] { shelves.homeMediaItems }
    var continueWatchingItems: [MediaItem] { shelves.continueWatchingItems }
    var recentlyAddedItems: [MediaItem] { shelves.recentlyAddedItems }
    var movieItems: [MediaItem] { shelves.movieItems }
    var seriesGroups: [SeriesGroup] { shelves.seriesGroups }
    var heroItem: MediaItem? { shelves.heroItem }

    private var loadTask: Task<Void, Never>?
    var isLoading: Bool { loadTask != nil }
    private var queuedReload: AtomicFlag?
    private var probeAfterLoad: AtomicFlag?
    private var editRevision: UInt64 = 0
    private var pendingEdits: [UUID: PendingMediaEdits] = [:]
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
        reloadAndProbe(upgrade: true)
        StorageManager.scheduleThumbnailCleanup(database: .shared)
        // Attach IPv4-only LAN Remote Web Server (auto-starts only if user previously enabled it)
        RemoteWebServer.shared.attach(library: self)
        BackgroundTaskCenter.shared.attach(library: self)
    }

    // MARK: - Private Space Dual-Space Switching

    private func invalidateSpace() {
        spaceRevision = UUID()
        queuedReload = nil
        probeAfterLoad = nil
        loadTask?.cancel()
        loadTask = nil
        pendingEdits.removeAll()
        publish(LibraryShelves(sources: [], items: []))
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
            privateDatabase = db
            StorageManager.scheduleThumbnailCleanup(database: db)
        }

        isPrivateMode = true
        reloadAndProbe(upgrade: true)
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
        reloadAndProbe()
    }

    func clearActivePlaybackHistory(includeLockedPrivate: Bool = false) {
        let db = activeDatabase
        DatabaseManager.progressWrites.sync {
            StorageManager.clearPlaybackHistory(database: db)
            if includeLockedPrivate && !db.isPrivate {
                StorageManager.clearPrivatePlaybackHistoryEvenWhileLocked()
            }
        }
        playbackHistoryCleared()
    }

    func playbackHistoryCleared() {
        // Ignore callbacks already queued for the main actor before the clear.
        historyClearedAt = Date()
        reloadFromDatabase(discardPatches: true)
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
            reloadAndProbe()
        }
    }

    private func publish(_ next: LibraryShelves) {
        objectWillChange.send()
        shelves = next
        membershipRevision &+= 1
        editRevision &+= 1
    }

    private func patch(_ id: UUID, fingerprint: String, _ change: (inout PendingMediaEdits) -> Void) {
        let current = shelves.item(id)
        guard current?.fileFingerprint == fingerprint || loadTask != nil else { return }
        var edits = pendingEdits[id] ?? PendingMediaEdits(fingerprint: fingerprint)
        if edits.fingerprint != fingerprint { edits = PendingMediaEdits(fingerprint: fingerprint) }
        change(&edits)
        if loadTask != nil { pendingEdits[id] = edits }
        guard var item = current, item.fileFingerprint == fingerprint else { return }
        edits.apply(to: &item)
        objectWillChange.send()
        shelves.apply([item])
        editRevision &+= 1
    }

    nonisolated private static func loadShelves(_ db: DatabaseManager, upgrade: Bool) async -> LibraryShelves? {
        guard !Task.isCancelled else { return nil }
        if upgrade { db.upgradeOutdatedScraperMetadata() }
        let sources = db.fetchSources()
        guard !Task.isCancelled else { return nil }
        let items = db.fetchAllItems()
        guard !Task.isCancelled else { return nil }
        return LibraryShelves(sources: sources, items: items)
    }

    func reloadAndProbe(upgrade: Bool = false) {
        reloadFromDatabase(upgrade: upgrade, probe: BackgroundTaskCenter.shared.cancellationFlag(isPrivate: isPrivateMode))
    }

    /// Only the newest load for the active space can publish. Replay edits received
    /// during the read without copying stale metadata over a fresh scan.
    func reloadFromDatabase(upgrade: Bool = false, discardPatches: Bool = false, probe: AtomicFlag? = nil) {
        if discardPatches { pendingEdits.removeAll() }
        loadTask?.cancel()
        if let probe {
            probeTask?.cancel()
            probeAfterLoad = probe
        }
        let revision = spaceRevision
        let db = activeDatabase
        loadTask = Task { [weak self] in
            guard var next = await Self.loadShelves(db, upgrade: upgrade),
                  let self, !Task.isCancelled, self.spaceRevision == revision,
                  self.activeDatabase === db else { return }
            let patches = self.pendingEdits.compactMap { id, edits -> MediaItem? in
                guard var item = next.item(id) else { return nil }
                edits.apply(to: &item)
                return item
            }
            next.apply(patches)
            self.pendingEdits.removeAll()
            self.loadTask = nil
            self.publish(next)
            self.restoreLocalBookmarks()
            if let flag = self.probeAfterLoad {
                self.probeAfterLoad = nil
                guard !flag.isSet, !PowerStateMonitor.shared.isSystemSleeping else { return }
                self.prewarmInitialThumbnails()
                self.startBackgroundProbing(unlessCancelled: flag)
            }
        }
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

    func homeMediaItems(for sourceId: UUID?) -> [MediaItem] {
        guard let sourceId else { return homeMediaItems }
        if let cached = shelves.homeItemsBySourceId[sourceId] { return cached }
        return (shelves.itemsBySourceId[sourceId] ?? [])
            .sorted { ($0.capturedAt ?? $0.modifiedAt) > ($1.capturedAt ?? $1.modifiedAt) }
    }

    func items(for sourceId: UUID) -> [MediaItem] {
        shelves.itemsBySourceId[sourceId] ?? []
    }

    func source(for item: MediaItem) -> MediaSource? {
        shelves.sourcesById[item.sourceId]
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

    func applySourceRename(id: UUID, name: String) {
        guard loadTask == nil, shelves.sourcesById[id] != nil else {
            reloadFromDatabase()
            return
        }
        objectWillChange.send()
        shelves.renameSource(id: id, name: name)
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
        if typeChanged {
            reloadFromDatabase()
            Task { await scanSource(updated) }
        } else {
            applySourceRename(id: updated.id, name: updated.name)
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

        guard let access = RemoteSourceAccess.make(for: candidate, passwordOverride: password.isEmpty ? nil : password) else {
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
        let cancellation = BackgroundTaskCenter.shared.cancellationFlag(isPrivate: isPrivateMode)
        let scan = try await Self.scanForSave(source, replacing: previous, password: password, access: access)
        guard !cancellation.isSet else { throw CancellationError() }
        try Task.checkCancellation()
        guard revision == spaceRevision, database === activeDatabase,
              !database.isPrivate || (generation != nil && generation == PrivateSpaceManager.shared.currentSessionGeneration())
        else { throw CancellationError() }

        if scan != nil {
            stopProbing()
            RemoteWebServer.shared.cancelHeadlessProbes(for: [source.id])
        }
        let saved: MediaSource
        let retiredIDs: [UUID]
        do {
            (saved, retiredIDs) = try await Self.commitSource(source, replacing: previous, password: password,
                                                              scan: scan, db: database)
        } catch {
            if scan != nil, revision == spaceRevision, !Task.isCancelled {
                startBackgroundProbing(unlessCancelled: cancellation)
            }
            throw error
        }
        if !database.isPrivate && scan != nil {
            BackgroundTaskCenter.shared.recordScan(saved, error: nil)
        }
        if previous?.hasSameLocation(as: source) == false {
            RemoteWebServer.shared.retireSource(source.id, itemIDs: retiredIDs, isPrivate: database.isPrivate)
        } else {
            RemoteWebServer.shared.retireMedia(retiredIDs, isPrivate: database.isPrivate)
        }
        guard revision == spaceRevision, database === activeDatabase else { return }
        if let scan {
            reloadFromDatabase(probe: cancellation)
            statusBanner = "「\(saved.name)」共索引 \(scan.items.count) 项" + scan.summarySuffix
        } else {
            applySourceRename(id: saved.id, name: saved.name)
        }
    }

    // Reconciliation can touch the entire source. Keep it off the main actor.
    nonisolated private static func commitSource(_ source: MediaSource, replacing previous: MediaSource?,
                                                  password: String, scan: ScanSnapshot?, db: DatabaseManager) async throws -> (MediaSource, [UUID]) {
        try db.persistRemoteSource(source, replacing: previous, password: password, scan: scan)
    }

    nonisolated static func scanForSave(_ source: MediaSource, replacing previous: MediaSource?,
                                        password: String, access: RemoteSourceAccess) async throws -> ScanSnapshot? {
        guard source.needsScan(replacing: previous, password: password) else { return nil }
        return try await scanItems(for: source, access: access)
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

        guard shelves.sourcesById[existing.id] != nil else { throw CancellationError() }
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

        guard let access = RemoteSourceAccess.make(for: updated, passwordOverride: effectivePassword.isEmpty ? nil : effectivePassword) else {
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

    func stopProbing() {
        probeTask?.cancel()
        probeAfterLoad = nil
        prewarmTask?.cancel()
    }

    func clearAndRegenerateThumbnails() {
        stopProbing()
        RemoteWebServer.shared.cancelHeadlessProbes(for: sources.map(\.id))
        StorageManager.clearAllThumbnails(database: activeDatabase)
        WebThumbnailByteCache.shared.clear(isPrivate: isPrivateMode)
        RemoteWebServer.shared.invalidateSnapshotCache(isPrivate: isPrivateMode)
        reloadAndProbe()
    }

    func finishSourceRemoval(_ source: MediaSource, removedItemIds: [UUID]) {
        stopProbing()
        RemoteWebServer.shared.retireSource(source.id, itemIDs: removedItemIds, isPrivate: isPrivateMode)
        activeSecurityScopedURLs.removeValue(forKey: source.id)?.stopAccessingSecurityScopedResource()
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
        guard itemsToDelete.allSatisfy({ shelves.item($0.id)?.fileFingerprint == $0.fileFingerprint }) else {
            let failures = itemsToDelete.map {
                MediaDeleteFailure(id: $0.id, title: $0.title, reason: "媒体库已变更，请刷新后重新选择")
            }
            return MediaDeleteReport(deletedIds: [], failures: failures)
        }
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
        let shouldResumeProbe = (activeProbeTaskId != nil || probeAfterLoad != nil)
        stopProbing()
        RemoteWebServer.shared.cancelHeadlessProbes(for: Array(Set(itemsToDelete.map(\.sourceId))))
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
                if shouldResumeProbe {
                    self.reloadAndProbe()
                } else {
                    self.reloadFromDatabase()
                }
                if !capturedPrivate {
                    let count = workOutcome.deleted.count
                    let msg = count == 1 ? "已删除文件并清理缓存" : "已删除 \(count) 个文件并清理缓存"
                    statusBanner = msg
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                        if self?.statusBanner == msg { self?.statusBanner = nil }
                    }
                }
            }
        } else if shouldResumeProbe && self.isPrivateMode == capturedPrivate && loadTask == nil {
            startBackgroundProbing(unlessCancelled: BackgroundTaskCenter.shared.cancellationFlag(isPrivate: capturedPrivate))
        }

        return MediaDeleteReport(deletedIds: workOutcome.deleted, failures: workOutcome.failures)
    }

    /// Synchronizes Mac UI immediately when media items are deleted from the LAN Web interface.
    func applyExternalItemDeletion(ids: [UUID], isPrivate: Bool) {
        guard !ids.isEmpty, self.isPrivateMode == isPrivate else { return }
        let shouldResumeProbe = (activeProbeTaskId != nil || probeAfterLoad != nil)
        stopProbing()
        if shouldResumeProbe {
            reloadAndProbe()
        } else {
            reloadFromDatabase()
        }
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
        shelves.coverPathBySourceId[sourceId]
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
            if let flag = self.queuedReload {
                self.queuedReload = nil
                self.reloadFromDatabase(probe: flag)
            }
        }
    }

    func scanSource(_ source: MediaSource, existingTaskId: UUID? = nil, kind: LuminaTaskRecord.Kind = .scan) async {
        let targetDB = activeDatabase
        let revision = spaceRevision
        let capturedPrivate = isPrivateMode
        let taskId = existingTaskId ?? UUID()
        let center = BackgroundTaskCenter.shared
        let cancellation = center.cancellationFlag(isPrivate: capturedPrivate)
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
            isScanning = true
            errorBanner = nil
            statusBanner = "正在扫描「\(source.name)」..."
            let worker = Task(priority: .userInitiated) {
                while let load = self.loadTask, revision == self.spaceRevision {
                    try Task.checkCancellation()
                    await load.value
                }
                try Task.checkCancellation()
                guard !cancellation.isSet, revision == self.spaceRevision,
                      self.shelves.sourcesById[source.id]?.hasSameScanConfiguration(as: source) == true
                else { throw CancellationError() }
                guard let access = self.remoteAccess(for: source) else { throw CocoaError(.fileReadNoSuchFile) }
                let result = try await Self.scanItems(for: source, access: access)
                try Task.checkCancellation()
                guard revision == self.spaceRevision else { throw CancellationError() }
                // Once reconciliation starts, an old probe must not overwrite new scan state.
                self.probeTask?.cancel()
                do {
                    try await Self.commitScan(result, source: source, db: targetDB, kind: kind)
                } catch {
                    if revision == self.spaceRevision && self.loadTask == nil && self.queuedReload == nil {
                        self.startBackgroundProbing(unlessCancelled: cancellation)
                    }
                    throw error
                }
                return result
            }
            scans.workers[taskId] = worker
            let scannedItems = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            // A completed commit must be visible even if cancellation races its return.
            guard revision == spaceRevision else {
                throw CancellationError()
            }
            if kind == .forceScrape {
                if capturedPrivate { PrivateThumbnailCache.shared.clear() }
                else { ThumbnailMemoryCache.shared.clear() }
            }
            if existingTaskId == nil {
                reloadFromDatabase(probe: cancellation)
            } else {
                // Rebuild once after a multi-source refresh, even if a later source fails.
                queuedReload = cancellation
            }
            if !capturedPrivate { center.recordScan(source, error: nil) }
            let unit = source.contentType == .homeMedia ? "个文件" : "个视频"
            let summary = "共索引 \(scannedItems.items.count) \(unit)" + scannedItems.summarySuffix
            center.finishTask(id: taskId, isPrivate: capturedPrivate, status: .completed, detail: summary)
            statusBanner = "「\(source.name)」\(summary)"
        } catch {
            let cancelled = error is CancellationError || Task.isCancelled || scans.workers[taskId]?.isCancelled == true || revision != spaceRevision
            center.finishTask(id: taskId, isPrivate: capturedPrivate, status: cancelled ? .cancelled : .failed,
                              detail: cancelled ? "已取消" : error.localizedDescription)
            guard revision == spaceRevision else { return }
            statusBanner = nil
            if !cancelled && !capturedPrivate { center.recordScan(source, error: error) }
            if !cancelled { errorBanner = "扫描「\(source.name)」失败：\(error.localizedDescription)" }
        }
    }

    nonisolated private static func commitScan(_ scan: ScanSnapshot, source: MediaSource,
                                               db: DatabaseManager, kind: LuminaTaskRecord.Kind) async throws {
        try Task.checkCancellation()
        var removed: [UUID] = []
        guard db.upsertScannedItems(sourceId: source.id, items: scan.items, scannedAt: Date(),
                                    expected: source, skipped: scan.skipped,
                                    forceRefresh: kind == .forceScrape, retryFailed: kind == .scrape,
                                    onReplaced: { removed = $0 })
        else { throw CocoaError(.fileWriteUnknown) }
        if !removed.isEmpty { await RemoteWebServer.shared.retireMedia(removed, isPrivate: db.isPrivate) }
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

    nonisolated private static func prepareTimelines(_ shelves: LibraryShelves,
                                                     changes: [MediaItem]) async -> LibraryShelves.TimelineUpdate? {
        shelves.timelines(for: changes)
    }

    private func applyProbes(_ batch: [DatabaseManager.ProbeUpdateBatchItem], cancellation: AtomicFlag) async {
        while !Task.isCancelled && !cancellation.isSet {
            if let loadTask {
                await loadTask.value
                continue
            }
            let revision = editRevision
            let changes = batch.compactMap { update -> MediaItem? in
                guard var item = shelves.item(update.itemId), item.fileFingerprint == update.fingerprint else { return nil }
                update.apply(to: &item)
                return item
            }
            guard !changes.isEmpty else { return }
            let prepared = await Self.prepareTimelines(shelves, changes: changes)
            guard !Task.isCancelled, !cancellation.isSet else { return }
            guard revision == editRevision, loadTask == nil else { continue }
            objectWillChange.send()
            shelves.apply(changes, prepared: prepared)
            editRevision &+= 1
            return
        }
    }

    nonisolated private static func pendingProbes(in items: [MediaItem], cancellation: AtomicFlag) async -> [MediaItem] {
        var pending: [MediaItem] = []
        for item in items {
            if Task.isCancelled || cancellation.isSet { return [] }
            if item.probeStatus == .downloading || item.probeStatus == .failed { continue }
            if item.probeStatus == .pending || item.thumbnailVersion < AppVersions.thumbnailVersion ||
                (item.probeStatus == .done && item.thumbnailPath.map { FileManager.default.fileExists(atPath: $0) } != true) {
                pending.append(item)
            }
        }
        return pending
    }

    private func startBackgroundProbing(unlessCancelled cancellation: AtomicFlag) {
        guard !cancellation.isSet, !PowerStateMonitor.shared.isSystemSleeping else { return }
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
            let pending = await Self.pendingProbes(in: snapshotItems, cancellation: cancellation)

            guard !Task.isCancelled, !cancellation.isSet, !PowerStateMonitor.shared.isSystemSleeping, self.isPrivateMode == capturedPrivate, !pending.isEmpty else { return }

            // Only resolve stream targets when a probe slot opens.
            let total = pending.count
            let maxConcurrency = PowerStateMonitor.canRunBackgroundWorkNow ? 3 : 1
            let privateGen: UInt64? = capturedPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
            if capturedPrivate && privateGen == nil { return }
            let blockingQueue = DispatchQueue(label: "com.lumina.library.probe", qos: .utility, attributes: .concurrent)

            var report = ProbeWriteReport()
            var pendingDBUpdates: [DatabaseManager.ProbeUpdateBatchItem] = []
            var lastFlushAt = CFAbsoluteTimeGetCurrent()

            @MainActor
            func flushProbeBatch(force: Bool) async {
                let now = CFAbsoluteTimeGetCurrent()
                let limit = pendingDBUpdates.first?.capturedAt == nil ? 8 : 128
                guard !pendingDBUpdates.isEmpty,
                      force || pendingDBUpdates.count >= limit || now - lastFlushAt >= 1.2 else { return }
                let batch = pendingDBUpdates
                lastFlushAt = now
                guard let written = try? await ProbeWriteReport.write({
                    guard !cancellation.isSet else { throw CancellationError() }
                    if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                        throw CancellationError()
                    }
                    return targetDB.batchUpdateProbeResults(batch)
                }), !Task.isCancelled, !cancellation.isSet, self.activeDatabase === targetDB else { return }
                pendingDBUpdates.removeAll(keepingCapacity: true)
                report.record(batch, written: written)
                let committed = batch.filter { written.contains($0.itemId) }
                if !committed.isEmpty { await self.applyProbes(committed, cancellation: cancellation) }
                guard !Task.isCancelled, !cancellation.isSet else { return }
                let title = committed.last.flatMap { self.item(id: $0.itemId)?.title } ?? ""
                self.statusBanner = "正在解析媒体与生成封面 (\(report.saved)/\(total))：\(title)"
                if let id = self.activeProbeTaskId {
                    BackgroundTaskCenter.shared.updateTask(
                        id: id, isPrivate: capturedPrivate, completedUnits: report.saved,
                        totalUnits: total, failedUnits: report.failed, detail: report.failed > 0 ? report.detail : title
                    )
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

                @MainActor
                func nextInput() -> (MediaItem, String, RemoteSourceAccess?)? {
                    while nextIdx < pending.count && !Task.isCancelled && !cancellation.isSet {
                        guard self.activeDatabase === targetDB else { return nil }
                        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { return nil }
                        let item = pending[nextIdx]
                        nextIdx += 1
                        guard self.item(id: item.id)?.fileFingerprint == item.fileFingerprint else { continue }
                        guard let input = self.mediaInputString(for: item) else {
                            report.skipped += 1
                            continue
                        }
                        return (item, input, self.source(for: item).flatMap { self.remoteAccess(for: $0) })
                    }
                    return nil
                }

                @MainActor
                func enqueueNext() {
                    guard let (item, inputTarget, access) = nextInput() else { return }
                    group.addTask(priority: .utility) {
                        // Offload blocking C/SMB/ffmpeg probe I/O to GCD utility queue so Swift's cooperative pool never starves!
                        let probed: MediaProbeResult? = await withCheckedContinuation { cont in
                            blockingQueue.async {
                                if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                                    cont.resume(returning: nil)
                                    return
                                }
                                cont.resume(returning: MediaProbeService.probeLibraryItem(
                                    item, input: inputTarget, access: access, isPrivate: capturedPrivate
                                ))
                            }
                        }
                        return (item, probed)
                    }
                }

                for _ in 0..<min(maxConcurrency, total) {
                    enqueueNext()
                }

                for await (item, probeResult) in group {
                    if Task.isCancelled || cancellation.isSet || self.isPrivateMode != capturedPrivate { break }
                    if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { break }

                    pendingDBUpdates.append(.init(item: item, result: probeResult))
                    enqueueNext()
                    await flushProbeBatch(force: false)
                }
            }
            // Final flush for any trailing items (guarded against Private Space lock/switch)
            if !Task.isCancelled && self.isPrivateMode == capturedPrivate {
                await flushProbeBatch(force: true)
            }

            if self.activeProbeTaskId == probeTaskId {
                self.activeProbeTaskId = nil
            }
            if Task.isCancelled || cancellation.isSet || self.isPrivateMode != capturedPrivate {
                BackgroundTaskCenter.shared.finishTask(id: probeTaskId, isPrivate: capturedPrivate, status: .cancelled, detail: "已取消")
            } else {
                let center = BackgroundTaskCenter.shared
                center.updateTask(id: probeTaskId, isPrivate: capturedPrivate, completedUnits: report.saved,
                                  failedUnits: report.failed, detail: report.detail)
                center.finishTask(id: probeTaskId, isPrivate: capturedPrivate,
                                  status: report.failed > 0 ? .failed : .completed, detail: report.detail)
                if report.unsaved > 0 { self.errorBanner = report.detail }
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
        return RemoteSourceAccess.make(for: source, passwordOverride: password)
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

    private var historyClearedAt = Date.distantPast

    func savePlaybackProgress(
        for item: MediaItem,
        position: Double,
        duration: Double,
        refreshShelves: Bool = false,
        synchronousDB: Bool = false
    ) {
        let itemId = item.id
        let fingerprint = item.fileFingerprint
        guard position.isFinite, position >= 0 else { return }
        let watched = duration.isFinite && duration > 10 && (position / duration) >= 0.94
        let storedPos = watched ? 0 : position
        let now = Date()
        let targetDB = activeDatabase
        let capturedPrivate = isPrivateMode
        let privateGen: UInt64? = capturedPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        if capturedPrivate && privateGen == nil { return }

        let writeDB: @Sendable () -> Bool = {
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                return false
            }
            return targetDB.updatePlaybackProgress(
                itemId: itemId, fingerprint: fingerprint,
                position: storedPos,
                duration: duration > 1 ? duration : nil,
                isWatched: watched,
                playedAt: now
            )
        }
        if synchronousDB {
            guard DatabaseManager.progressWrites.sync(execute: writeDB), refreshShelves else { return }
            applyExternalPlaybackProgress(itemId: itemId, fingerprint: fingerprint, position: storedPos,
                                          duration: duration, isWatched: watched, playedAt: now)
        } else {
            DatabaseManager.progressWrites.async { [weak self] in
                guard writeDB(), refreshShelves else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.activeDatabase === targetDB else { return }
                    self.applyExternalPlaybackProgress(itemId: itemId, fingerprint: fingerprint, position: storedPos,
                                                       duration: duration, isWatched: watched, playedAt: now)
                }
            }
        }
    }

    func cacheTimelineFixDetection(for item: MediaItem, needsFix: Bool, issue: String?) {
        guard shelves.item(item.id)?.fileFingerprint == item.fileFingerprint,
              activeDatabase.updateTimelineFix(itemId: item.id, fingerprint: item.fileFingerprint,
                                               needsFix: needsFix, issue: issue) else { return }
        patch(item.id, fingerprint: item.fileFingerprint) { $0.timeline = (needsFix, issue) }
    }

    func applyExternalPlaybackProgress(itemId: UUID, fingerprint: String, position: Double, duration: Double?, isWatched: Bool, playedAt: Date) {
        guard playedAt >= historyClearedAt else { return }
        patch(itemId, fingerprint: fingerprint) { edits in
            edits.recordProgress(position: position, duration: duration, watched: isWatched, date: playedAt)
        }
    }

    func toggleWatched(item: MediaItem) {
        setWatched(!item.isWatched, position: item.isWatched ? item.playbackPosition : 0, item: item)
    }

    func resetPlaybackProgress(item: MediaItem) {
        setWatched(false, position: 0, item: item)
    }

    private func setWatched(_ watched: Bool, position: Double, item: MediaItem) {
        let db = activeDatabase
        let now = Date()
        let saved = DatabaseManager.progressWrites.sync {
            db.updatePlaybackProgress(itemId: item.id, fingerprint: item.fileFingerprint,
                                      position: position, duration: nil, isWatched: watched, playedAt: now)
        }
        guard saved else { return }
        applyExternalPlaybackProgress(itemId: item.id, fingerprint: item.fileFingerprint,
                                      position: position, duration: nil, isWatched: watched, playedAt: now)
    }

    func nextEpisode(after item: MediaItem) -> MediaItem? {
        guard item.mediaKind == .episode,
              let group = seriesGroups.first(where: { $0.id == item.seriesGroupID }) else {
            return nil
        }
        let ordered = group.episodes
        guard let idx = ordered.firstIndex(where: { $0.id == item.id }) else {
            return nil
        }
        // Skip incomplete / temp-downloading episodes so Up Next & Next Episode never auto-crash into broken files
        return ordered[(idx + 1)...].first(where: { !$0.isIncompleteDownload })
    }

    private func restoreLocalBookmarks() {
        for src in sources where src.kind == .local {
            guard activeSecurityScopedURLs[src.id] == nil, let data = src.bookmarkData else { continue }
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

/// Normal-space lists contain stable item IDs only. All clients use the Mac's lists.
@MainActor
final class SavedVideos: ObservableObject {
    static let shared = SavedVideos()
    static let labels = [("favorites", "收藏"), ("later", "稍后观看")]
    @Published private(set) var lists: [String: [String]]

    private init() {
        lists = UserDefaults.standard.dictionary(forKey: "lumina.savedVideos") as? [String: [String]] ?? [:]
    }

    func set(_ id: UUID, list: String, saved: Bool) {
        guard Self.labels.contains(where: { $0.0 == list }) else { return }
        var ids = lists[list] ?? []
        ids.removeAll { $0 == id.uuidString }
        if saved { ids.insert(id.uuidString, at: 0) }
        lists[list] = ids
        UserDefaults.standard.set(lists, forKey: "lumina.savedVideos")
    }

    func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let removedStrings = Set(ids.map(\.uuidString))
        var changed = false
        var updated = lists
        for (k, arr) in lists {
            let filtered = arr.filter { !removedStrings.contains($0) }
            if filtered.count != arr.count {
                updated[k] = filtered
                changed = true
            }
        }
        if changed {
            lists = updated
            UserDefaults.standard.set(lists, forKey: "lumina.savedVideos")
        }
    }
}
