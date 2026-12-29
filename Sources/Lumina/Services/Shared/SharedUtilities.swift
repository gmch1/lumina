import Foundation
import Compression

/// Shared executable discovery for bundled/Homebrew FFmpeg & FFprobe.
enum FFmpegLocator {
    static let ffmpegPath: String = {
        for candidate in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return "ffmpeg"
    }()

    static let ffprobePath: String = {
        for candidate in ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe", "/usr/bin/ffprobe"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return "ffprobe"
    }()
}

/// Lock-protected one-shot / boolean flag safe across Swift concurrency & GCD callbacks.
final class AtomicFlag: @unchecked Sendable {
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

    /// Atomically transitions `false -> true` and returns `true` for the first caller only.
    func claimOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if flag { return false }
        flag = true
        return true
    }
}

/// Shared HTTP Range parsing & media MIME type lookup used by both local streaming bridge and LAN Web server.
enum HTTPMediaHelper {
    /// Parses `Range: bytes=start-end` against `totalSize`. Returns `(start, endInclusive, isPartial)` or `nil` for invalid/416 ranges.
    static func parseByteRange(_ header: String?, totalSize: Int64) -> (start: Int64, end: Int64, isPartial: Bool)? {
        guard totalSize > 0 else { return nil }
        guard let header, header.lowercased().hasPrefix("bytes=") else {
            return (0, totalSize - 1, false)
        }
        let spec = header.dropFirst(6).components(separatedBy: ",").first ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return (0, totalSize - 1, false) }

        if parts[0].isEmpty {
            guard let suffixLen = Int64(parts[1]), suffixLen > 0 else { return nil }
            let start = max(0, totalSize - suffixLen)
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

    static func videoMimeType(for fileName: String) -> String {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mkv": return "video/x-matroska"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "ts", "m2ts", "mts": return "video/mp2t"
        case "avi": return "video/x-msvideo"
        case "mpeg", "mpg", "vob": return "video/mpeg"
        case "flv": return "video/x-flv"
        case "wmv": return "video/x-ms-wmv"
        case "rmvb", "rm": return "application/vnd.rn-realmedia"
        case "3gp": return "video/3gpp"
        default: return photoMimeType(for: fileName)
        }
    }

    static func photoMimeType(for fileName: String) -> String {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "tif", "tiff": return "image/tiff"
        case "heic", "heif": return "image/heic"
        default: return "application/octet-stream"
        }
    }
}

