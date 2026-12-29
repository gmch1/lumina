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

    struct StreamKey: Hashable {
        let identity: String
        let isPrivate: Bool
        let privateGeneration: UInt64?

        var isCurrent: Bool {
            guard isPrivate else { return true }
            guard let privateGeneration else { return false }
            return PrivateSpaceManager.shared.isSessionValid(generation: privateGeneration)
        }
    }

    struct StreamTarget {
        let source: TargetSource
        let fileName: String
        let isPrivate: Bool
        // Ad-hoc targets have no catalog identity and must not share a previous lease.
        private(set) var version = UUID().uuidString
        let privateGeneration: UInt64?

        var isCurrent: Bool {
            !isPrivate || privateGeneration.map { PrivateSpaceManager.shared.isSessionValid(generation: $0) } == true
        }

        func cacheKey(_ location: String) -> StreamKey {
            let identity = "\(privateGeneration.map(String.init) ?? "normal")|\(version)|\(location)"
            return StreamKey(identity: identity, isPrivate: isPrivate, privateGeneration: privateGeneration)
        }

        init(access: RemoteSourceAccess, source: MediaSource, item: MediaItem, isPrivate: Bool) {
            self.fileName = item.fileName
            self.isPrivate = isPrivate
            self.privateGeneration = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
            let path = item.relativePath
            let size = item.fileSize
            switch access {
            case .local(let root):
                self.source = .local(path: URL(fileURLWithPath: root).appendingPathComponent(path).path)
            case .smb(let cfg): self.source = .smb(config: cfg, relativePath: path, fileSize: size)
            case .webdav(let cfg): self.source = .webdav(config: cfg, relativePath: path, fileSize: size)
            case .ftp(let cfg): self.source = .ftp(config: cfg, relativePath: path, fileSize: size)
            case .nfs(let cfg): self.source = .nfs(config: cfg, relativePath: path, fileSize: size)
            }
            // A successful credential replacement creates a new account ID. Never key on a password.
            let fingerprint = item.fileFingerprint.isEmpty
                ? MediaItem.makeFingerprint(size: size, modifiedAt: item.modifiedAt) : item.fileFingerprint
            version = [source.id.uuidString, item.id.uuidString, fingerprint, source.keychainAccount ?? "",
                       String(source.allowInsecureTLS)].joined(separator: "|")
        }

        init(config: SMBConfig, relativePath: String, fileName: String, fileSize: Int64, isPrivate: Bool = false) {
            self.source = .smb(config: config, relativePath: relativePath, fileSize: fileSize)
            self.fileName = fileName
            self.isPrivate = isPrivate
            self.privateGeneration = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        }

        init(webdavConfig: WebDAVConfig, relativePath: String, fileName: String, fileSize: Int64, isPrivate: Bool = false) {
            self.source = .webdav(config: webdavConfig, relativePath: relativePath, fileSize: fileSize)
            self.fileName = fileName
            self.isPrivate = isPrivate
            self.privateGeneration = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        }

        init(ftpConfig: FTPConfig, relativePath: String, fileName: String, fileSize: Int64, isPrivate: Bool = false) {
            self.source = .ftp(config: ftpConfig, relativePath: relativePath, fileSize: fileSize)
            self.fileName = fileName
            self.isPrivate = isPrivate
            self.privateGeneration = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        }

        init(nfsConfig: NFSConfig, relativePath: String, fileName: String, fileSize: Int64, isPrivate: Bool = false) {
            self.source = .nfs(config: nfsConfig, relativePath: relativePath, fileSize: fileSize)
            self.fileName = fileName
            self.isPrivate = isPrivate
            self.privateGeneration = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        }

        init(localPath: String, fileName: String, isPrivate: Bool = false) {
            self.source = .local(path: localPath)
            self.fileName = fileName
            self.isPrivate = isPrivate
            self.privateGeneration = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        }
    }

    private let listenerQueue = DispatchQueue(label: "com.lumina.smb.http.listener")
    private let registryLock = NSLock()
    private var targets: [UUID: StreamTarget] = [:]
    private var transcodeTelemetry: [UUID: TranscodeTelemetry] = [:]
    private var activeTranscodeProcesses: [UUID: (itemId: UUID, process: Process, isPrivate: Bool)] = [:]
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
    private var smbHandlePool: [StreamKey: [PooledSMBEntry]] = [:]
    private let smbPoolMaxPerKey = 4
    private let smbPoolMaxTotal = 10
    private let smbPoolIdleTTL: TimeInterval = 25

    /// Short-lived idle pool of mounted NFS file handles (20s TTL so NFSv4 open leases stay fresh).
    private struct PooledNFSEntry {
        let handle: NFSReadHandle
        let returnedAt: Date
        let isPrivate: Bool
    }
    private let nfsPoolLock = NSLock()
    private var nfsHandlePool: [StreamKey: [PooledNFSEntry]] = [:]
    private let nfsPoolMaxPerKey = 4
    private let nfsPoolMaxTotal = 8
    private let nfsPoolIdleTTL: TimeInterval = 20

    /// RAM-only metadata cache: up to 256 KiB at each end, populated only from requested bytes.
    /// Repeat reads of cached headers and indexes need no NAS round trip.
    private final class FileEdgeCacheEntry {
        let fileSize: Int64
        let cachedAt: Date
        var headData: Data?        // [0 ..< headData.count]
        var tailOffset: Int64 = 0
        var tailData: Data?        // [tailOffset ..< tailOffset + tailData.count]

        init(fileSize: Int64, cachedAt: Date = Date()) {
            self.fileSize = fileSize
            self.cachedAt = cachedAt
        }
    }
    private let normalEdgeCache = NSCache<NSString, FileEdgeCacheEntry>()
    private let privateEdgeCache = NSCache<NSString, FileEdgeCacheEntry>()
    private let edgeCacheLock = NSLock()
    private static let edgeCacheTTL: TimeInterval = 300      // 5 min TTL to prevent stale replaced files

    private var listener: NWListener?
    private let sessionToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private(set) var port: UInt16 = 0

    private static var ffmpegPath: String { FFmpegLocator.ffmpegPath }

    private init() {
        normalEdgeCache.totalCostLimit = 32 * 1024 * 1024   // 32 MB RAM cap (~14 files head+tail)
        privateEdgeCache.totalCostLimit = 16 * 1024 * 1024  // 16 MB RAM cap, wiped on lock
        startIfNeeded()
    }

    func startIfNeeded() {
        guard listener == nil else { return }
        do {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOptions)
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
        guard target.isCurrent else { registryLock.unlock(); return nil }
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
        preferSoftwareEncoder: Bool = false,
        sourceWidth: Int = 0,
        sourceHeight: Int = 0,
        sourceFPS: Double = 0
    ) -> URL? {
        guard quality.isTranscoded, register(itemId: itemId, target: target) != nil else { return nil }
        let ss = String(format: "%.2f", max(0, startSeconds))
        let sw = preferSoftwareEncoder ? "1" : "0"
        let fps = String(format: "%.2f", max(0, sourceFPS))
        return URL(string: "http://127.0.0.1:\(port)/transcode/\(sessionToken)/\(itemId.uuidString).ts?h=\(quality.maxHeight)&b=\(quality.bitrateKbps)&ss=\(ss)&sw=\(sw)&vw=\(max(0, sourceWidth))&vh=\(max(0, sourceHeight))&fps=\(fps)")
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

    /// Terminates active transcoders for `itemIds`, unregisters targets, and releases pooled SMB/NFS handles
    /// and RAM edge caches prior to remote file deletion so NAS servers do not reject `unlink` with busy errors.
    func prepareForFileDeletion(itemIds: [UUID], isPrivate: Bool) {
        let idSet = Set(itemIds)
        var procsToStop: [Process] = []
        registryLock.lock()
        for id in itemIds {
            targets.removeValue(forKey: id)
            transcodeTelemetry.removeValue(forKey: id)
        }
        for (procId, entry) in activeTranscodeProcesses where idSet.contains(entry.itemId) {
            procsToStop.append(entry.process)
            activeTranscodeProcesses.removeValue(forKey: procId)
        }
        registryLock.unlock()

        for proc in procsToStop where proc.isRunning {
            proc.terminate()
        }
        if isPrivate {
            edgeCacheLock.withLock { privateEdgeCache.removeAllObjects() }
            purgePrivateSMBHandles()
            purgePrivateNFSHandles()
        } else {
            normalEdgeCache.removeAllObjects()
            purgeNormalSMBHandles()
            purgeNormalNFSHandles()
        }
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
        purgePrivateNFSHandles()
        WebDAVSessionPool.shared.purgePrivate()
        NFSClient.clearVersionCache()
        edgeCacheLock.withLock { privateEdgeCache.removeAllObjects() }
    }

    /// Immediately terminates all local ffmpeg transcoders and closes all pooled SMB2/NFS/WebDAV handles on Mac sleep/lid-close.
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
        purgeAllNFSHandles()
        WebDAVSessionPool.shared.purgeAll()
    }

    func activeTranscodeCount(includePrivate: Bool) -> Int {
        registryLock.lock()
        defer { registryLock.unlock() }
        return activeTranscodeProcesses.values.filter { entry in
            entry.process.isRunning && (includePrivate || !entry.isPrivate)
        }.count
    }

    func pooledSMBHandleCount() -> Int {
        smbPoolLock.lock()
        defer { smbPoolLock.unlock() }
        return smbHandlePool.values.reduce(0) { $0 + $1.count }
    }

    /// Releases idle pooled SMB/NFS/WebDAV handles and RAM edge cache without interrupting active playback streams.
    func trimMemoryCaches(isPrivate: Bool) {
        if isPrivate {
            edgeCacheLock.withLock { privateEdgeCache.removeAllObjects() }
            purgePrivateSMBHandles()
            purgePrivateNFSHandles()
            WebDAVSessionPool.shared.purgePrivate()
        } else {
            normalEdgeCache.removeAllObjects()
            purgeNormalSMBHandles()
            purgeNormalNFSHandles()
            WebDAVSessionPool.shared.purgeNormal()
        }
    }

    private func validEdgeEntryLocked(cache: NSCache<NSString, FileEdgeCacheEntry>, key: StreamKey, expectedFileSize: Int64? = nil) -> FileEdgeCacheEntry? {
        guard key.isCurrent, let entry = cache.object(forKey: key.identity as NSString) else { return nil }
        if Date().timeIntervalSince(entry.cachedAt) > Self.edgeCacheTTL {
            cache.removeObject(forKey: key.identity as NSString)
            return nil
        }
        if let expected = expectedFileSize, expected > 0, entry.fileSize != expected {
            cache.removeObject(forKey: key.identity as NSString)
            return nil
        }
        return entry
    }

    private func cachedEdgeSlice(key: StreamKey, isPrivate: Bool, start: Int64, endInclusive: Int64, expectedFileSize: Int64? = nil) -> (fileSize: Int64, data: Data)? {
        let cache = isPrivate ? privateEdgeCache : normalEdgeCache
        edgeCacheLock.lock()
        defer { edgeCacheLock.unlock() }
        guard let entry = validEdgeEntryLocked(cache: cache, key: key, expectedFileSize: expectedFileSize) else { return nil }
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

    private func lookupCachedFileSize(key: StreamKey, isPrivate: Bool, expectedFileSize: Int64? = nil) -> Int64? {
        let cache = isPrivate ? privateEdgeCache : normalEdgeCache
        edgeCacheLock.lock()
        defer { edgeCacheLock.unlock() }
        return validEdgeEntryLocked(cache: cache, key: key, expectedFileSize: expectedFileSize)?.fileSize
    }

    // Pooled SMB/NFS handles can be stale. Validate them on edge reads before
    // sending headers, but never expand a small range to fill the cache.
    private func populateEdgeCacheIfNeeded(
        key: StreamKey, isPrivate: Bool, totalSize: Int64, start: Int64, end: Int64,
        readSlice: (UInt64, Int) -> Data?
    ) {
        guard key.isCurrent, let length = MediaEdgeRead.length(start: start, end: end, size: totalSize),
              let data = readSlice(UInt64(start), length), data.count == length else { return }
        storeEdge(key: key, isPrivate: isPrivate, totalSize: totalSize, start: start, data: data)
    }

    private func storeEdge(key: StreamKey, isPrivate: Bool, totalSize: Int64, start: Int64, data: Data) {
        let cache = isPrivate ? privateEdgeCache : normalEdgeCache
        edgeCacheLock.lock()
        defer { edgeCacheLock.unlock() }
        guard key.isCurrent else { return }
        let entry = validEdgeEntryLocked(cache: cache, key: key, expectedFileSize: totalSize)
            ?? FileEdgeCacheEntry(fileSize: totalSize)
        if start == 0 {
            guard data.count > (entry.headData?.count ?? 0) else { return }
            entry.headData = data
        } else {
            guard start + Int64(data.count) == totalSize,
                  data.count > (entry.tailData?.count ?? 0) else { return }
            entry.tailOffset = start
            entry.tailData = data
        }
        let cost = (entry.headData?.count ?? 0) + (entry.tailData?.count ?? 0)
        cache.setObject(entry, forKey: key.identity as NSString, cost: cost)
    }

    private func purgeNormalSMBHandles() {
        var toClose: [SMBReadHandle] = []
        smbPoolLock.lock()
        for (k, list) in smbHandlePool where !k.isPrivate {
            toClose.append(contentsOf: list.map(\.handle))
            smbHandlePool.removeValue(forKey: k)
        }
        smbPoolLock.unlock()
        for h in toClose { h.close(nonBlocking: true) }
    }

    private func purgeAllSMBHandles() {
        var toClose: [SMBReadHandle] = []
        smbPoolLock.lock()
        for list in smbHandlePool.values {
            toClose.append(contentsOf: list.map(\.handle))
        }
        smbHandlePool.removeAll()
        smbPoolLock.unlock()
        for h in toClose { h.close(nonBlocking: true) }
    }

    private func checkoutSMBHandle(config: SMBConfig, relativePath: String, key: StreamKey) throws -> (handle: SMBReadHandle, reused: Bool, key: StreamKey) {
        let now = Date()
        var staleToClose: [SMBReadHandle] = []
        var picked: SMBReadHandle?

        smbPoolLock.lock()
        guard key.isCurrent else {
            smbPoolLock.unlock()
            throw CancellationError()
        }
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

        for old in staleToClose { old.close(nonBlocking: true) }
        if let picked {
            return (picked, true, key)
        }
        let fresh = try SMBReadHandle(config: config, relativePath: relativePath)
        return (fresh, false, key)
    }

    private func releaseSMBHandle(_ handle: SMBReadHandle, key: StreamKey, isPrivate: Bool, healthy: Bool) {
        guard healthy else {
            handle.close(nonBlocking: true)
            return
        }
        let now = Date()
        var evicted: [SMBReadHandle] = []

        smbPoolLock.lock()
        guard key.isCurrent else {
            smbPoolLock.unlock()
            handle.close(nonBlocking: true)
            return
        }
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
            var oldestKey: StreamKey?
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

        for old in evicted { old.close(nonBlocking: true) }
    }

    private func purgePrivateSMBHandles() {
        var toClose: [SMBReadHandle] = []
        smbPoolLock.lock()
        for (k, list) in smbHandlePool where k.isPrivate {
            toClose.append(contentsOf: list.map(\.handle))
            smbHandlePool.removeValue(forKey: k)
        }
        smbPoolLock.unlock()
        for h in toClose { h.close(nonBlocking: true) }
    }

    // MARK: - Idle NFS Handle Pool (20s TTL)

    private func checkoutNFSHandle(config: NFSConfig, relativePath: String, key: StreamKey) throws -> (handle: NFSReadHandle, reused: Bool, key: StreamKey) {
        let now = Date()
        var staleToClose: [NFSReadHandle] = []
        var picked: NFSReadHandle?

        nfsPoolLock.lock()
        guard key.isCurrent else {
            nfsPoolLock.unlock()
            throw CancellationError()
        }
        if var list = nfsHandlePool[key] {
            while let last = list.popLast() {
                if now.timeIntervalSince(last.returnedAt) <= nfsPoolIdleTTL && last.handle.isHealthy {
                    picked = last.handle
                    break
                } else {
                    staleToClose.append(last.handle)
                }
            }
            if list.isEmpty {
                nfsHandlePool.removeValue(forKey: key)
            } else {
                nfsHandlePool[key] = list
            }
        }
        nfsPoolLock.unlock()

        for old in staleToClose { old.close(nonBlocking: true) }
        if let picked { return (picked, true, key) }
        let fresh = try NFSReadHandle(config: config, relativePath: relativePath)
        return (fresh, false, key)
    }

    private func releaseNFSHandle(_ handle: NFSReadHandle, key: StreamKey, isPrivate: Bool, healthy: Bool) {
        guard healthy && handle.isHealthy else {
            handle.close(nonBlocking: true)
            return
        }
        let now = Date()
        var evicted: [NFSReadHandle] = []

        nfsPoolLock.lock()
        guard key.isCurrent else {
            nfsPoolLock.unlock()
            handle.close(nonBlocking: true)
            return
        }
        for (k, entries) in nfsHandlePool {
            let kept = entries.filter { entry in
                if now.timeIntervalSince(entry.returnedAt) > nfsPoolIdleTTL {
                    evicted.append(entry.handle)
                    return false
                }
                return true
            }
            if kept.isEmpty { nfsHandlePool.removeValue(forKey: k) } else { nfsHandlePool[k] = kept }
        }
        var bucket = nfsHandlePool[key] ?? []
        bucket.append(PooledNFSEntry(handle: handle, returnedAt: now, isPrivate: isPrivate))
        while bucket.count > nfsPoolMaxPerKey {
            evicted.append(bucket.removeFirst().handle)
        }
        nfsHandlePool[key] = bucket

        var totalCount = nfsHandlePool.values.reduce(0) { $0 + $1.count }
        while totalCount > nfsPoolMaxTotal {
            var oldestKey: StreamKey?
            var oldestDate = Date.distantFuture
            for (k, list) in nfsHandlePool {
                if let first = list.first, first.returnedAt < oldestDate {
                    oldestDate = first.returnedAt
                    oldestKey = k
                }
            }
            guard let dropKey = oldestKey, var list = nfsHandlePool[dropKey], !list.isEmpty else { break }
            evicted.append(list.removeFirst().handle)
            if list.isEmpty { nfsHandlePool.removeValue(forKey: dropKey) } else { nfsHandlePool[dropKey] = list }
            totalCount -= 1
        }
        nfsPoolLock.unlock()
        for old in evicted { old.close(nonBlocking: true) }
    }

    private func purgeNormalNFSHandles() {
        var toClose: [NFSReadHandle] = []
        nfsPoolLock.lock()
        for (k, list) in nfsHandlePool where !k.isPrivate {
            toClose.append(contentsOf: list.map(\.handle))
            nfsHandlePool.removeValue(forKey: k)
        }
        nfsPoolLock.unlock()
        for h in toClose { h.close(nonBlocking: true) }
    }

    private func purgePrivateNFSHandles() {
        var toClose: [NFSReadHandle] = []
        nfsPoolLock.lock()
        for (k, list) in nfsHandlePool where k.isPrivate {
            toClose.append(contentsOf: list.map(\.handle))
            nfsHandlePool.removeValue(forKey: k)
        }
        nfsPoolLock.unlock()
        for h in toClose { h.close(nonBlocking: true) }
    }

    private func purgeAllNFSHandles() {
        var toClose: [NFSReadHandle] = []
        nfsPoolLock.lock()
        for list in nfsHandlePool.values { toClose.append(contentsOf: list.map(\.handle)) }
        nfsHandlePool.removeAll()
        nfsPoolLock.unlock()
        for h in toClose { h.close(nonBlocking: true) }
    }

    private func lookup(itemId: UUID) -> StreamTarget? {
        registryLock.lock()
        defer { registryLock.unlock() }
        guard let target = targets[itemId], target.isCurrent else { return nil }
        return target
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

    func recordExternalTransferBytes(_ count: Int) {
        recordTransferredBytes(count)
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

    private func updateTranscodeTelemetry(itemId: UUID, version: String, _ update: (inout TranscodeTelemetry) -> Void) {
        registryLock.lock()
        defer { registryLock.unlock() }
        guard let registered = targets[itemId], registered.version == version, registered.isCurrent else { return }
        var current = transcodeTelemetry[itemId] ?? TranscodeTelemetry()
        update(&current)
        transcodeTelemetry[itemId] = current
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
            let srcWidth = Int(queryItems.first(where: { $0.name == "vw" })?.value ?? "0") ?? 0
            let srcHeight = Int(queryItems.first(where: { $0.name == "vh" })?.value ?? "0") ?? 0
            let srcFPS = Double(queryItems.first(where: { $0.name == "fps" })?.value ?? "0") ?? 0
            handleTranscodeRequest(
                method: method,
                itemId: itemId,
                target: target,
                maxHeight: maxHeight,
                bitrateKbps: bitrateKbps,
                startSeconds: startSec,
                softwareEncoder: softwareEnc,
                sourceWidth: srcWidth,
                sourceHeight: srcHeight,
                sourceFPS: srcFPS,
                connection: connection,
                queue: queue
            )
            return
        }

        // Direct Range stream
        let queryItems = comps?.queryItems ?? []
        let isPreview = (queryItems.first(where: { $0.name == "preview" })?.value == "1")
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

        serveTarget(target, method: method, isPreview: isPreview, rangeHeader: rangeHeader,
                    extraHeaders: "", connection: connection, queue: queue)
    }

    func serveTarget(_ target: StreamTarget, method: String, isPreview: Bool, rangeHeader: String?,
                     extraHeaders: String, connection: NWConnection, queue: DispatchQueue) {
        guard target.isCurrent else { connection.cancel(); return }
        switch target.source {
        case .smb(let config, let relativePath, let fileSize):
            serveSMBDirectStream(
                poolKey: target.cacheKey("smb|\(config.username ?? "")@\(config.host):\(config.port)/\(config.share)/\(config.subpath)/\(relativePath)"),
                knownFileSize: fileSize,
                method: method,
                config: config,
                relativePath: relativePath,
                fileName: target.fileName,
                isPrivate: target.isPrivate,
                isPreview: isPreview,
                rangeHeader: rangeHeader,
                extraHeaders: extraHeaders,
                connection: connection,
                queue: queue
            )
        case .webdav(let config, let relativePath, let fileSize):
            serveWebDAVDirectStream(
                edgeKey: target.cacheKey("\(WebDAVSessionPool.poolKey(config: config, isPrivate: target.isPrivate))|\(config.subpath)/\(relativePath)"),
                method: method,
                config: config,
                relativePath: relativePath,
                knownFileSize: fileSize,
                fileName: target.fileName,
                isPrivate: target.isPrivate,
                isPreview: isPreview,
                rangeHeader: rangeHeader,
                extraHeaders: extraHeaders,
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
                isPrivate: target.isPrivate,
                rangeHeader: rangeHeader,
                extraHeaders: extraHeaders,
                connection: connection,
                queue: queue
            )
        case .nfs(let config, let relativePath, let fileSize):
            serveNFSDirectStream(
                poolKey: target.cacheKey("nfs\(config.preferredVersion ?? 0)|\(config.host):\(config.port)/\(config.exportPath)/\(config.subpath)/\(relativePath)"),
                knownFileSize: fileSize,
                method: method,
                config: config,
                relativePath: relativePath,
                fileName: target.fileName,
                isPrivate: target.isPrivate,
                isPreview: isPreview,
                rangeHeader: rangeHeader,
                extraHeaders: extraHeaders,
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
        poolKey: StreamKey,
        knownFileSize: Int64,
        method: String,
        config: SMBConfig,
        relativePath: String,
        fileName: String,
        isPrivate: Bool,
        isPreview: Bool,
        rangeHeader: String?,
        extraHeaders: String = "",
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        let mime = mimeType(for: fileName)

        // Ultra-fast 0.05ms RAM hit for MKV headers / Cues index / MP4 moov atoms (zero SMB2 roundtrips!)
        if let cachedSize = lookupCachedFileSize(key: poolKey, isPrivate: isPrivate, expectedFileSize: knownFileSize > 0 ? knownFileSize : nil),
           let (start, end, isPartial) = parseRange(rangeHeader, totalSize: cachedSize) {
            if method == "HEAD" {
                let contentLength = end - start + 1
                var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
                header += "Content-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLength)\r\n"
                if isPartial { header += "Content-Range: bytes \(start)-\(end)/\(cachedSize)\r\n" }
                header += extraHeaders
                header += "Connection: close\r\n\r\n"
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            if let hit = cachedEdgeSlice(key: poolKey, isPrivate: isPrivate, start: start, endInclusive: end, expectedFileSize: cachedSize) {
                let contentLength = end - start + 1
                var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
                header += "Content-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLength)\r\n"
                if isPartial { header += "Content-Range: bytes \(start)-\(end)/\(hit.fileSize)\r\n" }
                header += extraHeaders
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
                let cancelCallbackLock = NSLock()
                var onCancelExtra: (() -> Void)?
                let triggerCancel: () -> Void = {
                    cancelled.set()
                    cancelCallbackLock.lock()
                    let cb = onCancelExtra
                    onCancelExtra = nil
                    cancelCallbackLock.unlock()
                    cb?()
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .cancelled, .failed: triggerCancel()
                    default: break
                    }
                }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                    if isComplete || error != nil {
                        triggerCancel()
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
                            let lease = try self.checkoutSMBHandle(config: config, relativePath: relativePath, key: poolKey)
                            if isPreview {
                                self.streamSMBOnDemandLoop(
                                    connection: connection,
                                    handle: lease.handle,
                                    config: config,
                                    relativePath: relativePath,
                                    poolKey: poolKey,
                                    isPrivate: isPrivate,
                                    canRetryStaleHandle: lease.reused,
                                    offset: UInt64(nextOffset),
                                    endInclusive: UInt64(end),
                                    chunkSize: 128 * 1024,
                                    cancelled: cancelled,
                                    queue: queue
                                )
                            } else {
                                self.startSMBPipelinedStreaming(
                                    connection: connection,
                                    handle: lease.handle,
                                    config: config,
                                    relativePath: relativePath,
                                    poolKey: poolKey,
                                    isPrivate: isPrivate,
                                    canRetryStaleHandle: lease.reused,
                                    isFirstChunk: false,
                                    startOffset: UInt64(nextOffset),
                                    endInclusive: UInt64(end),
                                    cancelled: cancelled,
                                    registerReceiveHook: false,
                                    attachCancelHook: { hook in
                                        cancelCallbackLock.lock()
                                        if cancelled.isSet {
                                            cancelCallbackLock.unlock()
                                            hook()
                                        } else {
                                            onCancelExtra = hook
                                            cancelCallbackLock.unlock()
                                        }
                                    },
                                    queue: queue
                                )
                            }
                        } catch {
                            connection.cancel()
                        }
                    }
                })
                return
            }
        }

        do {
            let lease = try checkoutSMBHandle(config: config, relativePath: relativePath, key: poolKey)
            var handle = lease.handle
            var canRetryStale = lease.reused
            var totalSize = handle.fileSize
            guard totalSize > 0 else {
                releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: false)
                sendError(connection, status: "404 Not Found")
                return
            }

            if method == "HEAD" {
                guard let (start, end, isPartial) = parseRange(rangeHeader, totalSize: totalSize) else {
                    releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: true)
                    let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
                let contentLength = end - start + 1
                var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
                header += "Content-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLength)\r\n"
                if isPartial { header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n" }
                header += extraHeaders
                header += "Connection: close\r\n\r\n"
                releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: true)
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            // Validate/populate edge cache BEFORE building HTTP headers so a stale-handle reopen reflects live file size!
            if let (probeStart, probeEnd, _) = parseRange(rangeHeader, totalSize: totalSize) {
                populateEdgeCacheIfNeeded(key: poolKey, isPrivate: isPrivate, totalSize: totalSize, start: probeStart, end: probeEnd) { off, len in
                    try? handle.pread(offset: off, length: len)
                }
                if !handle.isHealthy && canRetryStale {
                    handle.close()
                    handle = try SMBReadHandle(config: config, relativePath: relativePath)
                    canRetryStale = false
                    totalSize = handle.fileSize
                    if totalSize > 0, let (freshStart, freshEnd, _) = parseRange(rangeHeader, totalSize: totalSize) {
                        populateEdgeCacheIfNeeded(key: poolKey, isPrivate: isPrivate, totalSize: totalSize, start: freshStart, end: freshEnd) { off, len in
                            try? handle.pread(offset: off, length: len)
                        }
                    }
                }
            }
            guard totalSize > 0 else {
                releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: false)
                sendError(connection, status: "404 Not Found")
                return
            }

            guard let (start, end, isPartial) = parseRange(rangeHeader, totalSize: totalSize) else {
                releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: handle.isHealthy)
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
            header += extraHeaders
            header += "Connection: close\r\n\r\n"

            // Single edge-cache lookup: satisfies full RAM hit immediately, or emits 256 KB head prefix on cold-open!
            var initialPayload = Data(header.utf8)
            var streamStartOffset = start
            var initialIsFirstChunk = true
            if let hit = cachedEdgeSlice(key: poolKey, isPrivate: isPrivate, start: start, endInclusive: end, expectedFileSize: totalSize) {
                initialPayload.append(hit.data)
                streamStartOffset = start + Int64(hit.data.count)
                initialIsFirstChunk = false
                if streamStartOffset > end {
                    releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: handle.isHealthy)
                    connection.send(content: initialPayload, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
            }

            let cancelled = ManagedFlag()
            let cancelCallbackLock = NSLock()
            var onCancelExtra: (() -> Void)?
            let triggerCancel: () -> Void = {
                cancelled.set()
                cancelCallbackLock.lock()
                let cb = onCancelExtra
                onCancelExtra = nil
                cancelCallbackLock.unlock()
                cb?()
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .cancelled, .failed:
                    triggerCancel()
                default:
                    break
                }
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                if isComplete || error != nil {
                    triggerCancel()
                    connection.cancel()
                }
            }

            let activeHandle = handle
            let retryStale = canRetryStale
            let resumeStart = streamStartOffset
            let firstChunkFlag = initialIsFirstChunk
            connection.send(content: initialPayload, completion: .contentProcessed { [weak self] error in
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
                if isPreview {
                    queue.async {
                        self.streamSMBOnDemandLoop(
                            connection: connection,
                            handle: activeHandle,
                            config: config,
                            relativePath: relativePath,
                            poolKey: poolKey,
                            isPrivate: isPrivate,
                            canRetryStaleHandle: retryStale,
                            offset: UInt64(resumeStart),
                            endInclusive: UInt64(end),
                            chunkSize: 128 * 1024,
                            cancelled: cancelled,
                            queue: queue
                        )
                    }
                    return
                }
                self.startSMBPipelinedStreaming(
                    connection: connection,
                    handle: activeHandle,
                    config: config,
                    relativePath: relativePath,
                    poolKey: poolKey,
                    isPrivate: isPrivate,
                    canRetryStaleHandle: retryStale,
                    isFirstChunk: firstChunkFlag,
                    startOffset: UInt64(resumeStart),
                    endInclusive: UInt64(end),
                    cancelled: cancelled,
                    registerReceiveHook: false,
                    attachCancelHook: { hook in
                        cancelCallbackLock.lock()
                        if cancelled.isSet {
                            cancelCallbackLock.unlock()
                            hook()
                        } else {
                            onCancelExtra = hook
                            cancelCallbackLock.unlock()
                        }
                    },
                    queue: queue
                )
            })
        } catch {
            if !isPrivate { print("[SMBBridge] Open failed") }
            sendError(connection, status: "502 Bad Gateway")
        }
    }

    /// Launches a thread-safe double-buffered SMB2 read-ahead pipeline:
    /// while chunk N (4 MB) is being transmitted over TCP/Wi-Fi, chunk N+1 (4 MB) is pre-fetched
    /// concurrently from the NAS on a dedicated serial I/O queue that exclusively owns `SMBReadHandle`.
    /// Lightweight on-demand 128 KB reader for `?preview=1` hover/cover extractions (zero 4 MB speculative prefetch).
    private func streamSMBOnDemandLoop(
        connection: NWConnection,
        handle: SMBReadHandle,
        config: SMBConfig,
        relativePath: String,
        poolKey: StreamKey,
        isPrivate: Bool,
        canRetryStaleHandle: Bool,
        offset: UInt64,
        endInclusive: UInt64,
        chunkSize: UInt64,
        cancelled: ManagedFlag,
        queue: DispatchQueue
    ) {
        if cancelled.isSet || offset > endInclusive {
            releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: handle.isHealthy)
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let toRead = Int(min(chunkSize, endInclusive - offset + 1))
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
                self.streamSMBOnDemandLoop(
                    connection: connection,
                    handle: activeHandle,
                    config: config,
                    relativePath: relativePath,
                    poolKey: poolKey,
                    isPrivate: isPrivate,
                    canRetryStaleHandle: false,
                    offset: nextOffset,
                    endInclusive: endInclusive,
                    chunkSize: chunkSize,
                    cancelled: cancelled,
                    queue: queue
                )
            }
        })
    }

    private func startSMBPipelinedStreaming(
        connection: NWConnection,
        handle: SMBReadHandle,
        config: SMBConfig,
        relativePath: String,
        poolKey: StreamKey,
        isPrivate: Bool,
        canRetryStaleHandle: Bool,
        isFirstChunk: Bool,
        startOffset: UInt64,
        endInclusive: UInt64,
        cancelled: ManagedFlag,
        registerReceiveHook: Bool = true,
        attachCancelHook: ((@escaping () -> Void) -> Void)? = nil,
        queue: DispatchQueue
    ) {
        var activeHandle = handle
        var allowStaleRetry = canRetryStaleHandle

        // A cached prefix has already supplied the first bytes. On a cold seek,
        // return a small slice before increasing the sequential read window.
        guard !cancelled.isSet else {
            releaseSMBHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: handle.isHealthy)
            connection.cancel()
            return
        }
        let pipeline = ReadAheadPipeline(
            startOffset: startOffset,
            endInclusive: endInclusive,
            firstChunkSize: isFirstChunk ? SMBReadWindow.initial : SMBReadWindow.remainder,
            steadyChunkSize: SMBReadWindow.limit(slice: handle.maxReadSize),
            adaptiveSMB: true,
            deliveryQueue: queue,
            readChunk: { offset, length in
                do {
                    let data = try activeHandle.pread(offset: offset, length: length)
                    allowStaleRetry = false
                    return data
                } catch {
                    activeHandle.close()
                    if allowStaleRetry, !cancelled.isSet,
                       let fresh = try? SMBReadHandle(config: config, relativePath: relativePath),
                       let retried = try? fresh.pread(offset: offset, length: length) {
                        activeHandle = fresh
                        allowStaleRetry = false
                        return retried
                    }
                    throw error
                }
            },
            onRelease: { [weak self] healthy in
                if let self {
                    self.releaseSMBHandle(activeHandle, key: poolKey, isPrivate: isPrivate, healthy: healthy && activeHandle.isHealthy)
                } else {
                    activeHandle.close()
                }
            }
        )

        if let attachCancelHook {
            attachCancelHook { pipeline.cancel() }
        } else {
            connection.stateUpdateHandler = { state in
                switch state {
                case .cancelled, .failed:
                    cancelled.set()
                    pipeline.cancel()
                default:
                    break
                }
            }
            if registerReceiveHook {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                    if isComplete || error != nil {
                        cancelled.set()
                        pipeline.cancel()
                        connection.cancel()
                    }
                }
            }
        }

        if cancelled.isSet {
            pipeline.cancel()
            connection.cancel()
            return
        }

        drainPipelineLoop(connection: connection, pipeline: pipeline, cancelled: cancelled)
    }

    private func drainPipelineLoop(
        connection: NWConnection,
        pipeline: ReadAheadPipeline,
        cancelled: ManagedFlag
    ) {
        if cancelled.isSet {
            pipeline.cancel()
            connection.cancel()
            return
        }
        pipeline.nextChunk { [weak self] chunk in
            guard let self else {
                pipeline.cancel()
                connection.cancel()
                return
            }
            if cancelled.isSet {
                pipeline.cancel()
                connection.cancel()
                return
            }
            guard let chunk, !chunk.isEmpty else {
                if pipeline.didFinishCleanly {
                    connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                } else {
                    connection.cancel()
                }
                return
            }
            self.recordTransferredBytes(chunk.count)
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                guard let self else {
                    pipeline.cancel()
                    connection.cancel()
                    return
                }
                if error != nil || cancelled.isSet {
                    pipeline.cancel()
                    connection.cancel()
                    return
                }
                self.drainPipelineLoop(connection: connection, pipeline: pipeline, cancelled: cancelled)
            })
        }
    }

    // MARK: - Unified Chunked Range Streaming (WebDAV / NFS / Local)

    private func serveChunkedRangeStream(
        method: String,
        fileName: String,
        totalSize: Int64,
        chunkSize: Int,
        rangeHeader: String?,
        connection: NWConnection,
        queue: DispatchQueue,
        readChunk: @escaping (UInt64, Int) -> Data?,
        onClose: @escaping () -> Void
    ) {
        guard totalSize > 0 else {
            onClose()
            sendError(connection, status: "404 Not Found")
            return
        }
        guard let (start, end, isPartial) = HTTPMediaHelper.parseByteRange(rangeHeader, totalSize: totalSize) else {
            onClose()
            let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let contentLength = end - start + 1
        var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(HTTPMediaHelper.videoMimeType(for: fileName))\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Content-Length: \(contentLength)\r\n"
        if isPartial {
            header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        if method == "HEAD" {
            onClose()
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let cancelled = AtomicFlag()
        let closed = AtomicFlag()
        let closeOnce: () -> Void = {
            if closed.claimOnce() { onClose() }
        }
        connection.stateUpdateHandler = { state in
            if case .cancelled = state { cancelled.set(); closeOnce() }
            if case .failed = state { cancelled.set(); closeOnce() }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
            if isComplete || error != nil {
                cancelled.set()
                closeOnce()
                connection.cancel()
            }
        }

        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil || cancelled.isSet {
                closeOnce()
                connection.cancel()
                return
            }
            self?.streamChunkedLoop(
                connection: connection,
                offset: UInt64(start),
                endInclusive: UInt64(end),
                chunkSize: UInt64(chunkSize),
                cancelled: cancelled,
                closeOnce: closeOnce,
                readChunk: readChunk,
                queue: queue
            )
        })
    }

    private func streamChunkedLoop(
        connection: NWConnection,
        offset: UInt64,
        endInclusive: UInt64,
        chunkSize: UInt64,
        cancelled: AtomicFlag,
        closeOnce: @escaping () -> Void,
        readChunk: @escaping (UInt64, Int) -> Data?,
        queue: DispatchQueue
    ) {
        if cancelled.isSet || offset > endInclusive {
            closeOnce()
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let toRead = Int(min(chunkSize, endInclusive - offset + 1))
        guard let chunk = readChunk(offset, toRead), !chunk.isEmpty, chunk.count <= toRead, !cancelled.isSet else {
            closeOnce()
            connection.cancel()
            return
        }
        recordTransferredBytes(chunk.count)
        let nextOffset = offset + UInt64(chunk.count)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error != nil || cancelled.isSet {
                closeOnce()
                connection.cancel()
                return
            }
            queue.async {
                self?.streamChunkedLoop(
                    connection: connection,
                    offset: nextOffset,
                    endInclusive: endInclusive,
                    chunkSize: chunkSize,
                    cancelled: cancelled,
                    closeOnce: closeOnce,
                    readChunk: readChunk,
                    queue: queue
                )
            }
        })
    }

    // MARK: - Direct WebDAV Range Streaming (Pooled TLS/HTTP2 Session + Edge Cache + ReadAheadPipeline)

    private func serveWebDAVDirectStream(
        edgeKey: StreamKey,
        method: String,
        config: WebDAVConfig,
        relativePath: String,
        knownFileSize: Int64,
        fileName: String,
        isPrivate: Bool,
        isPreview: Bool,
        rangeHeader: String?,
        extraHeaders: String = "",
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        if tryServeEdgeCachedRange(
            edgeKey: edgeKey,
            isPrivate: isPrivate,
            isPreview: isPreview,
            expectedFileSize: knownFileSize > 0 ? knownFileSize : nil,
            method: method,
            fileName: fileName,
            rangeHeader: rangeHeader,
            extraHeaders: extraHeaders,
            connection: connection,
            queue: queue,
            openContinuation: {
                guard let h = try? WebDAVReadHandle(config: config, relativePath: relativePath, knownFileSize: knownFileSize > 0 ? knownFileSize : nil, isPrivate: isPrivate, generation: edgeKey.privateGeneration) else {
                    return nil
                }
                return (
                    readChunk: { off, len in try h.pread(offset: off, length: len) },
                    onCancel: { h.close() },
                    onRelease: { _ in h.close() }
                )
            }
        ) {
            return
        }
        do {
            let handle = try WebDAVReadHandle(
                config: config,
                relativePath: relativePath,
                knownFileSize: knownFileSize > 0 ? knownFileSize : nil,
                isPrivate: isPrivate, generation: edgeKey.privateGeneration
            )
            let totalSize = handle.fileSize
            guard totalSize > 0 else {
                handle.close()
                sendError(connection, status: "404 Not Found")
                return
            }
            guard let (start, end, isPartial) = HTTPMediaHelper.parseByteRange(rangeHeader, totalSize: totalSize) else {
                handle.close()
                let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let contentLength = end - start + 1
            var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            header += "Content-Type: \(HTTPMediaHelper.videoMimeType(for: fileName))\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLength)\r\n"
            if isPartial { header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n" }
            header += extraHeaders
            header += "Connection: close\r\n\r\n"

            if method == "HEAD" {
                handle.close()
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            // The cache-hit path already returned above. Install disconnect hooks
            // before issuing the first GET, and reuse its bytes for the edge cache.
            let initialPayload = Data(header.utf8)
            let edgeLength = MediaEdgeRead.length(start: start, end: end, size: totalSize)
            let read: (UInt64, Int) throws -> Data = { [weak self] off, len in
                let data = try handle.pread(offset: off, length: len)
                if let edgeLength, off == UInt64(start), data.count == edgeLength {
                    self?.storeEdge(key: edgeKey, isPrivate: isPrivate, totalSize: totalSize, start: start, data: data)
                }
                return data
            }

            if isPreview {
                let cancelled = AtomicFlag()
                let closed = AtomicFlag()
                let closeOnce: () -> Void = { if closed.claimOnce() { handle.close() } }
                connection.stateUpdateHandler = { state in
                    if case .cancelled = state { cancelled.set(); closeOnce() }
                    if case .failed = state { cancelled.set(); closeOnce() }
                }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, err in
                    if isComplete || err != nil { cancelled.set(); closeOnce(); connection.cancel() }
                }
                connection.send(content: initialPayload, completion: .contentProcessed { [weak self] error in
                    if error != nil || cancelled.isSet { closeOnce(); connection.cancel(); return }
                    self?.streamChunkedLoop(
                        connection: connection,
                        offset: UInt64(start),
                        endInclusive: UInt64(end),
                        chunkSize: 128 * 1024,
                        cancelled: cancelled,
                        closeOnce: closeOnce,
                        readChunk: { off, len in try? read(off, len) },
                        queue: queue
                    )
                })
                return
            }

            startGenericPipelinedResponse(
                connection: connection,
                initialPayload: initialPayload,
                startOffset: UInt64(start),
                endInclusive: UInt64(end),
                firstChunkSize: MediaEdgeRead.firstChunk,
                steadyChunkSize: 2 * 1024 * 1024,
                queue: queue,
                readChunk: read,
                onCancel: { handle.close() },
                onRelease: { _ in handle.close() }
            )
        } catch {
            if !isPrivate {
                print("[MediaBridge] WebDAV open failed for \(relativePath): \(error)")
                fflush(stdout)
            }
            sendError(connection, status: "502 Bad Gateway")
        }
    }

    // MARK: - Direct FTP / FTPS Continuous Range Streaming

    private func serveFTPDirectStream(
        method: String,
        config: FTPConfig,
        relativePath: String,
        knownFileSize: Int64,
        fileName: String,
        isPrivate: Bool,
        rangeHeader: String?,
        extraHeaders: String = "",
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
            guard let (start, end, isPartial) = HTTPMediaHelper.parseByteRange(rangeHeader, totalSize: totalSize) else {
                let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            let contentLength = end - start + 1
            var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            header += "Content-Type: \(HTTPMediaHelper.videoMimeType(for: fileName))\r\n"
            header += "Accept-Ranges: bytes\r\n"
            header += "Content-Length: \(contentLength)\r\n"
            if isPartial {
                header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
            }
            header += extraHeaders
            header += "Connection: close\r\n\r\n"

            if method == "HEAD" {
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            let cancelled = AtomicFlag()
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
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try handle.streamRange(start: start, endInclusive: end) { chunk in
                            guard !cancelled.isSet else { return false }
                            self?.recordTransferredBytes(chunk.count)
                            let sem = DispatchSemaphore(value: 0)
                            let sendFailed = AtomicFlag()
                            connection.send(content: chunk, completion: .contentProcessed { err in
                                if err != nil { sendFailed.set() }
                                sem.signal()
                            })
                            if sem.wait(timeout: .now() + 30) == .timedOut || sendFailed.isSet || cancelled.isSet {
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
            if !isPrivate {
                print("[MediaBridge] FTP/FTPS open failed")
                fflush(stdout)
            }
            sendError(connection, status: "502 Bad Gateway")
        }
    }

    // MARK: - Direct NFS Range Streaming (Pooled Handle + Edge Cache + Async ReadAheadPipeline)

    private func serveNFSDirectStream(
        poolKey: StreamKey,
        knownFileSize: Int64,
        method: String,
        config: NFSConfig,
        relativePath: String,
        fileName: String,
        isPrivate: Bool,
        isPreview: Bool,
        rangeHeader: String?,
        extraHeaders: String = "",
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        if tryServeEdgeCachedRange(
            edgeKey: poolKey,
            isPrivate: isPrivate,
            isPreview: isPreview,
            expectedFileSize: knownFileSize > 0 ? knownFileSize : nil,
            method: method,
            fileName: fileName,
            rangeHeader: rangeHeader,
            extraHeaders: extraHeaders,
            connection: connection,
            queue: queue,
            openContinuation: { [weak self] in
                guard let self, let lease = try? self.checkoutNFSHandle(config: config, relativePath: relativePath, key: poolKey) else {
                    return nil
                }
                var activeHandle = lease.handle
                var allowStaleRetry = lease.reused
                let stopped = AtomicFlag()
                return (
                    readChunk: { off, len in
                        do {
                            let d = try activeHandle.pread(offset: off, length: len)
                            allowStaleRetry = false
                            return d
                        } catch {
                            activeHandle.close()
                            if allowStaleRetry, !stopped.isSet, poolKey.isCurrent,
                               let fresh = try? NFSReadHandle(config: config, relativePath: relativePath),
                               let retried = try? fresh.pread(offset: off, length: len) {
                                activeHandle = fresh
                                allowStaleRetry = false
                                return retried
                            }
                            throw error
                        }
                    },
                    onCancel: { stopped.set() },
                    onRelease: { [weak self] healthy in
                        if let self {
                            self.releaseNFSHandle(activeHandle, key: poolKey, isPrivate: isPrivate, healthy: healthy && activeHandle.isHealthy)
                        } else {
                            activeHandle.close()
                        }
                    }
                )
            }
        ) {
            return
        }
        do {
            let lease = try checkoutNFSHandle(config: config, relativePath: relativePath, key: poolKey)
            var handle = lease.handle
            var canRetryStale = lease.reused
            var totalSize = handle.fileSize
            guard totalSize > 0 else {
                releaseNFSHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: false)
                sendError(connection, status: "404 Not Found")
                return
            }

            if method == "HEAD" {
                guard let (start, end, isPartial) = HTTPMediaHelper.parseByteRange(rangeHeader, totalSize: totalSize) else {
                    releaseNFSHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: true)
                    let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
                let contentLength = end - start + 1
                var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
                header += "Content-Type: \(HTTPMediaHelper.videoMimeType(for: fileName))\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLength)\r\n"
                if isPartial { header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n" }
                header += extraHeaders
                header += "Connection: close\r\n\r\n"
                releaseNFSHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: true)
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            // Populate/verify edge cache & reopen stale pooled NFS handle BEFORE building HTTP headers!
            if let (probeStart, probeEnd, _) = HTTPMediaHelper.parseByteRange(rangeHeader, totalSize: totalSize) {
                populateEdgeCacheIfNeeded(key: poolKey, isPrivate: isPrivate, totalSize: totalSize, start: probeStart, end: probeEnd) { off, len in
                    try? handle.pread(offset: off, length: len)
                }
                if !handle.isHealthy && canRetryStale {
                    handle.close()
                    handle = try NFSReadHandle(config: config, relativePath: relativePath)
                    canRetryStale = false
                    totalSize = handle.fileSize
                    if totalSize > 0, let (freshStart, freshEnd, _) = HTTPMediaHelper.parseByteRange(rangeHeader, totalSize: totalSize) {
                        populateEdgeCacheIfNeeded(key: poolKey, isPrivate: isPrivate, totalSize: totalSize, start: freshStart, end: freshEnd) { off, len in
                            try? handle.pread(offset: off, length: len)
                        }
                    }
                }
            }
            guard totalSize > 0 else {
                releaseNFSHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: false)
                sendError(connection, status: "404 Not Found")
                return
            }
            guard let (start, end, isPartial) = HTTPMediaHelper.parseByteRange(rangeHeader, totalSize: totalSize) else {
                releaseNFSHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: handle.isHealthy)
                let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let contentLength = end - start + 1
            var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            header += "Content-Type: \(HTTPMediaHelper.videoMimeType(for: fileName))\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLength)\r\n"
            if isPartial { header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n" }
            header += extraHeaders
            header += "Connection: close\r\n\r\n"

            var initialPayload = Data(header.utf8)
            var streamStart = start
            var firstChunkFlag = true
            if let hit = cachedEdgeSlice(key: poolKey, isPrivate: isPrivate, start: start, endInclusive: end, expectedFileSize: totalSize) {
                initialPayload.append(hit.data)
                streamStart = start + Int64(hit.data.count)
                firstChunkFlag = false
                if streamStart > end {
                    releaseNFSHandle(handle, key: poolKey, isPrivate: isPrivate, healthy: handle.isHealthy)
                    connection.send(content: initialPayload, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
            }

            var activeHandle = handle
            var allowRetry = canRetryStale
            let cancelled = AtomicFlag()
            if isPreview {
                let closed = AtomicFlag()
                let closeOnce: () -> Void = { [weak self] in
                    if closed.claimOnce() {
                        if let self {
                            self.releaseNFSHandle(activeHandle, key: poolKey, isPrivate: isPrivate, healthy: activeHandle.isHealthy)
                        } else {
                            activeHandle.close()
                        }
                    }
                }
                // Only the read/send completion may return the C handle to its pool.
                connection.stateUpdateHandler = { state in
                    if case .cancelled = state { cancelled.set() }
                    if case .failed = state { cancelled.set() }
                }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, err in
                    if isComplete || err != nil { cancelled.set(); connection.cancel() }
                }
                connection.send(content: initialPayload, completion: .contentProcessed { [weak self] error in
                    if error != nil || cancelled.isSet { closeOnce(); connection.cancel(); return }
                    self?.streamChunkedLoop(
                        connection: connection,
                        offset: UInt64(streamStart),
                        endInclusive: UInt64(end),
                        chunkSize: 128 * 1024,
                        cancelled: cancelled,
                        closeOnce: closeOnce,
                        readChunk: { off, len in
                            do {
                                let d = try activeHandle.pread(offset: off, length: len)
                                allowRetry = false
                                return d
                            } catch {
                                activeHandle.close()
                                if allowRetry, !cancelled.isSet, poolKey.isCurrent,
                                   let fresh = try? NFSReadHandle(config: config, relativePath: relativePath),
                                   let retried = try? fresh.pread(offset: off, length: len) {
                                    activeHandle = fresh
                                    allowRetry = false
                                    return retried
                                }
                                return nil
                            }
                        },
                        queue: queue
                    )
                })
                return
            }

            startGenericPipelinedResponse(
                connection: connection,
                initialPayload: initialPayload,
                startOffset: UInt64(streamStart),
                endInclusive: UInt64(end),
                firstChunkSize: firstChunkFlag ? MediaEdgeRead.firstChunk : 1024 * 1024,
                steadyChunkSize: 4 * 1024 * 1024,
                queue: queue,
                readChunk: { off, len in
                    do {
                        let d = try activeHandle.pread(offset: off, length: len)
                        allowRetry = false
                        return d
                    } catch {
                        activeHandle.close()
                        if allowRetry, !cancelled.isSet, poolKey.isCurrent,
                           let fresh = try? NFSReadHandle(config: config, relativePath: relativePath),
                           let retried = try? fresh.pread(offset: off, length: len) {
                            activeHandle = fresh
                            allowRetry = false
                            return retried
                        }
                        throw error
                    }
                },
                onCancel: { cancelled.set() },
                onRelease: { [weak self] healthy in
                    if let self {
                        self.releaseNFSHandle(activeHandle, key: poolKey, isPrivate: isPrivate, healthy: healthy && activeHandle.isHealthy)
                    } else {
                        activeHandle.close()
                    }
                }
            )
        } catch {
            if !isPrivate {
                print("[MediaBridge] NFS open failed for \(relativePath): \(error)")
                fflush(stdout)
            }
            sendError(connection, status: "502 Bad Gateway")
        }
    }

    private func startGenericPipelinedResponse(
        connection: NWConnection,
        initialPayload: Data,
        startOffset: UInt64,
        endInclusive: UInt64,
        firstChunkSize: UInt64,
        steadyChunkSize: UInt64,
        queue: DispatchQueue,
        readChunk: @escaping (UInt64, Int) throws -> Data,
        onCancel: (() -> Void)? = nil,
        onRelease: @escaping (Bool) -> Void
    ) {
        let cancelled = ManagedFlag()
        let cancelCallbackLock = NSLock()
        var onCancelExtra: (() -> Void)?
        let triggerCancel: () -> Void = {
            cancelled.set()
            onCancel?()
            cancelCallbackLock.lock()
            let cb = onCancelExtra
            onCancelExtra = nil
            cancelCallbackLock.unlock()
            cb?()
        }
        connection.stateUpdateHandler = { state in
            if case .cancelled = state { triggerCancel() }
            if case .failed = state { triggerCancel() }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, err in
            if isComplete || err != nil {
                triggerCancel()
                connection.cancel()
            }
        }
        connection.send(content: initialPayload, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil, !cancelled.isSet else {
                onRelease(false)
                connection.cancel()
                return
            }
            let pipeline = ReadAheadPipeline(
                startOffset: startOffset,
                endInclusive: endInclusive,
                firstChunkSize: firstChunkSize,
                steadyChunkSize: steadyChunkSize,
                deliveryQueue: queue,
                readChunk: readChunk,
                onCancel: onCancel,
                onRelease: onRelease
            )
            cancelCallbackLock.lock()
            if cancelled.isSet {
                cancelCallbackLock.unlock()
                pipeline.cancel()
                connection.cancel()
                return
            }
            onCancelExtra = { pipeline.cancel() }
            cancelCallbackLock.unlock()
            self.drainPipelineLoop(connection: connection, pipeline: pipeline, cancelled: cancelled)
        })
    }

    /// Serves a Range or HEAD request from the RAM Head/Tail edge cache for WebDAV/NFS when cached.
    private func tryServeEdgeCachedRange(
        edgeKey: StreamKey,
        isPrivate: Bool,
        isPreview: Bool,
        expectedFileSize: Int64?,
        method: String,
        fileName: String,
        rangeHeader: String?,
        extraHeaders: String = "",
        connection: NWConnection,
        queue: DispatchQueue,
        openContinuation: @escaping () -> (readChunk: (UInt64, Int) throws -> Data, onCancel: (() -> Void)?, onRelease: (Bool) -> Void)?
    ) -> Bool {
        guard let cachedSize = lookupCachedFileSize(key: edgeKey, isPrivate: isPrivate, expectedFileSize: expectedFileSize),
              let (start, end, isPartial) = HTTPMediaHelper.parseByteRange(rangeHeader, totalSize: cachedSize) else {
            return false
        }
        let mime = HTTPMediaHelper.videoMimeType(for: fileName)
        let contentLength = end - start + 1
        var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLength)\r\n"
        if isPartial { header += "Content-Range: bytes \(start)-\(end)/\(cachedSize)\r\n" }
        header += extraHeaders
        header += "Connection: close\r\n\r\n"

        if method == "HEAD" {
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return true
        }
        guard let hit = cachedEdgeSlice(key: edgeKey, isPrivate: isPrivate, start: start, endInclusive: end, expectedFileSize: cachedSize) else {
            return false
        }
        var resp = Data(header.utf8)
        resp.append(hit.data)
        let nextOffset = start + Int64(hit.data.count)
        if nextOffset > end {
            connection.send(content: resp, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return true
        }

        let cancelled = AtomicFlag()
        let cancelCallbackLock = NSLock()
        var onCancelExtra: (() -> Void)?
        let triggerCancel: () -> Void = {
            cancelled.set()
            cancelCallbackLock.lock()
            let cb = onCancelExtra
            onCancelExtra = nil
            cancelCallbackLock.unlock()
            cb?()
        }
        connection.stateUpdateHandler = { state in
            if case .cancelled = state { triggerCancel() }
            if case .failed = state { triggerCancel() }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
            if isComplete || error != nil {
                triggerCancel()
                connection.cancel()
            }
        }
        connection.send(content: resp, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil, !cancelled.isSet else {
                connection.cancel()
                return
            }
            queue.async {
                guard !cancelled.isSet, let cont = openContinuation() else {
                    connection.cancel()
                    return
                }
                if isPreview {
                    let closed = AtomicFlag()
                    let closeOnce: () -> Void = {
                        if closed.claimOnce() { cont.onRelease(true) }
                    }
                    cancelCallbackLock.lock()
                    if cancelled.isSet {
                        cancelCallbackLock.unlock()
                        closeOnce()
                        connection.cancel()
                        return
                    }
                    // Cancel network I/O immediately, but let streamChunkedLoop release
                    // the handle after any in-flight synchronous pread returns.
                    onCancelExtra = cont.onCancel
                    cancelCallbackLock.unlock()
                    self.streamChunkedLoop(
                        connection: connection,
                        offset: UInt64(nextOffset),
                        endInclusive: UInt64(end),
                        chunkSize: 128 * 1024,
                        cancelled: cancelled,
                        closeOnce: closeOnce,
                        readChunk: { off, len in try? cont.readChunk(off, len) },
                        queue: queue
                    )
                    return
                }
                let pipeline = ReadAheadPipeline(
                    startOffset: UInt64(nextOffset),
                    endInclusive: UInt64(end),
                    firstChunkSize: 1024 * 1024,
                    steadyChunkSize: 4 * 1024 * 1024,
                    deliveryQueue: queue,
                    readChunk: cont.readChunk,
                    onCancel: cont.onCancel,
                    onRelease: cont.onRelease
                )
                cancelCallbackLock.lock()
                if cancelled.isSet {
                    cancelCallbackLock.unlock()
                    pipeline.cancel()
                    connection.cancel()
                    return
                }
                onCancelExtra = { pipeline.cancel() }
                cancelCallbackLock.unlock()
                self.drainPipelineLoop(connection: connection, pipeline: pipeline, cancelled: cancelled)
            }
        })
        return true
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
        serveChunkedRangeStream(
            method: method,
            fileName: fileName,
            totalSize: totalSize,
            chunkSize: 1024 * 1024,
            rangeHeader: rangeHeader,
            connection: connection,
            queue: queue,
            readChunk: { offset, len in
                try? fh.seek(toOffset: offset)
                return try? fh.read(upToCount: len)
            },
            onClose: { try? fh.close() }
        )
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
        sourceWidth: Int = 0,
        sourceHeight: Int = 0,
        sourceFPS: Double = 0,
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

        // Skip redundant GPU->CPU->GPU scale/fps filters when dimensions are already even and within target tier!
        var vfParts: [String] = []
        let dimsEvenAndFit = sourceWidth > 0 && sourceHeight > 0
            && sourceHeight <= maxHeight
            && (sourceWidth % 2 == 0)
            && (sourceHeight % 2 == 0)
        if !dimsEvenAndFit {
            vfParts.append("scale=-2:'min(ih,\(maxHeight))':flags=fast_bilinear")
        }
        if sourceFPS <= 0 || sourceFPS > 60.5 {
            vfParts.append("fps=fps=min(source_fps\\,60)")
        }
        if !vfParts.isEmpty {
            args += ["-vf", vfParts.joined(separator: ",")]
        }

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
            "-flush_packets", "1",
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

        let isPrivateTarget = target.isPrivate
        let procId = UUID()
        let version = target.version
        guard target.isCurrent else { connection.cancel(); return }
        do {
            try process.run()
            // Close parent-side write ends immediately so EOF propagates cleanly on child exit
            try? pipe.fileHandleForWriting.close()
            try? progressPipe.fileHandleForWriting.close()
            registryLock.lock()
            // Share the purge lock so either purge owns this process or we stop it here.
            guard target.isCurrent, targets[itemId]?.version == target.version else {
                registryLock.unlock()
                if process.isRunning { process.terminate() }
                try? pipe.fileHandleForReading.close()
                try? progressPipe.fileHandleForReading.close()
                connection.cancel()
                return
            }
            activeTranscodeProcesses[procId] = (itemId, process, isPrivateTarget)
            registryLock.unlock()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            try? progressPipe.fileHandleForReading.close()
            try? progressPipe.fileHandleForWriting.close()
            if !isPrivateTarget {
                print("[SMBBridge] Failed to launch transcoder: \(error)")
            }
            sendError(connection, status: "500 Internal Server Error")
            return
        }

        updateTranscodeTelemetry(itemId: itemId, version: version) { t in
            t.startOffset = startSeconds
            t.transcodedUntil = startSeconds
            t.speed = ""
            t.bitrate = ""
            t.isActive = true
        }

        // Parse real-time ffmpeg `-progress pipe:2` telemetry (out_time_us, speed, bitrate)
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
                            self?.updateTranscodeTelemetry(itemId: itemId, version: version) { $0.transcodedUntil = absSec }
                        } else if key == "speed", val != "N/A" {
                            self?.updateTranscodeTelemetry(itemId: itemId, version: version) { $0.speed = val }
                        } else if key == "bitrate", val != "N/A" {
                            self?.updateTranscodeTelemetry(itemId: itemId, version: version) { $0.bitrate = val }
                        }
                    }
                }
            }
            try? fh.close()
            self?.updateTranscodeTelemetry(itemId: itemId, version: version) { $0.isActive = false }
        }

        let streamerLock = NSLock()
        var activeStreamer: NonBlockingPipeStreamer?

        let cleanupProcess: () -> Void = { [weak self] in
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
            self?.updateTranscodeTelemetry(itemId: itemId, version: version) { $0.isActive = false }
        }

        let cleanup: () -> Void = {
            cleanupProcess()
            streamerLock.lock()
            let s = activeStreamer
            activeStreamer = nil
            streamerLock.unlock()
            if let s {
                // NonBlockingPipeStreamer's cancelHandler owns closing `readHandle` exclusively
                s.stop()
            }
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
                cleanupProcess()
                try? pipe.fileHandleForReading.close()
                connection.cancel()
                return
            }
            let streamer = NonBlockingPipeStreamer(
                readHandle: pipe.fileHandleForReading,
                connection: connection,
                queue: queue,
                onBytesSent: { [weak self] n in self?.recordTransferredBytes(n) },
                onFinish: cleanupProcess
            )
            streamerLock.lock()
            if cancelled.isSet {
                streamerLock.unlock()
                streamer.stop()
                connection.cancel()
                return
            }
            activeStreamer = streamer
            streamerLock.unlock()
            streamer.start()
        })
    }

    // MARK: - Helpers

    private func parseRange(_ header: String?, totalSize: Int64) -> (Int64, Int64, Bool)? {
        HTTPMediaHelper.parseByteRange(header, totalSize: totalSize)
    }

    private func sendError(_ connection: NWConnection, status: String) {
        let resp = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func mimeType(for fileName: String) -> String {
        HTTPMediaHelper.videoMimeType(for: fileName)
    }
}

