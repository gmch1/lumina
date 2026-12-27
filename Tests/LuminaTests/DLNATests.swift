import XCTest
@testable import Lumina

final class DLNATests: XCTestCase {
    private let base = "http://192.168.1.10:8200"
    private func item(_ source: MediaSource, path: String, kind: MediaKind = .movie) -> MediaItem {
        MediaItem(id: UUID(), sourceId: source.id, relativePath: path,
            fileName: (path as NSString).lastPathComponent, fileSize: 123456, modifiedAt: Date(),
            title: "旅行 & <夏日>", secondaryTitle: nil, year: nil, mediaKind: kind,
            seriesName: nil, seriesKey: nil, seasonNumber: nil, episodeNumber: nil,
            qualityTags: [], duration: 3661, width: 1920, height: 1080, videoCodec: nil, audioCodec: nil,
            frameRate: nil, hdrType: nil, thumbnailPath: "/sensitive/album.jpg", probeStatus: .done,
            playbackPosition: 0, isWatched: false, lastPlayedAt: nil, addedAt: Date())
    }

    func testDirectoryFiltersAndPaginates() throws {
        let shared = MediaSource(name: "家庭 & 视频", kind: .smb, smbHost: "secret-nas", smbShare: "Films")
        let other = MediaSource(name: "未共享", kind: .local)
        let a = item(shared, path: "2026/Episode 10.mkv")
        let b = item(shared, path: "2026/Episode 2.mkv")
        let hidden = item(other, path: "secret.mp4")
        var downloading = item(shared, path: "unready.mp4")
        downloading.probeStatus = .downloading
        let cat = DLNACatalog(sources: [shared, other], items: [a,b,hidden,downloading], selected: [shared.id], version: 123)
        XCTAssertEqual(cat.items.count, 2)
        XCTAssertNil(cat.items[hidden.id])
        XCTAssertEqual(cat.folders["0"]?.children, [shared.id.uuidString])
        let folder = try XCTUnwrap(cat.folders[shared.id.uuidString]?.children.first)
        XCTAssertEqual(cat.folders[folder]?.children, [b.id.uuidString, a.id.uuidString])
        func browse(_ id: String, _ flag: String, _ start: Int, _ count: Int) throws -> UPnPXML {
            let request = UPnP.action("Browse", service: UPnP.directory, fields: [
                ("ObjectID", id), ("BrowseFlag", flag), ("StartingIndex", String(start)), ("RequestedCount", String(count))
            ])
            let reply = cat.respond(content: true, body: Data(request.utf8), base: base)
            XCTAssertFalse(reply.xml.contains("secret-nas"))
            XCTAssertFalse(reply.xml.contains("sensitive"))
            let xml = try UPnPXML.parse(Data(reply.xml.utf8))
            return try XCTUnwrap(xml["Body"]?.children.first)
        }
        let root = try browse("0", "BrowseDirectChildren", 0, 0)
        let directories = try UPnPXML.parse(Data(try XCTUnwrap(root["Result"]?.value).utf8))
        XCTAssertEqual(directories["container"]?["title"]?.value, shared.name)
        let page = try browse(folder, "BrowseDirectChildren", 1, 1)
        XCTAssertEqual(page["TotalMatches"]?.value, "2")
        XCTAssertEqual(page["NumberReturned"]?.value, "1")
        let didl = try UPnPXML.parse(Data(try XCTUnwrap(page["Result"]?.value).utf8))
        XCTAssertEqual(didl["item"]?["res"]?.value, base + "/dlna/media/\(a.id.uuidString).mkv")
        XCTAssertEqual(didl["item"]?["title"]?.value, a.title)
        XCTAssertEqual(try browse(folder, "BrowseDirectChildren", 999, 0)["NumberReturned"]?.value, "0")
        XCTAssertEqual(try browse(hidden.id.uuidString, "BrowseMetadata", 0, 0)["detail"]?["UPnPError"]?["errorCode"]?.value, "701")
        XCTAssertEqual(try browse(b.id.uuidString, "BrowseMetadata", 0, 0)["NumberReturned"]?.value, "1")
        XCTAssertTrue(DLNACatalog(sources: [shared], items: [a], selected: [], version: 1).items.isEmpty)
    }

