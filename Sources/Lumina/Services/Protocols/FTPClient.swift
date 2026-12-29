import Foundation
import CLibCURL

struct FTPConfig: Sendable {
    let host: String
    let port: Int
    let subpath: String
    let username: String?
    let password: String?
    let useTLS: Bool
    let allowInsecureTLS: Bool

    /// Port 990 uses Implicit FTPS (`ftps://`), while port 21 (or custom port) uses Explicit FTPS (`ftp://` + `CURLUSESSL_ALL`).
    var isImplicitTLS: Bool {
        useTLS && port == 990
    }
}

enum FTPError: LocalizedError {
    case initFailed
    case invalidListing(String)
    case requestFailed(Int, String)
    case fileNotFound(String)

    var errorDescription: String? {
        switch self {
        case .invalidListing(let reason): return reason
        case .initFailed:
            return "无法初始化 FTP/FTPS 客户端"
        case .requestFailed(let code, let msg):
            return ProtocolErrorTranslator.translateFTP(curlCode: code, raw: msg)
        case .fileNotFound(let path):
            return "未找到远程文件或无法获取大小：\(path)"
        }
    }
}

/// Parses UNIX `LIST` and DOS FTP directory listings, accurately preserving spaces & UTF-8 Chinese filenames.
enum FTPListingParser {
    private static let monthMap: [String: Int] = [
        "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
        "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12
    ]

    static func parse(_ listing: String, relativeDir: String) throws -> [MediaFileEntry] {
        var entries: [MediaFileEntry] = []
        let lines = listing.components(separatedBy: CharacterSet.newlines)
        let currentYear = Calendar.current.component(.year, from: Date())

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            guard !line.isEmpty else { continue }
            if line.hasPrefix("total "), Int(line.dropFirst(6).trimmingCharacters(in: .whitespaces)) != nil { continue }
            guard let entry = parseUnixLine(line, relativeDir: relativeDir, currentYear: currentYear)
                    ?? parseDosLine(line, relativeDir: relativeDir) else {
                throw FTPError.invalidListing("无法识别 FTP 目录格式，已保留原有索引")
            }
            let name = entry.name
            if name == "." || name == ".." || name.hasPrefix("._") || name == ".DS_Store"
                || DownloadCompletenessDetector.isIgnoredDirectory(name) { continue }
            guard !name.isEmpty, !name.contains("/"), !name.contains("\u{0}") else {
                throw FTPError.invalidListing("FTP 文件名无效，已保留原有索引")
            }
            entries.append(entry)
        }
        return entries
    }

    private static func parseUnixLine(_ line: String, relativeDir: String, currentYear: Int) -> MediaFileEntry? {
        guard let first = line.first, ["-", "d", "l"].contains(first) else { return nil }
        // Split only the first 8 whitespace-delimited columns so spaces inside filenames remain intact!
        // Example: "drwx------   1 994      1004              816 Aug 14 17:12 【高清影视之家发布 www.HDBTHD.com】戏台..."
        let chars = Array(line)
        var tokens: [String] = []
        var idx = 0
        let count = chars.count

        while idx < count && tokens.count < 8 {
            while idx < count && (chars[idx] == " " || chars[idx] == "\t") { idx += 1 }
            let start = idx
            while idx < count && chars[idx] != " " && chars[idx] != "\t" { idx += 1 }
            if start < idx {
                tokens.append(String(chars[start..<idx]))
            }
        }
        guard tokens.count == 8 else { return nil }

        // Advance past separator whitespace before filename (typically 1 space)
        while idx < count && (chars[idx] == " " || chars[idx] == "\t") { idx += 1 }
        guard idx < count else { return nil }

        var name = String(chars[idx..<count])
        if first == "l", let arrow = name.range(of: " -> ") {
            name = String(name[..<arrow.lowerBound])
        }

        let isDir = (first == "d")
        guard let size = Int64(tokens[4]), size >= 0 else { return nil }
        guard let modDate = parseUnixDate(monthStr: tokens[5], dayStr: tokens[6], timeOrYear: tokens[7], currentYear: currentYear) else { return nil }
        let relPath = relativeDir.isEmpty ? name : "\(relativeDir)/\(name)"

        return MediaFileEntry(
            relativePath: relPath,
            name: name,
            isDirectory: isDir,
            size: size,
            modifiedAt: modDate
        )
    }

    private static func parseDosLine(_ line: String, relativeDir: String) -> MediaFileEntry? {
        // Example: "08-14-26  05:12PM       <DIR>          Movies Folder"
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 20, trimmed.first?.isNumber == true else { return nil }
        let parts = trimmed.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 4 else { return nil }
        let sizeOrDir = String(parts[2])
        let name = String(parts[3]).trimmingCharacters(in: .whitespaces)
        let isDir = sizeOrDir.uppercased() == "<DIR>"
        guard let size = isDir ? 0 : Int64(sizeOrDir), size >= 0 else { return nil }
        let date = String(parts[0]) + " " + String(parts[1])
        guard let modified = dosDates.lazy.compactMap({ $0.date(from: date) }).first else { return nil }
        let relPath = relativeDir.isEmpty ? name : "\(relativeDir)/\(name)"
        return MediaFileEntry(relativePath: relPath, name: name, isDirectory: isDir, size: size, modifiedAt: modified)
    }

    private static let dosDates = ["MM-dd-yy hh:mma", "MM-dd-yyyy hh:mma"].map { format in
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = format
        return parser
    }

    private static func parseUnixDate(monthStr: String, dayStr: String, timeOrYear: String, currentYear: Int) -> Date? {
        guard let month = monthMap[monthStr.lowercased()], let day = Int(dayStr), (1...31).contains(day) else { return nil }
        let calendar = Calendar.current
        var parts = DateComponents(month: month, day: day)
        if timeOrYear.contains(":") {
            let hm = timeOrYear.split(separator: ":")
            guard hm.count == 2, let hour = Int(hm[0]), let minute = Int(hm[1]),
                  (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            parts.year = currentYear
            parts.hour = hour
            parts.minute = minute
            if let date = calendar.date(from: parts), date.timeIntervalSinceNow > 86400 {
                parts.year = currentYear - 1
            }
        } else {
            guard let year = Int(timeOrYear), year > 0 else { return nil }
            parts.year = year
        }
        return calendar.date(from: parts)
    }
}

