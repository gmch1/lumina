import Foundation
import Network

enum PlaybackQuality: String, CaseIterable, Identifiable, Hashable {
    case original = "original"
    case timelineFix = "timeline_fix"
    case q1080High = "1080p_12m"
    case q1080 = "1080p_6m"
    case q720 = "720p_3m"
    case q480 = "480p_1.5m"

    /// User-facing quality tiers shown in player menus (`.timelineFix` is auto-applied silently when needed).
    static let userSelectableCases: [PlaybackQuality] = [.original, .q1080High, .q1080, .q720, .q480]

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return "原画直解"
        case .timelineFix: return "原画（流畅优化）"
        case .q1080High: return "1080p · 12 Mbps"
        case .q1080: return "1080p · 6 Mbps"
        case .q720: return "720p · 3 Mbps"
        case .q480: return "480p · 1.5 Mbps"
        }
    }

    var shortBadge: String {
        switch self {
        case .original: return "原画"
        case .timelineFix: return "原画 · 流畅优化"
        case .q1080High: return "1080p 12M"
        case .q1080: return "1080p 6M"
        case .q720: return "720p 3M"
        case .q480: return "480p 1.5M"
        }
    }

    var maxHeight: Int {
        switch self {
        case .original: return 0
        case .timelineFix: return 2160
        case .q1080High, .q1080: return 1080
        case .q720: return 720
        case .q480: return 480
        }
    }

    var bitrateKbps: Int {
        switch self {
        case .original: return 0
        case .timelineFix: return 16000
        case .q1080High: return 12000
        case .q1080: return 6000
        case .q720: return 3000
        case .q480: return 1500
        }
    }

    var isTranscoded: Bool { self != .original }
}

struct TranscodeTelemetry {
    var startOffset: Double = 0
    var transcodedUntil: Double = 0
    var speed: String = ""
    var bitrate: String = ""
    var isActive: Bool = false
}

/// Localhost-only HTTP/1.1 streaming & on-the-fly transcoding bridge.
/// - `/stream/<token>/<uuid>[.ext]`: zero-copy HTTP Range bridge over user-space libsmb2 (no Finder mount).
/// - `/transcode/<token>/<uuid>.ts?h=1080&b=6000&ss=300&sw=0`: real-time local bitrate/resolution transcoder via ffmpeg.
final class SMBStreamingServer {
    static let shared = SMBStreamingServer()

    enum TargetSource {
        case smb(config: SMBConfig, relativePath: String, fileSize: Int64)
        case webdav(config: WebDAVConfig, relativePath: String, fileSize: Int64)
        case ftp(config: FTPConfig, relativePath: String, fileSize: Int64)
        case nfs(config: NFSConfig, relativePath: String, fileSize: Int64)
        case local(path: String)
    }

    struct StreamTarget {
        let source: TargetSource
        let fileName: String
        let isPrivate: Bool

        init(config: SMBConfig, relativePath: String, fileName: String, fileSize: Int64, isPrivate: Bool = false) {
            self.source = .smb(config: config, relativePath: relativePath, fileSize: fileSize)
            self.fileName = fileName
            self.isPrivate = isPrivate
        }

        init(webdavConfig: WebDAVConfig, relativePath: String, fileName: String, fileSize: Int64, isPrivate: Bool = false) {
            self.source = .webdav(config: webdavConfig, relativePath: relativePath, fileSize: fileSize)
            self.fileName = fileName
            self.isPrivate = isPrivate
        }

        init(ftpConfig: FTPConfig, relativePath: String, fileName: String, fileSize: Int64, isPrivate: Bool = false) {
            self.source = .ftp(config: ftpConfig, relativePath: relativePath, fileSize: fileSize)
            self.fileName = fileName
            self.isPrivate = isPrivate
        }

        init(nfsConfig: NFSConfig, relativePath: String, fileName: String, fileSize: Int64, isPrivate: Bool = false) {
            self.source = .nfs(config: nfsConfig, relativePath: relativePath, fileSize: fileSize)
            self.fileName = fileName
            self.isPrivate = isPrivate
        }

        init(localPath: String, fileName: String, isPrivate: Bool = false) {
            self.source = .local(path: localPath)
            self.fileName = fileName
            self.isPrivate = isPrivate
        }
    }

    private let listenerQueue = DispatchQueue(label: "com.lumina.smb.http.listener")
    private let registryLock = NSLock()
    private var targets: [UUID: StreamTarget] = [:]
    private var transcodeTelemetry: [UUID: TranscodeTelemetry] = [:]
    private var activeTranscodeProcesses: [UUID: (process: Process, isPrivate: Bool)] = [:]
    private let throughputLock = NSLock()
    private var recentBytesWindow: [(Date, Int)] = []

    /// Short-lived idle pool of authenticated SMB2 file handles so repeated HTTP Range probes
    /// (MKV header -> Cues tail -> keyframe seek) reuse an already-open SMB2 session (~0ms)
    /// instead of doing 3 full TCP + NTLM + TreeConnect handshakes per thumbnail frame.
    private struct PooledSMBEntry {
        let handle: SMBReadHandle
        let returnedAt: Date
        let isPrivate: Bool
    }
    private let smbPoolLock = NSLock()
    private var smbHandlePool: [String: [PooledSMBEntry]] = [:]
    private let smbPoolMaxPerKey = 4
    private let smbPoolMaxTotal = 10
    private let smbPoolIdleTTL: TimeInterval = 25

    /// RAM-only MKV/MP4 Head (256 KB) + Tail (2 MB) metadata edge cache.
    /// Serves repeated MKV EBML headers / Cues seek tables and MP4 moov atoms in ~0.05ms with ZERO Wi-Fi roundtrips!
    private final class FileEdgeCacheEntry {
        let fileSize: Int64
        var headData: Data?        // [0 ..< headData.count]
        var tailOffset: Int64 = 0
        var tailData: Data?        // [tailOffset ..< tailOffset + tailData.count]

        init(fileSize: Int64) {
            self.fileSize = fileSize
        }
    }
    private let normalEdgeCache = NSCache<NSString, FileEdgeCacheEntry>()
    private let privateEdgeCache = NSCache<NSString, FileEdgeCacheEntry>()
    private let edgeCacheLock = NSLock()
    private static let edgeHeadSize: Int = 256 * 1024        // 256 KB
    private static let edgeTailSize: Int64 = 2 * 1024 * 1024 // 2 MB

