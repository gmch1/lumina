import Foundation

struct OnlineSubtitleCandidate: Identifiable, Hashable {
    let id: String
    let provider: String // "OpenSubtitles" | "伪射手 (Assrt)"
    let title: String
    let language: String
    let format: String
    let downloadCount: Int
    let isHashMatch: Bool
    let fileId: Int?          // OpenSubtitles file_id
    let assrtId: Int?         // Assrt sub id
    let directDownloadURL: String?
}

enum SubtitleServiceError: LocalizedError {
    case missingAPIKeys
    case networkFailed(String)
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKeys:
            return "尚未配置在线字幕接口（请在「偏好设置 ⌘,」→「字幕服务」填入 OpenSubtitles API Key 或 伪射手 Token）"
        case .networkFailed(let msg):
            return "搜索字幕失败：\(msg)"
        case .downloadFailed(let msg):
            return "下载或解析字幕失败：\(msg)"
        }
    }
}

/// Unified subtitle matching, UTF-8 encoding normalization, MovieHash calculation, and online search.
enum SubtitleService {
    static let openSubtitlesKeyAccount = "api-opensubtitles-key"
    static let assrtTokenAccount = "api-assrt-token"

    static var openSubtitlesAPIKey: String {
        get { KeychainService.loadPassword(account: openSubtitlesKeyAccount) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                KeychainService.deletePassword(account: openSubtitlesKeyAccount)
            } else {
                try? KeychainService.savePassword(trimmed, account: openSubtitlesKeyAccount)
            }
        }
    }

    static var assrtToken: String {
        get { KeychainService.loadPassword(account: assrtTokenAccount) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                KeychainService.deletePassword(account: assrtTokenAccount)
            } else {
                try? KeychainService.savePassword(trimmed, account: assrtTokenAccount)
            }
        }
    }

    // MARK: - Encoding Sanitizer (GB18030 / GBK / Big5 / UTF-16 -> UTF-8)

    /// Converts subtitle text bytes of common Chinese/Western encodings cleanly to UTF-8.
    static func normalizeToUTF8(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }

        // Strip UTF-8 BOM if present and verify valid UTF-8
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            let stripped = data.dropFirst(3)
            if String(data: stripped, encoding: .utf8) != nil {
                return Data(stripped)
            }
        }
        if String(data: data, encoding: .utf8) != nil {
            return data
        }

        // UTF-16 BOM
        if data.starts(with: [0xFF, 0xFE]), let s = String(data: data, encoding: .utf16LittleEndian) {
            return Data(s.utf8)
        }
        if data.starts(with: [0xFE, 0xFF]), let s = String(data: data, encoding: .utf16BigEndian) {
            return Data(s.utf8)
        }

        // GB18030 (superset of GBK & GB2312)
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        )
        if let s = String(data: data, encoding: gb18030) {
            return Data(s.utf8)
        }

        // Big5 (Traditional Chinese)
        let big5 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue))
        )
        if let s = String(data: data, encoding: big5) {
            return Data(s.utf8)
        }

        // Fallback ISO Latin-1
        if let s = String(data: data, encoding: .isoLatin1) {
            return Data(s.utf8)
        }
        return data
    }

    // MARK: - Enhanced Local & SMB Sidecar Subtitle Matching (includes Subs/ Subtitles/ subdirs)

    /// Ephemeral URLSession with zero disk cache (`Cache.db`), zero cookies, and zero credential storage
    /// so online subtitle searches never cause SSD cache writes or leave query history on disk.
    private static let ephemeralSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        return URLSession(configuration: cfg)
    }()

    private static let subtitleSubdirs = ["Subs", "Subtitles", "subs", "subtitles", "字幕"]

    /// In-memory subtitle track & UTF-8 content cache (5-minute TTL) to avoid redundant NAS listings
    /// and repeated SSD writes when opening a video or serving WebVTT tracks (0 SSD writes for Web & Private!).
    struct CachedMemorySubtitle: Sendable {
        let fileName: String
        let ext: String
        let utf8Data: Data
    }

    private struct DiskSubtitleCacheEntry {
        let urls: [URL]
        let expiresAt: Date
    }

    private struct MemorySubtitleCacheEntry {
        let tracks: [CachedMemorySubtitle]
        let expiresAt: Date
    }

    private static let cacheLock = NSLock()
    private static var diskSubtitleCache: [String: DiskSubtitleCacheEntry] = [:]
    private static var memorySubtitleCache: [String: MemorySubtitleCacheEntry] = [:]
    private static let subtitleCacheTTL: TimeInterval = 300

    static func purgePrivateCache() {
        cacheLock.lock()
        diskSubtitleCache = diskSubtitleCache.filter { !$0.key.hasPrefix("prv:") }
        memorySubtitleCache = memorySubtitleCache.filter { !$0.key.hasPrefix("prv:") }
        cacheLock.unlock()
    }

    static func purgeItemCache(itemId: UUID) {
        purgeItemCaches([itemId])
    }

    static func purgeItemCaches(_ ids: [UUID]) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        for id in ids {
            for prefix in ["pub:", "prv:"] {
                let key = prefix + id.uuidString
                diskSubtitleCache.removeValue(forKey: key)
                memorySubtitleCache.removeValue(forKey: key)
            }
        }
    }

    private static func findRemoteSubtitleCandidates(item: MediaItem, access: RemoteSourceAccess) -> [SMBFileEntry] {
        let parentRelDir = (item.relativePath as NSString).deletingLastPathComponent
        guard let sameDirEntries = try? access.listDirectory(relativeDir: parentRelDir) else {
            return []
        }
        let videoCountInDir = sameDirEntries.filter { !$0.isDirectory && FilenameParser.isVideoFile($0.name) }.count

        var candidates: [(entry: SMBFileEntry, score: Int)] = []
        for entry in sameDirEntries where !entry.isDirectory && FilenameParser.isSubtitleFile(entry.name) {
            let s = scoreSubtitleMatch(subName: entry.name, item: item, singleVideoInDir: videoCountInDir == 1)
            if s > 0 { candidates.append((entry, s)) }
        }

        let subDirNames = Set(sameDirEntries.filter(\.isDirectory).map(\.name))
        for folder in subtitleSubdirs where subDirNames.contains(folder) {
            let subRelDir = parentRelDir.isEmpty ? folder : "\(parentRelDir)/\(folder)"
            if let nested = try? access.listDirectory(relativeDir: subRelDir) {
                for entry in nested where !entry.isDirectory && FilenameParser.isSubtitleFile(entry.name) {
                    let s = scoreSubtitleMatch(subName: entry.name, item: item, singleVideoInDir: videoCountInDir == 1)
                    if s > 0 { candidates.append((entry, s - 2)) }
                }
            }
        }
        return candidates.sorted(by: { $0.score > $1.score }).prefix(6).map(\.entry)
    }

    /// Pure RAM subtitle discovery & UTF-8 caching for Web Player (0 SSD writes, safe for Private Space).
    static func discoverSubtitlesInMemory(
        item: MediaItem,
        access: RemoteSourceAccess?,
        database: DatabaseManager = .shared,
        isPrivate: Bool = false
    ) -> [CachedMemorySubtitle] {
        let privateGen: UInt64? = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        if isPrivate && privateGen == nil { return [] }

        let key = (isPrivate ? "prv:" : "pub:") + item.id.uuidString
        let now = Date()
        cacheLock.lock()
        if let hit = memorySubtitleCache[key], hit.expiresAt > now {
            cacheLock.unlock()
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                return []
            }
            return hit.tracks
        }
        cacheLock.unlock()

        var tracks: [CachedMemorySubtitle] = []
        var seenNames: Set<String> = []

        // 1. Saved local subtitles previously downloaded or imported
        for saved in database.fetchSavedSubtitles(itemId: item.id) {
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { return [] }
            let url = URL(fileURLWithPath: saved.localPath)
            if let raw = try? Data(contentsOf: url) {
                let utf8 = normalizeToUTF8(raw)
                tracks.append(CachedMemorySubtitle(fileName: url.lastPathComponent, ext: url.pathExtension.lowercased(), utf8Data: utf8))
                seenNames.insert(url.lastPathComponent.lowercased())
            }
        }

        // 2. Remote/local sidecar subtitles — kept strictly in RAM (zero SSD writes!)
        if let access {
            for entry in findRemoteSubtitleCandidates(item: item, access: access) {
                if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { return [] }
                if seenNames.contains(entry.name.lowercased()) { continue }
                if let raw = try? access.readSmallFile(relativePath: entry.relativePath, isPrivate: isPrivate) {
                    let utf8 = normalizeToUTF8(raw)
                    let ext = URL(fileURLWithPath: entry.name).pathExtension.lowercased()
                    tracks.append(CachedMemorySubtitle(fileName: entry.name, ext: ext, utf8Data: utf8))
                    seenNames.insert(entry.name.lowercased())
                }
            }
        }

        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            return []
        }

        cacheLock.lock()
        // Keep cache bounded
        if memorySubtitleCache.count > 64 {
            memorySubtitleCache = memorySubtitleCache.filter { $0.value.expiresAt > now }
        }
        memorySubtitleCache[key] = MemorySubtitleCacheEntry(tracks: tracks, expiresAt: now.addingTimeInterval(subtitleCacheTTL))
        cacheLock.unlock()

        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            purgePrivateCache()
            return []
        }
        return tracks
    }

    static func discoverSidecarSubtitles(
        item: MediaItem,
        access: RemoteSourceAccess?,
        prefix: String = "remote",
        database: DatabaseManager = .shared,
        isPrivate: Bool = false
    ) -> [URL] {
        let privateGen: UInt64? = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        if isPrivate && privateGen == nil { return [] }

        let key = (isPrivate ? "prv:" : "pub:") + item.id.uuidString
        let now = Date()
        let fm = FileManager.default
        cacheLock.lock()
        if let hit = diskSubtitleCache[key], hit.expiresAt > now,
           hit.urls.allSatisfy({ fm.fileExists(atPath: $0.path) }) {
            cacheLock.unlock()
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                return []
            }
            return hit.urls
        }
        cacheLock.unlock()

        // 1. Saved local subtitles previously downloaded or imported for this item
        var results: [URL] = database.fetchSavedSubtitles(itemId: item.id).map {
            URL(fileURLWithPath: $0.localPath)
        }
        guard let access else { return results }

        let baseSubDir = isPrivate
            ? PrivateSpaceManager.shared.privateTempSubtitlesDirectory
            : database.subtitlesCacheDirectory
        let itemSubDir = baseSubDir.appendingPathComponent(item.id.uuidString, isDirectory: true)

        let candidates = findRemoteSubtitleCandidates(item: item, access: access)
        if !candidates.isEmpty {
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { return [] }
            try? fm.createDirectory(at: itemSubDir, withIntermediateDirectories: true)
        }

        for entry in candidates {
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                try? fm.removeItem(at: itemSubDir)
                return []
            }
            let cached = itemSubDir.appendingPathComponent("\(prefix)-\(entry.name)")
            // Skip redundant NAS download & SSD write when already cached on disk (non-empty)
            if let existingSize = (try? cached.resourceValues(forKeys: [.fileSizeKey]).fileSize), existingSize > 0 {
                if !results.contains(cached) { results.append(cached) }
                continue
            }
            if let raw = try? access.readSmallFile(relativePath: entry.relativePath, isPrivate: isPrivate) {
                if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                    try? fm.removeItem(at: itemSubDir)
                    return []
                }
                let normalized = normalizeToUTF8(raw)
                if (try? normalized.write(to: cached, options: .atomic)) != nil, !results.contains(cached) {
                    results.append(cached)
                }
            }
        }

        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            try? fm.removeItem(at: itemSubDir)
            purgePrivateCache()
            return []
        }

        cacheLock.lock()
        if diskSubtitleCache.count > 64 {
            diskSubtitleCache = diskSubtitleCache.filter { $0.value.expiresAt > now }
        }
        diskSubtitleCache[key] = DiskSubtitleCacheEntry(urls: results, expiresAt: now.addingTimeInterval(subtitleCacheTTL))
        cacheLock.unlock()

        if !isPrivate && !candidates.isEmpty {
            enforceTempSubtitleDiskBudget(baseDir: baseSubDir, database: database, keepingItemId: item.id)
        }

        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            try? fm.removeItem(at: itemSubDir)
            purgePrivateCache()
            return []
        }
        return results
    }

    /// Bounds temporary sidecar subtitle directories on disk (max 64 items) while strictly preserving `saved_subtitles`.
    private static func enforceTempSubtitleDiskBudget(baseDir: URL, database: DatabaseManager, keepingItemId: UUID) {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: baseDir,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let maxDirs = 64
        guard dirs.count > maxDirs else { return }
        let savedPaths = Set(database.allSavedSubtitlePaths().map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
        })
        let keepName = keepingItemId.uuidString
        let candidates: [(url: URL, mtime: Date)] = dirs.compactMap { url in
            guard url.lastPathComponent != keepName else { return nil }
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            guard vals?.isDirectory == true else { return nil }
            return (url, vals?.contentModificationDate ?? .distantPast)
        }.sorted { $0.mtime < $1.mtime }

        var remainingCount = dirs.count
        for entry in candidates where remainingCount > maxDirs {
            // Never evict a directory that holds a user-saved subtitle
            let children = (try? fm.contentsOfDirectory(at: entry.url, includingPropertiesForKeys: nil)) ?? []
            let hasSaved = children.contains {
                savedPaths.contains($0.resolvingSymlinksInPath().standardizedFileURL.path)
            }
            if !hasSaved {
                if (try? fm.removeItem(at: entry.url)) != nil {
                    remainingCount -= 1
                }
            }
        }
    }

    static func scoreSubtitleMatch(subName: String, item: MediaItem, singleVideoInDir: Bool) -> Int {
        let lowerSub = subName.lowercased()
        let videoStem = URL(fileURLWithPath: item.fileName).deletingPathExtension().lastPathComponent.lowercased()
        var score = 0

        if lowerSub.hasPrefix(videoStem) {
            score += 60
        } else if let epCode = item.displayEpisodeCode?.lowercased(), lowerSub.contains(epCode) {
            score += 45
        } else if let epNum = item.episodeNumber,
                  lowerSub.range(of: String(format: "(?:e|ep)0*%d(?:[^0-9]|$)", epNum), options: .regularExpression) != nil {
            score += 35
        } else if lowerSub.contains(item.title.lowercased()) {
            score += 30
        } else if let sec = item.secondaryTitle?.lowercased(), sec.count >= 3, lowerSub.contains(sec) {
            score += 25
        } else if singleVideoInDir {
            score += 20
        }

        guard score > 0 else { return 0 }

        // Language preference bonus: Bilingual Chinese > Simplified > Traditional > English
        if lowerSub.contains("简英") || lowerSub.contains("双语") || lowerSub.contains("chs&eng") || lowerSub.contains("zh-hans&en") {
            score += 18
        } else if lowerSub.contains("chs") || lowerSub.contains(".sc.") || lowerSub.contains("简体") || lowerSub.contains("zh-hans") || lowerSub.contains("zh-cn") {
            score += 14
        } else if lowerSub.contains("cht") || lowerSub.contains(".tc.") || lowerSub.contains("繁体") || lowerSub.contains("zh-hant") {
            score += 11
        } else if lowerSub.contains(".zh.") || lowerSub.contains("chi") || lowerSub.contains("中字") {
            score += 10
        } else if lowerSub.contains("eng") || lowerSub.contains(".en.") {
            score += 5
        }

        // Prefer styled ASS/SSA slightly over plain SRT when tied
        if lowerSub.hasSuffix(".ass") || lowerSub.hasSuffix(".ssa") {
            score += 2
        }
        return score
    }

    // MARK: - OpenSubtitles MovieHash (64-bit, reads only first + last 64 KB!)

    static func computeOpenSubtitlesHash(reader: RandomAccessByteReader) -> String? {
        let chunkSize = 65536
        let fileSize = reader.totalSize
        guard fileSize >= Int64(chunkSize * 2),
              let head = reader.read(at: 0, count: chunkSize), head.count == chunkSize,
              let tail = reader.read(at: fileSize - Int64(chunkSize), count: chunkSize), tail.count == chunkSize else {
            return nil
        }

        var hash = UInt64(bitPattern: fileSize)
        func accumulate(_ data: Data) {
            data.withUnsafeBytes { raw in
                let words = raw.bindMemory(to: UInt64.self)
                for w in words {
                    hash = hash &+ UInt64(littleEndian: w)
                }
            }
        }
        accumulate(head)
        accumulate(tail)
        return String(format: "%016llx", hash)
    }

    static func computeMovieHash(item: MediaItem, access: RemoteSourceAccess?, isPrivate: Bool = false) -> String? {
        guard let access,
              let reader = access.makeByteReader(relativePath: item.relativePath, knownFileSize: item.fileSize > 0 ? item.fileSize : nil, isPrivate: isPrivate) else {
            return nil
        }
        return computeOpenSubtitlesHash(reader: reader)
    }

    // MARK: - Online Search (OpenSubtitles REST API v1 + Assrt 伪射手)

    static func searchOnline(
        query: String,
        item: MediaItem,
        movieHash: String?
    ) async throws -> [OnlineSubtitleCandidate] {
        let osKey = openSubtitlesAPIKey
        let assrtKey = assrtToken
        if osKey.isEmpty && assrtKey.isEmpty {
            throw SubtitleServiceError.missingAPIKeys
        }

        var all: [OnlineSubtitleCandidate] = []
        var lastError: Error?

        if !osKey.isEmpty {
            do {
                let osResults = try await searchOpenSubtitles(apiKey: osKey, query: query, item: item, movieHash: movieHash)
                all.append(contentsOf: osResults)
            } catch {
                lastError = error
            }
        }

        if !assrtKey.isEmpty {
            do {
                let assrtResults = try await searchAssrt(token: assrtKey, query: query)
                all.append(contentsOf: assrtResults)
            } catch {
                lastError = error
            }
        }

        if all.isEmpty, let lastError {
            throw lastError
        }

        return all.sorted { a, b in
            if a.isHashMatch != b.isHashMatch { return a.isHashMatch }
            return a.downloadCount > b.downloadCount
        }
    }

    private static func searchOpenSubtitles(
        apiKey: String,
        query: String,
        item: MediaItem,
        movieHash: String?
    ) async throws -> [OnlineSubtitleCandidate] {
        var comps = URLComponents(string: "https://api.opensubtitles.com/api/v1/subtitles")!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "languages", value: "zh-cn,zh-tw,en")
        ]
        if let movieHash, !movieHash.isEmpty {
            items.append(URLQueryItem(name: "moviehash", value: movieHash))
        }
        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            items.append(URLQueryItem(name: "query", value: query))
        }
        if item.mediaKind == .episode, let s = item.seasonNumber, let e = item.episodeNumber {
            items.append(URLQueryItem(name: "season_number", value: "\(s)"))
            items.append(URLQueryItem(name: "episode_number", value: "\(e)"))
        }
        comps.queryItems = items

        var req = URLRequest(url: comps.url!)
        req.setValue(apiKey, forHTTPHeaderField: "Api-Key")
        req.setValue("Lumina v\(AppVersions.appVersion)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 15

        let (data, resp) = try await ephemeralSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw SubtitleServiceError.networkFailed("OpenSubtitles HTTP \(code)")
        }

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            return []
        }

        var results: [OnlineSubtitleCandidate] = []
        for entry in list.prefix(20) {
            guard let attrs = entry["attributes"] as? [String: Any],
                  let files = attrs["files"] as? [[String: Any]],
                  let firstFile = files.first,
                  let fileId = firstFile["file_id"] as? Int else { continue }

            let fileName = (firstFile["file_name"] as? String)
                ?? (attrs["release"] as? String)
                ?? "subtitle.srt"
            let lang = (attrs["language"] as? String) ?? "unknown"
            let downloads = (attrs["download_count"] as? Int) ?? 0
            let hashMatch = (attrs["moviehash_match"] as? Bool) ?? false
            let ext = URL(fileURLWithPath: fileName).pathExtension.uppercased()

            results.append(OnlineSubtitleCandidate(
                id: "os-\(fileId)",
                provider: "OpenSubtitles",
                title: fileName,
                language: lang.uppercased(),
                format: ext.isEmpty ? "SRT" : ext,
                downloadCount: downloads,
                isHashMatch: hashMatch,
                fileId: fileId,
                assrtId: nil,
                directDownloadURL: nil
            ))
        }
        return results
    }

    private static func searchAssrt(token: String, query: String) async throws -> [OnlineSubtitleCandidate] {
        var comps = URLComponents(string: "https://api.assrt.net/v1/sub/search")!
        comps.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "cnt", value: "15")
        ]
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = 15

        let (data, resp) = try await ephemeralSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw SubtitleServiceError.networkFailed("伪射手 HTTP \(code)")
        }

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let subObj = root["sub"] as? [String: Any],
              let list = subObj["subs"] as? [[String: Any]] else {
            return []
        }

        return list.compactMap { entry -> OnlineSubtitleCandidate? in
            guard let id = entry["id"] as? Int else { return nil }
            let title = (entry["native_name"] as? String) ?? (entry["videoname"] as? String) ?? "字幕 #\(id)"
            let subtype = (entry["subtype"] as? String) ?? "SRT/ASS"
            let langDesc = ((entry["lang"] as? [String: Any])?["desc"] as? String) ?? "中文"
            let vote = (entry["vote_score"] as? Int) ?? 0
            return OnlineSubtitleCandidate(
                id: "assrt-\(id)",
                provider: "伪射手",
                title: title,
                language: langDesc,
                format: subtype.uppercased(),
                downloadCount: vote,
                isHashMatch: false,
                fileId: nil,
                assrtId: id,
                directDownloadURL: nil
            )
        }
    }

    /// Downloads a selected online subtitle, extracts if zipped, normalizes to UTF-8,
    /// persists to local Subtitles/<itemId>/, and records it in SQLite.
    static func downloadAndInstall(candidate: OnlineSubtitleCandidate, for item: MediaItem) async throws -> SavedSubtitle {
        let downloadURL: URL
        var suggestedFileName = candidate.title

        if let fileId = candidate.fileId {
            let apiKey = openSubtitlesAPIKey
            guard !apiKey.isEmpty else { throw SubtitleServiceError.missingAPIKeys }
            var req = URLRequest(url: URL(string: "https://api.opensubtitles.com/api/v1/download")!)
            req.httpMethod = "POST"
            req.setValue(apiKey, forHTTPHeaderField: "Api-Key")
            req.setValue("Lumina v\(AppVersions.appVersion)", forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["file_id": fileId])

            let (data, resp) = try await ephemeralSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let link = json["link"] as? String,
                  let url = URL(string: link) else {
                throw SubtitleServiceError.downloadFailed("OpenSubtitles 未返回下载链接（可能超出今日免费配额）")
            }
            if let fn = json["file_name"] as? String, !fn.isEmpty { suggestedFileName = fn }
            downloadURL = url
        } else if let assrtId = candidate.assrtId {
            let token = assrtToken
            guard !token.isEmpty else { throw SubtitleServiceError.missingAPIKeys }
            var comps = URLComponents(string: "https://api.assrt.net/v1/sub/detail")!
            comps.queryItems = [
                URLQueryItem(name: "token", value: token),
                URLQueryItem(name: "id", value: "\(assrtId)")
            ]
            let (data, _) = try await ephemeralSession.data(from: comps.url!)
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sub = root["sub"] as? [String: Any],
                  let subs = sub["subs"] as? [[String: Any]],
                  let first = subs.first,
                  let urlStr = first["url"] as? String,
                  let url = URL(string: urlStr) else {
                throw SubtitleServiceError.downloadFailed("伪射手详情未返回下载链接")
            }
            if let fn = first["filename"] as? String, !fn.isEmpty { suggestedFileName = fn }
            downloadURL = url
        } else if let direct = candidate.directDownloadURL, let url = URL(string: direct) {
            downloadURL = url
        } else {
            throw SubtitleServiceError.downloadFailed("缺少下载地址")
        }

        let (rawBytes, _) = try await ephemeralSession.data(from: downloadURL)
        return try installSubtitleBytes(
            rawBytes,
            suggestedFileName: suggestedFileName,
            language: candidate.language,
            provider: candidate.provider,
            for: item
        )
    }

    /// Saves a downloaded or user-imported subtitle (handles .zip archives automatically and converts to UTF-8).
    static func installSubtitleBytes(
        _ rawBytes: Data,
        suggestedFileName: String,
        language: String,
        provider: String,
        for item: MediaItem,
        database: DatabaseManager = .shared
    ) throws -> SavedSubtitle {
        let itemSubDir = database.subtitlesCacheDirectory
            .appendingPathComponent(item.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: itemSubDir, withIntermediateDirectories: true)

        var finalBytes = rawBytes
        var finalName = sanitizeFileName(suggestedFileName)

        // Auto-extract .zip subtitle archive via macOS /usr/bin/unzip
        let isZip = finalName.lowercased().hasSuffix(".zip") || rawBytes.starts(with: [0x50, 0x4B, 0x03, 0x04])
        if isZip {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("lumina-sub-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let zipFile = tmpDir.appendingPathComponent("archive.zip")
            try rawBytes.write(to: zipFile)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            proc.arguments = ["-o", "-q", zipFile.path, "-d", tmpDir.path]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()

            // Pick best subtitle inside archive
            var extracted: [(URL, Int)] = []
            if let enumerator = FileManager.default.enumerator(at: tmpDir, includingPropertiesForKeys: nil) {
                while let u = enumerator.nextObject() as? URL {
                    if FilenameParser.isSubtitleFile(u.lastPathComponent) {
                        let score = scoreSubtitleMatch(subName: u.lastPathComponent, item: item, singleVideoInDir: true)
                        extracted.append((u, score))
                    }
                }
            }
            guard let best = extracted.sorted(by: { $0.1 > $1.1 }).first?.0,
                  let bestData = try? Data(contentsOf: best) else {
                throw SubtitleServiceError.downloadFailed("压缩包中未找到可用的 .srt / .ass 字幕文件")
            }
            finalBytes = bestData
            finalName = sanitizeFileName(best.lastPathComponent)
        }

        if !FilenameParser.isSubtitleFile(finalName) {
            finalName += ".srt"
        }

        let utf8Data = normalizeToUTF8(finalBytes)
        let outURL = itemSubDir.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(finalName)")
        try utf8Data.write(to: outURL, options: .atomic)

        let saved = SavedSubtitle(
            id: UUID(),
            itemId: item.id,
            fileName: finalName,
            localPath: outURL.path,
            language: language,
            provider: provider,
            createdAt: Date()
        )
        database.saveSubtitle(saved)
        return saved
    }

    private static func sanitizeFileName(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let cleaned = base.replacingOccurrences(of: #"[/\\:*?"<>|]"#, with: "_", options: .regularExpression)
        return cleaned.isEmpty ? "subtitle.srt" : cleaned
    }
}
