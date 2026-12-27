import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct DLNARenderer: Identifiable, Sendable {
    struct Service: Sendable {
        let type: String
        let url: URL
    }
    let id: String
    let name: String
    let address: String
    let localIP: String
    let transport: Service
    let manager: Service?

    // SSDP is unauthenticated. Never follow an advertised address to a different
    // host, accept credentials, use a proxy, or follow redirects.
    static func pinnedURL(_ raw: String, peer: String, relativeTo base: URL? = nil) -> URL? {
        guard raw.count <= 2048, !raw.contains("\\"), DLNALink.number(peer) != nil else { return nil }
        let candidate: String
        if let base, !raw.hasPrefix("/"), !raw.hasPrefix("//"), !raw.contains("://"),
           let colon = raw.firstIndex(of: ":"),
           (raw.firstIndex(of: "/").map { colon < $0 } ?? true) {
            // Many UPnP renderers (e.g. CyberLink/Cling/Android TV/Xiaomi/Redmi) emit relative controlURLs
            // like `_urn:schemas-upnp-org:service:AVTransport_control` without a leading slash.
            // Without `./` or `/`, RFC 3986 URL(string:relativeTo:) mistakes the colon prefix for a URI scheme.
            let prefix = raw[..<colon].lowercased()
            if ["file", "http", "https", "ftp", "ftps", "data", "javascript", "ws", "wss"].contains(prefix) {
                return nil
            }
            candidate = base.path.isEmpty ? "/" + raw : "./" + raw
        } else {
            candidate = raw
        }
        guard let url = URL(string: candidate, relativeTo: base)?.absoluteURL,
              url.scheme?.lowercased() == "http", url.host == peer, url.user == nil,
              url.password == nil, url.fragment == nil, (1...65535).contains(url.port ?? 80) else { return nil }
        return url
    }

    static func parse(_ data: Data, location: URL, peer: String, localIP: String) throws -> Self {
        let root = try UPnPXML.parse(data)
        let base = root["URLBase"].flatMap { pinnedURL($0.value, peer: peer) } ?? location
        func service(_ device: UPnPXML, kind: String) -> Service? {
            for node in device["serviceList"]?.children ?? [] {
                guard let type = node["serviceType"]?.value,
                      let version = type.split(separator: ":").last.flatMap({ Int($0) }),
                      (1...9).contains(version), type == "urn:schemas-upnp-org:service:\(kind):\(version)",
                      let path = node["controlURL"]?.value, !path.isEmpty,
                      let url = pinnedURL(path, peer: peer, relativeTo: base) else { continue }
                return Service(type: type, url: url)
            }
            return nil
        }
        func find(_ device: UPnPXML) -> Self? {
            if let transport = service(device, kind: "AVTransport"),
               device["deviceType"]?.value.contains(":MediaRenderer:") == true {
                let name = String((device["friendlyName"]?.value ?? "").prefix(80))
                let fallback = String(location.port ?? 80) + location.path
                return Self(id: peer + "|" + String((device["UDN"]?.value ?? fallback).prefix(160)),
                            name: name.isEmpty ? "DLNA · \(peer)" : name, address: peer, localIP: localIP,
                            transport: transport, manager: service(device, kind: "ConnectionManager"))
            }
            for child in device["deviceList"]?.children ?? [] {
                if let found = find(child) { return found }
            }
            return nil
        }
        guard let device = root["device"], let renderer = find(device) else { throw DLNAError.invalid }
        return renderer
    }

    static func discover(location: URL, peer: String, localIP: String) async throws -> Self {
        guard pinnedURL(location.absoluteString, peer: peer) != nil else { throw DLNAError.invalid }
        let data = try await DLNAHTTP.request(URLRequest(url: location))
        return try parse(data, location: location, peer: peer, localIP: localIP)
    }

    private func call(_ action: String, _ args: [(String, String)] = [], service: Service? = nil) async throws -> UPnPXML {
        let target = service ?? transport
        var request = URLRequest(url: target.url)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(target.type)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        let fields = service == nil ? [("InstanceID", "0")] + args : args
        request.httpBody = Data(UPnP.action(action, service: target.type, fields: fields).utf8)
        let data = try await DLNAHTTP.request(request)
        let response = try UPnPXML.parse(data)
        guard let body = response["Body"], let result = body[action + "Response"] else {
            let label: String
            switch action {
            case "SetAVTransportURI", "Play": label = "播放"
            case "Pause": label = "暂停"
            case "Stop": label = "停止"
            case "Seek": label = "跳转进度"
            default: label = "投屏"
            }
            throw DLNAError.rejected("设备未能响应「\(label)」指令，请确认已开启投屏接收")
        }
        return result
    }

    func prefersCompatibility(for item: MediaItem) async -> Bool {
        guard let manager, item.mediaKind != .photo,
              let reply = try? await call("GetProtocolInfo", service: manager),
              let sink = reply["Sink"]?.value.lowercased(), !sink.isEmpty else { return false }
        return Self.prefersCompatibility(sink: sink, mime: DLNACatalog.mime(item))
    }

    static func prefersCompatibility(sink: String, mime: String) -> Bool {
        func normalized(_ raw: String) -> String {
            let type = raw.lowercased().components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces)
            return ["video/x-mkv", "video/mkv"].contains(type) ? "video/x-matroska" : type
        }
        let types = sink.lowercased().split(separator: ",").compactMap { entry -> String? in
            let parts = entry.split(separator: ":", maxSplits: 3)
            guard parts.count >= 3, parts[0].trimmingCharacters(in: .whitespaces) == "http-get" else { return nil }
            return normalized(String(parts[2]))
        }
        return types.contains("video/mp2t") && !types.contains("*") && !types.contains("video/*")
            && !types.contains(normalized(mime))
    }

    static func parseTime(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.uppercased().contains("NOT_IMPLEMENTED") else { return nil }
        let parts = trimmed.split(separator: ":")
        guard parts.count == 3,
              let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]),
              h.isFinite, m.isFinite, s.isFinite, h >= 0, m >= 0, s >= 0 else { return nil }
        return h * 3600 + m * 60 + s
    }

    func transportState() async throws -> String {
        try await call("GetTransportInfo")["CurrentTransportState"]?.value.uppercased() ?? ""
    }

    func position() async throws -> (uri: String, seconds: Double?, duration: Double?) {
        let reply = try await call("GetPositionInfo")
        let time = Self.parseTime(reply["RelTime"]?.value)
        let duration = Self.parseTime(reply["TrackDuration"]?.value)
        return (reply["TrackURI"]?.value ?? "", time, duration)
    }

    func resumePlayback(at seconds: Double) async throws -> Bool {
        // Wait through TRANSITIONING (Lebo Cast & Android TV renderers often buffer 2–5s before accepting Seek).
        for _ in 0..<15 {
            try await Task.sleep(nanoseconds: 400_000_000)
            guard let state = try? await transportState(), !state.isEmpty else { break }
            if state == "PLAYING" || state == "PAUSED_PLAYBACK" { break }
        }
        try Task.checkCancellation()
        do {
            try await command("seek", seconds: seconds)
            return true
        } catch {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 800_000_000)
            try Task.checkCancellation()
            do {
                try await command("seek", seconds: seconds)
                return true
            } catch {
                return false
            }
        }
    }

    func load(uri: String, metadata: String) async throws {
        // Many receivers reject a new URI in PLAYING/PAUSED. Idle receivers can
        // reject Stop as well, so allow that and still try the requested URI.
        try? await command("stop")
        try Task.checkCancellation()
        do {
            _ = try await call("SetAVTransportURI", [("CurrentURI", uri), ("CurrentURIMetaData", metadata)])
        } catch DLNAError.rejected {
            // Some TV receivers reject DIDL-Lite metadata but accept an empty value.
            try Task.checkCancellation()
            _ = try await call("SetAVTransportURI", [("CurrentURI", uri), ("CurrentURIMetaData", "")])
        }
        try Task.checkCancellation()
        try await command("play")
    }

    func command(_ action: String, seconds: Double = 0) async throws {
        switch action {
        case "play": _ = try await call("Play", [("Speed", "1")])
        case "pause": _ = try await call("Pause")
        case "stop": _ = try await call("Stop")
        case "seek": _ = try await call("Seek", [("Unit", "REL_TIME"), ("Target", UPnP.time(seconds))])
        default: throw DLNAError.invalid
        }
    }
}

