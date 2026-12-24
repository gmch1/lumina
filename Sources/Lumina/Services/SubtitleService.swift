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
            return "尚未配置在线字幕源 API Key（请在「设置 ⌘,」中填入 OpenSubtitles API Key 或 伪射手 Token）"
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

    private static let subtitleSubdirs = ["Subs", "Subtitles", "subs", "subtitles", "字幕"]

    static func discoverSidecarSubtitles(item: MediaItem, source: MediaSource, smbConfig: SMBConfig?) -> [URL] {
        // 1. Saved local subtitles previously downloaded or imported for this item
        var results: [URL] = DatabaseManager.shared.fetchSavedSubtitles(itemId: item.id).map {
            URL(fileURLWithPath: $0.localPath)
        }

        let itemSubDir = DatabaseManager.shared.subtitlesCacheDirectory
            .appendingPathComponent(item.id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: itemSubDir, withIntermediateDirectories: true)

        switch source.kind {
        case .local:
            guard let base = source.localPath else { return results }
            let videoURL = URL(fileURLWithPath: base).appendingPathComponent(item.relativePath)
            let parentDir = videoURL.deletingLastPathComponent()

            var candidates: [(url: URL, score: Int)] = []
            let sameDirFiles = (try? FileManager.default.contentsOfDirectory(at: parentDir, includingPropertiesForKeys: nil)) ?? []
            let videoCountInDir = sameDirFiles.filter { FilenameParser.isVideoFile($0.lastPathComponent) }.count

            for url in sameDirFiles where FilenameParser.isSubtitleFile(url.lastPathComponent) {
                let s = scoreSubtitleMatch(subName: url.lastPathComponent, item: item, singleVideoInDir: videoCountInDir == 1)
                if s > 0 { candidates.append((url, s)) }
            }

            // Also scan Subs/ Subtitles/ 字幕/ subdirectories
            for subFolder in subtitleSubdirs {
                let subDirURL = parentDir.appendingPathComponent(subFolder)
                if let subFiles = try? FileManager.default.contentsOfDirectory(at: subDirURL, includingPropertiesForKeys: nil) {
                    for url in subFiles where FilenameParser.isSubtitleFile(url.lastPathComponent) {
                        let s = scoreSubtitleMatch(subName: url.lastPathComponent, item: item, singleVideoInDir: videoCountInDir == 1)
                        if s > 0 { candidates.append((url, s - 2)) }
                    }
                }
            }

            let sorted = candidates.sorted { $0.score > $1.score }.prefix(6)
            for (url, _) in sorted {
                if let raw = try? Data(contentsOf: url) {
                    let normalized = normalizeToUTF8(raw)
                    let cached = itemSubDir.appendingPathComponent("local-\(url.lastPathComponent)")
                    if (try? normalized.write(to: cached, options: .atomic)) != nil, !results.contains(cached) {
                        results.append(cached)
                    }
                }
            }

        case .smb:
            guard let config = smbConfig else { return results }
            let parentRelDir = (item.relativePath as NSString).deletingLastPathComponent
            guard let sameDirEntries = try? SMBClient.listDirectory(config, relativeDir: parentRelDir) else {
                return results
            }
            let videoCountInDir = sameDirEntries.filter { !$0.isDirectory && FilenameParser.isVideoFile($0.name) }.count

            var candidates: [(entry: SMBFileEntry, score: Int)] = []
            for entry in sameDirEntries where !entry.isDirectory && FilenameParser.isSubtitleFile(entry.name) {
                let s = scoreSubtitleMatch(subName: entry.name, item: item, singleVideoInDir: videoCountInDir == 1)
                if s > 0 { candidates.append((entry, s)) }
            }

            // Also check Subs/ Subtitles/ 字幕/ folders on NAS
            let subDirNames = Set(sameDirEntries.filter(\.isDirectory).map(\.name))
            for folder in subtitleSubdirs where subDirNames.contains(folder) {
                let subRelDir = parentRelDir.isEmpty ? folder : "\(parentRelDir)/\(folder)"
                if let nested = try? SMBClient.listDirectory(config, relativeDir: subRelDir) {
                    for entry in nested where !entry.isDirectory && FilenameParser.isSubtitleFile(entry.name) {
                        let s = scoreSubtitleMatch(subName: entry.name, item: item, singleVideoInDir: videoCountInDir == 1)
                        if s > 0 { candidates.append((entry, s - 2)) }
                    }
                }
            }

            for (entry, _) in candidates.sorted(by: { $0.score > $1.score }).prefix(6) {
                if let raw = try? SMBClient.readSmallFile(config, relativePath: entry.relativePath) {
                    let normalized = normalizeToUTF8(raw)
                    let cached = itemSubDir.appendingPathComponent("smb-\(entry.name)")
                    if (try? normalized.write(to: cached, options: .atomic)) != nil, !results.contains(cached) {
                        results.append(cached)
                    }
                }
            }
        }

        return results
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

    static func computeMovieHash(item: MediaItem, source: MediaSource, smbConfig: SMBConfig?) -> String? {
        switch source.kind {
        case .local:
            guard let base = source.localPath else { return nil }
            let path = URL(fileURLWithPath: base).appendingPathComponent(item.relativePath).path
            guard let reader = LocalFileByteReader(path: path) else { return nil }
            return computeOpenSubtitlesHash(reader: reader)
        case .smb:
            guard let cfg = smbConfig,
                  let reader = SMBFileByteReader(config: cfg, relativePath: item.relativePath) else {
                return nil
            }
            return computeOpenSubtitlesHash(reader: reader)
        }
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

        let (data, resp) = try await URLSession.shared.data(for: req)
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

        let (data, resp) = try await URLSession.shared.data(for: req)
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

            let (data, resp) = try await URLSession.shared.data(for: req)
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
            let (data, _) = try await URLSession.shared.data(from: comps.url!)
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

        let (rawBytes, _) = try await URLSession.shared.data(from: downloadURL)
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
        for item: MediaItem
    ) throws -> SavedSubtitle {
        let itemSubDir = DatabaseManager.shared.subtitlesCacheDirectory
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
        DatabaseManager.shared.saveSubtitle(saved)
        return saved
    }

    private static func sanitizeFileName(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let cleaned = base.replacingOccurrences(of: #"[/\\:*?"<>|]"#, with: "_", options: .regularExpression)
        return cleaned.isEmpty ? "subtitle.srt" : cleaned
    }
}