private typealias ManagedFlag = AtomicFlag

enum MediaEdgeRead {
    static let firstChunk: UInt64 = 256 * 1024

    static func length(start: Int64, end: Int64, size: Int64) -> Int? {
        guard start >= 0, start <= end, end < size else { return nil }
        let length = end - start + 1
        if start == 0 {
            // Tiny probes (e.g. bytes=0-1) go through the bounded range reader.
            // A two-byte cached prefix would fragment the next open-ended GET.
            let head = min(size, Int64(firstChunk))
            return length >= head ? Int(head) : nil
        }
        guard end == size - 1, length <= Int64(firstChunk) else { return nil }
        return Int(length)
    }
}

/// Batch sizes for sequential SMB playback, independent of the per-PDU limit.
/// Budget about 100 ms of NAS data per batch. Hysteresis avoids switching sizes
/// on every read when bandwidth is close to a boundary.
enum SMBReadWindow {
    static let initial = MediaEdgeRead.firstChunk
    static let remainder: UInt64 = 1024 * 1024 - initial

    static func limit(slice: UInt32) -> UInt64 {
        // Never require more than one window of eight negotiated READs.
        min(8 * 1024 * 1024, max(initial, UInt64(slice) * 8))
    }

    static func next(size: UInt64, elapsedNS: UInt64, limit: UInt64) -> UInt64 {
        if elapsedNS > 160_000_000 { return max(initial, size / 2) }
        // Deliver exactly one MiB across the first two batches on fast links.
        if elapsedNS <= 30_000_000 {
            if size == initial { return min(limit, remainder) }
            if size == remainder { return min(limit, 4 * 1024 * 1024) }
            return min(limit, size * 4)
        }
        if elapsedNS <= 65_000_000 { return min(limit, size * 2) }
        return size
    }
}

