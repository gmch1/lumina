import Foundation

struct ParsedMediaInfo {
    var title: String
    var secondaryTitle: String?
    var year: Int?
    var mediaKind: MediaKind
    var seriesName: String?
    var seriesKey: String?
    var seasonNumber: Int?
    var episodeNumber: Int?
    var qualityTags: [String]
}

enum FilenameParser {
    static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "ts", "m2ts", "mts",
        "webm", "flv", "wmv", "rmvb", "rm", "mpg", "mpeg", "vob", "3gp"
    ]

    static let subtitleExtensions: Set<String> = [
        "srt", "ass", "ssa", "vtt", "sub", "sup"
    ]

    static let photoExtensions: Set<String> = [
        "jpg", "jpeg", "heic", "heif", "png", "webp", "tiff", "tif", "gif"
    ]

    static func isVideoFile(_ fileName: String) -> Bool {
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        return videoExtensions.contains(ext)
    }

    static func isSubtitleFile(_ fileName: String) -> Bool {
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        return subtitleExtensions.contains(ext)
    }

    static func isPhotoFile(_ fileName: String) -> Bool {
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        return photoExtensions.contains(ext)
    }

    static func parse(relativePath: String, contentType: LibraryContentType = .mixed) -> ParsedMediaInfo {
        let components = relativePath
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        let fileName = components.last ?? relativePath
        let stem = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent

        // Home videos & photos: preserve original filename & folder album, never apply movie/TV scraping rules
        if contentType == .homeMedia {
            let isPhoto = isPhotoFile(fileName)
            let albumName = components.count >= 2 ? components[components.count - 2] : nil
            return ParsedMediaInfo(
                title: stem,
                secondaryTitle: albumName,
                year: nil,
                mediaKind: isPhoto ? .photo : .video,
                seriesName: albumName,
                seriesKey: nil,
                seasonNumber: nil,
                episodeNumber: nil,
                qualityTags: []
            )
        }

        let parentFolder = components.count >= 2 ? components[components.count - 2] : nil
        let grandParentFolder = components.count >= 3 ? components[components.count - 3] : nil

        let combinedForTags = [parentFolder, stem].compactMap { $0 }.joined(separator: " ")
        let qualityTags = extractQualityTags(from: combinedForTags)
        let year = extractYear(from: stem) ?? parentFolder.flatMap(extractYear(from:))

        // Detect Season & Episode from filename first, then fall back to parent folder for season
        let fileSE = extractSeasonEpisode(from: stem)
        let parentSeason = parentFolder.flatMap(extractSeasonOnly(from:))
            ?? grandParentFolder.flatMap(extractSeasonOnly(from:))

        let hasSeriesHintInParent = parentFolder.map { folder in
            folder.contains("全") && folder.contains("集")
                || extractSeasonOnly(from: folder) != nil
        } ?? false

        if contentType != .movies, let se = fileSE {
            let season = se.season ?? parentSeason ?? 1
            let episode = se.episode

            // Choose best source for series name (prefer CJK parent folder title when filename is English-only)
            let parentCandidate = parentFolder.flatMap { isSeasonFolderName($0) ? nil : $0 }
                ?? grandParentFolder.flatMap { isSeasonFolderName($0) ? nil : $0 }

            let rawSeriesCandidate: String
            if let parent = parentCandidate,
               containsCJK(splitPrimaryAndSecondaryTitle(parent, year: year).primary),
               !(se.prefixBeforeToken.map(containsCJK) ?? false) {
                rawSeriesCandidate = parent
            } else if let beforeToken = se.prefixBeforeToken, cleanRawTitle(beforeToken).count >= 2 {
                rawSeriesCandidate = beforeToken
            } else if let parent = parentCandidate {
                rawSeriesCandidate = parent
            } else {
                rawSeriesCandidate = stem
            }

            var splitTitle = splitPrimaryAndSecondaryTitle(rawSeriesCandidate, year: year)
            if splitTitle.secondary == nil,
               let beforeToken = se.prefixBeforeToken {
                let eng = splitPrimaryAndSecondaryTitle(beforeToken, year: year).primary
                if !eng.isEmpty && eng.lowercased() != splitTitle.primary.lowercased() {
                    splitTitle.secondary = eng
                }
            }
            let seriesTitle = splitTitle.primary.isEmpty ? cleanRawTitle(stem) : splitTitle.primary
            let epDisplayTitle = "\(seriesTitle) · " + String(format: "S%02dE%02d", season, episode)

            return ParsedMediaInfo(
                title: epDisplayTitle,
                secondaryTitle: splitTitle.secondary,
                year: year,
                mediaKind: .episode,
                seriesName: seriesTitle,
                seriesKey: normalizeSeriesKey(seriesTitle, secondary: splitTitle.secondary),
                seasonNumber: season,
                episodeNumber: episode,
                qualityTags: qualityTags
            )
        }

        // Check if it's a bare episode number inside a series folder (e.g. "01.mkv", "02.mp4")
        if contentType != .movies, hasSeriesHintInParent, let bareEp = extractBareEpisodeNumber(from: stem), let parent = parentFolder {
            let season = parentSeason ?? 1
            let splitTitle = splitPrimaryAndSecondaryTitle(parent, year: year)
            let seriesTitle = splitTitle.primary.isEmpty ? cleanRawTitle(parent) : splitTitle.primary
            let epDisplayTitle = "\(seriesTitle) · " + String(format: "S%02dE%02d", season, bareEp)

            return ParsedMediaInfo(
                title: epDisplayTitle,
                secondaryTitle: splitTitle.secondary,
                year: year,
                mediaKind: .episode,
                seriesName: seriesTitle,
                seriesKey: normalizeSeriesKey(seriesTitle, secondary: splitTitle.secondary),
                seasonNumber: season,
                episodeNumber: bareEp,
                qualityTags: qualityTags
            )
        }

        // Otherwise treat as Movie / standalone Video.
        // If parent folder has a much richer release name than the file (or contains CJK title), prefer parent folder.
        let fileSplit = splitPrimaryAndSecondaryTitle(stem, year: year)
        let parentSplit = parentFolder.map { splitPrimaryAndSecondaryTitle($0, year: year) }

        var chosen: (primary: String, secondary: String?)
        if let p = parentSplit, !p.primary.isEmpty,
           (!containsCJK(fileSplit.primary) && containsCJK(p.primary)) || fileSplit.primary.count < 2 {
            chosen = p
            if chosen.secondary == nil && !fileSplit.primary.isEmpty && fileSplit.primary.lowercased() != p.primary.lowercased() {
                chosen.secondary = fileSplit.primary
            }
        } else if !fileSplit.primary.isEmpty {
            chosen = fileSplit
        } else if let p = parentSplit, !p.primary.isEmpty {
            chosen = p
        } else {
            chosen = (stem, nil)
        }

        return ParsedMediaInfo(
            title: chosen.primary,
            secondaryTitle: chosen.secondary,
            year: year,
            mediaKind: .movie,
            seriesName: nil,
            seriesKey: nil,
            seasonNumber: nil,
            episodeNumber: nil,
            qualityTags: qualityTags
        )
    }

    // MARK: - Season & Episode Extraction

    private struct SeasonEpisodeMatch {
        let season: Int?
        let episode: Int
        let prefixBeforeToken: String?
    }

    private static func extractSeasonEpisode(from text: String) -> SeasonEpisodeMatch? {
        let patterns: [(String, Bool)] = [
            // S01E02 or S1E2 or S01.E02 or S01_E02
            (#"(?i)(?:^|[\s._\-\[\(])S(\d{1,2})[\s._\-]?E(\d{1,3})(?:$|[\s._\-\]\)])"#, true),
            // 1x02
            (#"(?i)(?:^|[\s._\-])(\d{1,2})x(\d{1,3})(?:$|[\s._\-])"#, true),
            // 第1季第2集
            (#"第\s*(\d{1,2})\s*季\s*第\s*(\d{1,3})\s*[集话話]"#, true),
            // EP02 / E02
            (#"(?i)(?:^|[\s._\-\[\(])EP?(\d{1,3})(?:$|[\s._\-\]\)])"#, false),
            // 第02集 / 第2话
            (#"第\s*(\d{1,3})\s*[集话話]"#, false)
        ]

        for (pattern, hasSeason) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = text as NSString
            let range = NSRange(location: 0, length: ns.length)
            if let match = regex.firstMatch(in: text, range: range) {
                let prefix = ns.substring(to: match.range.location)
                if hasSeason, match.numberOfRanges >= 3 {
                    let s = Int(ns.substring(with: match.range(at: 1)))
                    let e = Int(ns.substring(with: match.range(at: 2))) ?? 0
                    if e > 0 {
                        return SeasonEpisodeMatch(season: s, episode: e, prefixBeforeToken: prefix)
                    }
                } else if match.numberOfRanges >= 2 {
                    let e = Int(ns.substring(with: match.range(at: 1))) ?? 0
                    if e > 0 {
                        return SeasonEpisodeMatch(season: nil, episode: e, prefixBeforeToken: prefix)
                    }
                }
            }
        }
        return nil
    }

    private static func extractSeasonOnly(from text: String) -> Int? {
        let patterns = [
            #"(?i)(?:^|[\s._\-\[\(])S(\d{1,2})(?:$|[\s._\-\]\)])"#,
            #"(?i)Season[\s._\-]*(\d{1,2})"#,
            #"第\s*(\d{1,2})\s*季"#
        ]
        for p in patterns {
            if let regex = try? NSRegularExpression(pattern: p),
               let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
               m.numberOfRanges >= 2 {
                return Int((text as NSString).substring(with: m.range(at: 1)))
            }
        }
        return nil
    }

    private static func extractBareEpisodeNumber(from stem: String) -> Int? {
        let trimmed = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        if let n = Int(trimmed), n > 0, n <= 300 {
            return n
        }
        return nil
    }

    private static func isSeasonFolderName(_ name: String) -> Bool {
        let lower = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return lower.range(of: #"^(season\s*\d+|s\d{1,2}|第\s*\d+\s*季)$"#, options: .regularExpression) != nil
    }

    // MARK: - Title Cleaning & Bilingual Splitting

    private static func splitPrimaryAndSecondaryTitle(_ raw: String, year: Int?) -> (primary: String, secondary: String?) {
        var s = raw

        // 1. Strip site promo blocks like 【高清影视之家发布 www.xxx.com】
        s = replaceRegex(s, pattern: #"【[^】]*】"#, with: " ")
        // 2. Strip bracketed metadata like [全8集], [120帧率版本], [EZTVx.to], [简繁英字幕]
        s = replaceRegex(s, pattern: #"\[[^\]]*\]"#, with: " ")
        // 3. Truncate from release tech boundary onwards (year, resolution, season, WEB-DL, BluRay, H265...)
        let cutPattern = #"(?i)(?:^|[\s._\-])(?:(?:19\d{2}|20\d{2})(?:[\s._\-]|$)|S\d{1,2}(?:E\d{1,3})?(?:[\s._\-]|$)|2160p|1080p|720p|480p|4K|UHD|WEB[\-.]?DL|WEBRip|BluRay|BDRip|REMUX|HDR\d*|DV|DoVi|H\.?265|H\.?264|x265|x264|HEVC|AV1|HQ\.WEB|DSNP|NF\.WEB|ATVP|DTS|DDP|AAC|120fps|60fps)"#
        if let regex = try? NSRegularExpression(pattern: cutPattern),
           let m = regex.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)),
           m.range.location > 0 {
            s = (s as NSString).substring(to: m.range.location)
        }

        // Remove trailing release group like -DreamHD if still present
        s = replaceRegex(s, pattern: #"-[A-Za-z0-9]+$"#, with: "")

        // Split Chinese primary title + English secondary title if both exist
        // e.g. "戏台 .The.Stage" or "杀人者的购物中心2 .A.Shop.for.Killers"
        let cleaned = cleanRawTitle(s)
        if containsCJK(cleaned) {
            if let match = firstRegexMatch(in: cleaned, pattern: #"^([\p{Han}\p{Hiragana}\p{Katakana}0-9：:·\-\s]+?)\s+([A-Za-z][A-Za-z0-9\s':,\-&]+)$"#) {
                let cjk = match[1].trimmingCharacters(in: .whitespacesAndNewlines)
                let eng = match[2].trimmingCharacters(in: .whitespacesAndNewlines)
                if !cjk.isEmpty && eng.count >= 2 {
                    return (cjk, eng)
                }
            }
            return (cleaned, nil)
        }

        // Title-case purely lowercase English titles (e.g. "lanterns" -> "Lanterns")
        let formatted = (cleaned == cleaned.lowercased()) ? smartTitleCase(cleaned) : cleaned
        return (formatted, nil)
    }

    private static func cleanRawTitle(_ raw: String) -> String {
        var s = raw
        s = replaceRegex(s, pattern: #"【[^】]*】"#, with: " ")
        s = replaceRegex(s, pattern: #"\[[^\]]*\]"#, with: " ")
        s = s.replacingOccurrences(of: ".", with: " ")
        s = s.replacingOccurrences(of: "_", with: " ")
        s = replaceRegex(s, pattern: #"\s+"#, with: " ")
        return s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—")))
    }

    private static func normalizeSeriesKey(_ title: String, secondary: String?) -> String {
        let base = title.lowercased()
            .replacingOccurrences(of: #"[\s._\-:：·]+"#, with: "", options: .regularExpression)
        if !base.isEmpty { return base }
        return (secondary ?? title).lowercased()
            .replacingOccurrences(of: #"[\s._\-]+"#, with: "", options: .regularExpression)
    }

    private static func extractYear(from text: String) -> Int? {
        let pattern = #"(?:^|[\s._\-\(\[])((?:19|20)\d{2})(?:$|[\s._\-\)\]])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for m in matches where m.numberOfRanges >= 2 {
            if let y = Int(ns.substring(with: m.range(at: 1))), (1920...2035).contains(y) {
                return y
            }
        }
        return nil
    }

    private static func extractQualityTags(from text: String) -> [String] {
        var tags: [String] = []
        let rules: [(String, String)] = [
            (#"(?i)(?:2160p|4K|UHD)"#, "4K"),
            (#"(?i)1080p"#, "1080p"),
            (#"(?i)720p"#, "720p"),
            (#"(?i)(?:\bDV\b|DoVi|Dolby[\s.]?Vision)"#, "DV"),
            (#"(?i)HDR10\+"#, "HDR10+"),
            (#"(?i)\bHDR\d*\b"#, "HDR"),
            (#"(?i)(?:H\.?265|x265|HEVC)"#, "HEVC"),
            (#"(?i)\bAV1\b"#, "AV1"),
            (#"(?i)(?:120fps|120帧)"#, "120fps"),
            (#"(?i)60fps"#, "60fps"),
            (#"(?i)Atmos"#, "Atmos"),
            (#"(?i)DTS"#, "DTS"),
            (#"(?i)DDP"#, "DDP"),
            (#"高码版"#, "高码"),
            (#"国粤"#, "国粤双语")
        ]
        for (pattern, label) in rules {
            if text.range(of: pattern, options: .regularExpression) != nil, !tags.contains(label) {
                tags.append(label)
            }
        }
        return tags
    }

    private static func containsCJK(_ s: String) -> Bool {
        s.range(of: #"\p{Han}"#, options: .regularExpression) != nil
    }

    private static func smartTitleCase(_ s: String) -> String {
        let minor: Set<String> = ["a", "an", "the", "of", "in", "on", "for", "to", "and", "or", "at", "by"]
        let words = s.split(separator: " ").map(String.init)
        return words.enumerated().map { idx, w in
            if idx > 0 && minor.contains(w.lowercased()) {
                return w.lowercased()
            }
            return w.prefix(1).uppercased() + w.dropFirst()
        }.joined(separator: " ")
    }

    private static func replaceRegex(_ input: String, pattern: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let range = NSRange(location: 0, length: (input as NSString).length)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: replacement)
    }

    private static func firstRegexMatch(in input: String, pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = input as NSString
        guard let m = regex.firstMatch(in: input, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { idx in
            let r = m.range(at: idx)
            return r.location == NSNotFound ? "" : ns.substring(with: r)
        }
    }
}
