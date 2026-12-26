import Foundation
import AppKit

/// Ultra-lightweight, RAM-only timeline hover thumbnail extractor shared by Mac Native Player and Web Remote Player.
/// - Quantizes timestamps into 5s/10s buckets so scrubbing hits an in-memory `NSCache` (0 SSD writes!).
/// - Uses fast `-probesize 1000000 -analyzeduration 500000 -ss <t> -noaccurate_seek -map 0:v:0 -an -sn -dn -threads 2`
///   combined with `SMBStreamingServer`'s idle SMB2 handle pool for fast LAN keyframe extraction without starving video playback.
/// - Deduplicates in-flight requests and allows 2 overlapping interactive slots so moving the mouse updates thumbnails
///   smoothly instead of killing every almost-finished extraction.
/// - Supports gentle low-priority background timeline pre-warming (12 evenly-spaced keyframes, ~40 KB total RAM) that pauses
///   immediately whenever an interactive hover request arrives.
/// - Strictly privacy-safe: private space frames live only in RAM and are purged instantly on lock.
final class SeekThumbnailService: @unchecked Sendable {
    static let shared = SeekThumbnailService()

    private let normalCache = NSCache<NSString, NSData>()
    private let privateCache = NSCache<NSString, NSData>()
    private let normalImageCache = NSCache<NSString, NSImage>()
    private let privateImageCache = NSCache<NSString, NSImage>()
    private let interactiveQueue = DispatchQueue(label: "com.lumina.seek.thumbnails.interactive", qos: .userInitiated, attributes: .concurrent)
    private let backgroundQueue = DispatchQueue(label: "com.lumina.seek.thumbnails.bg", qos: .background)

    private struct PendingInteractiveRequest {
        let itemId: UUID
        let itemKey: String
        let cacheKey: String
        let input: String
        let bucket: Int
        let isPrivate: Bool
        let privateGen: UInt64?
        let cancelPrevious: Bool
    }

    private let lock = NSLock()
    private struct PooledAVSession {
        let session: PersistentAVPreviewSession
        var lastUsedAt: Date
    }
    /// Persistent in-process `CLibAV` preview sessions keyed by `itemKey` (LRU capped at 6 + 18s idle auto-teardown).
    private var avSessionsByItem: [String: PooledAVSession] = [:]
    private let maxAVSessions = 6
    /// Tracks the latest interactive hover bucket per `itemKey` so stale queued decodes skip immediately.
    private var latestInteractiveBucketByItem: [String: Int] = [:]
    /// Strict 1-active + 1-pending latest-wins scheduler per itemKey (prevents GCD thread explosion on rapid scrubbing!).
    private var runningInteractiveItems: Set<String> = []
    private var pendingInteractiveByItem: [String: PendingInteractiveRequest] = [:]
    /// Track cached bucket timestamps per `itemKey` for O(1) nearest-neighbor 0ms fallback previews.
    private var cachedBucketsByItem: [String: Set<Int>] = [:]
    /// Up to 3 concurrent interactive fallback ffmpeg processes per itemKey.
    private var activeInteractiveProcsByItem: [String: [Process]] = [:]
    /// Separate single background fallback process per itemKey.
    private var activeBackgroundProcByItem: [String: Process] = [:]
    /// Deduplicates identical `(cacheKey)` requests.
    private var inFlightWaiters: [String: [CheckedContinuation<Data?, Never>]] = [:]
    /// Counts active interactive requests so background pre-warming yields immediately to real hovers.
    private var activeInteractiveCount: Int = 0
    /// Active background pre-warm tasks keyed by itemKey.
    private var prewarmTokens: [String: UUID] = [:]

    private static var ffmpegPath: String { FFmpegLocator.ffmpegPath }

