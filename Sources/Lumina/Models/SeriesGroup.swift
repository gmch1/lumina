import Foundation

struct SeriesGroup: Identifiable, Hashable {
    let id: String // source UUID and normalized series key
    let title: String
    let secondaryTitle: String?
    let year: Int?
    var episodes: [MediaItem]

    static func grouped(_ episodes: [MediaItem]) -> [SeriesGroup] {
        Dictionary(grouping: episodes, by: \.seriesGroupID).compactMap { key, eps -> SeriesGroup? in
            guard let first = eps.first else { return nil }
            let ordered = eps.sorted {
                ($0.seasonNumber ?? 1, $0.episodeNumber ?? 0, $0.fileName) <
                ($1.seasonNumber ?? 1, $1.episodeNumber ?? 0, $1.fileName)
            }
            return SeriesGroup(id: key, title: eps.lazy.compactMap(\.seriesName).first ?? first.title,
                               secondaryTitle: eps.lazy.compactMap(\.secondaryTitle).first,
                               year: eps.lazy.compactMap(\.year).first, episodes: ordered)
        }.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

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
        episodes.lazy.filter { $0.lastPlayedAt != nil }
            .max { ($0.lastPlayedAt ?? .distantPast) < ($1.lastPlayedAt ?? .distantPast) }
    }

    // Unlike the series detail button, never loop back to a previous season,
    // and avoid duplicating a show that already has an in-progress episode in Continue Watching.
    var followUp: (episode: MediaItem, date: Date)? {
        guard !episodes.contains(where: \.isInProgress),
              let latest = latestPlayedEpisode, latest.isWatched, let date = latest.lastPlayedAt,
              let index = episodes.firstIndex(where: { $0.id == latest.id }),
              let next = episodes.dropFirst(index + 1).first(where: {
                  !$0.isIncompleteDownload && !$0.isWatched && !$0.isInProgress
              }) else { return nil }
        return (next, date)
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