/// Single-slot double-buffered read-ahead pipeline for high-throughput LAN streaming.
/// - Exclusively runs all `readChunk` and `onRelease` calls on its private serial `ioQueue` so non-thread-safe
///   C handles (such as `libsmb2`'s `smb2_context`) are NEVER accessed concurrently or freed mid-read.
/// - Overlaps NAS read of chunk N+1 (up to 8 MiB) with TCP/Wi-Fi transmission of chunk N, strictly capped
///   at 1 buffered chunk in RAM per active stream.
final class ReadAheadPipeline: @unchecked Sendable {
    private let endInclusive: UInt64
    private let adaptiveSMB: Bool
    private let steadyChunkSize: UInt64
    private let deliveryQueue: DispatchQueue
    private let ioQueue: DispatchQueue
    private let readChunk: (UInt64, Int) throws -> Data
    private let onCancel: (() -> Void)?
    private let onRelease: (Bool) -> Void

    // Exclusively mutated on `ioQueue`
    private var currentOffset: UInt64
    private var nextReadSize: UInt64
    private var handleReleased = false
    private var handleHealthy = true

    // Guarded by `stateLock` (never held during I/O or callbacks)
    private let stateLock = NSLock()
    private var bufferedChunk: Data?
    private var waiter: ((Data?) -> Void)?
    private var isFetching = false
    private var eofReached = false
    private var didFail = false
    private var cancelled = false

