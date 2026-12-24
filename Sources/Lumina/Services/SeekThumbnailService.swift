import Foundation
import AppKit

/// Ultra-lightweight, RAM-only timeline hover thumbnail extractor shared by Mac Native Player and Web Remote Player.
/// - Quantizes timestamps into 5s/10s buckets so scrubbing across pixels hits an in-memory `NSCache` (0 SSD writes!).
/// - Uses fast keyframe-only `-ss ... -noaccurate_seek` + 240px JPEG (~7KB) for ~120ms LAN response.
/// - Strictly privacy-safe: private space frames live only in RAM and are purged instantly on lock.
final class SeekThumbnailService: @unchecked Sendable {
    static let shared = SeekThumbnailService()

    private let normalCache = NSCache<NSString, NSData>()
    private let privateCache = NSCache<NSString, NSData>()
    private let workQueue = DispatchQueue(label: "com.lumina.seek.thumbnails", qos: .userInitiated, attributes: .concurrent)
    private let activeLock = NSLock()
    private var activeProcessByKey: [String: Process] = [:]

    private static let ffmpegPath: String = {
        for candidate in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return "ffmpeg"
    }()

    private init() {
        normalCache.totalCostLimit = 32 * 1024 * 1024   // 32 MB RAM cap (~4,000 preview frames)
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
        activeLock.lock()
        for key in idSet {
            if let p = activeProcessByKey.removeValue(forKey: key), p.isRunning {
                p.terminate()
            }
        }
        activeLock.unlock()
    }

    func purgePrivateCache() {
        privateCache.removeAllObjects()
        activeLock.lock()
        let privProcs = activeProcessByKey.filter { $0.key.hasPrefix("prv:") }.values
        for p in privProcs where p.isRunning { p.terminate() }
        activeProcessByKey = activeProcessByKey.filter { !$0.key.hasPrefix("prv:") }
        activeLock.unlock()
    }

    func cachedJPEG(itemId: UUID, bucketSeconds: Int, isPrivate: Bool) -> Data? {
        let key = cacheKey(itemId: itemId, bucket: bucketSeconds, isPrivate: isPrivate)
        let cache = isPrivate ? privateCache : normalCache
        return cache.object(forKey: key as NSString) as Data?
    }

    /// Fetches (or returns cached) 240px JPEG preview frame for the given timestamp bucket.
    /// Cancels any older in-flight extraction for the same `itemId` when `cancelPrevious` is true.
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
            workQueue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: nil)
                    return
                }
                if let hit = self.cachedJPEG(itemId: itemId, bucketSeconds: bucket, isPrivate: isPrivate) {
                    cont.resume(returning: hit)
                    return
                }

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: Self.ffmpegPath)
                var args: [String] = [
                    "-nostdin", "-hide_banner", "-loglevel", "error",
                    "-ss", "\(bucket)",
                    "-noaccurate_seek"
                ]
                if input.hasPrefix("http://") {
                    args += ["-multiple_requests", "0"]
                }
                args += [
                    "-i", input,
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

                self.activeLock.lock()
                if cancelPrevious, let old = self.activeProcessByKey[itemKey], old.isRunning {
                    old.terminate()
                }
                self.activeProcessByKey[itemKey] = proc
                self.activeLock.unlock()

                do {
                    try proc.run()
                } catch {
                    cont.resume(returning: nil)
                    return
                }

                var outData = Data()
                let readGroup = DispatchGroup()
                readGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    readGroup.leave()
                }

                let sem = DispatchSemaphore(value: 0)
                proc.terminationHandler = { _ in sem.signal() }
                if sem.wait(timeout: .now() + 6.0) == .timedOut {
                    proc.terminate()
                    _ = sem.wait(timeout: .now() + 1.0)
                }
                readGroup.wait()

                self.activeLock.lock()
                if self.activeProcessByKey[itemKey] === proc {
                    self.activeProcessByKey.removeValue(forKey: itemKey)
                }
                self.activeLock.unlock()

                if proc.terminationStatus == 0 && outData.count > 512 {
                    let cache = isPrivate ? self.privateCache : self.normalCache
                    cache.setObject(outData as NSData, forKey: cKey as NSString, cost: outData.count)
                    cont.resume(returning: outData)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private func cacheKey(itemId: UUID, bucket: Int, isPrivate: Bool) -> String {
        "\(isPrivate ? "p" : "n"):\(itemId.uuidString):\(bucket)"
    }
}
