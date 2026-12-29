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
            return "请在「设置 → 字幕服务」中填写 OpenSubtitles API Key 或伪射手 Token。"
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
    /// and repeated SSD writes when opening a video or serving WebVTT/DLNA SRT tracks (0 SSD writes!).
    struct CachedMemorySubtitle: Sendable {
        let fileName: String
        let ext: String
        let utf8Data: Data
        let embeddedStreamIndex: Int?
        let language: String?
        let isEmbedded: Bool

        init(
            fileName: String,
            ext: String,
            utf8Data: Data,
            embeddedStreamIndex: Int? = nil,
            language: String? = nil
        ) {
            self.fileName = fileName
            self.ext = ext
            self.utf8Data = utf8Data
            self.embeddedStreamIndex = embeddedStreamIndex
            self.language = language
            self.isEmbedded = embeddedStreamIndex != nil
        }
    }

    private struct DiskSubtitleCacheEntry {
        let urls: [URL]
        let expiresAt: Date
    }

    private struct MemorySubtitleCacheEntry {
        let tracks: [CachedMemorySubtitle]
        let probedEmbedded: Bool
        let expiresAt: Date
    }

    private struct EmbeddedPayloadCacheEntry {
        let data: Data
        let expiresAt: Date
    }

    struct CachedAudioTrack: Sendable {
        let index: Int
        let language: String
        let label: String
    }

    private struct AudioTracksCacheEntry {
        let tracks: [CachedAudioTrack]
        let expiresAt: Date
    }

    private static let cacheLock = NSLock()
    private static var diskSubtitleCache: [String: DiskSubtitleCacheEntry] = [:]
    private static var memorySubtitleCache: [String: MemorySubtitleCacheEntry] = [:]
    private static var embeddedPayloadCache: [String: EmbeddedPayloadCacheEntry] = [:]
    private static var audioTracksCache: [String: AudioTracksCacheEntry] = [:]
    private static var activePrivateProbeProcesses: [UUID: Process] = [:]
    private static let audioProbeQueue = DispatchQueue(label: "com.lumina.audio.probe", qos: .utility, attributes: .concurrent)
    private static let audioProbeLimit = DispatchSemaphore(value: 3)
    private static let subtitleCacheTTL: TimeInterval = 300

    static func purgePrivateCache() {
        cacheLock.lock()
        diskSubtitleCache = diskSubtitleCache.filter { !$0.key.hasPrefix("prv:") }
        memorySubtitleCache = memorySubtitleCache.filter { !$0.key.hasPrefix("prv:") }
        embeddedPayloadCache = embeddedPayloadCache.filter { !$0.key.hasPrefix("prv:") }
        audioTracksCache = audioTracksCache.filter { !$0.key.hasPrefix("prv:") }
        let procs = Array(activePrivateProbeProcesses.values)
        activePrivateProbeProcesses.removeAll()
        cacheLock.unlock()
        for p in procs where p.isRunning { p.terminate() }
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
                let embPrefix = key + ":s"
                embeddedPayloadCache = embeddedPayloadCache.filter { !$0.key.hasPrefix(embPrefix) }
                let audioPrefix = key + ":"
                audioTracksCache = audioTracksCache.filter { !$0.key.hasPrefix(audioPrefix) }
            }
        }
    }

    private static func findRemoteSubtitleCandidates(item: MediaItem, access: RemoteSourceAccess) -> [MediaFileEntry] {
        let parentRelDir = (item.relativePath as NSString).deletingLastPathComponent
        guard let sameDirEntries = try? access.listDirectory(relativeDir: parentRelDir) else {
            return []
        }
        let videoCountInDir = sameDirEntries.filter { !$0.isDirectory && FilenameParser.isVideoFile($0.name) }.count

        var candidates: [(entry: MediaFileEntry, score: Int)] = []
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

    /// Pure RAM subtitle discovery & UTF-8 caching for Web Player & DLNA (0 SSD writes, safe for Private Space).
    /// When `inputSource` is provided for a video item, also probes embedded MKV/MP4 text subtitle tracks via ffprobe.
    static func discoverSubtitlesInMemory(
        item: MediaItem,
        access: RemoteSourceAccess?,
        database: DatabaseManager = .shared,
        isPrivate: Bool = false,
        inputSource: String? = nil
    ) -> [CachedMemorySubtitle] {
        let privateGen: UInt64? = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        if isPrivate && privateGen == nil { return [] }

        let wantsEmbedded = inputSource != nil && item.mediaKind != .photo
        let key = (isPrivate ? "prv:" : "pub:") + item.id.uuidString
        let now = Date()
        cacheLock.lock()
        if let hit = memorySubtitleCache[key], hit.expiresAt > now,
           (!wantsEmbedded || hit.probedEmbedded) {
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
                tracks.append(CachedMemorySubtitle(
                    fileName: url.lastPathComponent,
                    ext: url.pathExtension.lowercased(),
                    utf8Data: utf8,
                    language: saved.language.isEmpty ? inferLanguageHint(from: url.lastPathComponent) : saved.language
                ))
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
                    tracks.append(CachedMemorySubtitle(
                        fileName: entry.name,
                        ext: ext,
                        utf8Data: utf8,
                        language: inferLanguageHint(from: entry.name)
                    ))
                    seenNames.insert(entry.name.lowercased())
                }
            }
        }

        // 3. Embedded MKV/MP4 text subtitle tracks (probed via ffprobe, extracted lazily on demand into RAM)
        if let inputSource, item.mediaKind != .photo {
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { return [] }
            let embedded = probeEmbeddedTextSubtitles(inputSource: inputSource)
            tracks.append(contentsOf: embedded)
        }

        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            return []
        }

        cacheLock.lock()
        // Keep cache bounded
        if memorySubtitleCache.count > 64 {
            memorySubtitleCache = memorySubtitleCache.filter { $0.value.expiresAt > now }
        }
        memorySubtitleCache[key] = MemorySubtitleCacheEntry(
            tracks: tracks,
            probedEmbedded: wantsEmbedded,
            expiresAt: now.addingTimeInterval(subtitleCacheTTL)
        )
        cacheLock.unlock()

        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            purgePrivateCache()
            return []
        }
        return tracks
    }

    /// Loads UTF-8 text for a discovered subtitle track strictly in RAM (zero SSD writes).
    /// Sidecar/saved tracks return immediately; embedded MKV/MP4 text tracks are extracted once via ffmpeg pipe and cached in RAM.
    static func loadSubtitleTextInMemory(
        itemId: UUID,
        track: CachedMemorySubtitle,
        inputSource: String?,
        isPrivate: Bool = false,
        privateGen: UInt64? = nil
    ) -> (text: String, ext: String)? {
        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            return nil
        }
        if !track.utf8Data.isEmpty {
            let text = String(data: track.utf8Data, encoding: .utf8) ?? ""
            return text.isEmpty ? nil : (text, track.ext)
        }
        guard let streamIdx = track.embeddedStreamIndex, let inputSource else { return nil }
        let cacheKey = "\(isPrivate ? "prv" : "pub"):\(itemId.uuidString):s\(streamIdx)"
        let now = Date()
        cacheLock.lock()
        if let hit = embeddedPayloadCache[cacheKey], hit.expiresAt > now {
            cacheLock.unlock()
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { return nil }
            let text = String(data: hit.data, encoding: .utf8) ?? ""
            return text.isEmpty ? nil : (text, "srt")
        }
        cacheLock.unlock()

        var args: [String] = [
            "-nostdin", "-hide_banner", "-loglevel", "error",
            "-probesize", "1000000", "-analyzeduration", "1000000"
        ]
        if inputSource.hasPrefix("http://") {
            args += ["-multiple_requests", "0"]
        }
        args += ["-i", inputSource, "-vn", "-an", "-dn", "-map", "0:s:\(streamIdx)", "-f", "srt", "pipe:1"]

        guard let raw = runBoundedProcess(
            executable: FFmpegLocator.ffmpegPath,
            arguments: args,
            timeout: 25.0,
            maxBytes: 4 * 1024 * 1024
        ), !raw.isEmpty else {
            return nil
        }

        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            return nil
        }
        let utf8 = normalizeToUTF8(raw)
        cacheLock.lock()
        if embeddedPayloadCache.count > 48 {
            embeddedPayloadCache = embeddedPayloadCache.filter { $0.value.expiresAt > now }
        }
        embeddedPayloadCache[cacheKey] = EmbeddedPayloadCacheEntry(data: utf8, expiresAt: now.addingTimeInterval(subtitleCacheTTL))
        cacheLock.unlock()

        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            purgePrivateCache()
            return nil
        }
        let text = String(data: utf8, encoding: .utf8) ?? ""
        return text.isEmpty ? nil : (text, "srt")
    }

    private static let supportedEmbeddedTextCodecs: Set<String> = [
        "subrip", "srt", "ass", "ssa", "webvtt", "mov_text", "text", "utf8"
    ]

    static func discoverAudioTracksInMemory(
        itemId: UUID,
        fingerprint: String,
        input: String,
        isPrivate: Bool = false,
        privateGen: UInt64? = nil
    ) async -> [[String: Any]] {
        if isPrivate, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            return []
        }
        let cacheKey = "\(isPrivate ? "prv" : "pub"):\(itemId.uuidString):\(fingerprint)"
        let now = Date()
        let cachedHit: [CachedAudioTrack]? = cacheLock.withLock {
            guard let hit = audioTracksCache[cacheKey], hit.expiresAt > now else { return nil }
            return hit.tracks
        }
        if let cachedHit {
            if isPrivate, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                return []
            }
            return cachedHit.map { ["index": $0.index, "language": $0.language, "label": $0.label] }
        }

        // Run off Swift Concurrency's cooperative pool on a bounded GCD queue so slow NAS probes never starve HTTP routes.
        let probed: [CachedAudioTrack] = await withCheckedContinuation { continuation in
            audioProbeQueue.async {
                audioProbeLimit.wait()
                defer { audioProbeLimit.signal() }
                if isPrivate, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                    continuation.resume(returning: [])
                    return
                }
                let tracks = probeAudioTracks(input: input, isPrivate: isPrivate, privateGen: privateGen)
                continuation.resume(returning: tracks)
            }
        }

        if isPrivate, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            return []
        }
        if !probed.isEmpty {
            let storeNow = Date()
            cacheLock.withLock {
                if audioTracksCache.count > 64 {
                    audioTracksCache = audioTracksCache.filter { $0.value.expiresAt > storeNow }
                }
                audioTracksCache[cacheKey] = AudioTracksCacheEntry(
                    tracks: probed,
                    expiresAt: storeNow.addingTimeInterval(subtitleCacheTTL)
                )
            }
            if isPrivate, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                purgePrivateCache()
                return []
            }
        }
        return probed.map { ["index": $0.index, "language": $0.language, "label": $0.label] }
    }

    static func audioTracks(input: String) -> [[String: Any]] {
        probeAudioTracks(input: input, isPrivate: false, privateGen: nil)
            .map { ["index": $0.index, "language": $0.language, "label": $0.label] }
    }

    private static func probeAudioTracks(input: String, isPrivate: Bool, privateGen: UInt64?) -> [CachedAudioTrack] {
        var args = [
            "-v", "error",
            "-probesize", "1000000",
            "-analyzeduration", "1000000",
            "-select_streams", "a",
            "-show_entries", "stream=codec_name:stream_tags=language,title",
            "-of", "json"
        ]
        if input.hasPrefix("http://") { args += ["-multiple_requests", "0"] }
        args.append(input)
        guard let data = runBoundedProcess(executable: FFmpegLocator.ffprobePath, arguments: args,
                                           timeout: 6, maxBytes: 512 * 1024,
                                           trackPrivate: isPrivate, privateGen: privateGen),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]] else { return [] }
        return streams.prefix(64).enumerated().map { index, stream in
            var rawLang = ""
            var rawTitle = ""
            if let tags = stream["tags"] as? [String: Any] {
                for (k, v) in tags {
                    let lk = k.lowercased()
                    if lk == "language", let s = v as? String {
                        rawLang = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if lk == "title", let s = v as? String {
                        rawTitle = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
            let cleanRawLang = rawLang.lowercased() == "und" ? "" : rawLang
            let normalizedLang = normalizeLangHint(language: cleanRawLang, title: rawTitle) ?? cleanRawLang.lowercased()
            let finalLang = normalizedLang == "und" ? "" : normalizedLang
            let codec = (stream["codec_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parts = [rawTitle, cleanRawLang, codec].filter { !$0.isEmpty && $0.lowercased() != "und" }
            let label = (["音轨 \(index + 1)"] + parts).joined(separator: " · ")
            return CachedAudioTrack(index: index, language: finalLang, label: label)
        }
    }

    private static func probeEmbeddedTextSubtitles(inputSource: String) -> [CachedMemorySubtitle] {
        var args: [String] = [
            "-v", "error",
            "-probesize", "1000000",
            "-analyzeduration", "1000000",
            "-select_streams", "s",
            "-show_entries", "stream=index,codec_name:stream_tags=language,title",
            "-of", "json"
        ]
        if inputSource.hasPrefix("http://") {
            args += ["-multiple_requests", "0"]
        }
        args.append(inputSource)

        guard let data = runBoundedProcess(
            executable: FFmpegLocator.ffprobePath,
            arguments: args,
            timeout: 5.0,
            maxBytes: 512 * 1024
        ),
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let streams = obj["streams"] as? [[String: Any]] else {
            return []
        }

        var indexed: [(priority: Int, order: Int, track: CachedMemorySubtitle)] = []
        for (subOrder, stream) in streams.enumerated() {
            let codec = (stream["codec_name"] as? String)?.lowercased() ?? ""
            guard supportedEmbeddedTextCodecs.contains(codec) else { continue }
            let tags = stream["tags"] as? [String: Any]
            let rawLang = (tags?["language"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawTitle = (tags?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label = formatEmbeddedSubtitleLabel(language: rawLang, title: rawTitle, order: subOrder)
            let langHint = normalizeLangHint(language: rawLang, title: rawTitle)
            let priority = (langHint == "zh") ? 0 : (langHint == "en" ? 1 : 2)
            let track = CachedMemorySubtitle(
                fileName: label,
                ext: "srt",
                utf8Data: Data(),
                embeddedStreamIndex: subOrder,
                language: langHint
            )
            indexed.append((priority, subOrder, track))
        }
        return indexed
            .sorted { $0.priority != $1.priority ? $0.priority < $1.priority : $0.order < $1.order }
            .prefix(8)
            .map(\.track)
    }

    private static func normalizeLangHint(language: String, title: String) -> String? {
        let joined = (language + " " + title).lowercased()
        if joined.contains("chi") || joined.contains("zho") || joined.contains("zh")
            || joined.contains("chs") || joined.contains("cht") || joined.contains("简")
            || joined.contains("繁") || joined.contains("中") || joined.contains("chinese") {
            return "zh"
        }
        if joined.contains("eng") || language.lowercased() == "en" || joined.contains("english") || joined.contains("英") {
            return "en"
        }
        if joined.contains("jpn") || language.lowercased() == "ja" || joined.contains("日") {
            return "ja"
        }
        if joined.contains("kor") || language.lowercased() == "ko" || joined.contains("韩") {
            return "ko"
        }
        return language.isEmpty ? nil : language.lowercased()
    }

    private static func inferLanguageHint(from fileName: String) -> String? {
        normalizeLangHint(language: "", title: fileName)
    }

    private static func formatEmbeddedSubtitleLabel(language: String, title: String, order: Int) -> String {
        let lowerLang = language.lowercased()
        let langName: String
        switch lowerLang {
        case "chs", "zh-cn", "zh-hans", "sc": langName = "简体中文"
        case "cht", "zh-tw", "zh-hk", "zh-hant", "tc": langName = "繁体中文"
        case "chi", "zho", "zh": langName = "中文"
        case "eng", "en": langName = "英文"
        case "jpn", "ja": langName = "日语"
        case "kor", "ko": langName = "韩语"
        case "fre", "fra", "fr": langName = "法语"
        case "ger", "deu", "de": langName = "德语"
        case "spa", "es": langName = "西班牙语"
        case "und", "": langName = ""
        default: langName = language.uppercased()
        }

        let cleanTitle = String(title.prefix(36))
        if !cleanTitle.isEmpty {
            if !langName.isEmpty && !cleanTitle.localizedCaseInsensitiveContains(langName) &&
                !(langName == "中文" && (cleanTitle.contains("简") || cleanTitle.contains("繁") || cleanTitle.contains("中"))) {
                return "内封 · \(langName) (\(cleanTitle))"
            }
            return "内封 · \(cleanTitle)"
        }
        if !langName.isEmpty {
            return "内封 · \(langName)"
        }
        return "内封字幕 #\(order + 1)"
    }

    /// Converts SRT / WebVTT / ASS / SSA text into clean UTF-8 SRT for DLNA receivers (e.g. Lebo Cast).
    static func convertToSRT(_ text: String, ext: String) -> String {
        var normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lowerExt = ext.lowercased()
        let trimmedHead = normalized.trimmingCharacters(in: .whitespacesAndNewlines)

        if lowerExt == "ass" || lowerExt == "ssa" {
            var cues: [String] = []
            var seq = 1
            for line in normalized.components(separatedBy: "\n") where line.hasPrefix("Dialogue:") {
                let payload = String(line.dropFirst("Dialogue:".count))
                let fields = payload.split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false).map(String.init)
                guard fields.count == 10 else { continue }
                let start = normalizeASSTimeToSRT(fields[1].trimmingCharacters(in: .whitespaces))
                let end = normalizeASSTimeToSRT(fields[2].trimmingCharacters(in: .whitespaces))
                let body = fields[9]
                    .replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: "\\N", with: "\n")
                    .replacingOccurrences(of: "\\n", with: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty {
                    cues.append("\(seq)\n\(start) --> \(end)\n\(body)")
                    seq += 1
                }
            }
            return cues.joined(separator: "\n\n") + (cues.isEmpty ? "" : "\n")
        }

        if lowerExt == "vtt" || trimmedHead.hasPrefix("WEBVTT") {
            let blocks = normalized.components(separatedBy: "\n\n")
            var cues: [String] = []
            var seq = 1
            for (idx, block) in blocks.enumerated() {
                let t = block.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty { continue }
                if idx == 0 && t.hasPrefix("WEBVTT") { continue }
                if t.hasPrefix("NOTE") || t.hasPrefix("STYLE") || t.hasPrefix("REGION") { continue }
                let lines = t.components(separatedBy: "\n")
                guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
                let parts = lines[arrowIdx].components(separatedBy: "-->")
                guard parts.count == 2 else { continue }
                let start = normalizeVTTTimeToSRT(parts[0].trimmingCharacters(in: .whitespaces))
                let endToken = parts[1].trimmingCharacters(in: .whitespaces).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                let end = normalizeVTTTimeToSRT(endToken)
                let bodyLines = lines[(arrowIdx + 1)...].joined(separator: "\n")
                    .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !bodyLines.isEmpty {
                    cues.append("\(seq)\n\(start) --> \(end)\n\(bodyLines)")
                    seq += 1
                }
            }
            return cues.joined(separator: "\n\n") + (cues.isEmpty ? "" : "\n")
        }

        // Standard SRT: normalize dot milliseconds to comma milliseconds if present
        normalized = normalized.replacingOccurrences(
            of: #"(\d{2}:\d{2}:\d{2})\.(\d{3})"#,
            with: "$1,$2",
            options: .regularExpression
        )
        return normalized
    }

    private static func normalizeASSTimeToSRT(_ t: String) -> String {
        let parts = t.split(separator: ":")
        guard parts.count == 3 else { return "00:00:00,000" }
        let h = String(format: "%02d", Int(parts[0]) ?? 0)
        let m = String(format: "%02d", Int(parts[1]) ?? 0)
        let secParts = parts[2].split(separator: ".")
        let s = String(format: "%02d", Int(secParts.first ?? "0") ?? 0)
        let cs = secParts.count > 1 ? String(secParts[1]).padding(toLength: 3, withPad: "0", startingAt: 0) : "000"
        return "\(h):\(m):\(s),\(cs)"
    }

    private static func normalizeVTTTimeToSRT(_ t: String) -> String {
        let clean = t.replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":")
        let h: Int
        let m: Int
        let sRaw: String
        if parts.count == 3 {
            h = Int(parts[0]) ?? 0
            m = Int(parts[1]) ?? 0
            sRaw = String(parts[2])
        } else if parts.count == 2 {
            h = 0
            m = Int(parts[0]) ?? 0
            sRaw = String(parts[1])
        } else {
            return "00:00:00,000"
        }
        let secParts = sRaw.split(separator: ".")
        let s = Int(secParts.first ?? "0") ?? 0
        let ms = secParts.count > 1 ? String(secParts[1].prefix(3)).padding(toLength: 3, withPad: "0", startingAt: 0) : "000"
        return String(format: "%02d:%02d:%02d,%@", h, m, s, ms)
    }

    private static func runBoundedProcess(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        maxBytes: Int,
        trackPrivate: Bool = false,
        privateGen: UInt64? = nil
    ) -> Data? {
        if trackPrivate, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            return nil
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let sem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in sem.signal() }

        let procId = UUID()
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            return nil
        }
        if trackPrivate {
            cacheLock.lock()
            activePrivateProbeProcesses[procId] = process
            cacheLock.unlock()
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                if process.isRunning { process.terminate() }
            }
        }
        defer {
            if trackPrivate {
                cacheLock.lock()
                activePrivateProbeProcesses.removeValue(forKey: procId)
                cacheLock.unlock()
            }
        }

        let overflow = AtomicFlag()
        var outData = Data()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let handle = stdoutPipe.fileHandleForReading
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                if outData.count + chunk.count > maxBytes {
                    overflow.set()
                    process.terminate()
                    break
                }
                outData.append(chunk)
            }
            readGroup.leave()
        }

        if sem.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = sem.wait(timeout: .now() + 2)
            return nil
        }
        readGroup.wait()

        guard !overflow.isSet, process.terminationStatus == 0 else {
            return nil
        }
        return outData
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