    var didFinishCleanly: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return eofReached && !didFail && !cancelled
    }

    init(
        startOffset: UInt64,
        endInclusive: UInt64,
        firstChunkSize: UInt64,
        steadyChunkSize: UInt64,
        adaptiveSMB: Bool = false,
        deliveryQueue: DispatchQueue,
        readChunk: @escaping (UInt64, Int) throws -> Data,
        onCancel: (() -> Void)? = nil,
        onRelease: @escaping (Bool) -> Void
    ) {
        self.currentOffset = startOffset
        self.endInclusive = endInclusive
        self.adaptiveSMB = adaptiveSMB
        self.steadyChunkSize = max(1, steadyChunkSize)
        self.nextReadSize = max(1, adaptiveSMB ? min(firstChunkSize, steadyChunkSize) : firstChunkSize)
        self.deliveryQueue = deliveryQueue
        self.ioQueue = DispatchQueue(label: "com.lumina.readahead.\(UUID().uuidString.prefix(6))", qos: .userInitiated)
        self.readChunk = readChunk
        self.onCancel = onCancel
        self.onRelease = onRelease

        schedulePrefetchIfNeeded()
    }

    func nextChunk(completion: @escaping (Data?) -> Void) {
        stateLock.lock()
        if cancelled {
            stateLock.unlock()
            deliveryQueue.async { completion(nil) }
            return
        }
        if let ready = bufferedChunk {
            bufferedChunk = nil
            let shouldPrefetchMore = !eofReached && !didFail && !isFetching
            if shouldPrefetchMore { isFetching = true }
            stateLock.unlock()

            if shouldPrefetchMore {
                ioQueue.async { self.performReadOnIOQueue() }
            }
            deliveryQueue.async { completion(ready) }
            return
        }
        if eofReached || didFail {
            stateLock.unlock()
            deliveryQueue.async { completion(nil) }
            return
        }
        waiter = completion
        let shouldStart = !isFetching
        if shouldStart { isFetching = true }
        stateLock.unlock()

        if shouldStart {
            ioQueue.async { self.performReadOnIOQueue() }
        }
    }

    func cancel() {
        stateLock.lock()
        if cancelled {
            stateLock.unlock()
            return
        }
        cancelled = true
        bufferedChunk = nil
        let pendingWaiter = waiter
        waiter = nil
        stateLock.unlock()

        if let pendingWaiter {
            deliveryQueue.async { pendingWaiter(nil) }
        }
        onCancel?()
        ioQueue.async {
            self.releaseHandleOnIOQueueOnce()
        }
    }

    private func schedulePrefetchIfNeeded() {
        stateLock.lock()
        guard !cancelled && !eofReached && !didFail && !isFetching && bufferedChunk == nil else {
            stateLock.unlock()
            return
        }
        isFetching = true
        stateLock.unlock()
        ioQueue.async { self.performReadOnIOQueue() }
    }

    private func performReadOnIOQueue() {
        stateLock.lock()
        let isCancelled = cancelled
        stateLock.unlock()
        if isCancelled {
            finishOnIOQueue(eof: false, failed: false, healthy: true)
            return
        }

        if currentOffset > endInclusive {
            finishOnIOQueue(eof: true, failed: false, healthy: true)
            return
        }

        let started = adaptiveSMB ? DispatchTime.now().uptimeNanoseconds : 0
        let remaining = endInclusive - currentOffset + 1
        let toRead = Int(min(nextReadSize, remaining))

        let chunk: Data
        do {
            chunk = try readChunk(currentOffset, toRead)
        } catch {
            finishOnIOQueue(eof: false, failed: true, healthy: false)
            return
        }

        if chunk.isEmpty || chunk.count > toRead {
            // Premature EOF before `endInclusive`: mark as failed (not clean EOF) so truncated streams abort cleanly!
            finishOnIOQueue(eof: false, failed: true, healthy: false)
            return
        }

        if adaptiveSMB {
            let elapsed = DispatchTime.now().uptimeNanoseconds - started
            nextReadSize = chunk.count == toRead
                ? SMBReadWindow.next(size: nextReadSize, elapsedNS: elapsed, limit: steadyChunkSize)
                : SMBReadWindow.initial
        } else {
            nextReadSize = steadyChunkSize
        }
        currentOffset += UInt64(chunk.count)
        let reachedEndAfterChunk = currentOffset > endInclusive

        stateLock.lock()
        isFetching = false
        if cancelled {
            let w = waiter
            waiter = nil
            stateLock.unlock()
            releaseHandleOnIOQueueOnce()
            if let w { deliveryQueue.async { w(nil) } }
            return
        }
        if reachedEndAfterChunk {
            eofReached = true
        }
        if let w = waiter {
            waiter = nil
            let shouldImmediatelyPrefetchNext = !reachedEndAfterChunk
            if shouldImmediatelyPrefetchNext { isFetching = true }
            stateLock.unlock()

            if reachedEndAfterChunk {
                releaseHandleOnIOQueueOnce()
            }
            deliveryQueue.async { w(chunk) }
            if shouldImmediatelyPrefetchNext {
                ioQueue.async { self.performReadOnIOQueue() }
            }
        } else {
            bufferedChunk = chunk
            stateLock.unlock()
            if reachedEndAfterChunk {
                releaseHandleOnIOQueueOnce()
            }
        }
    }

    private func finishOnIOQueue(eof: Bool, failed: Bool, healthy: Bool) {
        if !healthy { handleHealthy = false }
        stateLock.lock()
        isFetching = false
        if eof { eofReached = true }
        if failed { didFail = true }
        let w = waiter
        waiter = nil
        stateLock.unlock()

        releaseHandleOnIOQueueOnce()
        if let w {
            deliveryQueue.async { w(nil) }
        }
    }

    private func releaseHandleOnIOQueueOnce() {
        guard !handleReleased else { return }
        handleReleased = true
        onRelease(handleHealthy)
    }

    deinit {
        if !handleReleased {
            handleReleased = true
            onRelease(false)
        }
    }
}