private final class CurlBufferBox {
    var data = Data()
    var maxBytes: Int?
}

private final class CurlStreamBox {
    let onChunk: (Data) -> Bool
    var aborted = false

    init(onChunk: @escaping (Data) -> Bool) {
        self.onChunk = onChunk
    }
}

private let luminaCurlBufferWriteCallback: lumina_curl_write_cb = { ptr, size, nmemb, userdata in
    guard let ptr, let userdata else { return 0 }
    let byteCount = size * nmemb
    let box = Unmanaged<CurlBufferBox>.fromOpaque(userdata).takeUnretainedValue()
    if let limit = box.maxBytes, box.data.count >= limit {
        return 0 // Stop early once we have enough bytes
    }
    let toCopy: Int
    if let limit = box.maxBytes {
        toCopy = min(byteCount, limit - box.data.count)
    } else {
        toCopy = byteCount
    }
    box.data.append(UnsafeBufferPointer(start: ptr, count: toCopy).withMemoryRebound(to: UInt8.self) { Data($0) })
    return toCopy == byteCount ? byteCount : 0
}

private let luminaCurlStreamWriteCallback: lumina_curl_write_cb = { ptr, size, nmemb, userdata in
    guard let ptr, let userdata else { return 0 }
    let byteCount = size * nmemb
    let box = Unmanaged<CurlStreamBox>.fromOpaque(userdata).takeUnretainedValue()
    if box.aborted { return 0 }
    let chunk = UnsafeRawBufferPointer(start: ptr, count: byteCount)
    let shouldContinue = box.onChunk(Data(chunk))
    if !shouldContinue {
        box.aborted = true
        return 0
    }
    return byteCount
}

