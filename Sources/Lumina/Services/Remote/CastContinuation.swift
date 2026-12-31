import Foundation

enum CastContinuation {
    static func next(after item: MediaItem, shared: some Sequence<MediaItem>) -> MediaItem? {
        guard item.mediaKind == .episode, item.episodeNumber != nil else { return nil }
        let group = item.seriesGroupID
        let key = (item.seasonNumber ?? 1, item.episodeNumber ?? 0)
        return shared.lazy.filter {
            $0.sourceId == item.sourceId && $0.mediaKind == .episode && $0.episodeNumber != nil &&
            ($0.seasonNumber ?? 1, $0.episodeNumber ?? 0) > key &&
            !$0.isIncompleteDownload && $0.seriesGroupID == group
        }.min { ($0.seasonNumber ?? 1, $0.episodeNumber ?? 0, $0.fileName) <
                   ($1.seasonNumber ?? 1, $1.episodeNumber ?? 0, $1.fileName) }
    }

    /// Match the actual playing file, then resolve the successor from this catalog.
    /// A previously unavailable episode may have finished downloading since cast start.
    static func next(playing: MediaItem, catalog: [UUID: MediaItem]) -> MediaItem? {
        guard let current = catalog[playing.id],
              current.fileFingerprint == playing.fileFingerprint, current.sourceId == playing.sourceId,
              !current.isIncompleteDownload else { return nil }
        return next(after: current, shared: catalog.values)
    }

    // Validation can fail before control() reserves the transport. A later
    // command must keep its own state even when an earlier advance fails.
    static func ownsFailedAdvance(start: UInt64, current: UInt64) -> Bool {
        current == start || current == (start &+ 1)
    }

    static func ended(position: Double?, duration: Double, age: TimeInterval, paused: Bool) -> Bool {
        guard let position, duration > 10, !paused, age >= 0, age < 12 else { return false }
        return position >= duration - min(6, duration * 0.05)
    }
}