/// Non-blocking `DispatchSourceRead` streamer for ffmpeg stdout pipes.
/// Delivers each flushed fMP4 / MPEG-TS fragment immediately (preserving `-flush_packets 1`),
/// never blocks the `NWConnection` serial queue, enforces strict libdispatch suspend/cancel balance,
/// and transfers exclusive `FileHandle` close ownership to `cancelHandler` to prevent FD reuse races.
final class NonBlockingPipeStreamer: @unchecked Sendable {
    private let readHandle: FileHandle
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let source: DispatchSourceRead
    private let onBytesSent: ((Int) -> Void)?
    private let onFinish: () -> Void
    private var isSuspended = true
    private var isStopped = false
    private var eofSeen = false
    private var inFlightSends = 0
    private let maxInFlightSends = 2
    private let scratchBuffer: UnsafeMutableRawPointer
    private let scratchCapacity = 262_144

    init(
        readHandle: FileHandle,
        connection: NWConnection,
        queue: DispatchQueue,
        onBytesSent: ((Int) -> Void)? = nil,
        onFinish: @escaping () -> Void
    ) {
        self.readHandle = readHandle
        self.connection = connection
        self.queue = queue
        self.onBytesSent = onBytesSent
        self.onFinish = onFinish
        self.scratchBuffer = UnsafeMutableRawPointer.allocate(byteCount: scratchCapacity, alignment: 16)

        let fd = readHandle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        self.source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let ownedHandle = readHandle
        self.source.setCancelHandler {
            try? ownedHandle.close()
        }
        self.source.setEventHandler { [weak self] in
            self?.handleReadableOnQueue()
        }
    }