private let luminaCurlDiscardCallback: lumina_curl_write_cb = { _, size, nmemb, _ in
    size * nmemb
}

/// Pure user-space FTP & FTPS (Explicit & Implicit TLS) reader backed by macOS system `libcurl`.
final class FTPReadHandle {
    let config: FTPConfig
    let fileURLString: String
    let fileSize: Int64

    init(config: FTPConfig, relativePath: String, knownFileSize: Int64? = nil) throws {
        FTPClient.ensureGlobalInit()
        self.config = config
        self.fileURLString = FTPClient.buildURLString(config: config, relativePath: relativePath, isDirectory: false)
        if let known = knownFileSize, known > 0 {
            self.fileSize = known
        } else {
            self.fileSize = try FTPClient.probeFileSize(urlString: self.fileURLString, config: config)
        }
    }

    func pread(offset: UInt64, length: Int) throws -> Data {
        guard length > 0, offset < UInt64(max(0, fileSize)) else { return Data() }
        let clampedEnd = min(offset + UInt64(length) - 1, UInt64(max(0, fileSize - 1)))
        let rangeStr = "\(offset)-\(clampedEnd)"
        return try FTPClient.fetchRange(urlString: fileURLString, config: config, range: rangeStr, maxBytes: length)
    }

    /// Streams a continuous byte range `[start, endInclusive]` over a single FTP/FTPS data socket.
    /// Ideal for high-throughput video playback with zero per-chunk reconnect latency.
    func streamRange(start: Int64, endInclusive: Int64, onChunk: @escaping (Data) -> Bool) throws {
        try FTPClient.streamRange(
            urlString: fileURLString,
            config: config,
            start: start,
            endInclusive: endInclusive,
            onChunk: onChunk
        )
    }
}

final class FTPFileByteReader: RandomAccessByteReader {
    private let handle: FTPReadHandle
    var totalSize: Int64 { handle.fileSize }

    init?(config: FTPConfig, relativePath: String, knownFileSize: Int64? = nil) {
        guard let h = try? FTPReadHandle(config: config, relativePath: relativePath, knownFileSize: knownFileSize),
              h.fileSize >= 16 else {
            return nil
        }
        self.handle = h
    }

    func read(at offset: Int64, count: Int) -> Data? {
        guard offset >= 0, offset < totalSize, count > 0 else { return nil }
        let clamped = Int(min(Int64(count), totalSize - offset))
        return try? handle.pread(offset: UInt64(offset), length: clamped)
    }
}

enum FTPClient {
    private static let globalInitOnce: Void = {
        curl_global_init(Int(CURL_GLOBAL_DEFAULT))
    }()

    static func ensureGlobalInit() {
        _ = globalInitOnce
    }

