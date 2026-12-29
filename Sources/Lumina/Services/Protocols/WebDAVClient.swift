import Foundation
import CryptoKit

struct WebDAVConfig: Sendable {
    let host: String
    let port: Int
    let subpath: String
    let username: String?
    let password: String?
    let useTLS: Bool
    let allowInsecureTLS: Bool

    var scheme: String { useTLS ? "https" : "http" }

    var baseOrigin: String {
        let defaultPort = useTLS ? 443 : 80
        let portPart = (port == defaultPort || port <= 0) ? "" : ":\(port)"
        return "\(scheme)://\(host)\(portPart)"
    }
}

enum WebDAVError: LocalizedError {
    case invalidURL(String)
    case httpError(Int, String)
    case networkError(String)
    case parseError(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "WebDAV 地址格式无效：\(raw)"
        case .httpError(let code, let msg):
            return ProtocolErrorTranslator.translateWebDAV(httpCode: code, raw: msg)
        case .networkError(let msg):
            return ProtocolErrorTranslator.translateWebDAV(httpCode: nil, raw: msg)
        case .parseError(let msg):
            return "解析 WebDAV 目录失败：目标路径可能不是有效的 WebDAV 目录（\(msg)）"
        }
    }
}

private final class WebDAVRangeTaskContext {
    let requestedOffset: Int
    let requestedLength: Int
    let maxBytesFor200: Int
    let sem = DispatchSemaphore(value: 0)
    var statusCode: Int = 0
    var response: HTTPURLResponse?
    var receivedData = Data()
    var satisfiedEarly = false
    var rejectedOversized200 = false
    var error: Error?

    init(offset: UInt64, length: Int, maxBytesFor200: Int = 8 * 1024 * 1024) {
        self.requestedOffset = offset > UInt64(Int.max) ? Int.max : Int(offset)
        self.requestedLength = length
        self.maxBytesFor200 = maxBytesFor200
    }
}

private final class WebDAVSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate {
    let allowInsecureTLS: Bool
    let username: String?
    let password: String?
    private let rangeLock = NSLock()
    private var rangeContexts: [Int: WebDAVRangeTaskContext] = [:]

    init(allowInsecureTLS: Bool, username: String?, password: String?) {
        self.allowInsecureTLS = allowInsecureTLS
        self.username = username
        self.password = password
    }

    func registerRangeContext(_ ctx: WebDAVRangeTaskContext, for taskId: Int) {
        rangeLock.lock()
        rangeContexts[taskId] = ctx
        rangeLock.unlock()
    }

    func removeRangeContext(for taskId: Int) -> WebDAVRangeTaskContext? {
        rangeLock.lock()
        defer { rangeLock.unlock() }
        return rangeContexts.removeValue(forKey: taskId)
    }