    func testDescriptionDiscoveryAndAddressRules() throws {
        let id = "uuid:" + UUID().uuidString
        let packet = SSDP.packet(id: id, target: UPnP.mediaServer, location: base + "/dlna/device.xml")
        XCTAssertEqual(SSDP.headers(packet)["usn"], id + "::" + UPnP.mediaServer)
        XCTAssertEqual(SSDP.headers(SSDP.search(UPnP.renderer))["st"], UPnP.renderer)
        let device = try UPnPXML.parse(Data(UPnP.device(id: id, name: "家庭 & Lumina", base: base).utf8))
        XCTAssertEqual(device["device"]?["friendlyName"]?.value, "家庭 & Lumina")
        for content in [true,false] {
            let doc = try UPnPXML.parse(Data(UPnP.scpd(content: content).utf8))
            XCTAssertNotNil(doc["actionList"])
            XCTAssertNotNil(doc["serviceStateTable"])
        }
        let link = DLNALink(ip: "192.168.1.10", mask: 0xffffff00)
        XCTAssertTrue(link.includes("192.168.1.98"))
        for invalid in ["192.168.2.98", "192.168.1.255", "127.0.0.1", "8.8.8.8", "::1"] {
            XCTAssertFalse(link.includes(invalid))
        }
    }

    func testRendererDescriptionAndEndpointPinning() throws {
        let peer = "192.168.1.34"
        let url = try XCTUnwrap(URL(string: "http://\(peer):8200/a/device.xml"))
        let xml = """
        <root xmlns="urn:schemas-upnp-org:device-1-0"><device><deviceType>\(UPnP.renderer)</deviceType>
        <friendlyName>投影仪 &amp; 客厅</friendlyName><UDN>uuid:1234</UDN>
        <serviceList><service><serviceType>\(UPnP.transport)</serviceType><controlURL>../play</controlURL></service></serviceList>
        </device></root>
        """
        let device = try DLNARenderer.parse(Data(xml.utf8), location: url, peer: peer, localIP: "192.168.1.10")
        XCTAssertEqual(device.name, "投影仪 & 客厅")
        XCTAssertEqual(device.transport.url.absoluteString, "http://192.168.1.34:8200/play")
        let colonControlXML = """
        <root xmlns="urn:schemas-upnp-org:device-1-0"><device><deviceType>\(UPnP.renderer)</deviceType>
        <friendlyName>客厅设备</friendlyName><UDN>uuid:5678</UDN>
        <serviceList><service><serviceType>\(UPnP.transport)</serviceType>
        <controlURL>_urn:schemas-upnp-org:service:AVTransport_control</controlURL></service></serviceList>
        </device><URLBase>http://\(peer):49152</URLBase></root>
        """
        let colonDevice = try DLNARenderer.parse(Data(colonControlXML.utf8), location: url, peer: peer, localIP: "192.168.1.10")
        XCTAssertEqual(colonDevice.transport.url.absoluteString, "http://\(peer):49152/_urn:schemas-upnp-org:service:AVTransport_control")
        for invalid in ["file:///tmp/info", "file:/tmp/info", "http://localhost/", "http://192.168.1.35/", "//127.0.0.1/",
                        "http://user@192.168.1.34/"] {
            XCTAssertNil(DLNARenderer.pinnedURL(invalid, peer: peer, relativeTo: url))
        }
        XCTAssertThrowsError(try UPnPXML.parse(Data("<!DOCTYPE root><root/>".utf8)))
        XCTAssertEqual(UPnP.time(3661), "01:01:01")
    }

