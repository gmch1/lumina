import Foundation
import CoreGraphics
import ImageIO

struct MediaProbeResult {
    let duration: Double
    let width: Int
    let height: Int
    let videoCodec: String?
    let audioCodec: String?
    let frameRate: Double?
    let hdrType: String?
    let thumbnailPath: String?
    let needsTimelineFix: Bool
    let timelineIssue: String?
    let capturedAt: Date?
    let cameraModel: String?
    var isIncompleteDownload: Bool = false
}

/// Detects unfinished / qBittorrent / BitTorrent temporary & preallocated video downloads with minimal I/O:
/// 1. Ignored torrent/NAS junk directories (`.unwanted`, `@eaDir`, `#recycle`, `.Trash`, etc.) — skipped completely.
/// 2. Explicit downloader temp suffixes (`filename.mkv.!qB`, `.!ut`, `.part`, `.xltd`, `.td`, `.bc!`, etc.) and 0-byte/tiny files — 0 extra I/O.
/// 3. Companion control files (`.aria2`, `.!qB`, `.part`, `.xltd.cfg`, etc.) — 0 extra I/O.
/// 4. 16-point 4 KB-aligned sampling (~64 KB total, ~15ms on LAN) checking for sparse/preallocated BT zero holes
///    and missing MKV/MP4/AVI/TS/FLV container headers before spawning ffprobe/ffmpeg.
enum DownloadCompletenessDetector {
    /// Directories that contain downloader partial junk or NAS metadata and must NEVER be indexed.
    static let ignoredDirectoryNames: Set<String> = [
        ".unwanted", "@eadir", "#recycle", ".recycle.bin", "$recycle.bin",
        ".trash", ".trashes", ".@__thumb", ".spotlight-v100", ".fseventsd",
        "system volume information", "#snapshot", "@recycle", "@tmp", "@synoresource",
        ".zfs", ".snapshot", "lost+found", "@recently-snapshot", ".@__qini"
    ]

    /// Temporary extensions appended directly to downloading media files (e.g. qBittorrent `movie.mkv.!qB`).
    static let tempDownloadSuffixes: [String] = [
        ".!qb", ".!ut", ".part", ".xltd", ".td", ".bc!",
        ".download", ".downloading", ".crdownload", ".incomplete", ".tmp"
    ]

    /// Sidecar companion control files placed alongside an actively downloading video file.
    private static let companionSuffixes: [String] = [
        ".aria2", ".!qb", ".!ut", ".part", ".xltd", ".xltd.cfg",
        ".td", ".td.cfg", ".bc!", ".download", ".downloading", ".crdownload", ".tmp"
    ]

    /// True if a directory name should be skipped during recursive media scans (e.g. qBittorrent `.unwanted`).
    static func isIgnoredDirectory(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ignoredDirectoryNames.contains(lower)
    }

    /// True if any path component belongs to an ignored directory (e.g. `Series/.unwanted/ep01.mkv`).
    static func isIgnoredPath(_ relativePath: String) -> Bool {
        let parts = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
        for comp in parts.dropLast() {
            if isIgnoredDirectory(String(comp)) {
                return true
            }
        }
        return false
    }

    /// True if `fileName` ends with a downloader temporary suffix such as qBittorrent's `.!qB`.
    static func hasTempDownloadExtension(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        return tempDownloadSuffixes.contains { lower.hasSuffix($0) }
    }

    /// If `path` is a downloader temporary file wrapping a video (e.g. `Movie.2025.mkv.!qB`),
    /// returns the underlying video path (`Movie.2025.mkv`); otherwise returns `nil`.
    static func stripTempDownloadExtension(from path: String) -> String? {
        let lower = path.lowercased()
        for suffix in tempDownloadSuffixes where lower.hasSuffix(suffix) {
            let stripped = String(path.dropLast(suffix.count))
            if FilenameParser.isVideoFile(stripped) {
                return stripped
            }
        }
        return nil
    }

    /// Parent directory names used by qBittorrent / Transmission / Aria2 to stage unfinished downloads.
    static let incompleteDirectoryNames: Set<String> = [
        "incomplete", ".incomplete", "downloading", ".downloading", "incompleted", "unfinished"
    ]