/// Shared playback timestamp formatter (`H:MM:SS` or `M:SS`).
enum TimeFormatHelper {
    static func format(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// Zero-dependency RFC 1952 GZIP compressor/decompressor powered by Apple's `Compression` framework.
/// Uses `COMPRESSION_ZLIB` (raw RFC 1951 deflate) wrapped with a standard 10-byte GZIP header + IEEE CRC32/ISIZE trailer.
enum GzipCompressor {
    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { raw in
            for b in raw {
                let idx = Int((crc ^ UInt32(b)) & 0xFF)
                crc = crc32Table[idx] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    /// Compresses `data` into RFC 1952 GZIP bytes. Returns `nil` if input is empty or compression doesn't shrink payload.
    static func compress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let dstCap = max(64, data.count + 64)
        var dst = [UInt8](repeating: 0, count: dstCap)
        let compressedSize: Int = data.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            return compression_encode_buffer(
                &dst,
                dstCap,
                srcBase,
                data.count,
                nil,
                COMPRESSION_ZLIB
            )
        }
        guard compressedSize > 0 else { return nil }

        // Standard RFC 1952 GZIP wrapper: 10-byte header + raw deflate + 4-byte CRC32 + 4-byte ISIZE
        let totalOut = 10 + compressedSize + 8
        guard totalOut < data.count else { return nil }

        var out = Data(capacity: totalOut)
        out.append(contentsOf: [0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
        out.append(dst, count: compressedSize)

        var crc = crc32(data).littleEndian
        var isize = UInt32(truncatingIfNeeded: data.count).littleEndian
        withUnsafeBytes(of: &crc) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &isize) { out.append(contentsOf: $0) }
        return out
    }

    /// Decompresses RFC 1952 GZIP bytes (slice-safe for non-zero `Data.startIndex`, including 0-byte members).
    static func decompress(_ data: Data, maxOutputBytes: Int = 32 * 1024 * 1024) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 0x08 else { return nil }
        let flags = bytes[3]
        var offset = 10
        if (flags & 0x04) != 0 { // FEXTRA
            guard offset + 2 <= bytes.count else { return nil }
            let xlen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + xlen
        }
        if (flags & 0x08) != 0 { // FNAME
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flags & 0x10) != 0 { // FCOMMENT
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flags & 0x02) != 0 { // FHCRC
            offset += 2
        }
        guard offset <= bytes.count - 8 else { return nil }

        let trailerStart = bytes.count - 8
        let expectedCRC = UInt32(bytes[trailerStart])
            | (UInt32(bytes[trailerStart + 1]) << 8)
            | (UInt32(bytes[trailerStart + 2]) << 16)
            | (UInt32(bytes[trailerStart + 3]) << 24)
        let expectedISize = UInt32(bytes[trailerStart + 4])
            | (UInt32(bytes[trailerStart + 5]) << 8)
            | (UInt32(bytes[trailerStart + 6]) << 16)
            | (UInt32(bytes[trailerStart + 7]) << 24)

        let payloadCount = trailerStart - offset
        guard payloadCount > 0 else { return nil }
        let initialCap = min(maxOutputBytes, max(Int(expectedISize) + 64, payloadCount * 4))
        var dst = [UInt8](repeating: 0, count: max(64, initialCap))
        let decodedSize: Int = bytes.withUnsafeBytes { srcRaw in
            guard let base = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
            return compression_decode_buffer(
                &dst,
                dst.count,
                base.advanced(by: offset),
                payloadCount,
                nil,
                COMPRESSION_ZLIB
            )
        }
        guard decodedSize >= 0 else { return nil }
        if decodedSize == 0 && expectedISize != 0 { return nil }
        let result = Data(dst[0..<decodedSize])
        guard crc32(result) == expectedCRC, UInt32(truncatingIfNeeded: result.count) == expectedISize else {
            return nil
        }
        return result
    }
}

/// Send the same path to the same serial queue. The second reader rechecks
/// the cache after the first finishes, without blocking unrelated UI work.
enum ThumbnailWork {
    private static let lanes = (0..<4).map {
        DispatchQueue(label: "com.lumina.cover.\($0)", qos: .userInitiated, autoreleaseFrequency: .workItem)
    }

    static func enqueue(path: String, work: @escaping @Sendable () -> Void) {
        lanes[Int(path.hashValue.magnitude % UInt(lanes.count))].async(execute: work)
    }
}

/// Bounded in-memory JPEG byte + ETag cache for `/api/thumb/:id` so LAN browsers & phones load
/// poster walls at 0ms RAM speed with zero SSD reads and zero repeated Private Space AES-GCM decryptions.
final class WebThumbnailByteCache: @unchecked Sendable {
    static let shared = WebThumbnailByteCache()

    final class Entry {
        let data: Data
        let etag: String
        init(data: Data, etag: String) {
            self.data = data
            self.etag = etag
        }
    }

    private let normalCache = NSCache<NSString, Entry>()
    private let privateCache = NSCache<NSString, Entry>()

    private init() {
        normalCache.totalCostLimit = 48 * 1024 * 1024   // 48 MB (~2,500+ cover JPEGs)
        privateCache.totalCostLimit = 24 * 1024 * 1024  // 24 MB, wiped immediately on lock
    }

    func entry(forPath path: String, isPrivate: Bool) -> Entry? {
        (isPrivate ? privateCache : normalCache).object(forKey: path as NSString)
    }

    func store(_ data: Data, forPath path: String, isPrivate: Bool) -> Entry {
        let entry = Self.makeEntry(data)
        store(entry, forPath: path, isPrivate: isPrivate)
        return entry
    }

    static func makeEntry(_ data: Data) -> Entry {
        var hash: UInt64 = 14695981039346656037
        data.withUnsafeBytes { raw in
            for b in raw {
                hash ^= UInt64(b)
                hash &*= 1099511628211
            }
        }
        let etag = "\"t-\(String(hash, radix: 16))-\(data.count)\""
        return Entry(data: data, etag: etag)
    }

    func store(_ entry: Entry, forPath path: String, isPrivate: Bool) {
        (isPrivate ? privateCache : normalCache).setObject(entry, forKey: path as NSString, cost: max(1, entry.data.count))
    }

    func remove(forPath path: String, isPrivate: Bool) {
        (isPrivate ? privateCache : normalCache).removeObject(forKey: path as NSString)
    }

    func clear(isPrivate: Bool) {
        (isPrivate ? privateCache : normalCache).removeAllObjects()
    }
}