    func testSOAPConnectionManagerAndPhoto() throws {
        let src = MediaSource(name: "Photos", kind: .local, contentType: .homeMedia)
        var photo = item(src, path: "p.jpg", kind: .photo)
        photo.fileSize = 1000
        let cat = DLNACatalog(sources: [src], items: [photo], selected: [src.id], version: 77)
        let request = UPnP.action("GetProtocolInfo", service: UPnP.connection, fields: [])
        let result = cat.respond(content: false, body: Data(request.utf8), base: base)
        XCTAssertTrue(result.xml.contains("http-get:*:image/jpeg:*"))
        XCTAssertTrue(cat.didl([photo.id.uuidString], base: base).contains("object.item.imageItem.photo"))
        XCTAssertTrue(cat.respond(content: true, body: Data(request.utf8), base: base).status.hasPrefix("500"))
    }

    func testCompatibleStreamAndSinkAliases() {
        let source = MediaSource(name: "Test", kind: .local)
        let video = item(source, path: "movie.mkv")
        let cat = DLNACatalog(sources: [source], items: [video], selected: [source.id], version: 1)
        let didl = cat.didl([video.id.uuidString], base: base, compatible: true)
        XCTAssertTrue(didl.contains("video/mp2t:DLNA.ORG_OP=00;DLNA.ORG_CI=1"))
        XCTAssertTrue(didl.contains(".ts</res>"))
        XCTAssertFalse(didl.contains(" size="))
        XCTAssertTrue(UPnP.transportStreamHeader.contains("Accept-Ranges: none"))
        XCTAssertTrue(UPnP.transportStreamHeader.contains("transferMode.dlna.org: Streaming"))
        XCTAssertFalse(UPnP.transportStreamHeader.contains("Content-Length"))
        XCTAssertNotEqual(UPnP.features(photo: true), UPnP.features())
        let ts = "http-get:*:video/mp2t;codecs=avc1:*"
        XCTAssertTrue(DLNARenderer.prefersCompatibility(sink: ts, mime: "video/x-matroska"))
        for type in ["video/mkv", "video/x-mkv", "video/x-matroska;codecs=hvc1", "video/*", "*"] {
            XCTAssertFalse(DLNARenderer.prefersCompatibility(sink: ts + ",http-get:*:\(type):*", mime: "video/x-matroska"))
        }
        XCTAssertFalse(DLNARenderer.prefersCompatibility(sink: "http-get:*:video/mp4:*", mime: "video/x-matroska"))
    }

    func testChunkedSOAPAndAbsoluteTargets() throws {
        let decoder = DLNAChunkedBody()
        let packet = Data("4;test=1\r\n<xml\r\n2\r\n/>\r\n0\r\n\r\n".utf8)
        for byte in packet.dropLast() { XCTAssertNil(try decoder.append(Data([byte]))) }
        XCTAssertEqual(try decoder.append(Data(packet.suffix(1))), Data("<xml/>".utf8))
        for bad in ["-1\r\n", "40001\r\n", "1\r\nabc", "0\r\n\r\nextra"] {
            XCTAssertThrowsError(try DLNAChunkedBody().append(Data(bad.utf8)))
        }
        XCTAssertEqual(UPnP.requestPath(base + "/dlna/device.xml", base: base), "/dlna/device.xml")
        XCTAssertEqual(UPnP.requestPath("/dlna/content?x=1", base: base), "/dlna/content")
        XCTAssertNil(UPnP.requestPath("/api/library", base: base))
        XCTAssertNil(UPnP.requestPath("http://192.168.1.20:8200/dlna/content", base: base))
    }