    /// True if any parent directory component is a known downloader incomplete staging folder
    /// (e.g. qBittorrent's `downloads/incomplete/...`).
    static func isInIncompleteDirectory(_ relativePath: String) -> Bool {
        let parts = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
        for comp in parts.dropLast() {
            if incompleteDirectoryNames.contains(comp.lowercased()) {
                return true
            }
        }
        return false
    }

    /// True when the filesystem's actual on-disk allocated bytes are significantly smaller than
    /// the logical file size (e.g. Finder showing "2.87 GB（磁盘上的 989.9 MB）" for a sparse BT download).
    /// Tolerates ~3% / 4 MB slack so compressed filesystems (ZFS/Btrfs/APFS) on finished videos never false-positive.
    static func isSparseIncomplete(logicalSize: Int64, allocatedSize: Int64?) -> Bool {
        guard let alloc = allocatedSize, logicalSize >= Int64(1024 * 1024) else {
            return false
        }
        if alloc <= 0 {
            return true
        }
        guard alloc < logicalSize else { return false }
        let missingBytes = logicalSize - alloc
        return missingBytes >= Int64(4 * 1024 * 1024) && (alloc * 100 < logicalSize * 97)
    }

    /// True if a BitTorrent / download-manager control file exists beside `relativePath`.
    static func hasDownloadingCompanion(relativePath: String, allLowercasePaths: Set<String>) -> Bool {
        let lower = relativePath.replacingOccurrences(of: "\\", with: "/").lowercased()
        for suffix in companionSuffixes {
            if allLowercasePaths.contains(lower + suffix) {
                return true
            }
        }
        return false
    }

    /// Fast sparse-allocation + multi-point sampling check to catch qBittorrent/BT files
    /// (including sparse files where on-disk allocated size < logical size, e.g. 989 MB / 2.87 GB).
    static func isIncompleteVideo(reader: RandomAccessByteReader, fileName: String, sampleCount: Int = 17) -> Bool {
        if hasTempDownloadExtension(fileName) {
            return true
        }
        let total = reader.totalSize
        // 0-byte or <16 KB video file is never a valid playable video (e.g. freshly started sparse qBittorrent file)
        if total < Int64(16 * 1024) {
            return true
        }
        // Authoritative filesystem sparse check (0 video-byte reads!):
        // catches SMB2 SPARSE_FILE flag or allocation_size < logical size (exact metric Finder displays!)
        if reader.isSparseFile || isSparseIncomplete(logicalSize: total, allocatedSize: reader.allocatedSize) {
            return true
        }

        let chunkSize = 4096
        let effectiveName = stripTempDownloadExtension(from: fileName) ?? fileName
        let ext = URL(fileURLWithPath: effectiveName).pathExtension.lowercased()

        // Build evenly spaced 4 KB-aligned offsets spanning [0% .. 100%]
        let clampedSamples = max(3, min(sampleCount, 24))
        var offsets: [Int64] = [0]
        if total > Int64(chunkSize * 2) {
            let interiorCount = clampedSamples - 2
            let usableSpan = total - Int64(chunkSize)
            if interiorCount > 0 && usableSpan > Int64(chunkSize) {
                for i in 1...interiorCount {
                    let pos = (total * Int64(i)) / Int64(interiorCount + 1)
                    if pos > 0 && pos < usableSpan && pos != offsets.last {
                        offsets.append(pos)
                    }
                }
            }
            let tailOffset = max(0, total - Int64(chunkSize))
            if tailOffset != offsets.last {
                offsets.append(tailOffset)
            }
        }

        // Batch all sampling offsets in a single pipelined read (1-2 RTTs on SMB instead of 17 serial RTTs!)
        // Keeps full preallocated-BT zero-hole detection accuracy with ~10x lower LAN latency.
        let samples = reader.readBatch(offsets: offsets, count: chunkSize)
        for idx in offsets.indices {
            guard idx < samples.count, let data = samples[idx], data.count >= 16 else {
                continue
            }
            // Normal compressed video entropy never produces a 4 KB block of all 0x00 bytes
            // (or >=87.5% zeros in interior media payload blocks).
            if idx == 0 {
                if isAllZero(data) { return true }
            } else {
                if isZeroHole(data) { return true }
            }
            // Validate container magic bytes on head block (offset 0)
            if idx == 0 && data.count >= 16 {
                if (ext == "mkv" || ext == "webm") {
                    if !(data[0] == 0x1A && data[1] == 0x45 && data[2] == 0xDF && data[3] == 0xA3) {
                        return true
                    }
                } else if (ext == "mp4" || ext == "m4v" || ext == "mov") {
                    let atomType = String(bytes: data[4..<8], encoding: .ascii) ?? ""
                    let validAtoms: Set<String> = ["ftyp", "moov", "mdat", "wide", "free", "skip", "pnot"]
                    if !validAtoms.contains(atomType) {
                        return true
                    }
                } else if ext == "avi" {
                    let magic = String(bytes: data[0..<4], encoding: .ascii) ?? ""
                    if magic != "RIFF" { return true }
                } else if ext == "flv" {
                    let magic = String(bytes: data[0..<3], encoding: .ascii) ?? ""
                    if magic != "FLV" { return true }
                } else if ext == "ts" && data.count >= 189 {
                    if data[0] != 0x47 || data[188] != 0x47 { return true }
                }
            }
        }
        return false
    }

