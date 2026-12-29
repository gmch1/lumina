import XCTest
@testable import Lumina

final class NetworkProtocolTests: XCTestCase {

    // MARK: - Universal Remote URL Parser

    func testRemoteURLParserAllSchemes() {
        let smb = RemoteURLParser.parse("smb://alice@192.168.1.100/download/Movies")
        XCTAssertEqual(smb?.kind, .smb)
        XCTAssertEqual(smb?.host, "192.168.1.100")
        XCTAssertEqual(smb?.port, 445)
        XCTAssertEqual(smb?.shareOrExport, "download")
        XCTAssertEqual(smb?.subpath, "Movies")
        XCTAssertEqual(smb?.username, "alice")

        let dav = RemoteURLParser.parse("https://192.168.1.100:5006/download")
        XCTAssertEqual(dav?.kind, .webdav)
        XCTAssertEqual(dav?.host, "192.168.1.100")
        XCTAssertEqual(dav?.port, 5006)
        XCTAssertEqual(dav?.subpath, "download")
        XCTAssertEqual(dav?.useTLS, true)

        let davHttp = RemoteURLParser.parse("http://192.168.1.100:5005")
        XCTAssertEqual(davHttp?.kind, .webdav)
        XCTAssertEqual(davHttp?.port, 5005)
        XCTAssertEqual(davHttp?.useTLS, false)
        XCTAssertEqual(davHttp?.subpath, "")

        let ftps = RemoteURLParser.parse("ftps://192.168.1.100:21/download")
        XCTAssertEqual(ftps?.kind, .ftps)
        XCTAssertEqual(ftps?.port, 21)
        XCTAssertEqual(ftps?.subpath, "download")
        XCTAssertEqual(ftps?.useTLS, true)

        let ftp = RemoteURLParser.parse("ftp://192.168.1.100:21/download")
        XCTAssertEqual(ftp?.kind, .ftp)
        XCTAssertEqual(ftp?.port, 21)
        XCTAssertEqual(ftp?.subpath, "download")
        XCTAssertEqual(ftp?.useTLS, false)

        let nfs = RemoteURLParser.parse("nfs://192.168.1.100/fs/1000/nfs")
        XCTAssertEqual(nfs?.kind, .nfs)
        XCTAssertEqual(nfs?.host, "192.168.1.100")
        XCTAssertEqual(nfs?.port, 2049)
        XCTAssertEqual(nfs?.shareOrExport, "/fs/1000/nfs")
        XCTAssertEqual(nfs?.subpath, "")
    }

    // MARK: - WebDAV PROPFIND XML Parser

