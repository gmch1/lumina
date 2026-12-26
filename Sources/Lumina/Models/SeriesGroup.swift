import Foundation

struct SeriesGroup: Identifiable, Hashable {
    let id: String // normalized seriesKey
    let title: String
    let secondaryTitle: String?
    let year: Int?
    let episodes: [MediaItem]

    var seasons: [Int] {
        let set = Set(episodes.map { $0.seasonNumber ?? 1 })
        return set.sorted()
    }

    func episodes(for season: Int) -> [MediaItem] {
        episodes
            .filter { ($0.seasonNumber ?? 1) == season }
            .sorted { ($0.episodeNumber ?? 0, $0.fileName) < ($1.episodeNumber ?? 0, $1.fileName) }
    }

    var representativeThumbnailPath: String? {
        if let latest = latestPlayedEpisode, let thumb = latest.thumbnailPath {
            return thumb
        }
        return episodes.first(where: { $0.thumbnailPath != nil })?.thumbnailPath
    }

    var latestPlayedEpisode: MediaItem? {
        episodes
            .filter { $0.lastPlayedAt != nil }
            .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
            .first
    }

    var nextUpEpisode: MediaItem? {
        let ready = episodes.filter { !$0.isIncompleteDownload }
        let pool = ready.isEmpty ? episodes : ready
        if let inProgress = pool
            .filter({ $0.isInProgress })
            .sorted(by: { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) })
            .first {
            return inProgress
        }
        let ordered = pool.sorted {
            ($0.seasonNumber ?? 1, $0.episodeNumber ?? 0, $0.fileName) <
            ($1.seasonNumber ?? 1, $1.episodeNumber ?? 0, $1.fileName)
        }
        return ordered.first(where: { !$0.isWatched }) ?? ordered.first
    }

    var episodeCountText: String {
        if seasons.count > 1 {
            return "\(seasons.count) 季 · \(episodes.count) 集"
        } else if let s = seasons.first, s > 1 {
            return "第 \(s) 季 · \(episodes.count) 集"
        }
        return "共 \(episodes.count) 集"
    }

    var resolutionBadge: String? {
        episodes.compactMap(\.resolutionBadge).first
    }
}