    private static func isAllZero(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            for b in raw where b != 0 {
                return false
            }
            return true
        }
    }

    /// True if all bytes are zero or >= 87.5% of a >= 1 KB interior video block consists of 0x00 bytes.
    private static func isZeroHole(_ data: Data) -> Bool {
        guard data.count >= 1024 else { return isAllZero(data) }
        var zeroCount = 0
        data.withUnsafeBytes { raw in
            for b in raw where b == 0 {
                zeroCount += 1
            }
        }
        return zeroCount * 8 >= data.count * 7
    }
}

extension DatabaseManager.ProbeUpdateBatchItem {
    init(item: MediaItem, result: MediaProbeResult?) {
        let data = result ?? MediaProbeResult(
            duration: item.duration, width: item.width, height: item.height, videoCodec: item.videoCodec,
            audioCodec: item.audioCodec, frameRate: item.frameRate, hdrType: item.hdrType,
            thumbnailPath: item.thumbnailPath, needsTimelineFix: item.needsTimelineFix,
            timelineIssue: item.timelineIssue, capturedAt: item.capturedAt, cameraModel: item.cameraModel
        )
        self.init(itemId: item.id, fingerprint: item.fileFingerprint, duration: data.duration,
                  width: data.width, height: data.height, videoCodec: data.videoCodec,
                  audioCodec: data.audioCodec, frameRate: data.frameRate, hdrType: data.hdrType,
                  thumbnailPath: data.thumbnailPath,
                  status: result == nil ? .failed : (data.isIncompleteDownload ? .downloading : .done),
                  needsTimelineFix: data.needsTimelineFix, timelineIssue: data.timelineIssue,
                  capturedAt: data.capturedAt, cameraModel: data.cameraModel,
                  previousThumbnailPath: item.thumbnailPath)
    }
}

enum MediaProbeService {
    /// The decoder writes before SQLite validates the fingerprint. Give every attempt
    /// its own cover path so a late write cannot replace another probe's image.
    static func probeLibraryItem(_ item: MediaItem, input: String, access: RemoteSourceAccess?,
                                 isPrivate: Bool) -> MediaProbeResult? {
        let coverID = UUID()
        if item.mediaKind == .photo {
            let photo: PhotoProbeResult?
            if let access {
                photo = PhotoProbeService.probe(access: access, relativePath: item.relativePath,
                                                itemId: coverID, isPrivate: isPrivate)
            } else {
                photo = PhotoProbeService.probeLocal(path: input, itemId: coverID, isPrivate: isPrivate)
            }
            guard let photo else { return nil }
            return MediaProbeResult(duration: 0, width: photo.width, height: photo.height,
                                    videoCodec: "PHOTO", audioCodec: nil, frameRate: nil, hdrType: nil,
                                    thumbnailPath: photo.thumbnailPath, needsTimelineFix: false,
                                    timelineIssue: nil, capturedAt: photo.capturedAt, cameraModel: photo.cameraModel)
        }
        return probeAndThumbnail(input: input, itemId: coverID, fileName: item.fileName,
                                 remoteAccess: access.map { ($0, item.relativePath, item.fileSize) },
                                 isPrivate: isPrivate)
    }

