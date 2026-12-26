import Foundation

enum MP4TimelineInspectResult: Equatable {
    case notMP4
    case healthy
    case missingCTTS
    case allZeroCTTS
}

protocol RandomAccessByteReader {
    var totalSize: Int64 { get }
    var allocatedSize: Int64? { get }
    var isSparseFile: Bool { get }
    var isHealthy: Bool { get }
    func read(at offset: Int64, count: Int) -> Data?
    func readBatch(offsets: [Int64], count: Int) -> [Data?]
}

extension RandomAccessByteReader {
    var allocatedSize: Int64? { nil }
    var isSparseFile: Bool { false }
    var isHealthy: Bool { true }
    func readBatch(offsets: [Int64], count: Int) -> [Data?] {
        offsets.map { read(at: $0, count: count) }
    }
}

final class LocalFileByteReader: RandomAccessByteReader {
    private let fh: FileHandle
    let totalSize: Int64
    let allocatedSize: Int64?

    init?(path: String) {
        guard let fh = FileHandle(forReadingAtPath: path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size >= 16 else {
            return nil
        }
        self.fh = fh
        self.totalSize = size
        let url = URL(fileURLWithPath: path)
        if let vals = try? url.resourceValues(forKeys: [.fileAllocatedSizeKey, .totalFileAllocatedSizeKey]),
           let alloc = vals.fileAllocatedSize ?? vals.totalFileAllocatedSize {
            self.allocatedSize = Int64(alloc)
        } else {
            self.allocatedSize = nil
        }
    }

    deinit {
        try? fh.close()
    }

    func read(at offset: Int64, count: Int) -> Data? {
        guard offset >= 0, offset < totalSize, count > 0 else { return nil }
        do {
            try fh.seek(toOffset: UInt64(offset))
            let data = try fh.read(upToCount: count)
            return data
        } catch {
            return nil
        }
    }
}

final class SMBFileByteReader: RandomAccessByteReader {
    private let handle: SMBReadHandle
    private var cachedAllocatedSize: Int64?
    private var didQueryAllocatedSize = false

    var totalSize: Int64 { handle.fileSize }
    var isSparseFile: Bool { handle.isSparseAttribute }
    var isHealthy: Bool { handle.isHealthy }
    var allocatedSize: Int64? {
        if !didQueryAllocatedSize {
            didQueryAllocatedSize = true
            cachedAllocatedSize = handle.queryAllocatedSize()
        }
        return cachedAllocatedSize
    }

    init?(config: SMBConfig, relativePath: String) {
        guard let h = try? SMBReadHandle(config: config, relativePath: relativePath),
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

    func readBatch(offsets: [Int64], count: Int) -> [Data?] {
        guard count > 0, !offsets.isEmpty else { return Array(repeating: nil, count: offsets.count) }
        let uOffsets = offsets.map { $0 >= 0 ? UInt64($0) : UInt64.max }
        return handle.preadBatch(offsets: uOffsets, length: count)
    }
}

/// Box-level ISO-BMFF (MP4/M4V/MOV) timeline anomaly detector ported from `timelinefix`.
///
/// Detection signature (zero false positives, near-zero I/O):
///   1. MP4/MOV container (`moov -> trak(vide) -> mdia -> minf -> stbl`)
///   2. Video track is missing a `ctts` (Composition Time to Sample) box OR all `ctts` offsets are 0
///   3. Combined with `has_b_frames > 0` from ffprobe => B-frame video with pts == dts, which drops frames
///      on direct playback and should be routed through Lumina's live timestamp-rebuilding transcode stream.
enum MP4TimelineInspector {
    private static let mp4Extensions: Set<String> = ["mp4", "m4v", "mov"]

    private struct Box {
        let type: String
        let offset: Int64
        let size: Int64
        let headerSize: Int64
    }

    static func isCandidateExtension(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        // Already repaired by timelinefix (`*-fix.mp4`)
        if lower.hasSuffix("-fix.mp4") || lower.hasSuffix("-fix.mov") || lower.hasSuffix("-fix.m4v") {
            return false
        }
        let ext = URL(fileURLWithPath: lower).pathExtension
        return mp4Extensions.contains(ext)
    }

    static func inspectLocal(path: String) -> MP4TimelineInspectResult {
        guard isCandidateExtension(path), let reader = LocalFileByteReader(path: path) else {
            return .notMP4
        }
        return inspect(reader: reader)
    }

    static func inspectSMB(config: SMBConfig, relativePath: String) -> MP4TimelineInspectResult {
        guard isCandidateExtension(relativePath),
              let reader = SMBFileByteReader(config: config, relativePath: relativePath) else {
            return .notMP4
        }
        return inspect(reader: reader)
    }

    private final class MemorySliceByteReader: RandomAccessByteReader {
        let baseOffset: Int64
        let data: Data
        var totalSize: Int64 { baseOffset + Int64(data.count) }

        init(baseOffset: Int64, data: Data) {
            self.baseOffset = baseOffset
            self.data = data
        }

        func read(at offset: Int64, count: Int) -> Data? {
            guard count > 0, offset >= baseOffset else { return nil }
            let localStart = Int(offset - baseOffset)
            guard localStart < data.count else { return nil }
            let localEnd = localStart + min(count, data.count - localStart)
            return data.subdata(in: localStart..<localEnd)
        }
    }