    func lookupRangeContext(for taskId: Int) -> WebDAVRangeTaskContext? {
        rangeLock.lock()
        defer { rangeLock.unlock() }
        return rangeContexts[taskId]
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let ctx = lookupRangeContext(for: dataTask.taskIdentifier) else {
            completionHandler(.allow)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        ctx.statusCode = http.statusCode
        ctx.response = http
        if http.statusCode == 206 {
            guard WebDAVClient.validRange(http.value(forHTTPHeaderField: "Content-Range"),
                                          offset: ctx.requestedOffset, length: ctx.requestedLength) else {
                completionHandler(.cancel)
                return
            }
            let reserve = min(ctx.requestedLength, 4 * 1024 * 1024)
            if reserve > 0 { ctx.receivedData.reserveCapacity(reserve) }
            completionHandler(.allow)
            return
        }
        if http.statusCode == 200 {
            // Guard against WebDAV servers that ignore `Range:` and stream an entire multi-GB video!
            let neededEnd = ctx.requestedOffset.addingReportingOverflow(ctx.requestedLength)
            if neededEnd.overflow || neededEnd.partialValue > ctx.maxBytesFor200 {
                ctx.rejectedOversized200 = true
                completionHandler(.cancel)
                return
            }
            ctx.receivedData.reserveCapacity(min(neededEnd.partialValue, ctx.maxBytesFor200))
            completionHandler(.allow)
            return
        }
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let ctx = lookupRangeContext(for: dataTask.taskIdentifier) else { return }
        if ctx.statusCode == 200 {
            let neededEnd = ctx.requestedOffset + ctx.requestedLength
            let remaining = neededEnd - ctx.receivedData.count
            if remaining > 0 {
                if data.count <= remaining {
                    ctx.receivedData.append(data)
                } else {
                    ctx.receivedData.append(data.prefix(remaining))
                }
            }
            if ctx.receivedData.count >= neededEnd {
                ctx.satisfiedEarly = true
                dataTask.cancel()
            }
        } else {
            let hardCap = ctx.requestedLength
            if ctx.receivedData.count < hardCap {
                let take = min(data.count, hardCap - ctx.receivedData.count)
                ctx.receivedData.append(data.prefix(take))
            }
            if ctx.receivedData.count >= hardCap {
                ctx.satisfiedEarly = true
                dataTask.cancel()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ctx = removeRangeContext(for: task.taskIdentifier) else { return }
        ctx.error = error
        ctx.sem.signal()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        if method == NSURLAuthenticationMethodServerTrust,
           allowInsecureTLS,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        if (method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest),
           challenge.previousFailureCount == 0, let u = username, !u.isEmpty {
            let cred = URLCredential(user: u, password: password ?? "", persistence: .forSession)
            completionHandler(.useCredential, cred)
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Never send credentials to a different endpoint or let DELETE become a GET.
        guard let original = task.originalRequest, let from = original.url, let to = request.url,
              WebDAVClient.sameOrigin(from, to),
              original.httpMethod == request.httpMethod, original.httpMethod != "DELETE" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }
}

/// Thread-safe LRU pool of persistent `URLSession`s for WebDAV (reuses TLS 1.3 + HTTP/2 / Keep-Alive).
/// - Strictly isolated by `(isPrivate, scheme, host, port, allowInsecureTLS, username, sha256(password))`
///   so Normal and Private spaces, strict vs self-signed TLS policies, and updated credentials NEVER cross-contaminate.
final class WebDAVSessionPool: @unchecked Sendable {
    static let shared = WebDAVSessionPool()

    private struct Entry {
        let session: URLSession
        let delegate: WebDAVSessionDelegate
        var lastUsedAt: Date
        let isPrivate: Bool
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let maxSessions = 8

    private init() {}

    static func poolKey(config: WebDAVConfig, isPrivate: Bool) -> String {
        let passHash = SHA256.hash(data: Data((config.password ?? "").utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(isPrivate ? "p" : "n")|\(config.scheme)|\(config.host):\(config.port)|\(config.allowInsecureTLS ? "1" : "0")|\(config.username ?? "")|\(passHash)"
    }

    func session(for config: WebDAVConfig, isPrivate: Bool, generation: UInt64?) throws -> URLSession {
        let key = Self.poolKey(config: config, isPrivate: isPrivate) + "|" + (generation.map(String.init) ?? "normal")
        let now = Date()
        var evicted: [URLSession] = []

        lock.lock()
        if isPrivate && generation.map({ PrivateSpaceManager.shared.isSessionValid(generation: $0) }) != true {
            lock.unlock()
            throw CancellationError()
        }
        if var existing = entries[key] {
            existing.lastUsedAt = now
            entries[key] = existing
            let s = existing.session
            lock.unlock()
            return s
        }

        let delegate = WebDAVSessionDelegate(
            allowInsecureTLS: config.allowInsecureTLS,
            username: config.username,
            password: config.password
        )
        let session = WebDAVClient.makeSession(delegate: delegate, timeout: 30, maxConnectionsPerHost: 6)
        entries[key] = Entry(session: session, delegate: delegate, lastUsedAt: now, isPrivate: isPrivate)

        while entries.count > maxSessions {
            if let oldest = entries.min(by: { $0.value.lastUsedAt < $1.value.lastUsedAt }) {
                evicted.append(oldest.value.session)
                entries.removeValue(forKey: oldest.key)
            } else {
                break
            }
        }
        lock.unlock()

        for old in evicted {
            old.finishTasksAndInvalidate()
        }
        return session
    }

    /// Gracefully drains Normal Space WebDAV sessions (used by memory trim without killing active streams).
    func purgeNormal() {
        var toDrain: [URLSession] = []
        lock.lock()
        for (k, e) in entries where !e.isPrivate {
            toDrain.append(e.session)
            entries.removeValue(forKey: k)
        }
        lock.unlock()
        for s in toDrain { s.finishTasksAndInvalidate() }
    }

    /// Immediately cancels all in-flight Private Space WebDAV tasks and destroys private sessions.
    func purgePrivate() {
        var toCancel: [URLSession] = []
        lock.lock()
        for (k, e) in entries where e.isPrivate {
            toCancel.append(e.session)
            entries.removeValue(forKey: k)
        }
        lock.unlock()
        for s in toCancel { s.invalidateAndCancel() }
    }

    func purgeAll() {
        var toCancel: [URLSession] = []
        lock.lock()
        toCancel = entries.values.map(\.session)
        entries.removeAll()
        lock.unlock()
        for s in toCancel { s.invalidateAndCancel() }
    }
}

/// Pure user-space WebDAV (HTTP/HTTPS) random-access file reader backed by a pooled `URLSession`.
/// Supports self-signed LAN certificates and bypasses system HTTP proxies so LAN NAS stays direct.
final class WebDAVReadHandle {
    let config: WebDAVConfig
    let fileURL: URL
    let fileSize: Int64
    private let isPrivate: Bool
    private let generation: UInt64?
    private let taskLock = NSLock()
    private var activeTask: URLSessionDataTask?
    private var isClosed = false

    init(config: WebDAVConfig, relativePath: String, knownFileSize: Int64? = nil, isPrivate: Bool = false, generation: UInt64? = nil) throws {
        self.generation = isPrivate ? (generation ?? PrivateSpaceManager.shared.currentSessionGeneration()) : nil
        self.config = config
        self.isPrivate = isPrivate
        self.fileURL = try WebDAVClient.buildURL(config: config, relativePath: relativePath, isDirectory: false)
        let session = try WebDAVSessionPool.shared.session(for: config, isPrivate: isPrivate, generation: self.generation)

        if let known = knownFileSize, known > 0 {
            self.fileSize = known
        } else {
            self.fileSize = try WebDAVClient.probeFileSize(url: self.fileURL, config: config, session: session)
        }
    }

    func pread(offset: UInt64, length: Int) throws -> Data {
        guard length > 0, offset < UInt64(max(0, fileSize)) else { return Data() }
        taskLock.lock()
        if isClosed {
            taskLock.unlock()
            throw WebDAVError.networkError("WebDAV 读取句柄已关闭")
        }
        taskLock.unlock()

        // Always fetch current live pooled session (prevents using an invalidated/evicted URLSession!)
        let session = try WebDAVSessionPool.shared.session(for: config, isPrivate: isPrivate, generation: self.generation)

        let clampedEnd = min(offset + UInt64(length) - 1, UInt64(max(0, fileSize - 1)))
        var req = WebDAVClient.makeRequest(url: fileURL, method: "GET", config: config)
        req.setValue("bytes=\(offset)-\(clampedEnd)", forHTTPHeaderField: "Range")

        let ctx = WebDAVRangeTaskContext(offset: offset, length: Int(clampedEnd - offset + 1))
        guard let delegate = session.delegate as? WebDAVSessionDelegate else {
            throw WebDAVError.networkError("WebDAV 会话已失效，请重试")
        }
        let task = session.dataTask(with: req)
        delegate.registerRangeContext(ctx, for: task.taskIdentifier)

        taskLock.lock()
        if isClosed {
            taskLock.unlock()
            _ = delegate.removeRangeContext(for: task.taskIdentifier)
            task.cancel()
            throw WebDAVError.networkError("WebDAV 读取句柄已关闭")
        }
        activeTask = task
        taskLock.unlock()

        task.resume()
        let waitResult = ctx.sem.wait(timeout: .now() + 35)

        taskLock.lock()
        if activeTask === task { activeTask = nil }
        let closedNow = isClosed
        taskLock.unlock()

        if waitResult == .timedOut {
            _ = delegate.removeRangeContext(for: task.taskIdentifier)
            task.cancel()
            throw WebDAVError.networkError("WebDAV 分片读取超时")
        }
        if ctx.rejectedOversized200 {
            throw WebDAVError.networkError("WebDAV 服务器不支持 Range 分片读取，已中止全文件下载以防内存溢出")
        }
        if closedNow && !ctx.satisfiedEarly && ctx.error != nil {
            throw WebDAVError.networkError("WebDAV 读取句柄已关闭")
        }
        if !ctx.satisfiedEarly, let err = ctx.error {
            if ctx.statusCode != 0 && ctx.statusCode != 200 && ctx.statusCode != 206 {
                throw WebDAVError.httpError(ctx.statusCode, HTTPURLResponse.localizedString(forStatusCode: ctx.statusCode))
            }
            throw WebDAVError.networkError(err.localizedDescription)
        }
        guard ctx.statusCode == 206 || ctx.statusCode == 200 else {
            if ctx.statusCode == 0 {
                throw WebDAVError.networkError("服务器未返回有效的 HTTP 响应")
            }
            throw WebDAVError.httpError(ctx.statusCode, HTTPURLResponse.localizedString(forStatusCode: ctx.statusCode))
        }
        let data = ctx.receivedData
        if ctx.statusCode == 200 {
            let start = ctx.requestedOffset
            guard data.count >= start + ctx.requestedLength else {
                throw WebDAVError.networkError("WebDAV 返回的数据不足")
            }
            let end = start + ctx.requestedLength
            return data.subdata(in: start..<end)
        }
        guard data.count == ctx.requestedLength else {
            throw WebDAVError.networkError("WebDAV 返回的分片长度不完整")
        }
        return data
    }

    func close() {
        // Only cancel this handle's in-flight task; keep the pooled TLS/HTTP2 session alive for reuse!
        taskLock.lock()
        isClosed = true
        let task = activeTask
        activeTask = nil
        taskLock.unlock()
        task?.cancel()
    }

    deinit {
        close()
    }
}

final class WebDAVFileByteReader: RandomAccessByteReader {
    private let handle: WebDAVReadHandle
    var totalSize: Int64 { handle.fileSize }

    init?(config: WebDAVConfig, relativePath: String, knownFileSize: Int64? = nil, isPrivate: Bool = false) {
        guard let h = try? WebDAVReadHandle(config: config, relativePath: relativePath, knownFileSize: knownFileSize, isPrivate: isPrivate),
              h.fileSize >= 16 else {
            return nil
        }
        self.handle = h
    }

    deinit {
        handle.close()
    }

    func read(at offset: Int64, count: Int) -> Data? {
        guard offset >= 0, offset < totalSize, count > 0 else { return nil }
        let clamped = Int(min(Int64(count), totalSize - offset))
        return try? handle.pread(offset: UInt64(offset), length: clamped)
    }
}

struct WebDAVParsedItem: Equatable {
    let href: String
    let displayName: String?
    let isDirectory: Bool
    let size: Int64?
    let modifiedAt: Date?
}

/// XML parser for WebDAV `PROPFIND` `<multistatus>` responses (handles any namespace prefix like `D:`, `d:`, or default).
final class WebDAVPropfindParser: NSObject, XMLParserDelegate {
    private var items: [WebDAVParsedItem] = []
    private var inResponse = false
    private var inResourceType = false
    private var currentText = ""
    private var href = ""
    private var root: String?
    private var invalid = false
    private struct Properties {
        var isDirectory: Bool?
        var displayName: String?
        var size: Int64?
        var modifiedAt: Date?
        var success = true
    }
    private var block: Properties?
    private var accepted = Properties()

    private static let rfc1123Formatters: [DateFormatter] = {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        return formats.map { fmt in
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = TimeZone(secondsFromGMT: 0)
            df.dateFormat = fmt
            return df
        }
    }()

    static func parse(_ xmlData: Data) throws -> [WebDAVParsedItem] {
        let parser = XMLParser(data: xmlData)
        let delegate = WebDAVPropfindParser()
        parser.delegate = delegate
        guard parser.parse() else {
            throw WebDAVError.parseError(parser.parserError?.localizedDescription ?? "XML 解析失败")
        }
        guard delegate.root == "multistatus", !delegate.invalid, !delegate.items.isEmpty else {
            throw WebDAVError.parseError("目录响应不完整，已保留原有索引")
        }
        return delegate.items
    }

    private func localName(_ elementName: String) -> String {
        if let idx = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: idx)...]).lowercased()
        }
        return elementName.lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        currentText = ""
        if root == nil { root = name }
        switch name {
        case "response":
            if inResponse { invalid = true }
            inResponse = true
            href = ""
            accepted = Properties()
        case "propstat":
            if block != nil || !inResponse { invalid = true }
            block = Properties()
        case "resourcetype":
            inResourceType = true
            block?.isDirectory = false
        case "collection" where inResourceType:
            block?.isDirectory = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        currentText += String(decoding: data, as: UTF8.self)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        defer { currentText = "" }
        guard inResponse else { return }
        let value = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch localName(elementName) {
        case "href" where block == nil:
            if !href.isEmpty { invalid = true }
            href = value
        case "status":
            let fields = value.split(whereSeparator: { $0.isWhitespace })
            guard fields.count >= 2, fields[0].hasPrefix("HTTP/"), let code = Int(fields[1]) else {
                invalid = true
                return
            }
            if !(200...299).contains(code) {
                if block != nil { block?.success = false } else { invalid = true }
            }
        case "displayname": block?.displayName = value
        case "getcontentlength":
            if let size = Int64(value), size >= 0 { block?.size = size }
        case "getlastmodified": block?.modifiedAt = parseHTTPDate(value)
        case "resourcetype": inResourceType = false
        case "propstat":
            // Servers usually send status after properties. Merge only successful blocks.
            if let props = block, props.success {
                accepted.isDirectory = props.isDirectory ?? accepted.isDirectory
                accepted.size = props.size ?? accepted.size
                accepted.displayName = props.displayName ?? accepted.displayName
                accepted.modifiedAt = props.modifiedAt ?? accepted.modifiedAt
            }
            block = nil
        case "response":
            inResponse = false
            guard !href.isEmpty, let directory = accepted.isDirectory else {
                invalid = true
                return
            }
            items.append(WebDAVParsedItem(href: href, displayName: accepted.displayName,
                                          isDirectory: directory, size: accepted.size, modifiedAt: accepted.modifiedAt))
        default: break
        }
    }

    private func parseHTTPDate(_ raw: String) -> Date? {
        for df in Self.rfc1123Formatters {
            if let d = df.date(from: raw) { return d }
        }
        return ISO8601DateFormatter().date(from: raw)
    }
}

enum WebDAVClient {
    static func sameOrigin(_ from: URL, _ to: URL) -> Bool {
        guard let scheme = from.scheme?.lowercased(), ["http", "https"].contains(scheme),
              scheme == to.scheme?.lowercased(), let host = from.host?.lowercased(),
              host == to.host?.lowercased(), to.user == nil, to.password == nil else { return false }
        let port = scheme == "https" ? 443 : 80
        return (from.port ?? port) == (to.port ?? port)
    }

    enum SizeLookup {
        case none, scan(includePhotos: Bool), deletion(String)

        func needsSize(path: String, name: String) -> Bool {
            switch self {
            case .none: return false
            case .scan(let photos): return FilenameParser.isVideoFile(name) || (photos && FilenameParser.isPhotoFile(name))
            case .deletion(let target): return path.utf8.elementsEqual(target.utf8)
            }
        }
    }

    private static let segmentAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }()

    static func encodePathSegment(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? segment
    }

    static func normalizedCombinedPath(subpath: String, relativePath: String) -> String {
        let parts = [subpath, relativePath]
            .flatMap { $0.split(separator: "/").map(String.init) }
            .filter { !$0.isEmpty }
        return parts.joined(separator: "/")
    }

    static func buildURL(config: WebDAVConfig, relativePath: String, isDirectory: Bool) throws -> URL {
        let combined = normalizedCombinedPath(subpath: config.subpath, relativePath: relativePath)
        let encodedPath: String
        if combined.isEmpty {
            encodedPath = "/"
        } else {
            let segs = combined.split(separator: "/").map { encodePathSegment(String($0)) }
            encodedPath = "/" + segs.joined(separator: "/") + (isDirectory ? "/" : "")
        }
        let urlStr = config.baseOrigin + encodedPath
        guard let url = URL(string: urlStr) else {
            throw WebDAVError.invalidURL(urlStr)
        }
        return url
    }

    static func makeSession(delegate: URLSessionDelegate, timeout: TimeInterval = 20, maxConnectionsPerHost: Int = 4) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout * 4, 120)
        cfg.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        cfg.connectionProxyDictionary = [:] // Direct LAN connection; never route through system HTTP proxy
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    static func makeRequest(url: URL, method: String, config: WebDAVConfig) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let user = config.username, !user.isEmpty {
            let token = Data("\(user):\(config.password ?? "")".utf8).base64EncodedString()
            req.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("Lumina/\(AppVersions.appVersion)", forHTTPHeaderField: "User-Agent")
        return req
    }

    static func performSync(session: URLSession, request: URLRequest) throws -> (Data, HTTPURLResponse) {
        var outData: Data?
        var outResp: URLResponse?
        var outErr: Error?
        let sem = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, resp, err in
            outData = data
            outResp = resp
            outErr = err
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 35) == .timedOut {
            task.cancel()
            throw WebDAVError.networkError("WebDAV 请求超时")
        }

        if let err = outErr {
            throw WebDAVError.networkError(err.localizedDescription)
        }
        guard let http = outResp as? HTTPURLResponse else {
            throw WebDAVError.networkError("服务器未返回有效的 HTTP 响应")
        }
        return (outData ?? Data(), http)
    }

    static func validRange(_ header: String?, offset: Int, length: Int) -> Bool {
        guard let header, offset >= 0, length > 0, length - 1 <= Int.max - offset else { return false }
        let parts = header.lowercased().split(separator: "/", omittingEmptySubsequences: false)
        let end = offset + (length - 1)
        guard parts.count == 2, parts[0] == "bytes \(offset)-\(end)" else { return false }
        return parts[1] == "*" || (Int(parts[1]) ?? 0) > end
    }

    static func probeFileSize(url: URL, config: WebDAVConfig, session: URLSession) throws -> Int64 {
        let headReq = makeRequest(url: url, method: "HEAD", config: config)
        if let (_, http) = try? performSync(session: session, request: headReq),
           (200..<300).contains(http.statusCode),
           http.expectedContentLength >= 0 {
            return http.expectedContentLength
        }
        var rangeReq = makeRequest(url: url, method: "GET", config: config)
        rangeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        // Use the bounded delegate even for a one-byte probe. A server may ignore Range.
        guard let delegate = session.delegate as? WebDAVSessionDelegate else {
            throw WebDAVError.networkError("无法探测文件大小")
        }
        let context = WebDAVRangeTaskContext(offset: 0, length: 1)
        let task = session.dataTask(with: rangeReq)
        delegate.registerRangeContext(context, for: task.taskIdentifier)
        task.resume()
        guard context.sem.wait(timeout: .now() + 35) == .success else {
            _ = delegate.removeRangeContext(for: task.taskIdentifier)
            task.cancel()
            throw WebDAVError.networkError("读取文件大小超时")
        }
        guard let http = context.response else { throw WebDAVError.networkError("无法读取文件大小") }
        let range = http.value(forHTTPHeaderField: "Content-Range")
        if http.statusCode == 206, validRange(range, offset: 0, length: 1),
           let raw = range?.split(separator: "/").last, let total = Int64(raw) {
            return total
        }
        if http.statusCode == 200 && http.expectedContentLength >= 0 { return http.expectedContentLength }
        if http.statusCode == 416 && range?.lowercased() == "bytes */0" { return 0 }
        throw WebDAVError.networkError("服务器未提供可靠的文件大小")
    }

    private static let propfindBody = Data("""
    <?xml version="1.0" encoding="utf-8" ?>
    <D:propfind xmlns:D="DAV:">
      <D:prop>
        <D:displayname/>
        <D:resourcetype/>
        <D:getcontentlength/>
        <D:getlastmodified/>
      </D:prop>
    </D:propfind>
    """.utf8)

    static func listDirectory(_ config: WebDAVConfig, relativeDir: String, sizes: SizeLookup = .none) throws -> [MediaFileEntry] {
        let delegate = WebDAVSessionDelegate(
            allowInsecureTLS: config.allowInsecureTLS,
            username: config.username,
            password: config.password
        )
        let session = makeSession(delegate: delegate, timeout: 20)
        defer { session.invalidateAndCancel() }
        return try listDirectory(config, relativeDir: relativeDir, session: session, sizes: sizes)
    }

    private static func listDirectory(_ config: WebDAVConfig, relativeDir: String, session: URLSession, sizes: SizeLookup) throws -> [MediaFileEntry] {
        let dirURL = try buildURL(config: config, relativePath: relativeDir, isDirectory: true)
        var req = makeRequest(url: dirURL, method: "PROPFIND", config: config)
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = propfindBody

        let (data, http) = try performSync(session: session, request: req)
        guard http.statusCode == 207 || http.statusCode == 200 else {
            throw WebDAVError.httpError(http.statusCode, HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }

        let parsed = try WebDAVPropfindParser.parse(data)
        let requestedNormalized = normalizedCombinedPath(subpath: config.subpath, relativePath: relativeDir)
        let rootSubpath = normalizedCombinedPath(subpath: config.subpath, relativePath: "")

        var results: [MediaFileEntry] = []
        var seen = Set<String>()
        for item in parsed {
            let decodedHrefPath = extractDecodedPath(from: item.href)
            // Skip self-directory entry
            if decodedHrefPath == requestedNormalized {
                guard item.isDirectory else { throw WebDAVError.parseError("目录类型不符") }
                continue
            }
            let prefix = requestedNormalized.isEmpty ? "" : requestedNormalized + "/"
            let child = decodedHrefPath.dropFirst(prefix.count)
            guard decodedHrefPath.hasPrefix(prefix), !child.isEmpty, !child.contains("/"),
                  child != ".", child != "..", seen.insert(decodedHrefPath).inserted else {
                throw WebDAVError.parseError("目录条目路径异常，已保留原有索引")
            }

            let relPath: String
            if rootSubpath.isEmpty {
                relPath = decodedHrefPath
            } else if decodedHrefPath.hasPrefix(rootSubpath + "/") {
                relPath = String(decodedHrefPath.dropFirst(rootSubpath.count + 1))
            } else {
                continue
            }

            let name = relPath.split(separator: "/").last.map(String.init) ?? item.displayName ?? ""
            if name.isEmpty || name == "." || name == ".." || name.hasPrefix("._") || name == ".DS_Store" || DownloadCompletenessDetector.isIgnoredDirectory(name) {
                continue
            }

            var size = item.size
            if size == nil && !item.isDirectory &&
                sizes.needsSize(path: relPath, name: name) {
                let url = try buildURL(config: config, relativePath: relPath, isDirectory: false)
                do { size = try probeFileSize(url: url, config: config, session: session) }
                catch { throw WebDAVError.parseError("无法核实媒体大小，已保留原有索引") }
            }
            results.append(MediaFileEntry(
                relativePath: relPath,
                name: name,
                isDirectory: item.isDirectory,
                size: size ?? 0,
                modifiedAt: item.modifiedAt ?? Date(timeIntervalSince1970: 0)
            ))
        }
        return results
    }

    static func testConnection(_ config: WebDAVConfig) throws -> Int {
        let entries = try listDirectory(config, relativeDir: "")
        return entries.count
    }

    static func listFilesRecursive(_ config: WebDAVConfig, includePhotos: Bool = true, maxDepth: Int = RemoteDirectoryWalk.depthLimit, onSkipped: ((String) -> Void)? = nil) throws -> [MediaFileEntry] {
        let delegate = WebDAVSessionDelegate(
            allowInsecureTLS: config.allowInsecureTLS,
            username: config.username,
            password: config.password
        )
        let session = makeSession(delegate: delegate, timeout: 20)
        defer { session.invalidateAndCancel() }

        return try RemoteDirectoryWalk.collect(maxDepth: maxDepth, onSkipped: onSkipped) { relDir in
            let entries: [MediaFileEntry]
            do {
                entries = try listDirectory(config, relativeDir: relDir, session: session, sizes: .scan(includePhotos: includePhotos))
            } catch WebDAVError.httpError(403, _) where !relDir.isEmpty {
                throw CocoaError(.fileReadNoPermission)
            }
            return (entries.filter(\.isDirectory).map(\.relativePath), entries.filter { !$0.isDirectory })
        }
    }

    static func readSmallFile(_ config: WebDAVConfig, relativePath: String, maxBytes: Int = 20 * 1024 * 1024, isPrivate: Bool = false) throws -> Data {
        let handle = try WebDAVReadHandle(config: config, relativePath: relativePath, isPrivate: isPrivate)
        defer { handle.close() }
        let len = min(Int(handle.fileSize), maxBytes)
        return try handle.pread(offset: 0, length: len)
    }

    /// Permanently deletes a single file over WebDAV (`DELETE`, idempotent on HTTP 404).
    static func deleteFile(_ config: WebDAVConfig, relativePath: String, isPrivate: Bool = false) throws {
        let safeRel = try RemoteSourceAccess.validateRelativeFilePath(relativePath)
        let url = try buildURL(config: config, relativePath: safeRel, isDirectory: false)
        let generation = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        let session = try WebDAVSessionPool.shared.session(for: config, isPrivate: isPrivate, generation: generation)
        let req = makeRequest(url: url, method: "DELETE", config: config)
        let (_, http) = try performSync(session: session, request: req)
        if [200, 204, 404].contains(http.statusCode) {
            return
        }
        if http.statusCode == 423 {
            throw WebDAVError.networkError("文件已被 NAS 锁定，暂时无法删除（HTTP 423）")
        }
        throw WebDAVError.httpError(http.statusCode, HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
    }

    private static func extractDecodedPath(from href: String) -> String {
        let rawPath: String
        if let u = URL(string: href), u.scheme != nil {
            rawPath = u.path
        } else {
            rawPath = href.removingPercentEncoding ?? href
        }
        return rawPath
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
            .joined(separator: "/")
    }
}
