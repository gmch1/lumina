import Foundation

struct StorageStats {
    var thumbnailBytes: Int64 = 0
    var thumbnailCount: Int = 0
    var orphanThumbnailBytes: Int64 = 0
    var orphanThumbnailCount: Int = 0
    var subtitleBytes: Int64 = 0
    var subtitleCount: Int = 0
    var databaseBytes: Int64 = 0

    var totalBytes: Int64 {
        thumbnailBytes + subtitleBytes + databaseBytes
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

enum StorageManager {
    /// Calculates exact on-disk cache footprint across thumbnails, orphan files, subtitles, and SQLite.
    static func inspectStorage() -> StorageStats {
        let fm = FileManager.default
        let db = DatabaseManager.shared
        let referenced = db.allReferencedThumbnailPaths()

        var stats = StorageStats()

        if let thumbFiles = try? fm.contentsOfDirectory(at: db.thumbnailsDirectory, includingPropertiesForKeys: [.fileSizeKey]) {
            for url in thumbFiles where !url.lastPathComponent.hasPrefix(".") {
                let sz = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                stats.thumbnailBytes += sz
                stats.thumbnailCount += 1
                if !referenced.contains(url.path) {
                    stats.orphanThumbnailBytes += sz
                    stats.orphanThumbnailCount += 1
                }
            }
        }

        if let subFiles = try? fm.contentsOfDirectory(at: db.subtitlesCacheDirectory, includingPropertiesForKeys: [.fileSizeKey]) {
            for url in subFiles where !url.lastPathComponent.hasPrefix(".") {
                let sz = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                stats.subtitleBytes += sz
                stats.subtitleCount += 1
            }
        }

        for name in ["lumina.sqlite", "lumina.sqlite-wal", "lumina.sqlite-shm"] {
            let url = db.appSupportDirectory.appendingPathComponent(name)
            if let sz = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                stats.databaseBytes += Int64(sz)
            }
        }

        return stats
    }

    /// Removes unreferenced orphan thumbnails and temporary SMB subtitle files, then compacts SQLite.
    /// Safe to run anytime; preserves all active thumbnails and watch history.
    @discardableResult
    static func pruneOrphansAndOptimize(clearSubtitles: Bool = true) -> (removedFiles: Int, freedBytes: Int64) {
        let fm = FileManager.default
        let db = DatabaseManager.shared
        let referenced = db.allReferencedThumbnailPaths()

        var removed = 0
        var freed: Int64 = 0

        if let thumbFiles = try? fm.contentsOfDirectory(at: db.thumbnailsDirectory, includingPropertiesForKeys: [.fileSizeKey]) {
            for url in thumbFiles where !url.lastPathComponent.hasPrefix(".") {
                if !referenced.contains(url.path) {
                    let sz = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    if (try? fm.removeItem(at: url)) != nil {
                        removed += 1
                        freed += sz
                    }
                }
            }
        }

        if clearSubtitles,
           let subFiles = try? fm.contentsOfDirectory(at: db.subtitlesCacheDirectory, includingPropertiesForKeys: [.fileSizeKey]) {
            for url in subFiles where !url.lastPathComponent.hasPrefix(".") {
                let sz = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                if (try? fm.removeItem(at: url)) != nil {
                    removed += 1
                    freed += sz
                }
            }
        }

        db.vacuumDatabase()
        return (removed, freed)
    }

    /// Clears all cached thumbnails from disk and marks items for lazy regeneration.
    static func clearAllThumbnails() {
        let fm = FileManager.default
        let db = DatabaseManager.shared
        if let thumbFiles = try? fm.contentsOfDirectory(at: db.thumbnailsDirectory, includingPropertiesForKeys: nil) {
            for url in thumbFiles {
                try? fm.removeItem(at: url)
            }
        }
        db.clearAllThumbnailReferences()
        db.vacuumDatabase()
    }

    /// Clears all encrypted playback positions and watched states while keeping libraries and thumbnails.
    static func clearPlaybackHistory() {
        DatabaseManager.shared.clearAllPlaybackHistory()
        DatabaseManager.shared.vacuumDatabase()
    }
}
