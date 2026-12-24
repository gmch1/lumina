import XCTest
@testable import Lumina

private final class SubtitleTestReader: RandomAccessByteReader {
    let data: Data
    var totalSize: Int64 { Int64(data.count) }
    init(_ data: Data) { self.data = data }
    func read(at offset: Int64, count: Int) -> Data? {
        guard offset >= 0, offset < totalSize else { return nil }
        let start = Int(offset)
        let end = min(data.count, start + count)
        return data.subdata(in: start..<end)
    }
}

final class SubtitleAndLibraryTypeTests: XCTestCase {
    func testHomeMediaPreservesRawFilenameAndExcludesOnlineScraping() {
        XCTAssertFalse(LibraryContentType.homeMedia.allowsOnlineMetadata)
        XCTAssertTrue(LibraryContentType.movies.allowsOnlineMetadata)
        XCTAssertTrue(LibraryContentType.shows.allowsOnlineMetadata)

        let photo = FilenameParser.parse(relativePath: "2026京都旅行/IMG_20260815_142031.HEIC", contentType: .homeMedia)
        XCTAssertEqual(photo.mediaKind, .photo)
        XCTAssertEqual(photo.title, "IMG_20260815_142031")
        XCTAssertEqual(photo.secondaryTitle, "2026京都旅行")

        let homeVideo = FilenameParser.parse(relativePath: "宝宝成长/2026_S01E01_公园.MOV", contentType: .homeMedia)
        XCTAssertEqual(homeVideo.mediaKind, .video)
        XCTAssertEqual(homeVideo.title, "2026_S01E01_公园")
        XCTAssertNil(homeVideo.episodeNumber)
    }

    func testMoviesContentTypeForcesMovieKind() {
        let parsed = FilenameParser.parse(relativePath: "Special.EP01.2025.2160p.mkv", contentType: .movies)
        XCTAssertEqual(parsed.mediaKind, .movie)
    }

    func testSubtitleGB18030AndUTF16NormalizeToUTF8() {
        let original = "1\n00:00:01,000 --> 00:00:03,000\n你好，世界！双语字幕测试\n"
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        )
        let gbkData = original.data(using: gb18030)!
        let normalizedGBK = SubtitleService.normalizeToUTF8(gbkData)
        XCTAssertEqual(String(data: normalizedGBK, encoding: .utf8), original)

        var utf16LE = Data([0xFF, 0xFE])
        utf16LE.append(original.data(using: .utf16LittleEndian)!)
        let normalizedUTF16 = SubtitleService.normalizeToUTF8(utf16LE)
        XCTAssertEqual(String(data: normalizedUTF16, encoding: .utf8), original)
    }

    func testSubtitleMatchScoringPrefersChineseBilingual() {
        let item = MediaItem(
            id: UUID(),
            sourceId: UUID(),
            relativePath: "Lanterns.S01E02.1080p.mkv",
            fileName: "Lanterns.S01E02.1080p.mkv",
            fileSize: 1000,
            modifiedAt: Date(),
            title: "Lanterns · S01E02",
            secondaryTitle: nil,
            year: 2026,
            mediaKind: .episode,
            seriesName: "Lanterns",
            seriesKey: "lanterns",
            seasonNumber: 1,
            episodeNumber: 2,
            qualityTags: [],
            duration: 3000,
            width: 1920,
            height: 1080,
            videoCodec: nil,
            audioCodec: nil,
            frameRate: nil,
            hdrType: nil,
            thumbnailPath: nil,
            probeStatus: .done,
            playbackPosition: 0,
            isWatched: false,
            lastPlayedAt: nil,
            addedAt: Date()
        )

        let bilingualScore = SubtitleService.scoreSubtitleMatch(subName: "Lanterns.S01E02.简英.ass", item: item, singleVideoInDir: false)
        let englishScore = SubtitleService.scoreSubtitleMatch(subName: "Lanterns.S01E02.eng.srt", item: item, singleVideoInDir: false)
        let wrongEpScore = SubtitleService.scoreSubtitleMatch(subName: "Lanterns.S01E05.chs.srt", item: item, singleVideoInDir: false)

        XCTAssertGreaterThan(bilingualScore, englishScore)
        XCTAssertEqual(wrongEpScore, 0)
    }

    func testOpenSubtitlesMovieHashComputation() {
        let buf = Data(repeating: 0x11, count: 140_000)
        let hash = SubtitleService.computeOpenSubtitlesHash(reader: SubtitleTestReader(buf))
        XCTAssertNotNil(hash)
        XCTAssertEqual(hash?.count, 16)
    }
}