    /// Tags loopback `SMBStreamingServer` URLs with `?preview=1` so the bridge serves lightweight
    /// 128 KB on-demand reads instead of pinning a 4 MB speculative ReadAheadPipeline per hover.
    static func previewTaggedInput(_ input: String) -> String {
        guard input.hasPrefix("http://127.0.0.1:"),
              var comps = URLComponents(string: input) else { return input }
        var items = comps.queryItems ?? []
        if items.contains(where: { $0.name == "preview" && $0.value == "1" }) {
            return input
        }
        items.append(URLQueryItem(name: "preview", value: "1"))
        comps.queryItems = items
        return comps.string ?? input
    }

    private func sessionFor(itemKey: String, input: String) -> PersistentAVPreviewSession {
        let tagged = Self.previewTaggedInput(input)
        let now = Date()
        var toClose: [PersistentAVPreviewSession] = []

        lock.lock()
        if var existing = avSessionsByItem[itemKey], existing.session.inputURL == tagged {
            existing.lastUsedAt = now
            avSessionsByItem[itemKey] = existing
            let s = existing.session
            lock.unlock()
            return s
        }
        if let old = avSessionsByItem.removeValue(forKey: itemKey) {
            toClose.append(old.session)
        }
        let fresh = PersistentAVPreviewSession(inputURL: tagged, maxWidth: 240, jpegQuality: 0.68, idleTimeout: 18.0)
        avSessionsByItem[itemKey] = PooledAVSession(session: fresh, lastUsedAt: now)
        while avSessionsByItem.count > maxAVSessions {
            if let oldest = avSessionsByItem.min(by: { $0.value.lastUsedAt < $1.value.lastUsedAt }) {
                toClose.append(oldest.value.session)
                avSessionsByItem.removeValue(forKey: oldest.key)
            } else {
                break
            }
        }
        lock.unlock()
        for old in toClose { old.close() }
        return fresh
    }

    private func storeCachedJPEG(_ jpeg: Data, itemId: UUID, itemKey: String, bucket: Int, isPrivate: Bool) {
        let cKey = cacheKey(itemId: itemId, bucket: bucket, isPrivate: isPrivate)
        let cache = isPrivate ? privateCache : normalCache
        cache.setObject(jpeg as NSData, forKey: cKey as NSString, cost: jpeg.count)
        lock.lock()
        cachedBucketsByItem[itemKey, default: []].insert(bucket)
        lock.unlock()
    }

    private init() {
        normalCache.totalCostLimit = 32 * 1024 * 1024        // 32 MB JPEG bytes RAM cap (~4,000+ preview frames)
        privateCache.totalCostLimit = 16 * 1024 * 1024       // 16 MB JPEG bytes RAM cap, wiped on lock
        normalImageCache.totalCostLimit = 24 * 1024 * 1024   // 24 MB pre-decoded CGImage hover cache (~90 frames)
        privateImageCache.totalCostLimit = 12 * 1024 * 1024  // 12 MB private pre-decoded hover cache, wiped on lock
    }

    /// Returns a pre-decoded `NSImage` for zero-cost main-thread hover display (never decodes JPEG on UI thread).
    func cachedDecodedImage(itemId: UUID, bucketSeconds: Int, isPrivate: Bool) -> NSImage? {
        let key = cacheKey(itemId: itemId, bucket: bucketSeconds, isPrivate: isPrivate) as NSString
        let cache = isPrivate ? privateImageCache : normalImageCache
        return cache.object(forKey: key)
    }