    deinit {
        scratchBuffer.deallocate()
    }

    func start() {
        queue.async { [self] in
            self.resumeOnQueue()
        }
    }

    func stop() {
        queue.async { [self] in
            self.stopOnQueue()
        }
    }

    private func pauseOnQueue() {
        guard !isStopped && !isSuspended else { return }
        isSuspended = true
        source.suspend()
    }

    private func resumeOnQueue() {
        guard !isStopped && isSuspended else { return }
        isSuspended = false
        source.resume()
    }

    private func stopOnQueue() {
        guard !isStopped else { return }
        isStopped = true
        // CRITICAL libdispatch invariant: always cancel() BEFORE resume() when suspended!
        source.cancel()
        if isSuspended {
            isSuspended = false
            source.resume()
        }
        onFinish()
    }

    private func finishEOFIfDrainedOnQueue() {
        guard eofSeen && inFlightSends == 0 && !isStopped else { return }
        stopOnQueue()
        connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
            self.connection.cancel()
        })
    }

    private func handleReadableOnQueue() {
        guard !isStopped && !eofSeen else { return }
        let fd = readHandle.fileDescriptor
        var n: Int = 0
        while true {
            n = Darwin.read(fd, scratchBuffer, scratchCapacity)
            if n < 0 && errno == EINTR { continue }
            break
        }
        if n > 0 {
            let chunk = Data(bytes: scratchBuffer, count: n)
            inFlightSends += 1
            if inFlightSends >= maxInFlightSends {
                pauseOnQueue()
            }
            onBytesSent?(n)
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.queue.async {
                    self.inFlightSends = max(0, self.inFlightSends - 1)
                    if error != nil || self.isStopped {
                        self.stopOnQueue()
                        self.connection.cancel()
                    } else if self.eofSeen {
                        self.finishEOFIfDrainedOnQueue()
                    } else if self.inFlightSends < self.maxInFlightSends {
                        self.resumeOnQueue()
                    }
                }
            })
        } else if n == 0 {
            eofSeen = true
            pauseOnQueue()
            finishEOFIfDrainedOnQueue()
        } else {
            let err = errno
            if err == EAGAIN || err == EWOULDBLOCK {
                return
            }
            stopOnQueue()
            connection.cancel()
        }
    }
}