    private static var ffprobePath: String { FFmpegLocator.ffprobePath }
    private static var ffmpegPath: String { FFmpegLocator.ffmpegPath }

    /// Fast pre-play check for MP4/MOV/M4V items that haven't completed Stage-2 background probing yet.
    /// Returns `(false, nil)` in 0ms for non-MP4 files; checks `moov -> ctts` in ~10-40ms for MP4s.
    static func quickCheckTimelineFix(
        input: String,
        fileName: String,
        remoteAccess: (RemoteSourceAccess, String, Int64)?,
        isPrivate: Bool = false
    ) -> (needsFix: Bool, issue: String?) {
        guard MP4TimelineInspector.isCandidateExtension(fileName) else {
            return (false, nil)
        }
        let boxResult: MP4TimelineInspectResult
        if let (access, relPath, knownSize) = remoteAccess,
           let reader = access.makeByteReader(relativePath: relPath, knownFileSize: knownSize > 0 ? knownSize : nil, isPrivate: isPrivate) {
            boxResult = MP4TimelineInspector.inspect(reader: reader)
        } else if !input.hasPrefix("http://") && !input.hasPrefix("https://") {
            boxResult = MP4TimelineInspector.inspectLocal(path: input)
        } else {
            return (false, nil)
        }

        switch boxResult {
        case .allZeroCTTS:
            return (true, "时间戳表 ctts 全零（已自动重建时间轴）")
        case .missingCTTS:
            // Only B-frame streams require a ctts table; confirm quickly with ffprobe (~100ms)
            if hasBFramesQuickCheck(input: input) {
                return (true, "B 帧视频缺时间戳表 ctts（已自动重建时间轴）")
            }
            return (false, nil)
        default:
            return (false, nil)
        }
    }

    private static func hasBFramesQuickCheck(input: String) -> Bool {
        let tagged = SeekThumbnailService.previewTaggedInput(input)
        guard let data = runProcess(
            executable: ffprobePath,
            arguments: [
                "-v", "quiet",
                "-select_streams", "v:0",
                "-show_entries", "stream=has_b_frames",
                "-of", "default=noprint_wrappers=1:nokey=1",
                "-analyzeduration", "1000000",
                "-probesize", "2000000",
                tagged
            ],
            timeout: 4
        ), let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let val = Int(str) else {
            return false
        }
        return val > 0
    }

