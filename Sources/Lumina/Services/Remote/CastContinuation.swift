import Foundation

enum CastContinuation {
    static func next(after item: MediaItem, shared: [MediaItem]) -> MediaItem? {
        guard item.mediaKind == .episode, item.episodeNumber != nil else { return nil }
        let sameShow = shared.filter {
            $0.sourceId == item.sourceId && $0.seriesGroupID == item.seriesGroupID &&
            $0.mediaKind == .episode && $0.episodeNumber != nil && !$0.isIncompleteDownload
        }
        let key = (item.seasonNumber ?? 1, item.episodeNumber ?? 0)
        return sameShow.filter { ($0.seasonNumber ?? 1, $0.episodeNumber ?? 0) > key }
            .min { ($0.seasonNumber ?? 1, $0.episodeNumber ?? 0, $0.fileName) <
                   ($1.seasonNumber ?? 1, $1.episodeNumber ?? 0, $1.fileName) }
    }

    static func ended(position: Double?, duration: Double, age: TimeInterval, paused: Bool) -> Bool {
        guard let position, duration > 10, !paused, age >= 0, age < 12 else { return false }
        return position >= duration - min(6, duration * 0.05)
    }
}