    private static let segmentAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }()

    static func buildURLString(config: FTPConfig, relativePath: String, isDirectory: Bool) -> String {
        let scheme = config.isImplicitTLS ? "ftps" : "ftp"
        let combined = [config.subpath, relativePath]
            .flatMap { $0.split(separator: "/").map(String.init) }
            .filter { !$0.isEmpty }
        let encodedPath: String
        if combined.isEmpty {
            encodedPath = "/"
        } else {
            let segs = combined.map { $0.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? $0 }
            encodedPath = "/" + segs.joined(separator: "/") + (isDirectory ? "/" : "")
        }
        return "\(scheme)://\(config.host):\(config.port)\(encodedPath)"
    }

    private static func makeEasyHandle(urlString: String, config: FTPConfig, timeoutSec: Int = 25) throws -> UnsafeMutableRawPointer {
        ensureGlobalInit()
        guard let curl = curl_easy_init() else {
            throw FTPError.initFailed
        }
        lumina_curl_setopt_str(curl, CURLOPT_URL, urlString)
        lumina_curl_setopt_long(curl, CURLOPT_NOSIGNAL, 1)
        lumina_curl_setopt_long(curl, CURLOPT_CONNECTTIMEOUT, 12)
        if timeoutSec > 0 {
            lumina_curl_setopt_long(curl, CURLOPT_TIMEOUT, timeoutSec)
        }
        // Bypass system proxies (e.g. Clash) for direct LAN NAS access
        lumina_curl_setopt_str(curl, CURLOPT_PROXY, "")
        lumina_curl_setopt_str(curl, CURLOPT_NOPROXY, "*")

        if let user = config.username, !user.isEmpty {
            lumina_curl_setopt_str(curl, CURLOPT_USERNAME, user)
            if let pass = config.password {
                lumina_curl_setopt_str(curl, CURLOPT_PASSWORD, pass)
            }
        }

        if config.useTLS {
            lumina_curl_setopt_long(curl, CURLOPT_USE_SSL, Int(CURLUSESSL_ALL))
            lumina_curl_setopt_long(curl, CURLOPT_FTPSSLAUTH, Int(CURLFTPAUTH_DEFAULT.rawValue))
            if config.allowInsecureTLS {
                lumina_curl_setopt_long(curl, CURLOPT_SSL_VERIFYPEER, 0)
                lumina_curl_setopt_long(curl, CURLOPT_SSL_VERIFYHOST, 0)
            } else {
                lumina_curl_setopt_long(curl, CURLOPT_SSL_VERIFYPEER, 1)
                lumina_curl_setopt_long(curl, CURLOPT_SSL_VERIFYHOST, 2)
            }
        }
        return curl
    }

    private static func errorMessage(_ code: CURLcode) -> String {
        if let cStr = curl_easy_strerror(code) {
            return String(cString: cStr)
        }
        return "libcurl error \(code.rawValue)"
    }

    static func probeFileSize(urlString: String, config: FTPConfig) throws -> Int64 {
        let curl = try makeEasyHandle(urlString: urlString, config: config, timeoutSec: 15)
        defer { curl_easy_cleanup(curl) }

        lumina_curl_setopt_long(curl, CURLOPT_NOBODY, 1)
        lumina_curl_setopt_writefn(curl, luminaCurlDiscardCallback)
        lumina_curl_setopt_headerfn(curl, luminaCurlDiscardCallback)

        let rc = curl_easy_perform(curl)
        guard rc == CURLE_OK else {
            throw FTPError.requestFailed(Int(rc.rawValue), errorMessage(rc))
        }
        var size: Int64 = -1
        lumina_curl_getinfo_int64(curl, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &size)
        guard size >= 0 else {
            throw FTPError.fileNotFound(urlString)
        }
        return size
    }

    static func fetchRange(urlString: String, config: FTPConfig, range: String, maxBytes: Int? = nil) throws -> Data {
        let curl = try makeEasyHandle(urlString: urlString, config: config, timeoutSec: 30)
        defer { curl_easy_cleanup(curl) }

        let box = CurlBufferBox()
        box.maxBytes = maxBytes
        let ptr = Unmanaged.passUnretained(box).toOpaque()

        lumina_curl_setopt_str(curl, CURLOPT_RANGE, range)
        lumina_curl_setopt_writefn(curl, luminaCurlBufferWriteCallback)
        lumina_curl_setopt_ptr(curl, CURLOPT_WRITEDATA, ptr)

        let rc = curl_easy_perform(curl)
        if rc != CURLE_OK && !(rc == CURLE_WRITE_ERROR && maxBytes != nil && box.data.count >= maxBytes!) {
            throw FTPError.requestFailed(Int(rc.rawValue), errorMessage(rc))
        }
        return box.data
    }

    static func streamRange(
        urlString: String,
        config: FTPConfig,
        start: Int64,
        endInclusive: Int64,
        onChunk: @escaping (Data) -> Bool
    ) throws {
        // No overall transfer timeout for long movies; only stall protection via low-speed limit
        let curl = try makeEasyHandle(urlString: urlString, config: config, timeoutSec: 0)
        defer { curl_easy_cleanup(curl) }

        let box = CurlStreamBox(onChunk: onChunk)
        let ptr = Unmanaged.passUnretained(box).toOpaque()

        lumina_curl_setopt_str(curl, CURLOPT_RANGE, "\(start)-\(endInclusive)")
        lumina_curl_setopt_long(curl, CURLOPT_BUFFERSIZE, 512 * 1024)
        lumina_curl_setopt_long(curl, CURLOPT_LOW_SPEED_LIMIT, 1)
        lumina_curl_setopt_long(curl, CURLOPT_LOW_SPEED_TIME, 30)
        lumina_curl_setopt_writefn(curl, luminaCurlStreamWriteCallback)
        lumina_curl_setopt_ptr(curl, CURLOPT_WRITEDATA, ptr)

        let rc = curl_easy_perform(curl)
        if rc != CURLE_OK && !box.aborted {
            throw FTPError.requestFailed(Int(rc.rawValue), errorMessage(rc))
        }
    }

    static func listDirectory(_ config: FTPConfig, relativeDir: String) throws -> [MediaFileEntry] {
        let urlString = buildURLString(config: config, relativePath: relativeDir, isDirectory: true)
        let curl = try makeEasyHandle(urlString: urlString, config: config, timeoutSec: 20)
        defer { curl_easy_cleanup(curl) }

        let box = CurlBufferBox()
        let ptr = Unmanaged.passUnretained(box).toOpaque()

        lumina_curl_setopt_writefn(curl, luminaCurlBufferWriteCallback)
        lumina_curl_setopt_ptr(curl, CURLOPT_WRITEDATA, ptr)

        let rc = curl_easy_perform(curl)
        guard rc == CURLE_OK else {
            throw FTPError.requestFailed(Int(rc.rawValue), errorMessage(rc))
        }

        guard let listing = String(data: box.data, encoding: .utf8) else { throw FTPError.invalidListing("FTP 目录编码不是 UTF-8") }
        return try FTPListingParser.parse(listing, relativeDir: relativeDir)
    }

    static func testConnection(_ config: FTPConfig) throws -> Int {
        let entries = try listDirectory(config, relativeDir: "")
        return entries.count
    }

    static func listFilesRecursive(_ config: FTPConfig, maxDepth: Int = RemoteDirectoryWalk.depthLimit, onSkipped: ((String) -> Void)? = nil) throws -> [MediaFileEntry] {
        // Reuse a single FTP/FTPS control connection (CURL handle) across the entire directory tree walk
        let rootURL = buildURLString(config: config, relativePath: "", isDirectory: true)
        let curl = try makeEasyHandle(urlString: rootURL, config: config, timeoutSec: 20)
        defer { curl_easy_cleanup(curl) }

        let box = CurlBufferBox()
        let ptr = Unmanaged.passUnretained(box).toOpaque()
        lumina_curl_setopt_writefn(curl, luminaCurlBufferWriteCallback)
        lumina_curl_setopt_ptr(curl, CURLOPT_WRITEDATA, ptr)

        func listWithHandle(relativeDir: String) throws -> [MediaFileEntry] {
            let dirURL = buildURLString(config: config, relativePath: relativeDir, isDirectory: true)
            box.data.removeAll(keepingCapacity: true)
            lumina_curl_setopt_str(curl, CURLOPT_URL, dirURL)
            let rc = curl_easy_perform(curl)
            if !relativeDir.isEmpty && rc == CURLE_REMOTE_ACCESS_DENIED { throw CocoaError(.fileReadNoPermission) }
            guard rc == CURLE_OK else {
                throw FTPError.requestFailed(Int(rc.rawValue), errorMessage(rc))
            }
            guard let listing = String(data: box.data, encoding: .utf8) else { throw FTPError.invalidListing("FTP 目录编码不是 UTF-8") }
            return try FTPListingParser.parse(listing, relativeDir: relativeDir)
        }

        return try RemoteDirectoryWalk.collect(maxDepth: maxDepth, onSkipped: onSkipped) { relDir in
            let entries = try listWithHandle(relativeDir: relDir)
            return (entries.filter(\.isDirectory).map(\.relativePath), entries.filter { !$0.isDirectory })
        }
    }

    static func readSmallFile(_ config: FTPConfig, relativePath: String, maxBytes: Int = 20 * 1024 * 1024) throws -> Data {
        let handle = try FTPReadHandle(config: config, relativePath: relativePath)
        let len = min(Int(handle.fileSize), maxBytes)
        return try handle.pread(offset: 0, length: len)
    }

    /// Permanently deletes a single file over FTP/FTPS via `CURLOPT_POSTQUOTE` (`DELE`).
    static func deleteFile(_ config: FTPConfig, relativePath: String) throws {
        let safeRel = try RemoteSourceAccess.validateRelativeFilePath(relativePath)
        let parts = safeRel.split(separator: "/").map(String.init)
        guard let fileName = parts.last, !fileName.isEmpty else {
            throw FTPError.fileNotFound(relativePath)
        }
        let parentDir = parts.dropLast().joined(separator: "/")
        let dirURL = buildURLString(config: config, relativePath: parentDir, isDirectory: true)
        let curl = try makeEasyHandle(urlString: dirURL, config: config, timeoutSec: 25)
        defer { curl_easy_cleanup(curl) }

        // Heap-allocate error buffer so its address stays valid for the entire duration of `curl_easy_perform`!
        let errBuf = UnsafeMutablePointer<CChar>.allocate(capacity: Int(CURL_ERROR_SIZE))
        errBuf.initialize(repeating: 0, count: Int(CURL_ERROR_SIZE))
        defer {
            lumina_curl_setopt_ptr(curl, CURLOPT_ERRORBUFFER, nil)
            errBuf.deallocate()
        }
        lumina_curl_setopt_ptr(curl, CURLOPT_ERRORBUFFER, errBuf)

        // Discard body output (no stdout leak) and capture FTP control replies to distinguish 550 not-found vs denied
        let replyBox = CurlBufferBox()
        let replyPtr = Unmanaged.passUnretained(replyBox).toOpaque()
        lumina_curl_setopt_writefn(curl, luminaCurlDiscardCallback)
        lumina_curl_setopt_headerfn(curl, luminaCurlBufferWriteCallback)
        lumina_curl_setopt_ptr(curl, CURLOPT_HEADERDATA, replyPtr)
        lumina_curl_setopt_long(curl, CURLOPT_NOBODY, 1)

        var quoteList: UnsafeMutablePointer<curl_slist>?
        let cmd = "DELE \(fileName)"
        quoteList = cmd.withCString { curl_slist_append(quoteList, $0) }
        defer {
            lumina_curl_setopt_slist(curl, CURLOPT_POSTQUOTE, nil)
            if let q = quoteList { curl_slist_free_all(q) }
        }
        lumina_curl_setopt_slist(curl, CURLOPT_POSTQUOTE, quoteList)

        let rc = curl_easy_perform(curl)
        if rc == CURLE_OK { return }

        let errDetail = String(cString: errBuf)
        let replyText = String(data: replyBox.data, encoding: .utf8) ?? String(data: replyBox.data, encoding: .isoLatin1) ?? ""
        let combinedLower = "\(errDetail)\n\(replyText)".lowercased()
        // FTP 550 "No such file" -> treat as already deleted; 550 permission denied -> surface error
        if (combinedLower.contains("no such file") || combinedLower.contains("not found") || combinedLower.contains("does not exist"))
            && !combinedLower.contains("denied") && !combinedLower.contains("permission") {
            return
        }
        throw FTPError.requestFailed(Int(rc.rawValue), errDetail.isEmpty ? errorMessage(rc) : errDetail)
    }
}
