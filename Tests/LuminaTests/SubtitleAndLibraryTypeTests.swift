import XCTest
@testable import Lumina

private final class SubtitleTestReader: RandomAccessByteReader {
    let data: Data
    let mockAllocatedSize: Int64?
    let mockLogicalSize: Int64?
    var totalSize: Int64 { mockLogicalSize ?? Int64(data.count) }
    var allocatedSize: Int64? { mockAllocatedSize }
    init(_ data: Data, logicalSize: Int64? = nil, allocatedSize: Int64? = nil) {
        self.data = data
        self.mockLogicalSize = logicalSize
        self.mockAllocatedSize = allocatedSize
    }
    func read(at offset: Int64, count: Int) -> Data? {
        guard offset >= 0, offset < Int64(data.count) else { return nil }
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

    func testFolderListingUsesFirstFileThumbnailAsFolderCover() {
        let srcId = UUID()
        func makeItem(_ relPath: String, thumb: String?) -> MediaItem {
            MediaItem(
                id: UUID(), sourceId: srcId, relativePath: relPath,
                fileName: (relPath as NSString).lastPathComponent,
                fileSize: 100, modifiedAt: Date(), title: (relPath as NSString).lastPathComponent,
                secondaryTitle: nil, year: nil, mediaKind: .movie,
                seriesName: nil, seriesKey: nil, seasonNumber: nil, episodeNumber: nil,
                qualityTags: [], duration: 60, width: 1920, height: 1080,
                videoCodec: "H.264", audioCodec: "AAC", frameRate: 24, hdrType: nil,
                thumbnailPath: thumb, probeStatus: .done, playbackPosition: 0,
                isWatched: false, lastPlayedAt: nil, addedAt: Date()
            )
        }

        let items = [
            makeItem("root_clip.mp4", thumb: "/tmp/root.jpg"),
            makeItem("2025旅行/01_东京.mp4", thumb: "/tmp/tokyo_first.jpg"),
            makeItem("2025旅行/02_大阪.mp4", thumb: "/tmp/osaka_second.jpg"),
            makeItem("2025旅行/美食/拉面.mp4", thumb: "/tmp/ramen.jpg")
        ]

        let rootListing = MediaFolderListing.build(items: items, currentPath: "")
        XCTAssertEqual(rootListing.files.count, 1)
        XCTAssertEqual(rootListing.folders.count, 1)
        XCTAssertEqual(rootListing.folders[0].name, "2025旅行")
        XCTAssertEqual(rootListing.folders[0].itemCount, 3)
        XCTAssertEqual(rootListing.folders[0].subfolderCount, 1)
        XCTAssertEqual(rootListing.folders[0].coverThumbnailPath, "/tmp/tokyo_first.jpg")

        let nestedListing = MediaFolderListing.build(items: items, currentPath: "2025旅行")
        XCTAssertEqual(nestedListing.files.count, 2)
        XCTAssertEqual(nestedListing.folders.count, 1)
        XCTAssertEqual(nestedListing.folders[0].name, "美食")
        XCTAssertEqual(nestedListing.folders[0].coverThumbnailPath, "/tmp/ramen.jpg")
        XCTAssertNotNil(nestedListing.folders[0].singleItem, "Single-file folder with no subfolders should expose singleItem for direct play")
        XCTAssertEqual(nestedListing.folders[0].singleItem?.fileName, "拉面.mp4")

        // Folder directly containing a downloading file shows `下载中`,
        // while ancestor folders do NOT bubble up the downloading badge!
        var dlItem = makeItem("incomplete/正在下/movie.mkv", thumb: nil)
        dlItem.probeStatus = .downloading
        let topListing = MediaFolderListing.build(items: [dlItem], currentPath: "")
        XCTAssertEqual(topListing.folders.count, 1)
        XCTAssertEqual(topListing.folders[0].name, "incomplete")
        XCTAssertEqual(topListing.folders[0].downloadingCount, 0, "Ancestor folders must NOT bubble up downloading status")
        XCTAssertFalse(topListing.folders[0].isAllDownloading)

        let parentListing = MediaFolderListing.build(items: [dlItem], currentPath: "incomplete")
        XCTAssertEqual(parentListing.folders.count, 1)
        XCTAssertEqual(parentListing.folders[0].name, "正在下")
        XCTAssertTrue(parentListing.folders[0].isAllDownloading)
        XCTAssertEqual(parentListing.folders[0].downloadingCount, 1)
    }

    func testDownloadCompletenessDetectorCompanionAndZeroHoleSampling() {
        // 1. Companion BT/download control files
        let dirFiles: Set<String> = [
            "movies/demo.mkv",
            "movies/demo.mkv.aria2",
            "movies/qb_video.mp4",
            "movies/qb_video.mp4.!qb",
            "movies/finished.mkv"
        ]
        XCTAssertTrue(DownloadCompletenessDetector.hasDownloadingCompanion(relativePath: "Movies/Demo.mkv", allLowercasePaths: dirFiles))
        XCTAssertTrue(DownloadCompletenessDetector.hasDownloadingCompanion(relativePath: "Movies/qb_video.mp4", allLowercasePaths: dirFiles))
        XCTAssertFalse(DownloadCompletenessDetector.hasDownloadingCompanion(relativePath: "Movies/finished.mkv", allLowercasePaths: dirFiles))

        // 2. Valid MKV with EBML header and non-zero payload -> NOT incomplete
        var validMKV = Data(repeating: 0x5A, count: 400_000)
        validMKV[0] = 0x1A; validMKV[1] = 0x45; validMKV[2] = 0xDF; validMKV[3] = 0xA3
        XCTAssertFalse(DownloadCompletenessDetector.isIncompleteVideo(reader: SubtitleTestReader(validMKV), fileName: "good.mkv"))

        // 3. Preallocated BT MKV with 4 KB all-zero hole at 50% -> incomplete!
        var holeMKV = validMKV
        let mid = holeMKV.count / 2
        holeMKV.replaceSubrange(mid..<(mid + 4096), with: Data(repeating: 0x00, count: 4096))
        XCTAssertTrue(DownloadCompletenessDetector.isIncompleteVideo(reader: SubtitleTestReader(holeMKV), fileName: "bt_hole.mkv"))

        // 4. MKV missing EBML header -> incomplete!
        let badHeadMKV = Data(repeating: 0x5A, count: 400_000)
        XCTAssertTrue(DownloadCompletenessDetector.isIncompleteVideo(reader: SubtitleTestReader(badHeadMKV), fileName: "bad_head.mkv"))

        // 5. Valid MP4 with ftyp atom -> NOT incomplete
        var validMP4 = Data(repeating: 0x3C, count: 400_000)
        validMP4.replaceSubrange(4..<8, with: Data("ftyp".utf8))
        XCTAssertFalse(DownloadCompletenessDetector.isIncompleteVideo(reader: SubtitleTestReader(validMP4), fileName: "good.mp4"))

        // 6. qBittorrent .!qB temp extension detection, stripping & .unwanted directory exclusion
        XCTAssertTrue(DownloadCompletenessDetector.hasTempDownloadExtension("Movie.2025.2160p.mkv.!qB"))
        XCTAssertEqual(
            DownloadCompletenessDetector.stripTempDownloadExtension(from: "Downloads/Movie.2025.2160p.mkv.!qB"),
            "Downloads/Movie.2025.2160p.mkv"
        )
        XCTAssertTrue(DownloadCompletenessDetector.isIgnoredDirectory(".unwanted"))
        XCTAssertTrue(DownloadCompletenessDetector.isIgnoredPath("Show.S01/.unwanted/Show.S01E03.mkv"))
        XCTAssertFalse(DownloadCompletenessDetector.isIgnoredPath("Show.S01/Show.S01E01.mkv"))

        // 7. 0-byte freshly allocated qBittorrent file -> incomplete!
        XCTAssertTrue(DownloadCompletenessDetector.isIncompleteVideo(reader: SubtitleTestReader(Data()), fileName: "empty.mkv"))

        // 8. 85%-downloaded MKV with first/last pieces present but a zero hole near 62% -> caught by 17-point sampling!
        var almostDoneMKV = Data(repeating: 0x5A, count: 1_000_000)
        almostDoneMKV[0] = 0x1A; almostDoneMKV[1] = 0x45; almostDoneMKV[2] = 0xDF; almostDoneMKV[3] = 0xA3
        let holeStart = 600_000
        almostDoneMKV.replaceSubrange(holeStart..<(holeStart + 80_000), with: Data(repeating: 0x00, count: 80_000))
        XCTAssertTrue(DownloadCompletenessDetector.isIncompleteVideo(reader: SubtitleTestReader(almostDoneMKV), fileName: "almost_done.mkv"))

        // 9. Sparse file allocation check (Finder: logical 2.87 GB vs on-disk 989.9 MB) -> caught immediately!
        XCTAssertTrue(DownloadCompletenessDetector.isSparseIncomplete(logicalSize: 2_873_096_091, allocatedSize: 989_900_000))
        XCTAssertFalse(DownloadCompletenessDetector.isSparseIncomplete(logicalSize: 2_873_096_091, allocatedSize: 2_873_098_240))
        XCTAssertFalse(DownloadCompletenessDetector.isSparseIncomplete(logicalSize: 2_873_096_091, allocatedSize: 2_850_000_000))
        let sparseReader = SubtitleTestReader(validMP4, logicalSize: 2_873_096_091, allocatedSize: 989_900_000)
        XCTAssertTrue(DownloadCompletenessDetector.isIncompleteVideo(reader: sparseReader, fileName: "sparse.mp4"))

        // 10. qBittorrent `incomplete/` staging directory detection
        XCTAssertTrue(DownloadCompletenessDetector.isInIncompleteDirectory("downloads/incomplete/Demo/movie.mp4"))
        XCTAssertTrue(DownloadCompletenessDetector.isInIncompleteDirectory("incomplete/movie.mkv"))
        XCTAssertFalse(DownloadCompletenessDetector.isInIncompleteDirectory("downloads/Movies/movie.mp4"))
    }
}