    /// Eagerly decodes JPEG preview bytes on a background thread and stores the resulting image in RAM.
    func decodeAndCacheImage(from jpeg: Data, itemId: UUID, bucketSeconds: Int, isPrivate: Bool) -> NSImage? {
        let privateGen: UInt64? = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        if isPrivate && privateGen == nil { return nil }
        let key = cacheKey(itemId: itemId, bucket: bucketSeconds, isPrivate: isPrivate) as NSString
        let cache = isPrivate ? privateImageCache : normalImageCache
        if let hit = cache.object(forKey: key) { return hit }
        guard let img = ThumbnailMemoryCache.decodeEagerly(fromData: jpeg, maxPixelSize: 480) else { return nil }
        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { return nil }
        let cost = max(1, Int(img.size.width * img.size.height) * 4)
        cache.setObject(img, forKey: key, cost: cost)
        if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            privateImageCache.removeAllObjects()
            return nil
        }
        return img
    }

    /// Bucket interval scales with duration: 5s for short clips (<10m), 10s for standard movies/episodes.
    static func quantizedBucket(seconds: Double, duration: Double) -> Int {
        let safeSec = seconds.isFinite ? min(max(0, seconds), 86_400 * 7) : 0
        let safeDur = duration.isFinite ? min(max(0, duration), 86_400 * 7) : 0
        let step = (safeDur > 0 && safeDur < 600) ? 5 : 10
        let clamped = max(0, safeDur > 1 ? min(safeSec, safeDur - 1) : safeSec)
        return (Int(clamped) / step) * step
    }

    func purgeItems(_ itemIds: [UUID], isPrivate: Bool) {
        guard !itemIds.isEmpty else { return }
        let cache = isPrivate ? privateCache : normalCache
        let prefix = isPrivate ? "prv:" : "pub:"
        lock.lock()
        var toTerminate: [Process] = []
        var sessionsToClose: [PersistentAVPreviewSession] = []
        var keysToRemove: [String] = []
        var droppedWaiters: [CheckedContinuation<Data?, Never>] = []
        for itemId in itemIds {
            let key = prefix + itemId.uuidString
            prewarmTokens.removeValue(forKey: key)
            if let buckets = cachedBucketsByItem.removeValue(forKey: key) {
                for b in buckets {
                    keysToRemove.append(cacheKey(itemId: itemId, bucket: b, isPrivate: isPrivate))
                }
            }
            latestInteractiveBucketByItem.removeValue(forKey: key)
            if let pending = pendingInteractiveByItem.removeValue(forKey: key) {
                if let w = inFlightWaiters.removeValue(forKey: pending.cacheKey) {
                    droppedWaiters.append(contentsOf: w)
                    activeInteractiveCount = max(0, activeInteractiveCount - 1)
                }
            }
            if let sess = avSessionsByItem.removeValue(forKey: key) {
                sessionsToClose.append(sess.session)
            }
            if let procs = activeInteractiveProcsByItem.removeValue(forKey: key) {
                toTerminate.append(contentsOf: procs)
            }
            if let bg = activeBackgroundProcByItem.removeValue(forKey: key) {
                toTerminate.append(bg)
            }
        }
        lock.unlock()
        for w in droppedWaiters { w.resume(returning: nil) }
        let imgCache = isPrivate ? privateImageCache : normalImageCache
        for ck in keysToRemove {
            cache.removeObject(forKey: ck as NSString)
            imgCache.removeObject(forKey: ck as NSString)
        }
        for s in sessionsToClose { s.close() }
        for p in toTerminate where p.isRunning { p.terminate() }
    }

    func purgePrivateCache() {
        privateCache.removeAllObjects()
        privateImageCache.removeAllObjects()
        lock.lock()
        var toTerminate: [Process] = []
        var sessionsToClose: [PersistentAVPreviewSession] = []
        var droppedWaiters: [CheckedContinuation<Data?, Never>] = []
        for (k, sess) in avSessionsByItem where k.hasPrefix("prv:") {
            sessionsToClose.append(sess.session)
            avSessionsByItem.removeValue(forKey: k)
        }
        for (k, pending) in pendingInteractiveByItem where k.hasPrefix("prv:") {
            pendingInteractiveByItem.removeValue(forKey: k)
            if let w = inFlightWaiters.removeValue(forKey: pending.cacheKey) {
                droppedWaiters.append(contentsOf: w)
                activeInteractiveCount = max(0, activeInteractiveCount - 1)
            }
        }
        cachedBucketsByItem = cachedBucketsByItem.filter { !$0.key.hasPrefix("prv:") }
        latestInteractiveBucketByItem = latestInteractiveBucketByItem.filter { !$0.key.hasPrefix("prv:") }
        for (k, procs) in activeInteractiveProcsByItem where k.hasPrefix("prv:") {
            toTerminate.append(contentsOf: procs)
            activeInteractiveProcsByItem.removeValue(forKey: k)
        }
        for (k, bg) in activeBackgroundProcByItem where k.hasPrefix("prv:") {
            toTerminate.append(bg)
            activeBackgroundProcByItem.removeValue(forKey: k)
        }
        prewarmTokens = prewarmTokens.filter { !$0.key.hasPrefix("prv:") }
        lock.unlock()
        for w in droppedWaiters { w.resume(returning: nil) }
        for s in sessionsToClose { s.close() }
        for p in toTerminate where p.isRunning { p.terminate() }
    }

    func stopPrewarm(itemId: UUID, isPrivate: Bool) {
        let itemKey = (isPrivate ? "prv:" : "pub:") + itemId.uuidString
        lock.lock()
        prewarmTokens.removeValue(forKey: itemKey)
        latestInteractiveBucketByItem.removeValue(forKey: itemKey)
        let sess = avSessionsByItem.removeValue(forKey: itemKey)?.session
        lock.unlock()
        sess?.close()
    }

    func activeExtractionCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let interactive = activeInteractiveProcsByItem.values.reduce(0) { acc, list in
            acc + list.filter(\.isRunning).count
        }
        let bg = activeBackgroundProcByItem.values.filter(\.isRunning).count
        return interactive + bg + activeInteractiveCount
    }

    func trimMemoryCache(isPrivate: Bool) {
        if isPrivate {
            privateCache.removeAllObjects()
            privateImageCache.removeAllObjects()
        } else {
            normalCache.removeAllObjects()
            normalImageCache.removeAllObjects()
        }
        let prefix = isPrivate ? "prv:" : "pub:"
        lock.lock()
        var sessionsToClose: [PersistentAVPreviewSession] = []
        for (k, s) in avSessionsByItem where k.hasPrefix(prefix) {
            sessionsToClose.append(s.session)
            avSessionsByItem.removeValue(forKey: k)
        }
        prewarmTokens = prewarmTokens.filter { !$0.key.hasPrefix(prefix) }
        cachedBucketsByItem = cachedBucketsByItem.filter { !$0.key.hasPrefix(prefix) }
        latestInteractiveBucketByItem = latestInteractiveBucketByItem.filter { !$0.key.hasPrefix(prefix) }
        lock.unlock()
        for s in sessionsToClose { s.close() }
    }

    /// Cancels all background timeline pre-warming (e.g. when MacBook switches to battery or Low Power Mode).
    func stopAllPrewarms() {
        lock.lock()
        prewarmTokens.removeAll()
        let bgProcs = Array(activeBackgroundProcByItem.values)
        activeBackgroundProcByItem.removeAll()
        lock.unlock()
        for p in bgProcs where p.isRunning { p.terminate() }
    }

    /// Immediately stops all background and interactive thumbnail extraction on system sleep / lid close.
    func suspendAllActivity() {
        lock.lock()
        prewarmTokens.removeAll()
        let sessionsToClose = avSessionsByItem.values.map(\.session)
        avSessionsByItem.removeAll()
        latestInteractiveBucketByItem.removeAll()
        var droppedWaiters: [CheckedContinuation<Data?, Never>] = []
        for pending in pendingInteractiveByItem.values {
            if let w = inFlightWaiters.removeValue(forKey: pending.cacheKey) {
                droppedWaiters.append(contentsOf: w)
                activeInteractiveCount = max(0, activeInteractiveCount - 1)
            }
        }
        pendingInteractiveByItem.removeAll()
        var toTerminate: [Process] = Array(activeBackgroundProcByItem.values)
        activeBackgroundProcByItem.removeAll()
        for procs in activeInteractiveProcsByItem.values {
            toTerminate.append(contentsOf: procs)
        }
        activeInteractiveProcsByItem.removeAll()
        lock.unlock()
        for w in droppedWaiters { w.resume(returning: nil) }
        for s in sessionsToClose { s.close() }
        for p in toTerminate where p.isRunning { p.terminate() }
    }

    func cachedJPEG(itemId: UUID, bucketSeconds: Int, isPrivate: Bool) -> Data? {
        let key = cacheKey(itemId: itemId, bucket: bucketSeconds, isPrivate: isPrivate)
        let cache = isPrivate ? privateCache : normalCache
        return cache.object(forKey: key as NSString) as Data?
    }

    /// Returns the nearest cached preview frame within `maxDeltaSeconds` (0ms RAM hit) so scrubbing
    /// shows an immediate contextual frame while the exact bucket extracts (~40ms).
    /// Prunes stale bucket indices if `NSCache` evicted them under memory pressure.
    func nearestCachedJPEG(itemId: UUID, seconds: Double, maxDeltaSeconds: Int = 90, isPrivate: Bool) -> (data: Data, bucket: Int)? {
        guard seconds.isFinite else { return nil }
        let safeSec = min(max(0, seconds), 86_400 * 7)
        let itemKey = (isPrivate ? "prv:" : "pub:") + itemId.uuidString
        lock.lock()
        let buckets = cachedBucketsByItem[itemKey]
        lock.unlock()
        guard let buckets, !buckets.isEmpty else { return nil }
        let target = Int(safeSec)
        let candidates = buckets
            .map { (bucket: $0, dist: abs($0 - target)) }
            .filter { $0.dist <= maxDeltaSeconds }
            .sorted { $0.dist < $1.dist }

        var evicted: [Int] = []
        var found: (Data, Int)?
        for cand in candidates {
            if let data = cachedJPEG(itemId: itemId, bucketSeconds: cand.bucket, isPrivate: isPrivate) {
                found = (data, cand.bucket)
                break
            } else {
                evicted.append(cand.bucket)
            }
        }
        if !evicted.isEmpty {
            lock.lock()
            if var set = cachedBucketsByItem[itemKey] {
                for b in evicted { set.remove(b) }
                cachedBucketsByItem[itemKey] = set
            }
            lock.unlock()
        }
        return found
    }

    /// Pre-warms up to 48 evenly-spaced timeline keyframes in RAM using the persistent in-process
    /// `CLibAV` session (~4–5 MB total sparse keyframe reads over LAN, finishes in ~1–2s on AC power).
    func prewarmTimeline(itemId: UUID, input: String, duration: Double, isPrivate: Bool) {
        guard duration >= 30, PowerStateMonitor.canRunBackgroundWorkNow else { return }
        let privateGen: UInt64? = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        if isPrivate && privateGen == nil { return }
        let itemKey = (isPrivate ? "prv:" : "pub:") + itemId.uuidString
        let runToken = UUID()

        lock.lock()
        if prewarmTokens[itemKey] != nil {
            lock.unlock()
            return
        }
        prewarmTokens[itemKey] = runToken
        lock.unlock()

        // 48 evenly distributed timestamps (2% .. 97%) quantized to exact hover buckets
        let sampleCount = duration >= 600 ? 48 : 24
        var buckets: [Int] = []
        for idx in 0..<sampleCount {
            let ratio = 0.02 + (0.95 * Double(idx) / Double(max(1, sampleCount - 1)))
            let b = Self.quantizedBucket(seconds: duration * ratio, duration: duration)
            if !buckets.contains(b) { buckets.append(b) }
        }

        // Delay pre-warming by 3.5s so initial video playback startup gets 100% of NAS Wi-Fi bandwidth!
        backgroundQueue.asyncAfter(deadline: .now() + 3.5) { [weak self] in
            guard let self else { return }
            defer {
                self.lock.lock()
                if self.prewarmTokens[itemKey] == runToken {
                    self.prewarmTokens.removeValue(forKey: itemKey)
                }
                self.lock.unlock()
            }
            // Verify token & private session BEFORE inserting/opening a session in the LRU pool!
            self.lock.lock()
            let validBeforeOpen = (self.prewarmTokens[itemKey] == runToken)
            self.lock.unlock()
            guard validBeforeOpen else { return }
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { return }

            let session = self.sessionFor(itemKey: itemKey, input: input)
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                self.purgePrivateCache()
                return
            }
            for b in buckets {
                self.lock.lock()
                let stillValid = (self.prewarmTokens[itemKey] == runToken)
                self.lock.unlock()
                if !stillValid { break }

                // Yield cleanly while user is actively hovering (interactive hover always has strict priority!)
                var waited = 0
                while waited < 25 {
                    self.lock.lock()
                    let busy = self.activeInteractiveCount > 0
                    let valid = (self.prewarmTokens[itemKey] == runToken)
                    self.lock.unlock()
                    if !valid { break }
                    if !busy { break }
                    Thread.sleep(forTimeInterval: 0.15)
                    waited += 1
                }
                self.lock.lock()
                let stillValidAfterWait = (self.prewarmTokens[itemKey] == runToken)
                self.lock.unlock()
                if !stillValidAfterWait { break }

                if self.cachedJPEG(itemId: itemId, bucketSeconds: b, isPrivate: isPrivate) != nil {
                    continue
                }

                if let jpeg = session.extractFrameSync(at: Double(b)) {
                    if let gen = privateGen {
                        guard PrivateSpaceManager.shared.isSessionValid(generation: gen) else { break }
                        self.storeCachedJPEG(jpeg, itemId: itemId, itemKey: itemKey, bucket: b, isPrivate: true)
                        if !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                            self.purgePrivateCache()
                            break
                        }
                    } else {
                        self.storeCachedJPEG(jpeg, itemId: itemId, itemKey: itemKey, bucket: b, isPrivate: false)
                    }
                }

                // Light pacing (25ms) so NAS & CPU stay 100% focused on smooth video playback
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
    }

    /// Fetches (or returns cached) 240px JPEG preview frame for the given timestamp bucket.
    /// Deduplicates identical in-flight buckets and keeps up to 2 overlapping interactive slots
    /// so scrubbing smoothly displays frames along the way instead of aborting every almost-finished frame.
    func fetchPreviewJPEG(
        itemId: UUID,
        input: String,
        seconds: Double,
        duration: Double,
        isPrivate: Bool,
        cancelPrevious: Bool = true
    ) async -> Data? {
        let privateGen: UInt64? = isPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        if isPrivate && privateGen == nil { return nil }

        let bucket = Self.quantizedBucket(seconds: seconds, duration: duration)
        if let hit = cachedJPEG(itemId: itemId, bucketSeconds: bucket, isPrivate: isPrivate) {
            if let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                return nil
            }
            return hit
        }

        let itemKey = (isPrivate ? "prv:" : "pub:") + itemId.uuidString
        let cKey = cacheKey(itemId: itemId, bucket: bucket, isPrivate: isPrivate)

        return await withCheckedContinuation { cont in
            var supersededWaiters: [CheckedContinuation<Data?, Never>] = []
            var shouldSpawnWorker = false
            let req = PendingInteractiveRequest(
                itemId: itemId,
                itemKey: itemKey,
                cacheKey: cKey,
                input: input,
                bucket: bucket,
                isPrivate: isPrivate,
                privateGen: privateGen,
                cancelPrevious: cancelPrevious
            )

            lock.lock()
            if var waiters = inFlightWaiters[cKey] {
                waiters.append(cont)
                inFlightWaiters[cKey] = waiters
                if cancelPrevious {
                    // User hovered back onto an already in-flight bucket -> restore it as latest & drop stale pending!
                    latestInteractiveBucketByItem[itemKey] = bucket
                    if let pending = pendingInteractiveByItem[itemKey], pending.cacheKey != cKey {
                        pendingInteractiveByItem.removeValue(forKey: itemKey)
                        supersededWaiters = inFlightWaiters.removeValue(forKey: pending.cacheKey) ?? []
                        activeInteractiveCount = max(0, activeInteractiveCount - 1)
                    }
                }
                lock.unlock()
                for w in supersededWaiters { w.resume(returning: nil) }
                return
            }
            inFlightWaiters[cKey] = [cont]
            activeInteractiveCount += 1
            if cancelPrevious {
                latestInteractiveBucketByItem[itemKey] = bucket
            }
            if runningInteractiveItems.contains(itemKey) {
                // Overwrite pending slot (latest-wins!) and immediately unblock any superseded waiters
                if let replaced = pendingInteractiveByItem.updateValue(req, forKey: itemKey),
                   replaced.cacheKey != cKey {
                    supersededWaiters = inFlightWaiters.removeValue(forKey: replaced.cacheKey) ?? []
                    activeInteractiveCount = max(0, activeInteractiveCount - 1)
                }
            } else {
                runningInteractiveItems.insert(itemKey)
                shouldSpawnWorker = true
            }
            lock.unlock()

            for w in supersededWaiters {
                w.resume(returning: nil)
            }
            guard shouldSpawnWorker else { return }

            interactiveQueue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: nil)
                    return
                }
                self.drainInteractiveLoop(initialRequest: req)
            }
        }
    }

    /// Strict 1-worker-per-item latest-wins loop: processes `initialRequest`, then immediately picks up
    /// the latest pending bucket if the user kept hovering, without spawning unbounded GCD threads.
    private func drainInteractiveLoop(initialRequest: PendingInteractiveRequest) {
        var current: PendingInteractiveRequest? = initialRequest
        while let req = current {
            let result = executeInteractiveRequest(req)

            lock.lock()
            let waiters = inFlightWaiters.removeValue(forKey: req.cacheKey) ?? []
            activeInteractiveCount = max(0, activeInteractiveCount - 1)
            if let next = pendingInteractiveByItem.removeValue(forKey: req.itemKey) {
                current = next
            } else {
                runningInteractiveItems.remove(req.itemKey)
                current = nil
            }
            lock.unlock()

            for w in waiters {
                w.resume(returning: result)
            }
        }
    }

    private func executeInteractiveRequest(_ req: PendingInteractiveRequest) -> Data? {
        let isPrivateStillValid: () -> Bool = {
            guard let gen = req.privateGen else { return true }
            return PrivateSpaceManager.shared.isSessionValid(generation: gen)
        }

        let checkSuperseded: () -> Bool = {
            guard req.cancelPrevious else { return false }
            self.lock.lock()
            defer { self.lock.unlock() }
            if let latest = self.latestInteractiveBucketByItem[req.itemKey], latest != req.bucket {
                return true
            }
            return false
        }

        if !isPrivateStillValid() {
            if req.isPrivate { purgePrivateCache() }
            return nil
        }
        if let hit = cachedJPEG(itemId: req.itemId, bucketSeconds: req.bucket, isPrivate: req.isPrivate) {
            return isPrivateStillValid() ? hit : nil
        }
        if checkSuperseded() {
            return nil
        }

        // Primary fast path: persistent in-process CLibAV + VideoToolbox session (~10–40ms, zero fork/exec!)
        let session = sessionFor(itemKey: req.itemKey, input: req.input)
        if let fastJPEG = session.extractFrameSync(
            at: Double(req.bucket),
            shouldAbort: { !isPrivateStillValid() || checkSuperseded() }
        ) {
            if isPrivateStillValid() {
                storeCachedJPEG(fastJPEG, itemId: req.itemId, itemKey: req.itemKey, bucket: req.bucket, isPrivate: req.isPrivate)
                if !isPrivateStillValid() {
                    purgePrivateCache()
                    return nil
                }
                return fastJPEG
            } else {
                if req.isPrivate { purgePrivateCache() }
                return nil
            }
        }
        if !isPrivateStillValid() || checkSuperseded() {
            if req.isPrivate && !isPrivateStillValid() { purgePrivateCache() }
            return nil
        }
        if let fallbackJPEG = extractFrameSync(
            itemKey: req.itemKey,
            input: Self.previewTaggedInput(req.input),
            bucket: req.bucket,
            isInteractive: true,
            maxConcurrentForItem: req.cancelPrevious ? 2 : 3,
            timeoutSeconds: 8.0
        ) {
            if isPrivateStillValid() {
                storeCachedJPEG(fallbackJPEG, itemId: req.itemId, itemKey: req.itemKey, bucket: req.bucket, isPrivate: req.isPrivate)
                if !isPrivateStillValid() {
                    purgePrivateCache()
                    return nil
                }
                return fallbackJPEG
            } else {
                if req.isPrivate { purgePrivateCache() }
                return nil
            }
        }
        return nil
    }

    private func extractFrameSync(
        itemKey: String,
        input: String,
        bucket: Int,
        isInteractive: Bool,
        maxConcurrentForItem: Int,
        timeoutSeconds: Double
    ) -> Data? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Self.ffmpegPath)
        var args: [String] = [
            "-nostdin", "-hide_banner", "-loglevel", "error",
            "-probesize", "1000000",
            "-analyzeduration", "500000",
            "-skip_frame", "nokey",
            "-ss", "\(bucket)",
            "-noaccurate_seek"
        ]
        if input.hasPrefix("http://") {
            args += ["-multiple_requests", "0"]
        }
        args += [
            "-i", input,
            "-map", "0:v:0",
            "-an", "-sn", "-dn",
            "-threads", isInteractive ? "2" : "1",
            "-frames:v", "1",
            "-vf", "scale=240:-2:force_original_aspect_ratio=decrease",
            "-q:v", "6",
            "-f", "image2pipe",
            "-vcodec", "mjpeg",
            "pipe:1"
        ]
        proc.arguments = args

        let outPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        var evicted: [Process] = []
        lock.lock()
        if isInteractive {
            var list = activeInteractiveProcsByItem[itemKey] ?? []
            list.removeAll { !$0.isRunning }
            while list.count >= maxConcurrentForItem {
                evicted.append(list.removeFirst())
            }
            list.append(proc)
            activeInteractiveProcsByItem[itemKey] = list
        } else {
            if let oldBg = activeBackgroundProcByItem[itemKey], oldBg.isRunning {
                evicted.append(oldBg)
            }
            activeBackgroundProcByItem[itemKey] = proc
        }
        lock.unlock()

        for old in evicted where old.isRunning {
            old.terminate()
        }

        let sem = DispatchSemaphore(value: 0)
        // Register terminationHandler BEFORE proc.run() so fast exits never miss the signal and wait out the full timeout!
        proc.terminationHandler = { _ in sem.signal() }

        do {
            try proc.run()
        } catch {
            proc.terminationHandler = nil
            removeProcess(proc, itemKey: itemKey, isInteractive: isInteractive)
            return nil
        }

        var outData = Data()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: isInteractive ? .userInitiated : .background).async {
            outData = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
            readGroup.leave()
        }

        if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            proc.terminate()
            _ = sem.wait(timeout: .now() + 1.0)
        }
        readGroup.wait()

        removeProcess(proc, itemKey: itemKey, isInteractive: isInteractive)

        if proc.terminationStatus == 0 && outData.count > 512 {
            return outData
        }
        return nil
    }

    private func removeProcess(_ proc: Process, itemKey: String, isInteractive: Bool) {
        lock.lock()
        if isInteractive {
            if var list = activeInteractiveProcsByItem[itemKey] {
                list.removeAll { $0 === proc || !$0.isRunning }
                if list.isEmpty {
                    activeInteractiveProcsByItem.removeValue(forKey: itemKey)
                } else {
                    activeInteractiveProcsByItem[itemKey] = list
                }
            }
        } else if activeBackgroundProcByItem[itemKey] === proc {
            activeBackgroundProcByItem.removeValue(forKey: itemKey)
        }
        lock.unlock()
    }

    private func cacheKey(itemId: UUID, bucket: Int, isPrivate: Bool) -> String {
        "\(isPrivate ? "p" : "n"):\(itemId.uuidString):\(bucket)"
    }
}
