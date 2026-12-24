import Foundation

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
        case "ts", "m2ts": return "video/mp2t"
        case "avi": return "video/x-msvideo"
        default: return "application/octet-stream"
        }
    }

    static func photoMimeType(for fileName: String) -> String {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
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