    private var listener: NWListener?
    private let sessionToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private(set) var port: UInt16 = 0

    private static let ffmpegPath: String = {
        for candidate in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return "ffmpeg"
    }()

    private init() {
        normalEdgeCache.totalCostLimit = 32 * 1024 * 1024   // 32 MB RAM cap (~14 files head+tail)
        privateEdgeCache.totalCostLimit = 16 * 1024 * 1024  // 16 MB RAM cap, wiped on lock
        startIfNeeded()
    }

    func startIfNeeded() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

            let listener = try NWListener(using: params)
            let sem = DispatchSemaphore(value: 0)

            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let assigned = listener.port?.rawValue {
                        self?.port = assigned
                        print("[SMBBridge] Listening on 127.0.0.1:\(assigned)")
                        fflush(stdout)
                    }
                    sem.signal()
                case .failed(let err):
                    print("[SMBBridge] Listener failed: \(err)")
                    fflush(stdout)
                    sem.signal()
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            listener.start(queue: listenerQueue)
            self.listener = listener
            _ = sem.wait(timeout: .now() + 3)
        } catch {
            print("[SMBBridge] Failed to start listener: \(error)")
        }
    }

    func register(itemId: UUID, target: StreamTarget) -> URL? {
        startIfNeeded()
        guard port != 0 else { return nil }
        registryLock.lock()
        targets[itemId] = target
        registryLock.unlock()

        let ext = URL(fileURLWithPath: target.fileName).pathExtension
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        return URL(string: "http://127.0.0.1:\(port)/stream/\(sessionToken)/\(itemId.uuidString)\(suffix)")
    }

    func registerTranscodeURL(
        itemId: UUID,
        target: StreamTarget,
        quality: PlaybackQuality,
        startSeconds: Double,
        preferSoftwareEncoder: Bool = false
    ) -> URL? {
        _ = register(itemId: itemId, target: target)
        guard port != 0, quality.isTranscoded else { return nil }
        let ss = String(format: "%.2f", max(0, startSeconds))
        let sw = preferSoftwareEncoder ? "1" : "0"
        return URL(string: "http://127.0.0.1:\(port)/transcode/\(sessionToken)/\(itemId.uuidString).ts?h=\(quality.maxHeight)&b=\(quality.bitrateKbps)&ss=\(ss)&sw=\(sw)")
    }

    func unregister(itemIds: [UUID]) {
        guard !itemIds.isEmpty else { return }
        registryLock.lock()
        for id in itemIds {
            targets.removeValue(forKey: id)
            transcodeTelemetry.removeValue(forKey: id)
        }
        registryLock.unlock()
    }

    func purgePrivateTargets() {
        registryLock.lock()
        let privateIds = targets.filter { $0.value.isPrivate }.map(\.key)
        for id in privateIds {
            targets.removeValue(forKey: id)
            transcodeTelemetry.removeValue(forKey: id)
        }
        let procs = activeTranscodeProcesses.values.filter(\.isPrivate).map(\.process)
        activeTranscodeProcesses = activeTranscodeProcesses.filter { !$0.value.isPrivate }
        registryLock.unlock()

        for proc in procs where proc.isRunning {
            proc.terminate()
        }
        purgePrivateSMBHandles()
        privateEdgeCache.removeAllObjects()
    }

    /// Immediately terminates all local ffmpeg transcoders and closes all pooled SMB2 handles on Mac sleep/lid-close.
    func suspendForSystemSleep() {
        registryLock.lock()
        let procs = activeTranscodeProcesses.values.map(\.process)
        activeTranscodeProcesses.removeAll()
        for key in transcodeTelemetry.keys {
            transcodeTelemetry[key]?.isActive = false
        }
        registryLock.unlock()

        for proc in procs where proc.isRunning {
            proc.terminate()
        }
        purgeAllSMBHandles()
    }

    private func cachedEdgeSlice(key: String, isPrivate: Bool, start: Int64, endInclusive: Int64) -> (fileSize: Int64, data: Data)? {
        let cache = isPrivate ? privateEdgeCache : normalEdgeCache
        edgeCacheLock.lock()
        defer { edgeCacheLock.unlock() }
        guard let entry = cache.object(forKey: key as NSString) else { return nil }
        let reqLen = endInclusive - start + 1
        // 1. Check Head slice [0 ..< headData.count] — supports BOTH exact range and open-ended `bytes=0-` prefix!
        if let head = entry.headData, start >= 0, start < Int64(head.count) {
            let s = Int(start)
            let sliceEnd = min(Int(endInclusive) + 1, head.count)
            if sliceEnd > s {
                return (entry.fileSize, head.subdata(in: s..<sliceEnd))
            }
        }
        // 2. Check Tail slice [tailOffset ..< tailOffset + tailData.count]
        if let tail = entry.tailData,
           start >= entry.tailOffset,
           endInclusive < entry.tailOffset + Int64(tail.count),
           reqLen > 0 {
            let s = Int(start - entry.tailOffset)
            let e = Int(endInclusive - entry.tailOffset) + 1
            return (entry.fileSize, tail.subdata(in: s..<e))
        }
        return nil
    }

    private func lookupCachedFileSize(key: String, isPrivate: Bool) -> Int64? {
        let cache = isPrivate ? privateEdgeCache : normalEdgeCache
        edgeCacheLock.lock()
        defer { edgeCacheLock.unlock() }
        return cache.object(forKey: key as NSString)?.fileSize
    }

    private func populateEdgeCacheIfNeeded(
        key: String,
        isPrivate: Bool,
        handle: SMBReadHandle,
        requestedStart: Int64
    ) {
        let totalSize = handle.fileSize
        guard totalSize > 0 else { return }
        let cache = isPrivate ? privateEdgeCache : normalEdgeCache

        edgeCacheLock.lock()
        let existing = cache.object(forKey: key as NSString)
        let needHead = (requestedStart < Int64(Self.edgeHeadSize)) && (existing?.headData == nil)
        let tailStart = max(0, totalSize - Self.edgeTailSize)
        let needTail = (requestedStart >= tailStart) && (existing?.tailData == nil)
        edgeCacheLock.unlock()

        guard needHead || needTail else { return }

        var newHead: Data?
        var newTail: Data?
        if needHead {
            let len = Int(min(Int64(Self.edgeHeadSize), totalSize))
            newHead = try? handle.pread(offset: 0, length: len)
        }
        if needTail {
            let len = Int(totalSize - tailStart)
            newTail = try? handle.pread(offset: UInt64(tailStart), length: len)
        }

        edgeCacheLock.lock()
        let entry = cache.object(forKey: key as NSString) ?? FileEdgeCacheEntry(fileSize: totalSize)
        if let newHead, !newHead.isEmpty { entry.headData = newHead }
        if let newTail, !newTail.isEmpty {
            entry.tailOffset = tailStart
            entry.tailData = newTail
        }
        let cost = (entry.headData?.count ?? 0) + (entry.tailData?.count ?? 0)
        cache.setObject(entry, forKey: key as NSString, cost: max(1, cost))
        edgeCacheLock.unlock()
    }

    /// Public pooled + pipelined SMB handle checkout for `RemoteWebServer` direct streaming.
    func checkoutPooledSMBHandle(config: SMBConfig, relativePath: String, isPrivate: Bool) throws -> (handle: SMBReadHandle, reused: Bool, key: String) {
        try checkoutSMBHandle(config: config, relativePath: relativePath, isPrivate: isPrivate)
    }

    func releasePooledSMBHandle(_ handle: SMBReadHandle, key: String, isPrivate: Bool, healthy: Bool) {
        releaseSMBHandle(handle, key: key, isPrivate: isPrivate, healthy: healthy && handle.isHealthy)
    }

    private func purgeAllSMBHandles() {
        var toClose: [SMBReadHandle] = []
        smbPoolLock.lock()
        for list in smbHandlePool.values {
            toClose.append(contentsOf: list.map(\.handle))
        }
        smbHandlePool.removeAll()
        smbPoolLock.unlock()
        for h in toClose { h.close() }
    }

    private func smbPoolKey(config: SMBConfig, relativePath: String, isPrivate: Bool) -> String {
        "\(isPrivate ? "p" : "n")|\(config.host):\(config.port)/\(config.share)/\(config.subpath)/\(relativePath)"
    }

    private func checkoutSMBHandle(config: SMBConfig, relativePath: String, isPrivate: Bool) throws -> (handle: SMBReadHandle, reused: Bool, key: String) {
        let key = smbPoolKey(config: config, relativePath: relativePath, isPrivate: isPrivate)
        let now = Date()
        var staleToClose: [SMBReadHandle] = []
        var picked: SMBReadHandle?

        smbPoolLock.lock()
        if var list = smbHandlePool[key] {
            while let last = list.popLast() {
                if now.timeIntervalSince(last.returnedAt) <= smbPoolIdleTTL {
                    picked = last.handle
                    break
                } else {
                    staleToClose.append(last.handle)
                }
            }
            if list.isEmpty {
                smbHandlePool.removeValue(forKey: key)
            } else {
                smbHandlePool[key] = list
            }
        }
        smbPoolLock.unlock()

        for old in staleToClose { old.close() }
        if let picked {
            return (picked, true, key)
        }
        let fresh = try SMBReadHandle(config: config, relativePath: relativePath)
        return (fresh, false, key)
    }

    private func releaseSMBHandle(_ handle: SMBReadHandle, key: String, isPrivate: Bool, healthy: Bool) {
        guard healthy else {
            handle.close()
            return
        }
        let now = Date()
        var evicted: [SMBReadHandle] = []

        smbPoolLock.lock()
        // Evict expired entries across all keys
        for (k, entries) in smbHandlePool {
            let kept = entries.filter { entry in
                if now.timeIntervalSince(entry.returnedAt) > smbPoolIdleTTL {
                    evicted.append(entry.handle)
                    return false
                }
                return true
            }
            if kept.isEmpty {
                smbHandlePool.removeValue(forKey: k)
            } else {
                smbHandlePool[k] = kept
            }
        }

        var bucket = smbHandlePool[key] ?? []
        bucket.append(PooledSMBEntry(handle: handle, returnedAt: now, isPrivate: isPrivate))
        while bucket.count > smbPoolMaxPerKey {
            evicted.append(bucket.removeFirst().handle)
        }
        smbHandlePool[key] = bucket

        // Enforce global cap by evicting oldest handle
        var totalCount = smbHandlePool.values.reduce(0) { $0 + $1.count }
        while totalCount > smbPoolMaxTotal {
            var oldestKey: String?
            var oldestDate = Date.distantFuture
            for (k, list) in smbHandlePool {
                if let first = list.first, first.returnedAt < oldestDate {
                    oldestDate = first.returnedAt
                    oldestKey = k
                }
            }
            guard let dropKey = oldestKey, var list = smbHandlePool[dropKey], !list.isEmpty else { break }
            evicted.append(list.removeFirst().handle)
            if list.isEmpty {
                smbHandlePool.removeValue(forKey: dropKey)
            } else {
                smbHandlePool[dropKey] = list
            }
            totalCount -= 1
        }
        smbPoolLock.unlock()

        for old in evicted { old.close() }
    }

    private func purgePrivateSMBHandles() {
        var toClose: [SMBReadHandle] = []
        smbPoolLock.lock()
        for (k, list) in smbHandlePool where k.hasPrefix("p|") {
            toClose.append(contentsOf: list.map(\.handle))
            smbHandlePool.removeValue(forKey: k)
        }
        smbPoolLock.unlock()
        for h in toClose { h.close() }
    }

    private func lookup(itemId: UUID) -> StreamTarget? {
        registryLock.lock()
        defer { registryLock.unlock() }
        return targets[itemId]
    }

    func latestTranscodeTelemetry(for itemId: UUID) -> TranscodeTelemetry? {
        registryLock.lock()
        defer { registryLock.unlock() }
        return transcodeTelemetry[itemId]
    }

    func currentTransferBytesPerSec() -> Double {
        let now = Date()
        let cutoff = now.addingTimeInterval(-1.5)
        throughputLock.lock()
        recentBytesWindow.removeAll { $0.0 < cutoff }
        let total = recentBytesWindow.reduce(0) { $0 + $1.1 }
        throughputLock.unlock()
        return Double(total) / 1.5
    }

    private func recordTransferredBytes(_ count: Int) {
        guard count > 0 else { return }
        let now = Date()
        throughputLock.lock()
        recentBytesWindow.append((now, count))
        if recentBytesWindow.count > 256 {
            let cutoff = now.addingTimeInterval(-1.5)
            recentBytesWindow.removeAll { $0.0 < cutoff }
        }
        throughputLock.unlock()
    }

    private func updateTranscodeTelemetry(itemId: UUID, _ update: (inout TranscodeTelemetry) -> Void) {
        registryLock.lock()
        var current = transcodeTelemetry[itemId] ?? TranscodeTelemetry()
        update(&current)
        transcodeTelemetry[itemId] = current
        registryLock.unlock()
    }

    private func handleConnection(_ connection: NWConnection) {
        let connQueue = DispatchQueue(label: "com.lumina.smb.http.conn.\(UUID().uuidString.prefix(6))", qos: .userInitiated)
        connection.start(queue: connQueue)
        receiveHTTPRequest(connection: connection, buffer: Data(), queue: connQueue)
    }

    private func receiveHTTPRequest(connection: NWConnection, buffer: Data, queue: DispatchQueue) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            if let headerEnd = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = accumulated.subdata(in: 0..<headerEnd.lowerBound)
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    self.sendError(connection, status: "400 Bad Request")
                    return
                }
                self.processRequest(headerText: headerText, connection: connection, queue: queue)
            } else if isComplete || accumulated.count > 65536 {
                connection.cancel()
            } else {
                self.receiveHTTPRequest(connection: connection, buffer: accumulated, queue: queue)
            }
        }
    }

    private func processRequest(headerText: String, connection: NWConnection, queue: DispatchQueue) {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendError(connection, status: "400 Bad Request")
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendError(connection, status: "400 Bad Request")
            return
        }
        let method = String(parts[0]).uppercased()
        let fullTarget = String(parts[1])
        let comps = URLComponents(string: "http://127.0.0.1\(fullTarget)")
        let rawPath = comps?.path ?? fullTarget.components(separatedBy: "?").first ?? ""

        // Expected: /(stream|transcode)/<token>/<uuid>[.ext]
        let segments = rawPath.split(separator: "/").map(String.init)
        guard segments.count == 3,
              (segments[0] == "stream" || segments[0] == "transcode"),
              segments[1] == sessionToken else {
            sendError(connection, status: "403 Forbidden")
            return
        }

        let mode = segments[0]
        let idPart = segments[2].components(separatedBy: ".").first ?? segments[2]
        guard let itemId = UUID(uuidString: idPart),
              let target = lookup(itemId: itemId) else {
            sendError(connection, status: "404 Not Found")
            return
        }

        if mode == "transcode" {
            let queryItems = comps?.queryItems ?? []
            let maxHeight = Int(queryItems.first(where: { $0.name == "h" })?.value ?? "1080") ?? 1080
            let bitrateKbps = Int(queryItems.first(where: { $0.name == "b" })?.value ?? "6000") ?? 6000
            let startSec = Double(queryItems.first(where: { $0.name == "ss" })?.value ?? "0") ?? 0
            let softwareEnc = (queryItems.first(where: { $0.name == "sw" })?.value ?? "0") == "1"
            handleTranscodeRequest(
                method: method,
                itemId: itemId,
                target: target,
                maxHeight: maxHeight,
                bitrateKbps: bitrateKbps,
                startSeconds: startSec,
                softwareEncoder: softwareEnc,
                connection: connection,
                queue: queue
            )
            return
        }

        // Direct Range stream
        var rangeHeader: String?
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "range" {
                    rangeHeader = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }

        switch target.source {
        case .smb(let config, let relativePath, _):
            serveSMBDirectStream(
                method: method,
                config: config,
                relativePath: relativePath,
                fileName: target.fileName,
                isPrivate: target.isPrivate,
                rangeHeader: rangeHeader,
                connection: connection,
                queue: queue
            )
        case .webdav(let config, let relativePath, let fileSize):
            serveWebDAVDirectStream(
                method: method,
                config: config,
                relativePath: relativePath,
                knownFileSize: fileSize,
                fileName: target.fileName,
                rangeHeader: rangeHeader,
                connection: connection,
                queue: queue
            )
        case .ftp(let config, let relativePath, let fileSize):
            serveFTPDirectStream(
                method: method,
                config: config,
                relativePath: relativePath,
                knownFileSize: fileSize,
                fileName: target.fileName,
                rangeHeader: rangeHeader,
                connection: connection,
                queue: queue
            )
        case .nfs(let config, let relativePath, _):
            serveNFSDirectStream(
                method: method,
                config: config,
                relativePath: relativePath,
                fileName: target.fileName,
                rangeHeader: rangeHeader,
                connection: connection,
                queue: queue
            )
        case .local(let path):
            serveLocalDirectStream(
                method: method,
                path: path,
                fileName: target.fileName,
                rangeHeader: rangeHeader,
                connection: connection,
                queue: queue
            )
        }
    }

    // MARK: - Direct SMB Range Streaming

    private func serveSMBDirectStream(
        method: String,
        config: SMBConfig,
        relativePath: String,
        fileName: String,
        isPrivate: Bool,
        rangeHeader: String?,
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        let poolKey = smbPoolKey(config: config, relativePath: relativePath, isPrivate: isPrivate)
        let mime = mimeType(for: fileName)

        // Ultra-fast 0.05ms RAM hit for MKV headers / Cues index / MP4 moov atoms (zero SMB2 roundtrips!)
        if let cachedSize = lookupCachedFileSize(key: poolKey, isPrivate: isPrivate),
           let (start, end, isPartial) = parseRange(rangeHeader, totalSize: cachedSize) {
            if method == "HEAD" {
                let contentLength = end - start + 1
                var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
                header += "Content-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLength)\r\n"
                if isPartial { header += "Content-Range: bytes \(start)-\(end)/\(cachedSize)\r\n" }
                header += "Connection: close\r\n\r\n"
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            if let hit = cachedEdgeSlice(key: poolKey, isPrivate: isPrivate, start: start, endInclusive: end) {
                let contentLength = end - start + 1
                var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
                header += "Content-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLength)\r\n"
                if isPartial { header += "Content-Range: bytes \(start)-\(end)/\(hit.fileSize)\r\n" }
                header += "Connection: close\r\n\r\n"
                var resp = Data(header.utf8)
                resp.append(hit.data)
                let nextOffset = start + Int64(hit.data.count)
                if nextOffset > end {
                    // Full range satisfied straight from RAM!
                    connection.send(content: resp, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
                // Open-ended prefix hit (e.g. `Range: bytes=0-` MKV header probe): deliver first 256 KB in 0.05ms from RAM,
                // and ONLY check out an SMB handle if the client actually stays connected past the header!
                let cancelled = ManagedFlag()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .cancelled, .failed: cancelled.set()
                    default: break
                    }
                }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                    if isComplete || error != nil {
                        cancelled.set()
                        connection.cancel()
                    }
                }
                connection.send(content: resp, completion: .contentProcessed { [weak self] error in
                    guard let self, error == nil, !cancelled.isSet else {
                        connection.cancel()
                        return
                    }
                    queue.async {
                        guard !cancelled.isSet else {
                            connection.cancel()
                            return
                        }
                        do {
                            let lease = try self.checkoutSMBHandle(config: config, relativePath: relativePath, isPrivate: isPrivate)
                            self.streamSMBLoop(
                                connection: connection,
                                handle: lease.handle,
                                config: config,
                                relativePath: relativePath,
                                poolKey: poolKey,
                                isPrivate: isPrivate,
                                canRetryStaleHandle: lease.reused,
                                isFirstChunk: false,
                                offset: UInt64(nextOffset),
                                endInclusive: UInt64(end),
                                cancelled: cancelled,
                                queue: queue
                            )
                        } catch {
                            connection.cancel()
                        }
                    }
                })
                return
            }
        }

        do {
            let lease = try checkoutSMBHandle(config: config, relativePath: relativePath, isPrivate: isPrivate)
            let handle = lease.handle
            let totalSize = handle.fileSize
            guard totalSize > 0 else {
                releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: false)
                sendError(connection, status: "404 Not Found")
                return
            }

            let range = parseRange(rangeHeader, totalSize: totalSize)
            guard let (start, end, isPartial) = range else {
                releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: true)
                let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            let contentLength = end - start + 1
            var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            header += "Content-Type: \(mime)\r\n"
            header += "Accept-Ranges: bytes\r\n"
            header += "Content-Length: \(contentLength)\r\n"
            if isPartial {
                header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
            }
            header += "Connection: close\r\n\r\n"

            if method == "HEAD" {
                releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: true)
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            // Populate head/tail edge cache if this request touches MKV header or Cues tail!
            populateEdgeCacheIfNeeded(key: poolKey, isPrivate: isPrivate, handle: handle, requestedStart: start)
            if let hit = cachedEdgeSlice(key: poolKey, isPrivate: isPrivate, start: start, endInclusive: end),
               start + Int64(hit.data.count) > end {
                releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: handle.isHealthy)
                var resp = Data(header.utf8)
                resp.append(hit.data)
                connection.send(content: resp, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            let cancelled = ManagedFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .cancelled, .failed:
                    cancelled.set()
                default:
                    break
                }
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                if isComplete || error != nil {
                    cancelled.set()
                    connection.cancel()
                }
            }

            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
                guard let self else {
                    handle.close()
                    connection.cancel()
                    return
                }
                if error != nil || cancelled.isSet {
                    self.releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: handle.isHealthy)
                    connection.cancel()
                    return
                }
                self.streamSMBLoop(
                    connection: connection,
                    handle: handle,
                    config: config,
                    relativePath: relativePath,
                    poolKey: poolKey,
                    isPrivate: isPrivate,
                    canRetryStaleHandle: lease.reused,
                    isFirstChunk: true,
                    offset: UInt64(start),
                    endInclusive: UInt64(end),
                    cancelled: cancelled,
                    queue: queue
                )
            })
        } catch {
            print("[SMBBridge] Open failed for \(relativePath): \(error)")
            fflush(stdout)
            sendError(connection, status: "502 Bad Gateway")
        }
    }

    private func streamSMBLoop(
        connection: NWConnection,
        handle: SMBReadHandle,
        config: SMBConfig,
        relativePath: String,
        poolKey: String,
        isPrivate: Bool,
        canRetryStaleHandle: Bool,
        isFirstChunk: Bool,
        offset: UInt64,
        endInclusive: UInt64,
        cancelled: ManagedFlag,
        queue: DispatchQueue
    ) {
        if cancelled.isSet || offset > endInclusive {
            releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: handle.isHealthy)
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }

        // First chunk: 256 KB for instant probe/TTFB; steady state: 4 MB saturating 4x multi-credit async SMB2 pipelining!
        let chunkSize: UInt64 = isFirstChunk ? (256 * 1024) : (4 * 1024 * 1024)
        let remaining = endInclusive - offset + 1
        let toRead = Int(min(chunkSize, remaining))

        var activeHandle = handle
        let chunk: Data
        do {
            chunk = try activeHandle.pread(offset: offset, length: toRead)
        } catch {
            activeHandle.close()
            if canRetryStaleHandle && !cancelled.isSet,
               let fresh = try? SMBReadHandle(config: config, relativePath: relativePath),
               let retried = try? fresh.pread(offset: offset, length: toRead) {
                activeHandle = fresh
                chunk = retried
            } else {
                connection.cancel()
                return
            }
        }

        if chunk.isEmpty || cancelled.isSet {
            releaseSMBHandle(activeHandle, key: poolKey, isPrivate: isPrivate, healthy: !chunk.isEmpty && activeHandle.isHealthy)
            connection.cancel()
            return
        }
        recordTransferredBytes(chunk.count)
        let nextOffset = offset + UInt64(chunk.count)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self else {
                activeHandle.close()
                connection.cancel()
                return
            }
            if error != nil || cancelled.isSet {
                self.releaseSMBHandle(activeHandle, key: poolKey, isPrivate: isPrivate, healthy: activeHandle.isHealthy)
                connection.cancel()
                return
            }
            queue.async {
                self.streamSMBLoop(
                    connection: connection,
                    handle: activeHandle,
                    config: config,
                    relativePath: relativePath,
                    poolKey: poolKey,
                    isPrivate: isPrivate,
                    canRetryStaleHandle: false,
                    isFirstChunk: false,
                    offset: nextOffset,
                    endInclusive: endInclusive,
                    cancelled: cancelled,
                    queue: queue
                )
            }
        })
    }

    // MARK: - Direct WebDAV Range Streaming

    private func serveWebDAVDirectStream(
        method: String,
        config: WebDAVConfig,
        relativePath: String,
        knownFileSize: Int64,
        fileName: String,
        rangeHeader: String?,
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        do {
            let handle = try WebDAVReadHandle(
                config: config,
                relativePath: relativePath,
                knownFileSize: knownFileSize > 0 ? knownFileSize : nil
            )
            let totalSize = handle.fileSize
            guard totalSize > 0 else {
                handle.close()
                sendError(connection, status: "404 Not Found")
                return
            }
            guard let (start, end, isPartial) = parseRange(rangeHeader, totalSize: totalSize) else {
                handle.close()
                let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            let contentLength = end - start + 1
            var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            header += "Content-Type: \(mimeType(for: fileName))\r\n"
            header += "Accept-Ranges: bytes\r\n"
            header += "Content-Length: \(contentLength)\r\n"
            if isPartial {
                header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
            }
            header += "Connection: close\r\n\r\n"

            if method == "HEAD" {
                handle.close()
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            let cancelled = ManagedFlag()
            connection.stateUpdateHandler = { state in
                if case .cancelled = state { cancelled.set() }
                if case .failed = state { cancelled.set() }
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                if isComplete || error != nil {
                    cancelled.set()
                    connection.cancel()
                }
            }

            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
                if error != nil || cancelled.isSet {
                    handle.close()
                    connection.cancel()
                    return
                }
                self?.streamWebDAVLoop(
                    connection: connection,
                    handle: handle,
                    offset: UInt64(start),
                    endInclusive: UInt64(end),
                    cancelled: cancelled,
                    queue: queue
                )
            })
        } catch {
            print("[MediaBridge] WebDAV open failed for \(relativePath): \(error)")
            fflush(stdout)
            sendError(connection, status: "502 Bad Gateway")
        }
    }

    private func streamWebDAVLoop(
        connection: NWConnection,
        handle: WebDAVReadHandle,
        offset: UInt64,
        endInclusive: UInt64,
        cancelled: ManagedFlag,
        queue: DispatchQueue
    ) {
        if cancelled.isSet || offset > endInclusive {
            handle.close()
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let chunkSize: UInt64 = 1024 * 1024 // 1MB chunks maximize HTTP/2 LAN throughput
        let remaining = endInclusive - offset + 1
        let toRead = Int(min(chunkSize, remaining))

        do {
            let chunk = try handle.pread(offset: offset, length: toRead)
            if chunk.isEmpty || cancelled.isSet {
                handle.close()
                connection.cancel()
                return
            }
            recordTransferredBytes(chunk.count)
            let nextOffset = offset + UInt64(chunk.count)
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                if error != nil || cancelled.isSet {
                    handle.close()
                    connection.cancel()
                    return
                }
                queue.async {
                    self?.streamWebDAVLoop(
                        connection: connection,
                        handle: handle,
                        offset: nextOffset,
                        endInclusive: endInclusive,
                        cancelled: cancelled,
                        queue: queue
                    )
                }
            })
        } catch {
            handle.close()
            connection.cancel()
        }
    }

    // MARK: - Direct FTP / FTPS Continuous Range Streaming

    private func serveFTPDirectStream(
        method: String,
        config: FTPConfig,
        relativePath: String,
        knownFileSize: Int64,
        fileName: String,
        rangeHeader: String?,
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        do {
            let handle = try FTPReadHandle(
                config: config,
                relativePath: relativePath,
                knownFileSize: knownFileSize > 0 ? knownFileSize : nil
            )
            let totalSize = handle.fileSize
            guard totalSize > 0 else {
                sendError(connection, status: "404 Not Found")
                return
            }
            guard let (start, end, isPartial) = parseRange(rangeHeader, totalSize: totalSize) else {
                let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            let contentLength = end - start + 1
            var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            header += "Content-Type: \(mimeType(for: fileName))\r\n"
            header += "Accept-Ranges: bytes\r\n"
            header += "Content-Length: \(contentLength)\r\n"
            if isPartial {
                header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
            }
            header += "Connection: close\r\n\r\n"

            if method == "HEAD" {
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            let cancelled = ManagedFlag()
            connection.stateUpdateHandler = { state in
                if case .cancelled = state { cancelled.set() }
                if case .failed = state { cancelled.set() }
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                if isComplete || error != nil {
                    cancelled.set()
                    connection.cancel()
                }
            }

            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
                if error != nil || cancelled.isSet {
                    connection.cancel()
                    return
                }
                // Stream entire requested Range over a single continuous FTP/FTPS data socket with backpressure
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try handle.streamRange(start: start, endInclusive: end) { chunk in
                            guard !cancelled.isSet else { return false }
                            self?.recordTransferredBytes(chunk.count)
                            let sem = DispatchSemaphore(value: 0)
                            var sendFailed = false
                            connection.send(content: chunk, completion: .contentProcessed { err in
                                if err != nil { sendFailed = true }
                                sem.signal()
                            })
                            sem.wait()
                            if sendFailed || cancelled.isSet {
                                cancelled.set()
                                return false
                            }
                            return true
                        }
                        if !cancelled.isSet {
                            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
                                connection.cancel()
                            })
                        } else {
                            connection.cancel()
                        }
                    } catch {
                        connection.cancel()
                    }
                }
            })
        } catch {
            print("[MediaBridge] FTP/FTPS open failed for \(relativePath): \(error)")
            fflush(stdout)
            sendError(connection, status: "502 Bad Gateway")
        }
    }

    // MARK: - Direct NFS Range Streaming

    private func serveNFSDirectStream(
        method: String,
        config: NFSConfig,
        relativePath: String,
        fileName: String,
        rangeHeader: String?,
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        do {
            let handle = try NFSReadHandle(config: config, relativePath: relativePath)
            let totalSize = handle.fileSize
            guard totalSize > 0 else {
                handle.close()
                sendError(connection, status: "404 Not Found")
                return
            }
            guard let (start, end, isPartial) = parseRange(rangeHeader, totalSize: totalSize) else {
                handle.close()
                let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            let contentLength = end - start + 1
            var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            header += "Content-Type: \(mimeType(for: fileName))\r\n"
            header += "Accept-Ranges: bytes\r\n"
            header += "Content-Length: \(contentLength)\r\n"
            if isPartial {
                header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
            }
            header += "Connection: close\r\n\r\n"

            if method == "HEAD" {
                handle.close()
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            let cancelled = ManagedFlag()
            connection.stateUpdateHandler = { state in
                if case .cancelled = state { cancelled.set() }
                if case .failed = state { cancelled.set() }
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                if isComplete || error != nil {
                    cancelled.set()
                    connection.cancel()
                }
            }

            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
                if error != nil || cancelled.isSet {
                    handle.close()
                    connection.cancel()
                    return
                }
                self?.streamNFSLoop(
                    connection: connection,
                    handle: handle,
                    offset: UInt64(start),
                    endInclusive: UInt64(end),
                    cancelled: cancelled,
                    queue: queue
                )
            })
        } catch {
            print("[MediaBridge] NFS open failed for \(relativePath): \(error)")
            fflush(stdout)
            sendError(connection, status: "502 Bad Gateway")
        }
    }

    private func streamNFSLoop(
        connection: NWConnection,
        handle: NFSReadHandle,
        offset: UInt64,
        endInclusive: UInt64,
        cancelled: ManagedFlag,
        queue: DispatchQueue
    ) {
        if cancelled.isSet || offset > endInclusive {
            handle.close()
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let chunkSize: UInt64 = 512 * 1024
        let remaining = endInclusive - offset + 1
        let toRead = Int(min(chunkSize, remaining))

        do {
            let chunk = try handle.pread(offset: offset, length: toRead)
            if chunk.isEmpty || cancelled.isSet {
                handle.close()
                connection.cancel()
                return
            }
            recordTransferredBytes(chunk.count)
            let nextOffset = offset + UInt64(chunk.count)
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                if error != nil || cancelled.isSet {
                    handle.close()
                    connection.cancel()
                    return
                }
                queue.async {
                    self?.streamNFSLoop(
                        connection: connection,
                        handle: handle,
                        offset: nextOffset,
                        endInclusive: endInclusive,
                        cancelled: cancelled,
                        queue: queue
                    )
                }
            })
        } catch {
            handle.close()
            connection.cancel()
        }
    }

    // MARK: - Direct Local File Range Streaming

    private func serveLocalDirectStream(
        method: String,
        path: String,
        fileName: String,
        rangeHeader: String?,
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        guard let fh = FileHandle(forReadingAtPath: path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let totalSize = (attrs[.size] as? NSNumber)?.int64Value,
              totalSize > 0 else {
            sendError(connection, status: "404 Not Found")
            return
        }

        guard let (start, end, isPartial) = parseRange(rangeHeader, totalSize: totalSize) else {
            try? fh.close()
            let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let contentLength = end - start + 1
        var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(mimeType(for: fileName))\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Content-Length: \(contentLength)\r\n"
        if isPartial {
            header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        if method == "HEAD" {
            try? fh.close()
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let cancelled = ManagedFlag()
        connection.stateUpdateHandler = { state in
            if case .cancelled = state { cancelled.set() }
            if case .failed = state { cancelled.set() }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
            if isComplete || error != nil {
                cancelled.set()
                connection.cancel()
            }
        }

        try? fh.seek(toOffset: UInt64(start))
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil || cancelled.isSet {
                try? fh.close()
                connection.cancel()
                return
            }
            self?.streamLocalLoop(connection: connection, fh: fh, remaining: contentLength, cancelled: cancelled, queue: queue)
        })
    }

    private func streamLocalLoop(connection: NWConnection, fh: FileHandle, remaining: Int64, cancelled: ManagedFlag, queue: DispatchQueue) {
        if cancelled.isSet || remaining <= 0 {
            try? fh.close()
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let toRead = Int(min(512 * 1024, remaining))
        let chunk = (try? fh.read(upToCount: toRead)) ?? Data()
        if chunk.isEmpty || cancelled.isSet {
            try? fh.close()
            connection.cancel()
            return
        }
        let nextRem = remaining - Int64(chunk.count)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error != nil || cancelled.isSet {
                try? fh.close()
                connection.cancel()
                return
            }
            queue.async {
                self?.streamLocalLoop(connection: connection, fh: fh, remaining: nextRem, cancelled: cancelled, queue: queue)
            }
        })
    }

    // MARK: - On-the-fly Bitrate / Compatibility Transcoding (MPEG-TS live stream)

    private func handleTranscodeRequest(
        method: String,
        itemId: UUID,
        target: StreamTarget,
        maxHeight: Int,
        bitrateKbps: Int,
        startSeconds: Double,
        softwareEncoder: Bool,
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n"
        if method == "HEAD" {
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let inputArg: String
        let isRemoteHTTPBridge: Bool
        switch target.source {
        case .local(let path):
            inputArg = path
            isRemoteHTTPBridge = false
        case .smb, .webdav, .ftp, .nfs:
            let ext = URL(fileURLWithPath: target.fileName).pathExtension
            let suffix = ext.isEmpty ? "" : ".\(ext)"
            inputArg = "http://127.0.0.1:\(port)/stream/\(sessionToken)/\(itemId.uuidString)\(suffix)"
            isRemoteHTTPBridge = true
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.ffmpegPath)

        var args: [String] = [
            "-nostdin", "-hide_banner", "-loglevel", "error",
            "-probesize", "2000000", "-analyzeduration", "1000000",
            "-fflags", "+genpts+discardcorrupt"
        ]
        if !softwareEncoder {
            // Hardware-accelerate decoding on Apple Silicon so 4K 120fps transcode runs >2-4x real-time!
            args += ["-hwaccel", "videotoolbox"]
        }
        if startSeconds > 0.5 {
            args += ["-ss", String(format: "%.2f", startSeconds)]
        }
        if isRemoteHTTPBridge {
            args += ["-multiple_requests", "0"]
        }
        args += ["-i", inputArg]
        args += ["-map", "0:v:0", "-map", "0:a:0?"]

        // Scale down to target height while preserving aspect ratio (divisible by 2) and cap at 60fps for smooth playback
        let vf = "scale=-2:'min(ih,\(maxHeight))':flags=fast_bilinear,fps=fps=min(source_fps\\,60)"
        args += ["-vf", vf]

        if softwareEncoder {
            args += [
                "-c:v", "libx264",
                "-preset", "veryfast",
                "-tune", "zerolatency",
                "-g", "48",
                "-keyint_min", "24",
                "-pix_fmt", "yuv420p",
                "-b:v", "\(bitrateKbps)k",
                "-maxrate", "\(Int(Double(bitrateKbps) * 1.25))k",
                "-bufsize", "\(bitrateKbps * 2)k"
            ]
        } else {
            // Apple Silicon VideoToolbox hardware H.264 encoder (ultra-low CPU, fast first keyframe!)
            args += [
                "-c:v", "h264_videotoolbox",
                "-realtime", "1",
                "-g", "48",
                "-keyint_min", "24",
                "-pix_fmt", "yuv420p",
                "-b:v", "\(bitrateKbps)k",
                "-maxrate", "\(Int(Double(bitrateKbps) * 1.3))k",
                "-bufsize", "\(bitrateKbps * 2)k"
            ]
        }

        args += [
            "-c:a", "aac",
            "-ac", "2",
            "-b:a", "192k",
            "-progress", "pipe:2",
            "-nostats",
            "-f", "mpegts",
            "pipe:1"
        ]

        process.arguments = args
        let pipe = Pipe()
        let progressPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = progressPipe

        updateTranscodeTelemetry(itemId: itemId) { t in
            t.startOffset = startSeconds
            t.transcodedUntil = startSeconds
            t.speed = ""
            t.bitrate = ""
            t.isActive = true
        }

        let isPrivateTarget = target.isPrivate
        let procId = UUID()
        do {
            try process.run()
            registryLock.lock()
            activeTranscodeProcesses[procId] = (process, isPrivateTarget)
            registryLock.unlock()
        } catch {
            if !isPrivateTarget {
                print("[SMBBridge] Failed to launch transcoder: \(error)")
            }
            updateTranscodeTelemetry(itemId: itemId) { $0.isActive = false }
            sendError(connection, status: "500 Internal Server Error")
            return
        }

        // Parse real-time ffmpeg `-progress pipe:2` telemetry (out_time_us, speed, bitrate)
        // Uses Swift throwing `read(upToCount:)` instead of legacy `availableData` to avoid uncatchable ObjC NSException on concurrent close!
        let cancelled = ManagedFlag()
        let cleanedUp = ManagedFlag()
        let progressQueue = DispatchQueue(label: "com.lumina.transcode.progress", qos: .utility)
        progressQueue.async { [weak self] in
            let fh = progressPipe.fileHandleForReading
            var pendingText = ""
            while !cancelled.isSet {
                guard let data = try? fh.read(upToCount: 4096), !data.isEmpty else { break }
                if let str = String(data: data, encoding: .utf8) {
                    pendingText += str
                    let lines = pendingText.components(separatedBy: "\n")
                    pendingText = lines.last ?? ""
                    for line in lines.dropLast() {
                        let kv = line.split(separator: "=", maxSplits: 1).map(String.init)
                        guard kv.count == 2 else { continue }
                        let key = kv[0].trimmingCharacters(in: .whitespaces)
                        let val = kv[1].trimmingCharacters(in: .whitespaces)
                        if key == "out_time_us", let us = Double(val), us >= 0 {
                            let absSec = startSeconds + (us / 1_000_000.0)
                            self?.updateTranscodeTelemetry(itemId: itemId) { $0.transcodedUntil = absSec }
                        } else if key == "speed", val != "N/A" {
                            self?.updateTranscodeTelemetry(itemId: itemId) { $0.speed = val }
                        } else if key == "bitrate", val != "N/A" {
                            self?.updateTranscodeTelemetry(itemId: itemId) { $0.bitrate = val }
                        }
                    }
                }
            }
            try? fh.close()
            self?.updateTranscodeTelemetry(itemId: itemId) { $0.isActive = false }
        }

        let cleanup: () -> Void = { [weak self] in
            if !cancelled.isSet {
                cancelled.set()
            }
            guard cleanedUp.claimOnce() else { return }
            if process.isRunning {
                process.terminate()
            }
            self?.registryLock.lock()
            self?.activeTranscodeProcesses.removeValue(forKey: procId)
            self?.registryLock.unlock()
            try? pipe.fileHandleForReading.close()
            self?.updateTranscodeTelemetry(itemId: itemId) { $0.isActive = false }
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed:
                cleanup()
            default:
                break
            }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
            if isComplete || error != nil {
                cleanup()
                connection.cancel()
            }
        }

        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil || cancelled.isSet {
                cleanup()
                connection.cancel()
                return
            }
            self?.streamTranscodeLoop(
                connection: connection,
                readHandle: pipe.fileHandleForReading,
                process: process,
                cancelled: cancelled,
                cleanup: cleanup,
                queue: queue
            )
        })
    }

    private func streamTranscodeLoop(
        connection: NWConnection,
        readHandle: FileHandle,
        process: Process,
        cancelled: ManagedFlag,
        cleanup: @escaping () -> Void,
        queue: DispatchQueue
    ) {
        if cancelled.isSet {
            cleanup()
            connection.cancel()
            return
        }
        let chunk = (try? readHandle.read(upToCount: 131_072)) ?? Data()
        if chunk.isEmpty || cancelled.isSet {
            cleanup()
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error != nil || cancelled.isSet {
                cleanup()
                connection.cancel()
                return
            }
            queue.async {
                self?.streamTranscodeLoop(
                    connection: connection,
                    readHandle: readHandle,
                    process: process,
                    cancelled: cancelled,
                    cleanup: cleanup,
                    queue: queue
                )
            }
        })
    }

    // MARK: - Helpers

    private func parseRange(_ header: String?, totalSize: Int64) -> (Int64, Int64, Bool)? {
        guard let header, header.lowercased().hasPrefix("bytes=") else {
            return (0, totalSize - 1, false)
        }
        let spec = header.dropFirst(6).components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? ""
        let parts = spec.components(separatedBy: "-")
        guard parts.count == 2 else { return nil }

        if parts[0].isEmpty, let suffix = Int64(parts[1]), suffix > 0 {
            let start = max(0, totalSize - suffix)
            return (start, totalSize - 1, true)
        }
        guard let start = Int64(parts[0]), start >= 0, start < totalSize else {
            return nil
        }
        if parts[1].isEmpty {
            return (start, totalSize - 1, true)
        }
        guard let end = Int64(parts[1]), end >= start else {
            return nil
        }
        return (start, min(end, totalSize - 1), true)
    }

    private func sendError(_ connection: NWConnection, status: String) {
        let resp = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func mimeType(for fileName: String) -> String {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mkv": return "video/x-matroska"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "ts", "m2ts": return "video/mp2t"
        case "avi": return "video/x-msvideo"
        default: return "application/octet-stream"
        }
    }
}

private final class ManagedFlag {
    private let lock = NSLock()
    private var flag = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    func claimOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if flag { return false }
        flag = true
        return true
    }
}