    /// Probes technical metadata, checks MP4 B-frame missing-ctts timeline anomalies,
    /// and extracts the sharpest, best-lit 16:9 keyframe thumbnail.
    static func probeAndThumbnail(
        input: String,
        itemId: UUID,
        fileName: String = "",
        remoteAccess: (RemoteSourceAccess, String, Int64)? = nil,
        isPrivate: Bool = false
    ) -> MediaProbeResult? {
        // Fast pre-check (~10-15ms): detect qBittorrent temp files & sparse/preallocated BT zero holes before spawning ffprobe/ffmpeg
        var precheckReader: RandomAccessByteReader?
        var precheckFileSize: Int64 = -1
        if !fileName.isEmpty {
            let samples: Int
            if let (access, relPath, knownSize) = remoteAccess {
                precheckReader = access.makeByteReader(relativePath: relPath, knownFileSize: knownSize > 0 ? knownSize : nil, isPrivate: isPrivate)
                switch access {
                case .webdav, .ftp: samples = 9
                default: samples = 17
                }
            } else if !input.hasPrefix("http://") && !input.hasPrefix("https://") {
                precheckReader = LocalFileByteReader(path: input)
                samples = 17
            } else {
                samples = 17
            }
            if let r = precheckReader { precheckFileSize = r.totalSize }
            if DownloadCompletenessDetector.hasTempDownloadExtension(fileName)
                || (precheckReader.map { DownloadCompletenessDetector.isIncompleteVideo(reader: $0, fileName: fileName, sampleCount: samples) } ?? false) {
                precheckReader = nil
                return MediaProbeResult(
                    duration: 0, width: 0, height: 0,
                    videoCodec: nil, audioCodec: nil, frameRate: nil, hdrType: nil,
                    thumbnailPath: nil, needsTimelineFix: false, timelineIssue: nil,
                    capturedAt: nil, cameraModel: nil, isIncompleteDownload: true
                )
            }
            // Don't pin NAS handles open across `ffprobe` for non-MP4 files or unhealthy readers!
            let effectiveNameForReuse = fileName.isEmpty ? input : fileName
            if !MP4TimelineInspector.isCandidateExtension(effectiveNameForReuse) || precheckReader?.isHealthy == false {
                precheckReader = nil
            }
        }

        let previewInput = SeekThumbnailService.previewTaggedInput(input)

        func candidateTimestamps(for dur: Double) -> [Double] {
            if dur > 120 { return [dur * 0.16, dur * 0.30, dur * 0.55] }
            if dur > 15 { return [dur * 0.22, dur * 0.45, dur * 0.70] }
            return [max(0, dur * 0.3)]
        }

        func parseCreationTime(_ raw: String?) -> Date? {
            guard let ct = raw, !ct.isEmpty else { return nil }
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return iso.date(from: ct) ?? ISO8601DateFormatter().date(from: ct)
        }

        func persistBestCover(_ jpeg: Data?) -> String? {
            guard let finalJPEG = jpeg else { return nil }
            if isPrivate {
                return PrivateSpaceManager.shared.writeEncryptedThumbnail(finalJPEG, itemId: itemId)
            }
            let outURL = DatabaseManager.shared.thumbnailsDirectory
                .appendingPathComponent("\(itemId.uuidString).jpg")
            do {
                try finalJPEG.write(to: outURL, options: .atomic)
                return outURL.path
            } catch {
                return nil
            }
        }

        var duration: Double = 0
        var width: Int = 0
        var height: Int = 0
        var videoCodec: String? = nil
        var audioCodec: String? = nil
        var frameRate: Double? = nil
        var hdrType: String? = nil
        var hasBFrames: Bool = false
        var capturedAt: Date? = nil
        var thumbPath: String? = nil
        var probedViaCLibAV = false

        // Primary single-open path: in-process CLibAV extracts ALL metadata AND smart cover frames
        // on one `AVFormatContext` (zero `ffprobe` fork/exec, zero duplicate container open, zero 4 MB prefetch waste!)
        var fastBestJPEG: Data?
        var fastBestScore: Double = -Double.infinity
        if let combined = FastAVCoverExtractor.probeMetadataAndExtractCovers(
            inputURL: previewInput,
            maxWidth: 720,
            jpegQuality: 0.82,
            timestampsForDuration: candidateTimestamps,
            earlyAccept: { jpeg in
                let score = scoreFrameQuality(jpegData: jpeg)
                if score > fastBestScore {
                    fastBestScore = score
                    fastBestJPEG = jpeg
                }
                return score >= 42
            }
        ) {
            probedViaCLibAV = true
            let m = combined.metadata
            duration = m.duration
            width = m.width
            height = m.height
            videoCodec = normalizeVideoCodec(m.videoCodecName)
            audioCodec = normalizeAudioCodec(m.audioCodecName)
            frameRate = m.frameRate
            hdrType = m.hdrType
            hasBFrames = m.hasBFrames
            capturedAt = parseCreationTime(m.creationTimeRaw)
            if let jpeg = fastBestJPEG {
                thumbPath = persistBestCover(jpeg)
            } else {
                // CLibAV parsed metadata cleanly but couldn't decode keyframe (e.g. exotic codec) -> fallback CLI cover
                thumbPath = extractSmartThumbnail(input: previewInput, duration: duration, itemId: itemId, isPrivate: isPrivate, skipCLibAV: true)
            }
        }

        if !probedViaCLibAV {
            guard let probeData = runProcess(
                executable: ffprobePath,
                arguments: [
                    "-v", "quiet",
                    "-print_format", "json",
                    "-show_format",
                    "-show_streams",
                    "-analyzeduration", "3000000",
                    "-probesize", "5000000",
                    previewInput
                ],
                timeout: 25
            ) else {
                precheckReader = nil
                // If ffprobe couldn't even parse container headers on a readable file, treat it as incomplete/downloading
                // rather than leaving it unbadged & falsely playable.
                if precheckFileSize >= 0 {
                    return MediaProbeResult(
                        duration: 0, width: 0, height: 0,
                        videoCodec: nil, audioCodec: nil, frameRate: nil, hdrType: nil,
                        thumbnailPath: nil, needsTimelineFix: false, timelineIssue: nil,
                        capturedAt: nil, cameraModel: nil, isIncompleteDownload: true
                    )
                }
                return nil
            }

            guard let json = try? JSONSerialization.jsonObject(with: probeData) as? [String: Any] else {
                precheckReader = nil
                return nil
            }

            let format = json["format"] as? [String: Any]
            let streams = json["streams"] as? [[String: Any]] ?? []

            let durationStr = format?["duration"] as? String
            duration = durationStr.flatMap(Double.init) ?? 0

            let videoStream = streams.first(where: { ($0["codec_type"] as? String) == "video" && (($0["disposition"] as? [String: Any])?["attached_pic"] as? Int ?? 0) == 0 })
            let audioStream = streams.first(where: { ($0["codec_type"] as? String) == "audio" })

            width = (videoStream?["width"] as? Int) ?? 0
            height = (videoStream?["height"] as? Int) ?? 0
            videoCodec = normalizeVideoCodec(videoStream?["codec_name"] as? String)
            audioCodec = normalizeAudioCodec(audioStream?["codec_name"] as? String)
            frameRate = parseFrameRate(videoStream?["avg_frame_rate"] as? String)
            hdrType = detectHDR(videoStream: videoStream)
            hasBFrames = ((videoStream?["has_b_frames"] as? Int) ?? 0) > 0

            if let tags = format?["tags"] as? [String: Any] {
                capturedAt = parseCreationTime((tags["creation_time"] as? String) ?? (tags["com.apple.quicktime.creationdate"] as? String))
            }
        }

        // Timelinefix box-level check: MP4/MOV/M4V + has_b_frames > 0 + missing/all-zero ctts
        var needsTimelineFix = false
        var timelineIssue: String? = nil
        let effectiveName = fileName.isEmpty ? input : fileName
        if hasBFrames && MP4TimelineInspector.isCandidateExtension(effectiveName) {
            var boxResult: MP4TimelineInspectResult = .notMP4
            // Reuse healthy `precheckReader` to avoid a redundant SMB/WebDAV/NFS handshake; if it died while
            // probing ran (returns `.notMP4` or becomes unhealthy), transparently reopen a fresh reader once!
            if let existingReader = precheckReader, existingReader.isHealthy {
                boxResult = MP4TimelineInspector.inspect(reader: existingReader)
                if boxResult == .notMP4, let (access, relPath, knownSize) = remoteAccess,
                   let freshReader = access.makeByteReader(relativePath: relPath, knownFileSize: knownSize > 0 ? knownSize : nil, isPrivate: isPrivate) {
                    boxResult = MP4TimelineInspector.inspect(reader: freshReader)
                }
            } else if let (access, relPath, knownSize) = remoteAccess,
               let reader = access.makeByteReader(relativePath: relPath, knownFileSize: knownSize > 0 ? knownSize : nil, isPrivate: isPrivate) {
                boxResult = MP4TimelineInspector.inspect(reader: reader)
            } else if !input.hasPrefix("http://") && !input.hasPrefix("https://") {
                boxResult = MP4TimelineInspector.inspectLocal(path: input)
            }
            switch boxResult {
            case .missingCTTS:
                needsTimelineFix = true
                timelineIssue = "缺时间戳表 ctts（B帧直放会掉帧，已自动启用时间轴修复流）"
            case .allZeroCTTS:
                needsTimelineFix = true
                timelineIssue = "时间戳表 ctts 全零（B帧直放会掉帧，已自动启用时间轴修复流）"
            default:
                break
            }
        }
        // Release reader immediately so NAS sockets are not pinned during fallback cover extraction
        precheckReader = nil

        if !probedViaCLibAV {
            thumbPath = extractSmartThumbnail(input: previewInput, duration: duration, itemId: itemId, isPrivate: isPrivate)
        }

        // Post-probe completeness guard: if ffprobe succeeded on the header (e.g. qBittorrent
        // "download first and last pieces first") but ffmpeg could not decode a single keyframe
        // across 3 interior timestamps, the video payload is incomplete / missing pieces!
        let missingMediaPayload = (thumbPath == nil && duration > 5 && width > 0)

        return MediaProbeResult(
            duration: duration,
            width: width,
            height: height,
            videoCodec: videoCodec,
            audioCodec: audioCodec,
            frameRate: frameRate,
            hdrType: hdrType,
            thumbnailPath: thumbPath,
            needsTimelineFix: needsTimelineFix,
            timelineIssue: timelineIssue,
            capturedAt: capturedAt,
            cameraModel: nil,
            isIncompleteDownload: missingMediaPayload
        )
    }

