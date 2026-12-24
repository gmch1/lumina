import XCTest
@testable import Lumina

final class FilenameParserTests: XCTestCase {
    func testEnglishEpisodeGrouping() {
        let ep1 = FilenameParser.parse(relativePath: "lanterns.2026.s01e01.1080p.web.h264-cakes[EZTVx.to].mkv")
        let ep2 = FilenameParser.parse(relativePath: "Lanterns.S01E02.1080p.WEB-DL.DUAL.5.1/Lanterns.S01E02.1080p.WEB-DL.mkv")

        XCTAssertEqual(ep1.mediaKind, .episode)
        XCTAssertEqual(ep2.mediaKind, .episode)
        XCTAssertEqual(ep1.seasonNumber, 1)
        XCTAssertEqual(ep1.episodeNumber, 1)
        XCTAssertEqual(ep2.seasonNumber, 1)
        XCTAssertEqual(ep2.episodeNumber, 2)
        XCTAssertEqual(ep1.seriesKey, ep2.seriesKey)
        XCTAssertEqual(ep1.year, 2026)
    }

    func testChineseSitePrefixedMovieFolder() {
        let path = "【高清影视之家发布 www.HDBTHD.com】戏台[高码版][国语配音+中文字幕].The.Stage.2025.2160p.HQ.WEB-DL.H265.DTS5.1-DreamHD/The.Stage.2025.2160p.mkv"
        let parsed = FilenameParser.parse(relativePath: path)

        XCTAssertEqual(parsed.mediaKind, .movie)
        XCTAssertEqual(parsed.title, "戏台")
        XCTAssertEqual(parsed.secondaryTitle, "The Stage")
        XCTAssertEqual(parsed.year, 2025)
        XCTAssertTrue(parsed.qualityTags.contains("4K"))
        XCTAssertTrue(parsed.qualityTags.contains("HEVC"))
    }

    func testChineseHighFrameRateMovie() {
        let path = "【高清影视之家发布 www.SSDSSE.com】捕风追影[120帧率版本][国粤多音轨+简繁英字幕].2025.2160p.WEB-DL.H265.120fps.DTS5.1.2Audio-DreamHD/捕风追影.mkv"
        let parsed = FilenameParser.parse(relativePath: path)

        XCTAssertEqual(parsed.mediaKind, .movie)
        XCTAssertEqual(parsed.title, "捕风追影")
        XCTAssertEqual(parsed.year, 2025)
        XCTAssertTrue(parsed.qualityTags.contains("120fps"))
        XCTAssertTrue(parsed.qualityTags.contains("4K"))
    }

    func testChineseSeriesFolderWithBareEpisode() {
        let path = "【高清剧集网发布 www.BPHDTV.com】杀人者的购物中心2[全8集][简繁英字幕].A.Shop.for.Killers.S02.1080p.DSNP.WEB-DL.DDP.5.1.H.264-BlackTV/EP03.mkv"
        let parsed = FilenameParser.parse(relativePath: path)

        XCTAssertEqual(parsed.mediaKind, .episode)
        XCTAssertEqual(parsed.seriesName, "杀人者的购物中心2")
        XCTAssertEqual(parsed.seasonNumber, 2)
        XCTAssertEqual(parsed.episodeNumber, 3)
    }

    func testNonVideoFilesExcluded() {
        XCTAssertFalse(FilenameParser.isVideoFile("kylin-v10.qcow2"))
        XCTAssertFalse(FilenameParser.isVideoFile("Kylin-Server-V10-SP3.iso"))
        XCTAssertTrue(FilenameParser.isVideoFile("movie.mkv"))
        XCTAssertTrue(FilenameParser.isVideoFile("clip.MP4"))
    }
}
