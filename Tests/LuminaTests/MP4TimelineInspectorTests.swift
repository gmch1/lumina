import XCTest
@testable import Lumina

private final class DataByteReader: RandomAccessByteReader {
    private let data: Data
    var totalSize: Int64 { Int64(data.count) }

    init(_ data: Data) { self.data = data }

    func read(at offset: Int64, count: Int) -> Data? {
        guard offset >= 0, offset < totalSize, count > 0 else { return nil }
        let start = Int(offset)
        let end = min(data.count, start + count)
        return data.subdata(in: start..<end)
    }
}

final class MP4TimelineInspectorTests: XCTestCase {
    private func makeBox(_ type: String, payload: Data) -> Data {
        var out = Data()
        let size = UInt32(8 + payload.count)
        out.append(contentsOf: [
            UInt8((size >> 24) & 0xFF),
            UInt8((size >> 16) & 0xFF),
            UInt8((size >> 8) & 0xFF),
            UInt8(size & 0xFF)
        ])
        out.append(contentsOf: type.utf8.prefix(4))
        out.append(payload)
        return out
    }

    private func makeSyntheticMP4(cttsOffsets: [Int32]?) -> Data {
        // hdlr FullBox: version/flags(4) + pre_defined(4) + handler("vide") + reserved(12)
        var hdlrPayload = Data(repeating: 0, count: 8)
        hdlrPayload.append(contentsOf: "vide".utf8)
        hdlrPayload.append(Data(repeating: 0, count: 12))
        let hdlr = makeBox("hdlr", payload: hdlrPayload)

        var stblPayload = makeBox("stts", payload: Data(repeating: 0, count: 8))
        if let offsets = cttsOffsets {
            // ctts FullBox: version/flags(4) + entry_count(4) + entries(count u32, offset s32)
            var cttsPayload = Data(repeating: 0, count: 4)
            let cnt = UInt32(offsets.count)
            cttsPayload.append(contentsOf: [UInt8((cnt >> 24) & 0xFF), UInt8((cnt >> 16) & 0xFF), UInt8((cnt >> 8) & 0xFF), UInt8(cnt & 0xFF)])
            for off in offsets {
                // sample_count = 1
                cttsPayload.append(contentsOf: [0, 0, 0, 1])
                let u = UInt32(bitPattern: off)
                cttsPayload.append(contentsOf: [UInt8((u >> 24) & 0xFF), UInt8((u >> 16) & 0xFF), UInt8((u >> 8) & 0xFF), UInt8(u & 0xFF)])
            }
            stblPayload.append(makeBox("ctts", payload: cttsPayload))
        }

        let stbl = makeBox("stbl", payload: stblPayload)
        let minf = makeBox("minf", payload: stbl)
        let mdia = makeBox("mdia", payload: hdlr + minf)
        let trak = makeBox("trak", payload: mdia)
        let moov = makeBox("moov", payload: trak)
        let ftyp = makeBox("ftyp", payload: Data("isom\0\0\0\0".utf8))
        let mdat = makeBox("mdat", payload: Data(repeating: 0xAA, count: 32))
        return ftyp + moov + mdat
    }

    func testDetectsMissingCTTS() {
        let data = makeSyntheticMP4(cttsOffsets: nil)
        XCTAssertEqual(MP4TimelineInspector.inspect(reader: DataByteReader(data)), .missingCTTS)
    }

    func testDetectsAllZeroCTTS() {
        let data = makeSyntheticMP4(cttsOffsets: [0, 0, 0, 0])
        XCTAssertEqual(MP4TimelineInspector.inspect(reader: DataByteReader(data)), .allZeroCTTS)
    }

    func testDetectsHealthyNonZeroCTTS() {
        let data = makeSyntheticMP4(cttsOffsets: [0, 1001, 2002, 0])
        XCTAssertEqual(MP4TimelineInspector.inspect(reader: DataByteReader(data)), .healthy)
    }

    func testSkipsAlreadyRepairedFixSuffixAndMKV() {
        XCTAssertTrue(MP4TimelineInspector.isCandidateExtension("movie.mp4"))
        XCTAssertTrue(MP4TimelineInspector.isCandidateExtension("clip.MOV"))
        XCTAssertFalse(MP4TimelineInspector.isCandidateExtension("movie-fix.mp4"))
        XCTAssertFalse(MP4TimelineInspector.isCandidateExtension("movie.mkv"))
    }
}