    func testWebDAVPropfindXMLParsing() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/download/</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype><D:collection xmlns:D="DAV:"/></D:resourcetype>
                <D:displayname>download</D:displayname>
                <D:getlastmodified>Tue, 24 Nov 2026 14:42:12 GMT</D:getlastmodified>
              </D:prop>
            </D:propstat>
          </D:response>
          <D:response>
            <D:href>/download/%E6%88%8F%E5%8F%B0.2025.mkv</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype/>
                <D:getcontentlength>4294967296</D:getcontentlength>
                <D:getlastmodified>Fri, 14 Aug 2026 17:12:55 GMT</D:getlastmodified>
              </D:prop>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """
        let parsed = try WebDAVPropfindParser.parse(Data(xml.utf8))
        XCTAssertEqual(parsed.count, 2)
        XCTAssertTrue(parsed[0].isDirectory)
        XCTAssertEqual(parsed[0].href, "/download/")
        XCTAssertFalse(parsed[1].isDirectory)
        XCTAssertEqual(parsed[1].size, 4_294_967_296)
        XCTAssertEqual(parsed[1].href.removingPercentEncoding, "/download/戏台.2025.mkv")
    }

    // MARK: - FTP UNIX & DOS Listing Parser (Spaces + Chinese Names)

    func testFTPListingParserPreservesSpacesAndChinese() throws {
        let listing = """
        -rwx------   1 994      1004       2431169756 Sep 12 15:29 lanterns.2026.s01e01.1080p.web.h264-cakes[EZTVx.to].mkv
        drwx------   1 994      1004              816 Aug 14 17:12 【高清影视之家发布 www.HDBTHD.com】戏台[高码版].The.Stage.2025
        -rwx------   1 994      1004             4096 Aug 14 17:12 .DS_Store
        """
        let entries = try FTPListingParser.parse(listing, relativeDir: "")
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].name, "lanterns.2026.s01e01.1080p.web.h264-cakes[EZTVx.to].mkv")
        XCTAssertFalse(entries[0].isDirectory)
        XCTAssertEqual(entries[0].size, 2_431_169_756)

        XCTAssertEqual(entries[1].name, "【高清影视之家发布 www.HDBTHD.com】戏台[高码版].The.Stage.2025")
        XCTAssertTrue(entries[1].isDirectory)
    }

    func testFTPRejectsPartialListingAndKeepsStableDOSDate() throws {
        let row = "08-14-26  05:12PM       123456          Film One.mp4"
        let entries = try FTPListingParser.parse(row, relativeDir: "Folder")
        XCTAssertEqual(entries.first?.relativePath, "Folder/Film One.mp4")
        XCTAssertEqual(entries.first?.modifiedAt, try FTPListingParser.parse(row, relativeDir: "").first?.modifiedAt)
        XCTAssertThrowsError(try FTPListingParser.parse(row + "\r\nunknown entry", relativeDir: ""))
        XCTAssertThrowsError(try FTPListingParser.parse("-rw-r--r-- 1 user group ? Aug 12 12:30 Film.mp4", relativeDir: ""))
        XCTAssertTrue(try FTPListingParser.parse("total 0\r\n", relativeDir: "").isEmpty)
    }

    func testWebDAVPartialResponsesAndUnknownSize() throws {
        let root = "<response><href>/</href><propstat><prop><resourcetype><collection/></resourcetype></prop></propstat></response>"
        let file = "<propstat><prop><resourcetype/></prop><status>HTTP/1.1 200 OK</status></propstat>"
        func parse(_ body: String) throws -> [WebDAVParsedItem] {
            let xml = "<multistatus xmlns='DAV:'>" + root + "<response><href>/a.mp4</href>" + body + "</response></multistatus>"
            return try WebDAVPropfindParser.parse(Data(xml.utf8))
        }
        XCTAssertThrowsError(try parse("<status>HTTP/1.1 403 Forbidden</status>"))
        XCTAssertThrowsError(try parse(file.replacingOccurrences(of: "200 OK", with: "403 Forbidden")))
        XCTAssertThrowsError(try WebDAVPropfindParser.parse(Data("<html/>".utf8)))
        let partial = try parse(file + "<propstat><prop><getcontentlength>0</getcontentlength></prop><status>HTTP/1.1 404 Not Found</status></propstat>")
        XCTAssertEqual(partial.count, 2)
        XCTAssertNil(partial.last?.size)
        XCTAssertNil(partial.last?.modifiedAt)
        let empty = try parse(file + "<propstat><prop><getcontentlength>0</getcontentlength></prop></propstat>")
        XCTAssertEqual(empty.last?.size, 0)
    }

    func testNewTLSConnectionsVerifyCertificatesByDefault() {
        for kind in [SourceKind.webdav, .ftps] {
            XCTAssertFalse(MediaSource(name: "Test", kind: kind).allowInsecureTLS)
        }
    }

    func testWebDAVRedirectOriginAndSizeScope() throws {
        let base = try XCTUnwrap(URL(string: "https://NAS.local/share"))
        XCTAssertTrue(WebDAVClient.sameOrigin(base, try XCTUnwrap(URL(string: "https://nas.local:443/share/"))))
        for other in ["http://nas.local/share", "https://other.local/share", "https://nas.local:444/share"] {
            XCTAssertFalse(WebDAVClient.sameOrigin(base, try XCTUnwrap(URL(string: other))))
        }
        let photo = "poster.jpg"
        let movie = "film.mp4"
        XCTAssertFalse(WebDAVClient.SizeLookup.none.needsSize(path: movie, name: movie))
        XCTAssertFalse(WebDAVClient.SizeLookup.scan(includePhotos: false).needsSize(path: photo, name: photo))
        XCTAssertTrue(WebDAVClient.SizeLookup.scan(includePhotos: true).needsSize(path: photo, name: photo))
        let deletion = WebDAVClient.SizeLookup.deletion("A/film.mp4")
        XCTAssertTrue(deletion.needsSize(path: "A/film.mp4", name: movie))
        XCTAssertFalse(deletion.needsSize(path: "B/film.mp4", name: movie))
    }

    func testFTPKindDeterminesEncryption() throws {
        for kind in [SourceKind.ftp, .ftps] {
            let src = MediaSource(name: "Test", kind: kind, smbHost: "test", smbPort: 21)
            guard case .ftp(let config) = try XCTUnwrap(RemoteSourceAccess.make(for: src, passwordOverride: nil))
            else { return XCTFail("Expected FTP transport") }
            XCTAssertEqual(config.useTLS, kind == .ftps)
        }
    }

    func testWebDAVRangeMustMatchRequestedBytes() {
        XCTAssertTrue(WebDAVClient.validRange("bytes 42-51/100", offset: 42, length: 10))
        XCTAssertFalse(WebDAVClient.validRange("bytes 0-9/100", offset: 42, length: 10))
        XCTAssertFalse(WebDAVClient.validRange("bytes 42-51/50", offset: 42, length: 10))
        XCTAssertFalse(WebDAVClient.validRange(nil, offset: 42, length: 10))
    }

    // MARK: - MediaSource Display Subtitles & Schema v5

    func testMediaSourceDisplaySubtitlesAndSchemaV5() {
        let dav = MediaSource(name: "DAV", kind: .webdav, smbHost: "192.168.1.100", smbPort: 5006, smbSubpath: "download", useTLS: true)
        XCTAssertEqual(dav.displaySubtitle, "https://192.168.1.100:5006/download")

        let ftps = MediaSource(name: "FTPS", kind: .ftps, smbHost: "192.168.1.100", smbPort: 21, smbSubpath: "download", useTLS: true)
        XCTAssertEqual(ftps.displaySubtitle, "ftps://192.168.1.100/download")

        let ftp = MediaSource(name: "FTP", kind: .ftp, smbHost: "192.168.1.100", smbPort: 21, smbSubpath: "download", useTLS: false)
        XCTAssertEqual(ftp.displaySubtitle, "ftp://192.168.1.100/download")

        let nfs = MediaSource(name: "NFS", kind: .nfs, smbHost: "192.168.1.100", smbPort: 2049, smbShare: "/fs/1000/nfs", smbSubpath: "download")
        XCTAssertEqual(nfs.displaySubtitle, "nfs://192.168.1.100/fs/1000/nfs/download")

        XCTAssertEqual(DatabaseManager.shared.currentSchemaVersion, AppVersions.databaseSchemaVersion)
        XCTAssertGreaterThanOrEqual(AppVersions.databaseSchemaVersion, 6)
    }

    func testProtocolErrorTranslatorHumanReadableMessages() {
        let logon = ProtocolErrorTranslator.translateSMB("Session setup failed with (0xc000006d) STATUS_LOGON_FAILURE")
        XCTAssertTrue(logon.contains("用户名或密码不正确"))

        let badShare = ProtocolErrorTranslator.translateSMB("Tree connect failed (0xc00000cc) STATUS_BAD_NETWORK_NAME")
        XCTAssertTrue(badShare.contains("共享名"))

        let missingSub = ProtocolErrorTranslator.translateSMB("Open dir failed (0xc0000034) STATUS_OBJECT_NAME_NOT_FOUND")
        XCTAssertTrue(missingSub.contains("子目录"))

        let dav405 = ProtocolErrorTranslator.translateWebDAV(httpCode: 405, raw: "Method Not Allowed")
        XCTAssertTrue(dav405.contains("不支持 WebDAV"))

        let ftpAuth = ProtocolErrorTranslator.translateFTP(curlCode: 67, raw: "Login denied")
        XCTAssertTrue(ftpAuth.contains("用户名或密码"))

        let nfsAcc = ProtocolErrorTranslator.translateNFS("MNT3ERR_ACCES Permission denied")
        XCTAssertTrue(nfsAcc.contains("insecure"))
    }

    // MARK: - Live LAN NAS Integration Verification (Env-Gated; No Hardcoded Credentials)

    func testLiveNetworkProtocolsIfConfigured() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["LUMINA_LIVE_HOST"], !host.isEmpty else {
            throw XCTSkip("Set LUMINA_LIVE_HOST / LUMINA_LIVE_USER / LUMINA_LIVE_PASS to run live NAS protocol tests")
        }
        let user = env["LUMINA_LIVE_USER"] ?? ""
        let pass = env["LUMINA_LIVE_PASS"] ?? ""
        let subpath = env["LUMINA_LIVE_SUBPATH"] ?? "download"

        // 1. WebDAV HTTPS (self-signed cert)
        let davPort = Int(env["LUMINA_LIVE_WEBDAV_PORT"] ?? "5006") ?? 5006
        let davCfg = WebDAVConfig(
            host: host,
            port: davPort,
            subpath: subpath,
            username: user,
            password: pass,
            useTLS: true,
            allowInsecureTLS: true
        )
        let davFiles = try WebDAVClient.listFilesRecursive(davCfg)
        let davVideos = davFiles.filter { !$0.isDirectory && FilenameParser.isVideoFile($0.name) }
        print("[LiveTest] WebDAV videos found: \(davVideos.count)")
        XCTAssertGreaterThan(davVideos.count, 0, "WebDAV should discover video files")

        if let firstVideo = davVideos.first {
            let itemId = UUID()
            let target = SMBStreamingServer.StreamTarget(
                webdavConfig: davCfg,
                relativePath: firstVideo.relativePath,
                fileName: firstVideo.name,
                fileSize: firstVideo.size
            )
            let streamURL = try XCTUnwrap(SMBStreamingServer.shared.register(itemId: itemId, target: target))
            let probe = MediaProbeService.probeAndThumbnail(
                input: streamURL.absoluteString,
                itemId: itemId,
                fileName: firstVideo.name,
                remoteAccess: (.webdav(davCfg), firstVideo.relativePath, firstVideo.size)
            )
            XCTAssertNotNil(probe, "WebDAV HTTP Range stream should probe cleanly via ffprobe")
            XCTAssertGreaterThan(probe?.duration ?? 0, 10)
            XCTAssertNotNil(probe?.thumbnailPath)
            if let tp = probe?.thumbnailPath {
                try? FileManager.default.removeItem(atPath: tp)
            }
            print("[LiveTest] WebDAV probed \(firstVideo.name): \(probe?.width ?? 0)x\(probe?.height ?? 0) \(probe?.videoCodec ?? "") duration=\(Int(probe?.duration ?? 0))s")
        }

        // 2. FTPS (Explicit TLS on port 21)
        let ftpPort = Int(env["LUMINA_LIVE_FTP_PORT"] ?? "21") ?? 21
        let ftpsCfg = FTPConfig(
            host: host,
            port: ftpPort,
            subpath: subpath,
            username: user,
            password: pass,
            useTLS: true,
            allowInsecureTLS: true
        )
        let ftpsFiles = try FTPClient.listFilesRecursive(ftpsCfg)
        let ftpsVideos = ftpsFiles.filter { !$0.isDirectory && FilenameParser.isVideoFile($0.name) }
        print("[LiveTest] FTPS videos found: \(ftpsVideos.count)")
        XCTAssertEqual(ftpsVideos.count, davVideos.count, "FTPS should match WebDAV video count")

        if let firstVideo = ftpsVideos.first {
            let itemId = UUID()
            let target = SMBStreamingServer.StreamTarget(
                ftpConfig: ftpsCfg,
                relativePath: firstVideo.relativePath,
                fileName: firstVideo.name,
                fileSize: firstVideo.size
            )
            let streamURL = try XCTUnwrap(SMBStreamingServer.shared.register(itemId: itemId, target: target))
            let probe = MediaProbeService.probeAndThumbnail(
                input: streamURL.absoluteString,
                itemId: itemId,
                fileName: firstVideo.name,
                remoteAccess: (.ftp(ftpsCfg), firstVideo.relativePath, firstVideo.size)
            )
            XCTAssertNotNil(probe, "FTPS HTTP Range stream should probe cleanly via ffprobe")
            XCTAssertGreaterThan(probe?.duration ?? 0, 10)
            if let tp = probe?.thumbnailPath {
                try? FileManager.default.removeItem(atPath: tp)
            }
            print("[LiveTest] FTPS probed \(firstVideo.name): \(probe?.width ?? 0)x\(probe?.height ?? 0) \(probe?.videoCodec ?? "")")
        }

        // 3. Plain FTP
        let ftpCfg = FTPConfig(
            host: host,
            port: ftpPort,
            subpath: subpath,
            username: user,
            password: pass,
            useTLS: false,
            allowInsecureTLS: true
        )
        let ftpFiles = try FTPClient.listFilesRecursive(ftpCfg)
        let ftpVideos = ftpFiles.filter { !$0.isDirectory && FilenameParser.isVideoFile($0.name) }
        print("[LiveTest] FTP videos found: \(ftpVideos.count)")
        XCTAssertEqual(ftpVideos.count, davVideos.count, "FTP should match WebDAV video count")

        if let firstVideo = ftpVideos.first {
            let reader = try XCTUnwrap(FTPFileByteReader(config: ftpCfg, relativePath: firstVideo.relativePath, knownFileSize: firstVideo.size))
            let header = try XCTUnwrap(reader.read(at: 0, count: 64))
            XCTAssertEqual(header.count, 64)
            print("[LiveTest] FTP random-access byte read OK (64B)")
        }

        // 4. NFS (if export is permitted for non-privileged client port; otherwise verify clear error message)
        if let nfsExport = env["LUMINA_LIVE_NFS_EXPORT"], !nfsExport.isEmpty {
            let nfsCfg = NFSConfig(host: host, port: 2049, exportPath: nfsExport, subpath: "")
            do {
                let nfsFiles = try NFSClient.listFilesRecursive(nfsCfg)
                let nfsVideos = nfsFiles.filter { !$0.isDirectory && FilenameParser.isVideoFile($0.name) }
                print("[LiveTest] NFS connected! total=\(nfsFiles.count) videos=\(nfsVideos.count)")
                if let firstVideo = nfsVideos.first {
                    let itemId = UUID()
                    let target = SMBStreamingServer.StreamTarget(
                        nfsConfig: nfsCfg,
                        relativePath: firstVideo.relativePath,
                        fileName: firstVideo.name,
                        fileSize: firstVideo.size
                    )
                    let streamURL = try XCTUnwrap(SMBStreamingServer.shared.register(itemId: itemId, target: target))
                    let probe = MediaProbeService.probeAndThumbnail(
                        input: streamURL.absoluteString,
                        itemId: itemId,
                        fileName: firstVideo.name,
                        remoteAccess: (.nfs(nfsCfg), firstVideo.relativePath, firstVideo.size)
                    )
                    XCTAssertNotNil(probe)
                    if let tp = probe?.thumbnailPath { try? FileManager.default.removeItem(atPath: tp) }
                }
            } catch {
                print("[LiveTest] NFS diagnostic: \(error.localizedDescription)")
                XCTAssertTrue(error.localizedDescription.contains("insecure") || error.localizedDescription.contains("NFS"))
            }
        }
    }
}