    static func inspect(reader: RandomAccessByteReader) -> MP4TimelineInspectResult {
        let topBoxes = parseBoxes(reader: reader, start: 0, end: reader.totalSize, tolerateTailJunk: true)
        guard let moov = topBoxes.first(where: { $0.type == "moov" }) else {
            return .notMP4
        }

        // Single-read fast path: pull the entire `moov` atom (up to 16 MB) into RAM in 1 network roundtrip
        // instead of issuing 20–50 separate 8-byte SMB/WebDAV/NFS box-header reads!
        let moovReader: RandomAccessByteReader
        let maxSingleMoovRead: Int64 = 16 * 1024 * 1024
        if moov.size > moov.headerSize && moov.size <= maxSingleMoovRead,
           let moovBlob = reader.read(at: moov.offset, count: Int(moov.size)),
           Int64(moovBlob.count) == moov.size {
            moovReader = MemorySliceByteReader(baseOffset: moov.offset, data: moovBlob)
        } else {
            moovReader = reader
        }

        let moovKids = parseBoxes(reader: moovReader, start: moov.offset + moov.headerSize, end: moov.offset + moov.size)
        for trak in moovKids where trak.type == "trak" {
            let trakKids = parseBoxes(reader: moovReader, start: trak.offset + trak.headerSize, end: trak.offset + trak.size)
            guard let mdia = trakKids.first(where: { $0.type == "mdia" }) else { continue }
            let mdiaKids = parseBoxes(reader: moovReader, start: mdia.offset + mdia.headerSize, end: mdia.offset + mdia.size)

            // Verify handler == "vide"
            guard let hdlr = mdiaKids.first(where: { $0.type == "hdlr" }),
                  let handlerType = readHandlerType(reader: moovReader, hdlr: hdlr),
                  handlerType == "vide" else {
                continue
            }

            guard let minf = mdiaKids.first(where: { $0.type == "minf" }) else { continue }
            let minfKids = parseBoxes(reader: moovReader, start: minf.offset + minf.headerSize, end: minf.offset + minf.size)
            guard let stbl = minfKids.first(where: { $0.type == "stbl" }) else { continue }
            let stblKids = parseBoxes(reader: moovReader, start: stbl.offset + stbl.headerSize, end: stbl.offset + stbl.size)

            guard let ctts = stblKids.first(where: { $0.type == "ctts" }) else {
                return .missingCTTS
            }
            return isCTTSAllZero(reader: moovReader, ctts: ctts) ? .allZeroCTTS : .healthy
        }

        return .notMP4
    }

    // MARK: - ISO-BMFF Box Helpers

    private static func parseBoxes(
        reader: RandomAccessByteReader,
        start: Int64,
        end: Int64,
        tolerateTailJunk: Bool = false
    ) -> [Box] {
        var result: [Box] = []
        var off = start
        var safetyCount = 0

        while off + 8 <= end && safetyCount < 2048 {
            safetyCount += 1
            guard let hdr = reader.read(at: off, count: 8), hdr.count == 8 else { break }
            let rawSize = Int64(readUInt32BE(hdr, 0))
            let type = String(bytes: hdr[4..<8], encoding: .isoLatin1) ?? ""

            var boxSize = rawSize
            var headerSize: Int64 = 8

            if rawSize == 1 {
                guard off + 16 <= end, let ext = reader.read(at: off + 8, count: 8), ext.count == 8 else { break }
                boxSize = Int64(bitPattern: readUInt64BE(ext, 0))
                headerSize = 16
            } else if rawSize == 0 {
                if type == "\0\0\0\0" { break }
                boxSize = end - off
            }

            if boxSize < headerSize || off + boxSize > end {
                if tolerateTailJunk && !result.isEmpty { break }
                return result
            }

            result.append(Box(type: type, offset: off, size: boxSize, headerSize: headerSize))
            off += boxSize
        }
        return result
    }

    private static func readHandlerType(reader: RandomAccessByteReader, hdlr: Box) -> String? {
        // FullBox: header(8/16) + version/flags(4) + pre_defined(4) + handler_type(4)
        let typeOffset = hdlr.offset + hdlr.headerSize + 8
        guard typeOffset + 4 <= hdlr.offset + hdlr.size,
              let data = reader.read(at: typeOffset, count: 4),
              data.count == 4 else {
            return nil
        }
        return String(bytes: data, encoding: .isoLatin1)
    }

    private static func isCTTSAllZero(reader: RandomAccessByteReader, ctts: Box) -> Bool {
        // FullBox: header + version/flags(4) + entry_count(4) + entries[count * 8B (sample_count u32, sample_offset s32/u32)]
        let payloadStart = ctts.offset + ctts.headerSize
        guard let countData = reader.read(at: payloadStart + 4, count: 4), countData.count == 4 else {
            return false
        }
        let entryCount = Int(readUInt32BE(countData, 0))
        if entryCount == 0 { return true }

        // Read in 64KB batches for speed over SMB (most ctts boxes are < 100KB)
        let maxEntriesByBox = Int(max(0, (ctts.offset + ctts.size - (payloadStart + 8)) / 8))
        let countToCheck = min(entryCount, maxEntriesByBox)
        let batchEntries = 8192 // 64 KB per read
        var checked = 0

        while checked < countToCheck {
            let n = min(batchEntries, countToCheck - checked)
            let readOff = payloadStart + 8 + Int64(checked * 8)
            guard let chunk = reader.read(at: readOff, count: n * 8), chunk.count >= n * 8 else {
                return false
            }
            for i in 0..<n {
                let offsetVal = readUInt32BE(chunk, i * 8 + 4)
                if offsetVal != 0 {
                    return false
                }
            }
            checked += n
        }
        return true
    }

    private static func readUInt32BE(_ data: Data, _ idx: Int) -> UInt32 {
        let base = data.startIndex + idx
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private static func readUInt64BE(_ data: Data, _ idx: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, idx))
        let lo = UInt64(readUInt32BE(data, idx + 4))
        return (hi << 32) | lo
    }
}