    private static func extractSmartThumbnail(input: String, duration: Double, itemId: UUID, isPrivate: Bool, skipCLibAV: Bool = false) -> String? {
        // Sample up to 3 timestamps across 16%-55% to avoid studio logos / black frames
        // and verify interior media payload is actually present.
        let timestamps: [Double]
        if duration > 120 {
            timestamps = [duration * 0.16, duration * 0.30, duration * 0.55]
        } else if duration > 15 {
            timestamps = [duration * 0.22, duration * 0.45, duration * 0.70]
        } else {
            timestamps = [max(0, duration * 0.3)]
        }

        var bestJPEG: Data?
        var bestScore: Double = -Double.infinity

        // Fast primary path: in-process CLibAV single-session extraction across all 1–3 timestamps
        let previewInput = SeekThumbnailService.previewTaggedInput(input)
        let fastCandidates: [Data] = skipCLibAV ? [] : FastAVCoverExtractor.extractCandidateFrames(
            inputURL: previewInput,
            timestamps: timestamps,
            maxWidth: 720,
            jpegQuality: 0.82
        ) { jpeg in
            let score = scoreFrameQuality(jpegData: jpeg)
            if score > bestScore {
                bestScore = score
                bestJPEG = jpeg
            }
            return score >= 42
        }

        // Automatic fallback to external ffmpeg CLI only if in-process CLibAV returned no usable frame
        if fastCandidates.isEmpty {
            for ts in timestamps {
                let tsStr = String(format: "%.2f", ts)
                var args: [String] = [
                    "-nostdin",
                    "-hide_banner", "-loglevel", "error",
                    "-probesize", "1000000",
                    "-analyzeduration", "500000",
                    "-skip_frame", "nokey",
                    "-ss", tsStr,
                    "-noaccurate_seek"
                ]
                if previewInput.hasPrefix("http://") {
                    args += ["-multiple_requests", "0"]
                }
                args += [
                    "-i", previewInput,
                    "-map", "0:v:0",
                    "-an", "-sn", "-dn",
                    "-threads", "2",
                    "-frames:v", "1",
                    "-vf", "scale=720:-2:force_original_aspect_ratio=decrease",
                    "-q:v", "3",
                    "-f", "image2pipe",
                    "-vcodec", "mjpeg",
                    "pipe:1"
                ]
                guard let jpeg = runProcess(executable: ffmpegPath, arguments: args, timeout: 15),
                      jpeg.count > 1024 else {
                    continue
                }

                let score = scoreFrameQuality(jpegData: jpeg)
                if score > bestScore {
                    bestScore = score
                    bestJPEG = jpeg
                }
                if score >= 42 {
                    break
                }
            }
        }

        guard let finalJPEG = bestJPEG else { return nil }
        if isPrivate {
            return PrivateSpaceManager.shared.writeEncryptedThumbnail(finalJPEG, itemId: itemId)
        }
        let outURL = DatabaseManager.shared.thumbnailsDirectory
            .appendingPathComponent("\(itemId.uuidString).jpg")
        do {
            try finalJPEG.write(to: outURL, options: .atomic)
            return outURL.path
        } catch {
            return nil
        }
    }

