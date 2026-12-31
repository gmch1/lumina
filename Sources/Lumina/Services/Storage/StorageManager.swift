import Foundation
import SQLite3

struct StorageStats {
    var thumbnailBytes: Int64 = 0
    var thumbnailCount: Int = 0
    var orphanThumbnailBytes: Int64 = 0
    var orphanThumbnailCount: Int = 0
    /// Temporary cached sidecar subtitles pulled from remote/local folders (safe to prune).
    var tempSubtitleBytes: Int64 = 0
    var tempSubtitleCount: Int = 0
    /// User-downloaded or imported subtitles tracked in `saved_subtitles` (never wiped during cleanup).
    var savedSubtitleBytes: Int64 = 0
    var savedSubtitleCount: Int = 0
    var databaseBytes: Int64 = 0

    var subtitleBytes: Int64 { tempSubtitleBytes + savedSubtitleBytes }

    var totalBytes: Int64 {
        thumbnailBytes + subtitleBytes + databaseBytes
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

enum StorageManager {
    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Calculates exact on-disk cache footprint across thumbnails, orphan files, subtitles (recursive), and SQLite.
    static func inspectStorage(database db: DatabaseManager = .shared) -> StorageStats {
        let fm = FileManager.default
        let referencedThumbs = db.allReferencedThumbnailPaths().map { Set($0.map(canonicalPath)) }
        let savedSubPaths = Set(db.allSavedSubtitlePaths().map(canonicalPath))

        var stats = StorageStats()

        if let thumbFiles = try? fm.contentsOfDirectory(at: db.thumbnailsDirectory, includingPropertiesForKeys: [.fileSizeKey]) {
            for url in thumbFiles where !url.lastPathComponent.hasPrefix(".") {
                let sz = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                stats.thumbnailBytes += sz
                stats.thumbnailCount += 1
                if let referencedThumbs, !referencedThumbs.contains(canonicalPath(url.path)) {
                    stats.orphanThumbnailBytes += sz
                    stats.orphanThumbnailCount += 1
                }
            }
        }

        if let enumerator = fm.enumerator(
            at: db.subtitlesCacheDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            while let url = enumerator.nextObject() as? URL {
                guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      vals.isRegularFile == true else { continue }
                let sz = Int64(vals.fileSize ?? 0)
                if savedSubPaths.contains(canonicalPath(url.path)) {
                    stats.savedSubtitleBytes += sz
                    stats.savedSubtitleCount += 1
                } else {
                    stats.tempSubtitleBytes += sz
                    stats.tempSubtitleCount += 1
                }
            }
        }

        let dbPrefix = db.isPrivate ? "private.sqlite" : "lumina.sqlite"
        for name in [dbPrefix, "\(dbPrefix)-wal", "\(dbPrefix)-shm"] {
            let url = db.appSupportDirectory.appendingPathComponent(name)
            if let sz = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                stats.databaseBytes += Int64(sz)
            }
        }

        return stats
    }

    /// Cover files are written before probe commit. Leave fresh files alone while a
    /// batch may still be in flight, including during a concurrent Mac/Web scan.
    static func scheduleThumbnailCleanup(database db: DatabaseManager) {
        Task.detached(priority: .background) { [weak db] in
            guard let db else { return }
            pruneOrphansAndOptimize(clearSubtitles: false, compactIfClean: false,
                                    minOrphanAgeSeconds: 600, database: db)
        }
    }

    /// Removes unreferenced orphan thumbnails and temporary cached sidecar subtitles, then compacts SQLite.
    /// Strictly preserves all active thumbnails, user-downloaded/imported subtitles (`saved_subtitles`), and watch history.
    @discardableResult
    static func pruneOrphansAndOptimize(
        clearSubtitles: Bool = true,
        compactIfClean: Bool = true,
        forceVacuum: Bool = false,
        minOrphanAgeSeconds: TimeInterval = 0,
        database db: DatabaseManager = .shared
    ) -> (removedFiles: Int, freedBytes: Int64) {
        let fm = FileManager.default
        guard let paths = db.allReferencedThumbnailPaths() else { return (0, 0) }
        let referencedThumbs = Set(paths.map(canonicalPath))
        let savedSubPaths = clearSubtitles ? Set(db.allSavedSubtitlePaths().map(canonicalPath)) : []
        let cutoffDate = minOrphanAgeSeconds > 0 ? Date().addingTimeInterval(-minOrphanAgeSeconds) : nil

        var removed = 0
        var freed: Int64 = 0

        if let thumbFiles = try? fm.contentsOfDirectory(
            at: db.thumbnailsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        ) {
            for url in thumbFiles where !url.lastPathComponent.hasPrefix(".") {
                if !referencedThumbs.contains(canonicalPath(url.path)) {
                    guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                          vals.isRegularFile == true else { continue }
                    if let cutoff = cutoffDate, (vals.contentModificationDate ?? .distantFuture) > cutoff { continue }
                    let sz = Int64(vals.fileSize ?? 0)
                    if (try? fm.removeItem(at: url)) != nil {
                        removed += 1
                        freed += sz
                    }
                }
            }
        }

        if clearSubtitles,
           let enumerator = fm.enumerator(
               at: db.subtitlesCacheDirectory,
               includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
               options: [.skipsHiddenFiles]
           ) {
            var tempFiles: [(URL, Int64)] = []
            while let url = enumerator.nextObject() as? URL {
                guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      vals.isRegularFile == true else { continue }
                if !savedSubPaths.contains(canonicalPath(url.path)) {
                    tempFiles.append((url, Int64(vals.fileSize ?? 0)))
                }
            }
            for (url, sz) in tempFiles {
                if (try? fm.removeItem(at: url)) != nil {
                    removed += 1
                    freed += sz
                }
            }
            // Remove empty per-item subtitle subdirectories left behind
            if let subDirs = try? fm.contentsOfDirectory(at: db.subtitlesCacheDirectory, includingPropertiesForKeys: [.isDirectoryKey]) {
                for dir in subDirs {
                    let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    if isDir, let children = try? fm.contentsOfDirectory(atPath: dir.path), children.isEmpty {
                        try? fm.removeItem(at: dir)
                    }
                }
            }
        }

        if removed > 0 || compactIfClean || forceVacuum {
            db.vacuumDatabase(force: forceVacuum)
        }
        return (removed, freed)
    }

    /// Clears all cached thumbnails from disk and marks items for lazy regeneration.
    static func clearAllThumbnails(database db: DatabaseManager = .shared) {
        // Drain already-started writes and clear their references before deleting files.
        guard db.clearAllThumbnailReferences() else { return }
        let fm = FileManager.default
        if let thumbFiles = try? fm.contentsOfDirectory(at: db.thumbnailsDirectory, includingPropertiesForKeys: nil) {
            for url in thumbFiles {
                try? fm.removeItem(at: url)
            }
        }
        if db.isPrivate {
            PrivateThumbnailCache.shared.clear()
        } else {
            ThumbnailMemoryCache.shared.clear()
        }
        db.vacuumDatabase(force: false)
    }

    /// Clears all encrypted playback positions and watched states while keeping libraries and thumbnails.
    static func clearPlaybackHistory(database db: DatabaseManager = .shared) -> Bool {
        guard db.clearAllPlaybackHistory() else { return false }
        db.vacuumDatabase()
        return true
    }

    /// Safely clears playback progress in Private Space (`private.sqlite`) EVEN WHILE LOCKED,
    /// without needing the 4-digit PIN or reading/decrypting any private titles or paths.
    static func clearPrivatePlaybackHistoryEvenWhileLocked() -> Bool {
        let dbURL = PrivateSpaceManager.shared.privateRootDirectory.appendingPathComponent("private.sqlite")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return true }
        var db: OpaquePointer?
        let result = sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(db) }
        guard result == SQLITE_OK, let db else { return false }
        sqlite3_busy_timeout(db, 5000)
        guard sqlite3_exec(db, DatabaseManager.clearHistorySQL, nil, nil, nil) == SQLITE_OK else { return false }
        // Maintenance failing after a committed edit must not revive the old progress writer.
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
        return true
    }
}
