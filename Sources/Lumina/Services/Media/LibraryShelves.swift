import Foundation

/// Sort once when membership changes. Probe and playback patches preserve identity,
/// source, title, relative path, modification date and episode numbering.
struct LibraryShelves {
    private(set) var sources: [MediaSource]
    private(set) var items: [MediaItem]
    private struct Slot {
        let item: Int
        var source = 0
        var recent: Int?
        var movie: Int?
        var episode: (Int, Int)?
    }
    private var slots: [UUID: Slot] = [:]
    private(set) var homeMediaItems: [MediaItem] = []
    private(set) var continueWatchingItems: [MediaItem] = []
    private(set) var recentlyAddedItems: [MediaItem] = []
    private(set) var movieItems: [MediaItem] = []
    private(set) var seriesGroups: [SeriesGroup] = []
    private(set) var heroItem: MediaItem? = nil
    private(set) var sourcesById: [UUID: MediaSource] = [:]
    private(set) var itemsBySourceId: [UUID: [MediaItem]] = [:]
    private(set) var homeItemsBySourceId: [UUID: [MediaItem]] = [:]
    private(set) var coverPathBySourceId: [UUID: String] = [:]

    init(sources: [MediaSource], items: [MediaItem]) {
        self.sources = sources
        self.items = items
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
        self.homeMediaItems = sortedHome
        self.continueWatchingItems = sortedCW
        self.recentlyAddedItems = sortedRecent
        self.movieItems = sortedMovies
        self.seriesGroups = sortedSeries
        self.heroItem = hero
        slots.reserveCapacity(items.count)
        for (i, item) in items.enumerated() { slots[item.id] = Slot(item: i) }
        for list in sortedBySource.values {
            for (i, item) in list.enumerated() { slots[item.id]?.source = i }
        }
        for (i, item) in sortedRecent.enumerated() { slots[item.id]?.recent = i }
        for (i, item) in sortedMovies.enumerated() { slots[item.id]?.movie = i }
        for (g, series) in sortedSeries.enumerated() {
            for (e, episode) in series.episodes.enumerated() { slots[episode.id]?.episode = (g, e) }
        }
    }