private final class DLNAHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // Each request has its own serial URLSession delegate queue and response limit.
    private var data = Data()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var cancelled = false
    private var status = 0

    private func start(_ task: URLSessionDataTask, _ waiter: CheckedContinuation<Data, Error>) {
        let start = lock.withLock {
            guard !cancelled else { return false }
            continuation = waiter
            return true
        }
        if start { task.resume() }
        else { waiter.resume(throwing: CancellationError()) }
    }

    // Completion and cancellation race to take the single waiter. Never call
    // URLSession or resume a Swift task while holding the lock.
    private func finish(_ result: Result<Data, Error>, cancelling: Bool = false) {
        let waiter = lock.withLock {
            if cancelling { cancelled = true }
            defer { continuation = nil }
            return continuation
        }
        waiter?.resume(with: result)
    }

    static func request(_ request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
        let delegate = DLNAHTTP()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task, continuation)
            }
        } onCancel: {
            delegate.finish(.failure(CancellationError()), cancelling: true)
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(response.expectedContentLength > 524288 ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive bytes: Data) {
        guard data.count + bytes.count <= 524288 else { dataTask.cancel(); return }
        data.append(bytes)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil {
            finish(.failure(DLNAError.unavailable))
        } else if !(200...299).contains(status) {
            finish(.failure(DLNAError.rejected("设备未能开始播放，可尝试切换「兼容」模式")))
        } else {
            finish(.success(data))
        }
    }
}
