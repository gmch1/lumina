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
    private let interactiveQueue = DispatchQueue(label: "com.lumina.seek.thumbnails.interactive", qos: .userInitiated, attributes: .concurrent)
    private let backgroundQueue = DispatchQueue(label: "com.lumina.seek.thumbnails.bg", qos: .background)

    private let lock = NSLock()
    /// Up to 3 concurrent interactive processes per itemKey so smooth scrubbing displays frames along the way.
    private var activeInteractiveProcsByItem: [String: [Process]] = [:]
    /// Separate single background pre-warm process per itemKey (NEVER evicts interactive hover processes!).
    private var activeBackgroundProcByItem: [String: Process] = [:]
    /// Deduplicates identical `(cacheKey)` requests.
    private var inFlightWaiters: [String: [CheckedContinuation<Data?, Never>]] = [:]
    /// Counts active interactive requests so background pre-warming yields immediately to real hovers.
    private var activeInteractiveCount: Int = 0
    /// Active background pre-warm tasks keyed by itemKey.
    private var prewarmTokens: [String: UUID] = [:]

    private static var ffmpegPath: String { FFmpegLocator.ffmpegPath }

    private init() {
        normalCache.totalCostLimit = 32 * 1024 * 1024   // 32 MB RAM cap (~4,000+ preview frames)
        privateCache.totalCostLimit = 16 * 1024 * 1024  // 16 MB RAM cap, wiped on lock
    }

    /// Bucket interval scales with duration: 5s for short clips (<10m), 10s for standard movies/episodes.
    static func quantizedBucket(seconds: Double, duration: Double) -> Int {
        let step = (duration > 0 && duration < 600) ? 5 : 10
        let clamped = max(0, duration > 1 ? min(seconds, duration - 1) : seconds)
        return (Int(clamped) / step) * step
    }

    func purgeItems(_ itemIds: [UUID], isPrivate: Bool) {
        guard !itemIds.isEmpty else { return }
        if isPrivate {
            privateCache.removeAllObjects()
        } else {
            normalCache.removeAllObjects()
        }
        let prefix = isPrivate ? "prv:" : "pub:"
        let idSet = Set(itemIds.map { prefix + $0.uuidString })
        lock.lock()
        var toTerminate: [Process] = []
        for key in idSet {
            prewarmTokens.removeValue(forKey: key)
            if let procs = activeInteractiveProcsByItem.removeValue(forKey: key) {
                toTerminate.append(contentsOf: procs)
            }
            if let bg = activeBackgroundProcByItem.removeValue(forKey: key) {
                toTerminate.append(bg)
            }
        }
        lock.unlock()
        for p in toTerminate where p.isRunning { p.terminate() }
    }

    func purgePrivateCache() {
        privateCache.removeAllObjects()
        lock.lock()
        var toTerminate: [Process] = []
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
        for p in toTerminate where p.isRunning { p.terminate() }
    }

    func stopPrewarm(itemId: UUID, isPrivate: Bool) {
        let itemKey = (isPrivate ? "prv:" : "pub:") + itemId.uuidString
        lock.lock()
        prewarmTokens.removeValue(forKey: itemKey)
        lock.unlock()
    }

    func activeExtractionCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let interactive = activeInteractiveProcsByItem.values.reduce(0) { acc, list in
            acc + list.filter(\.isRunning).count
        }
        let bg = activeBackgroundProcByItem.values.filter(\.isRunning).count
        return interactive + bg
    }

    func trimMemoryCache(isPrivate: Bool) {
        if isPrivate {
            privateCache.removeAllObjects()
        } else {
            normalCache.removeAllObjects()
        }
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
        var toTerminate: [Process] = Array(activeBackgroundProcByItem.values)
        activeBackgroundProcByItem.removeAll()
        for procs in activeInteractiveProcsByItem.values {
            toTerminate.append(contentsOf: procs)
        }
        activeInteractiveProcsByItem.removeAll()
        lock.unlock()
        for p in toTerminate where p.isRunning { p.terminate() }
    }

    func cachedJPEG(itemId: UUID, bucketSeconds: Int, isPrivate: Bool) -> Data? {
        let key = cacheKey(itemId: itemId, bucket: bucketSeconds, isPrivate: isPrivate)
        let cache = isPrivate ? privateCache : normalCache
        return cache.object(forKey: key as NSString) as Data?
    }

    /// Gently pre-warms 12 evenly-spaced timeline keyframes in RAM at `.background` QoS.
    /// Automatically skipped on MacBook battery power / Low Power Mode to save energy and avoid heat.
    func prewarmTimeline(itemId: UUID, input: String, duration: Double, isPrivate: Bool) {
        guard duration >= 30, PowerStateMonitor.canRunBackgroundWorkNow else { return }
        let itemKey = (isPrivate ? "prv:" : "pub:") + itemId.uuidString
        let runToken = UUID()

        lock.lock()
        if prewarmTokens[itemKey] != nil {
            // Already pre-warming or pre-warmed for this playback session
            lock.unlock()
            return
        }
        prewarmTokens[itemKey] = runToken
        lock.unlock()

        // 12 evenly distributed timestamps (4% .. 92%) quantized to exact hover buckets
        let sampleCount = 12
        var buckets: [Int] = []
        for idx in 0..<sampleCount {
            let ratio = 0.04 + (0.88 * Double(idx) / Double(sampleCount - 1))
            let b = Self.quantizedBucket(seconds: duration * ratio, duration: duration)
            if !buckets.contains(b) { buckets.append(b) }
        }

        backgroundQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            for b in buckets {
                // Stop if cancelled / player closed / private locked
                self.lock.lock()
                let stillValid = (self.prewarmTokens[itemKey] == runToken)
                self.lock.unlock()
                if !stillValid { break }

                // Yield cleanly while user is actively hovering (interactive hover always has strict priority!)
                var waited = 0
                while waited < 20 {
                    self.lock.lock()
                    let busy = self.activeInteractiveCount > 0
                    let valid = (self.prewarmTokens[itemKey] == runToken)
                    self.lock.unlock()
                    if !valid { break }
                    if !busy { break }
                    Thread.sleep(forTimeInterval: 0.25)
                    waited += 1
                }
                self.lock.lock()
                let stillValidAfterWait = (self.prewarmTokens[itemKey] == runToken)
                self.lock.unlock()
                if !stillValidAfterWait { break }

                if self.cachedJPEG(itemId: itemId, bucketSeconds: b, isPrivate: isPrivate) != nil {
                    continue
                }

                let cKey = self.cacheKey(itemId: itemId, bucket: b, isPrivate: isPrivate)
                if let jpeg = self.extractFrameSync(
                    itemKey: itemKey,
                    input: input,
                    bucket: b,
                    isInteractive: false,
                    maxConcurrentForItem: 1,
                    timeoutSeconds: 6.0
                ) {
                    let cache = isPrivate ? self.privateCache : self.normalCache
                    cache.setObject(jpeg as NSData, forKey: cKey as NSString, cost: jpeg.count)
                }

                // Gentle pacing so NAS & CPU stay 100% focused on smooth video playback
                Thread.sleep(forTimeInterval: 0.25)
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
        let bucket = Self.quantizedBucket(seconds: seconds, duration: duration)
        if let hit = cachedJPEG(itemId: itemId, bucketSeconds: bucket, isPrivate: isPrivate) {
            return hit
        }

        let itemKey = (isPrivate ? "prv:" : "pub:") + itemId.uuidString
        let cKey = cacheKey(itemId: itemId, bucket: bucket, isPrivate: isPrivate)

        return await withCheckedContinuation { cont in
            lock.lock()
            if var waiters = inFlightWaiters[cKey] {
                waiters.append(cont)
                inFlightWaiters[cKey] = waiters
                lock.unlock()
                return
            }
            inFlightWaiters[cKey] = [cont]
            activeInteractiveCount += 1
            lock.unlock()

            interactiveQueue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: nil)
                    return
                }
                defer {
                    self.lock.lock()
                    self.activeInteractiveCount = max(0, self.activeInteractiveCount - 1)
                    self.lock.unlock()
                }

                let result: Data?
                if let hit = self.cachedJPEG(itemId: itemId, bucketSeconds: bucket, isPrivate: isPrivate) {
                    result = hit
                } else if let jpeg = self.extractFrameSync(
                    itemKey: itemKey,
                    input: input,
                    bucket: bucket,
                    isInteractive: true,
                    maxConcurrentForItem: cancelPrevious ? 3 : 4,
                    timeoutSeconds: 8.0
                ) {
                    let cache = isPrivate ? self.privateCache : self.normalCache
                    cache.setObject(jpeg as NSData, forKey: cKey as NSString, cost: jpeg.count)
                    result = jpeg
                } else {
                    result = nil
                }

                self.lock.lock()
                let waiters = self.inFlightWaiters.removeValue(forKey: cKey) ?? []
                self.lock.unlock()
                for w in waiters {
                    w.resume(returning: result)
                }
            }
        }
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

        do {
            try proc.run()
        } catch {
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

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }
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