    mutating func renameSource(id: UUID, name: String) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[i].name = name
        sourcesById[id] = sources[i]
    }

    func item(_ id: UUID) -> MediaItem? {
        slots[id].map { items[$0.item] }
    }

    struct TimelineUpdate {
        let all: [MediaItem]
        let bySource: [UUID: [MediaItem]]
    }

    /// Re-sort only the home timeline on a capture date change. Use the database
    /// order for equal dates, just like the stable initial sort.
    func timelines(for changes: [MediaItem]) -> TimelineUpdate? {
        let home = changes.filter { slots[$0.id]?.recent == nil }
        guard home.contains(where: { item($0.id)?.capturedAt != $0.capturedAt }) else { return nil }
        let updates = Dictionary(home.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let sorted = homeMediaItems.map { updates[$0.id] ?? $0 }.sorted { lhs, rhs in
            let a = lhs.capturedAt ?? lhs.modifiedAt
            let b = rhs.capturedAt ?? rhs.modifiedAt
            return a == b ? (slots[lhs.id]?.item ?? 0) < (slots[rhs.id]?.item ?? 0) : a > b
        }
        let affected = Set(home.map(\.sourceId))
        let grouped = Dictionary(grouping: sorted.filter {
            affected.contains($0.sourceId) && homeItemsBySourceId[$0.sourceId] != nil
        }, by: \.sourceId)
        return TimelineUpdate(all: sorted, bySource: grouped)
    }

    mutating func apply(_ changes: [MediaItem]) {
        let timelines = timelines(for: changes)
        apply(changes, prepared: timelines)
    }

    mutating func apply(_ changes: [MediaItem], prepared: TimelineUpdate?) {
        if let prepared {
            homeMediaItems = prepared.all
            for (id, list) in prepared.bySource { homeItemsBySourceId[id] = list }
        }
        var covers = Set<UUID>()
        var updateHero = false
        for item in changes {
            guard let slot = slots[item.id] else { continue }
            let old = items[slot.item]
            items[slot.item] = item
            itemsBySourceId[item.sourceId]?[slot.source] = item
            if old.thumbnailPath != item.thumbnailPath || old.probeStatus != item.probeStatus {
                covers.insert(item.sourceId)
                updateHero = true
            }
            if let recent = slot.recent {
                recentlyAddedItems[recent] = item
                if let movie = slot.movie { movieItems[movie] = item }
                if let (group, episode) = slot.episode {
                    seriesGroups[group].episodes[episode] = item
                }
                if old.isInProgress || item.isInProgress {
                    continueWatchingItems.removeAll { $0.id == item.id }
                    if item.isInProgress {
                        let date = item.lastPlayedAt ?? .distantPast
                        let i = continueWatchingItems.firstIndex {
                            let other = $0.lastPlayedAt ?? .distantPast
                            return other < date || (other == date && (slots[$0.id]?.item ?? 0) > slot.item)
                        } ?? continueWatchingItems.endIndex
                        continueWatchingItems.insert(item, at: i)
                    }
                    updateHero = true
                }
                if heroItem?.id == item.id { heroItem = item }
            } else if prepared == nil {
                Self.replacePhoto(old, with: item, in: &homeMediaItems, slots: slots)
                if homeItemsBySourceId[item.sourceId] != nil {
                    Self.replacePhoto(old, with: item, in: &homeItemsBySourceId[item.sourceId]!, slots: slots)
                }
            }
        }
        for id in covers {
            let list = itemsBySourceId[id] ?? []
            coverPathBySourceId[id] = list.first { $0.thumbnailPath != nil && !$0.isIncompleteDownload }?.thumbnailPath
                ?? list.first { $0.thumbnailPath != nil }?.thumbnailPath
        }
        if updateHero {
            heroItem = continueWatchingItems.first { !$0.isIncompleteDownload }
                ?? recentlyAddedItems.first { $0.thumbnailPath != nil && !$0.isIncompleteDownload }
                ?? recentlyAddedItems.first { !$0.isIncompleteDownload } ?? recentlyAddedItems.first
        }
    }

    private static func replacePhoto(_ old: MediaItem, with item: MediaItem, in list: inout [MediaItem],
                                     slots: [UUID: Slot]) {
        func insertionPoint(_ target: MediaItem) -> Int {
            let date = target.capturedAt ?? target.modifiedAt
            let order = slots[target.id]?.item ?? 0
            var lo = 0, hi = list.count
            while lo < hi {
                let mid = (lo + hi) / 2
                let other = list[mid]
                let d = other.capturedAt ?? other.modifiedAt
                if d > date || (d == date && (slots[other.id]?.item ?? 0) < order) { lo = mid + 1 }
                else { hi = mid }
            }
            return lo
        }
        let i = insertionPoint(old)
        guard i < list.count, list[i].id == item.id else { return }
        list[i] = item
    }
}

/// Only the latest progress and timeline edit can overlap a reload. Probe writes
/// wait for the new shelves and verify the file identity before updating them.
struct PendingMediaEdits {
    let fingerprint: String
    var progress: (position: Double, duration: Double?, watched: Bool, date: Date)?
    var timeline: (needsFix: Bool, issue: String?)?

    mutating func recordProgress(position: Double, duration: Double?, watched: Bool, date: Date) {
        guard date >= (progress?.date ?? .distantPast) else { return }
        let valid = duration.flatMap { $0.isFinite && $0 > 1 ? $0 : nil }
        progress = (position, valid ?? progress?.duration, watched, date)
    }

    func apply(to item: inout MediaItem) {
        guard fingerprint == item.fileFingerprint else { return }
        if let progress, progress.date >= (item.lastPlayedAt ?? .distantPast) {
            item.playbackPosition = progress.position
            if let duration = progress.duration, duration.isFinite, duration > 1 { item.duration = duration }
            item.isWatched = progress.watched
            item.lastPlayedAt = progress.date
        }
        if let timeline {
            item.needsTimelineFix = timeline.needsFix
            item.timelineIssue = timeline.issue
        }
    }
}
