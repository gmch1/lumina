import Foundation

enum MediaKind: String, Codable, Hashable {
    case movie
    case episode
    case video
    case photo
}

enum ProbeStatus: String, Codable, Hashable {
    case pending
    case probing
    case done
    case downloading
    case failed
}

struct MediaItem: Identifiable, Hashable, Codable {
    let id: UUID
    let sourceId: UUID
    /// Relative path inside the source (POSIX `/` separated, no leading `/`)
    var relativePath: String
    var fileName: String
    var fileSize: Int64
    var modifiedAt: Date

    // Parsed metadata (Stage 1)
    var title: String
    var secondaryTitle: String?
    var year: Int?
    var mediaKind: MediaKind
    var seriesName: String?
    var seriesKey: String?
    var seasonNumber: Int?
    var episodeNumber: Int?
    var qualityTags: [String]

    // Probed metadata (Stage 2)
    var duration: Double
    var width: Int
    var height: Int
    var videoCodec: String?
    var audioCodec: String?
    var frameRate: Double?
    var hdrType: String?
    var thumbnailPath: String?
    var probeStatus: ProbeStatus
    var needsTimelineFix: Bool = false
    var timelineIssue: String? = nil
    var capturedAt: Date? = nil
    var cameraModel: String? = nil

    // Versioning & incremental fingerprint
    var scraperVersion: Int = AppVersions.scraperVersion
    var thumbnailVersion: Int = AppVersions.thumbnailVersion
    var fileFingerprint: String = ""

    // Playback state (stored encrypted at rest via hardware-bound AES-256-GCM)
    var playbackPosition: Double
    var isWatched: Bool
    var lastPlayedAt: Date?
    var addedAt: Date

    var seriesGroupID: String {
        let name = seriesKey ?? seriesName?.lowercased() ?? title.lowercased()
        return sourceId.uuidString + ":" + name
    }

    var isIncompleteDownload: Bool {
        probeStatus == .downloading || isTempDownloadFile
    }

    /// True when the file is literally a downloader temporary file (e.g. qBittorrent `.!qB`, `.part`, or 0 bytes)
    /// and should never be opened in the player.
    var isTempDownloadFile: Bool {
        fileSize < 16 * 1024 || DownloadCompletenessDetector.hasTempDownloadExtension(fileName)
    }

    static func makeFingerprint(size: Int64, modifiedAt: Date) -> String {
        "\(size)-\(Int(modifiedAt.timeIntervalSince1970))"
    }

    /// New covers use independent UUID filenames. Never expose a local path in the URL.
    var webThumbnailVersion: UUID? {
        guard let thumbnailPath else { return nil }
        let stem = URL(fileURLWithPath: thumbnailPath).deletingPathExtension().lastPathComponent
        return UUID(uuidString: stem) ?? id
    }

    func webThumbnailURL(privateToken: String?) -> String {
        guard let version = webThumbnailVersion?.uuidString else { return "" }
        if let privateToken { return "/api/private/thumb/\(id.uuidString)?pt=\(privateToken)&v=\(version)" }
        return "/api/thumb/\(id.uuidString)?v=\(version)"
    }

    var progress: Double {
        guard duration > 1 else { return 0 }
        return min(max(playbackPosition / duration, 0), 1)
    }

    var isInProgress: Bool {
        playbackPosition >= 10 && !isWatched && (duration <= 0 || progress < 0.94)
    }

    var resolutionBadge: String? {
        if height >= 2000 || width >= 3800 { return "4K" }
        if height >= 1000 || width >= 1800 { return "1080p" }
        if height >= 700 || width >= 1200 { return "720p" }
        for tag in qualityTags {
            let upper = tag.uppercased()
            if upper == "4K" || upper == "2160P" { return "4K" }
            if upper == "1080P" { return "1080p" }
            if upper == "720P" { return "720p" }
        }
        return nil
    }

    var displayEpisodeCode: String? {
        guard mediaKind == .episode, let ep = episodeNumber else { return nil }
        if let season = seasonNumber {
            return String(format: "S%02dE%02d", season, ep)
        }
        return String(format: "E%02d", ep)
    }

    var formattedDuration: String {
        guard duration > 0 else { return "" }
        let total = Int(duration)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var technicalBadges: [String] {
        var result: [String] = []
        if let res = resolutionBadge { result.append(res) }
        if let hdr = hdrType, !hdr.isEmpty { result.append(hdr) }
        if let codec = videoCodec, !codec.isEmpty {
            result.append(codec.uppercased())
        }
        if let fps = frameRate, fps >= 50 {
            result.append("\(Int(fps.rounded()))fps")
        }
        if let audio = audioCodec, !audio.isEmpty {
            result.append(audio.uppercased())
        }
        // Fallback to parsed tags if probe hasn't completed yet
        if result.isEmpty {
            return Array(qualityTags.prefix(3))
        }
        return Array(result.prefix(4))
    }
}