    @MainActor
    func testEndpointScopeAndRevocation() async {
        let link = DLNALink(ip: "192.168.1.10", mask: 0xffffff00)
        let endpoint = DLNAEndpoint(id: "uuid:test", name: "Lumina", port: 8200, selected: [], links: [link])
        XCTAssertEqual(endpoint.baseURL(host: "192.168.1.10:8200", peer: "192.168.1.42"), base)
        XCTAssertNil(endpoint.baseURL(host: "unrelated.example:8200", peer: "192.168.1.42"))
        XCTAssertNil(endpoint.baseURL(host: "192.168.1.10:8200", peer: "192.168.2.42"))
        let item = UUID()
        XCTAssertFalse(endpoint.permitsConversion(peer: "192.168.1.42", item: item))
        endpoint.allowConversion(("192.168.1.42", item))
        XCTAssertTrue(endpoint.permitsConversion(peer: "192.168.1.42", item: item))
        XCTAssertFalse(endpoint.permitsConversion(peer: "192.168.1.43", item: item))
        XCTAssertFalse(endpoint.permitsConversion(peer: "192.168.1.42", item: UUID()))
        let previous = endpoint.conversionPermit(peer: "192.168.1.42", item: item)
        endpoint.allowConversion(("192.168.1.42", UUID()))
        XCTAssertEqual(previous?.isSet, true)
        endpoint.setActiveSubtitle(("192.168.1.42", item, 2))
        XCTAssertEqual(endpoint.activeSubtitle(peer: "192.168.1.42", item: item), 2)
        XCTAssertNil(endpoint.activeSubtitle(peer: "192.168.1.43", item: item))
        endpoint.revoke()
        XCTAssertNil(endpoint.library())
        XCTAssertFalse(endpoint.permitsConversion(peer: "192.168.1.42", item: item))
        XCTAssertNil(endpoint.activeSubtitle(peer: "192.168.1.42", item: item))
    }

    func testDLNASubtitlesCompatSeekAndTimeParsing() {
        let source = MediaSource(name: "Test", kind: .local)
        let video = item(source, path: "movie.mkv")
        let cat = DLNACatalog(sources: [source], items: [video], selected: [source.id], version: 1)
        let subURL = "\(base)/dlna/sub/\(video.id.uuidString)/0.srt"
        let didl = cat.didl([video.id.uuidString], base: base, compatible: true, startSeconds: 125.4, subtitleURL: subURL)
        XCTAssertTrue(didl.contains("xmlns:sec=\"http://www.sec.co.kr/\""))
        XCTAssertTrue(didl.contains(".ts?ss=125</res>"))
        XCTAssertTrue(didl.contains("protocolInfo=\"http-get:*:text/srt:*\">\(subURL)</res>"))
        XCTAssertTrue(didl.contains("<sec:CaptionInfoEx sec:type=\"srt\">\(subURL)</sec:CaptionInfoEx>"))
        XCTAssertTrue(UPnP.transportStreamHeader(subtitleURL: subURL).contains("CaptionInfo.sec: \(subURL)\r\n"))

        XCTAssertEqual(DLNARenderer.parseTime("01:02:03"), 3723)
        XCTAssertEqual(DLNARenderer.parseTime("00:01:02.500") ?? -1, 62.5, accuracy: 0.001)
        XCTAssertNil(DLNARenderer.parseTime("NOT_IMPLEMENTED"))

        let ass = "Dialogue: 0,0:00:01.25,0:00:04.50,Default,,0,0,0,,{\\an8}你好\\N世界"
        let srtFromAss = SubtitleService.convertToSRT(ass, ext: "ass")
        XCTAssertTrue(srtFromAss.contains("00:00:01,250 --> 00:00:04,500"))
        XCTAssertTrue(srtFromAss.contains("你好\n世界"))
        XCTAssertFalse(srtFromAss.contains("\\an8"))

        let vtt = "WEBVTT\n\n01:02.500 --> 01:05.000 align:center\n<b>Hello</b>"
        let srtFromVtt = SubtitleService.convertToSRT(vtt, ext: "vtt")
        XCTAssertTrue(srtFromVtt.contains("00:01:02,500 --> 00:01:05,000"))
        XCTAssertTrue(srtFromVtt.contains("Hello"))
        XCTAssertFalse(srtFromVtt.contains("<b>"))
    }
}