    /// Evaluates frame quality based on brightness balance, luminance contrast, and edge sharpness.
    /// Higher score = richer, sharper, non-black frame.
    private static func scoreFrameQuality(jpegData: Data) -> Double {
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return -100
        }

        let w = 96
        let h = 54
        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let count = Double(pixels.count)
        let sum = pixels.reduce(0.0) { $0 + Double($1) }
        let mean = sum / count

        var varianceSum = 0.0
        for p in pixels {
            let d = Double(p) - mean
            varianceSum += d * d
        }
        let stdDev = sqrt(varianceSum / count)

        // Simple 4-neighbor Laplacian energy for sharpness
        var edgeSum = 0.0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let c = Double(pixels[y * w + x])
                let lap = abs(
                    4.0 * c
                    - Double(pixels[(y - 1) * w + x])
                    - Double(pixels[(y + 1) * w + x])
                    - Double(pixels[y * w + (x - 1)])
                    - Double(pixels[y * w + (x + 1)])
                )
                edgeSum += lap
            }
        }
        let sharpness = edgeSum / Double((w - 2) * (h - 2))

        // Penalize dark/black screens and washed-out white frames
        var brightnessPenalty = 0.0
        if mean < 24 {
            brightnessPenalty = (24 - mean) * 3.0
        } else if mean > 232 {
            brightnessPenalty = (mean - 232) * 3.0
        }

        return stdDev * 0.9 + sharpness * 1.4 - brightnessPenalty
    }

    private static func normalizeVideoCodec(_ raw: String?) -> String? {
        guard let raw = raw?.lowercased() else { return nil }
        switch raw {
        case "hevc", "h265": return "HEVC"
        case "h264", "avc": return "H.264"
        case "av1": return "AV1"
        case "vp9": return "VP9"
        case "mpeg4": return "MPEG4"
        case "mpeg2video": return "MPEG2"
        default: return raw.uppercased()
        }
    }

    private static func normalizeAudioCodec(_ raw: String?) -> String? {
        guard let raw = raw?.lowercased() else { return nil }
        switch raw {
        case "eac3": return "DD+"
        case "ac3": return "DD"
        case "dts": return "DTS"
        case "truehd": return "TrueHD"
        case "aac": return "AAC"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        default: return raw.uppercased()
        }
    }

    private static func parseFrameRate(_ raw: String?) -> Double? {
        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "/")
        if parts.count == 2, let num = Double(parts[0]), let den = Double(parts[1]), den > 0 {
            let fps = num / den
            return (fps > 1 && fps < 300) ? fps : nil
        }
        return Double(raw)
    }

    private static func detectHDR(videoStream: [String: Any]?) -> String? {
        guard let stream = videoStream else { return nil }
        if let sideData = stream["side_data_list"] as? [[String: Any]] {
            for sd in sideData {
                if let type = (sd["side_data_type"] as? String)?.lowercased(),
                   type.contains("dovi") || type.contains("dolby") {
                    return "DV"
                }
            }
        }
        let transfer = (stream["color_transfer"] as? String)?.lowercased() ?? ""
        if transfer == "smpte2084" { return "HDR10" }
        if transfer == "arib-std-b67" { return "HLG" }
        return nil
    }

    private static func runProcess(executable: String, arguments: [String], timeout: TimeInterval) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let sem = DispatchSemaphore(value: 0)
        // Register terminationHandler BEFORE process.run() so ultra-fast exits never miss the signal!
        process.terminationHandler = { _ in sem.signal() }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            print("[Probe] Failed to launch \(executable): \(error)")
            fflush(stdout)
            return nil
        }

        var outData = Data()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
            readGroup.leave()
        }

        if sem.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = sem.wait(timeout: .now() + 2)
            return nil
        }
        readGroup.wait()

        guard process.terminationStatus == 0 else {
            return nil
        }
        return outData
    }
}
