import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

enum DLNAError: LocalizedError {
    case invalid, unavailable, forbidden, busy, rejected(String)
    var errorDescription: String? {
        switch self {
        case .invalid: return "设备响应异常，请重试"
        case .unavailable: return "未连接到投屏设备，请确认电视或投影仪已开启投屏接收并重新搜索"
        case .forbidden: return "请先在「偏好设置 → 投屏」开启投屏并勾选该媒体库"
        case .busy: return "正在发送指令，请稍候"
        case .rejected(let message): return message
        }
    }
}

/// A small, bounded XML tree for UPnP descriptions and SOAP envelopes.
/// Namespaces are carried separately from local names (prefixes vary by vendor).
final class UPnPXML: NSObject, XMLParserDelegate {
    let name: String
    let namespace: String
    private var text = ""
    private(set) var children: [UPnPXML] = []
    private var stack: [UPnPXML] = []
    private var nodes = 0
    var value: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    subscript(_ key: String) -> UPnPXML? { children.first { $0.name == key } }

    init(_ name: String, namespace: String = "") {
        self.name = name
        self.namespace = namespace
    }

    static func parse(_ data: Data) throws -> UPnPXML {
        guard data.count <= 524288, let string = String(data: data, encoding: .utf8),
              !string.contains("\0"), !string.contains("<!DOCTYPE"), !string.contains("<!ENTITY") else {
            throw DLNAError.invalid
        }
        let tree = UPnPXML("document")
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = tree
        guard parser.parse(), tree.stack.isEmpty, tree.children.count == 1,
              let root = tree.children.first else { throw DLNAError.invalid }
        return root
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        nodes += 1
        guard nodes <= 8192, stack.count < 40 else { parser.abortParsing(); return }
        let child = UPnPXML(elementName, namespace: namespaceURI ?? "")
        (stack.last ?? self).children.append(child)
        stack.append(child)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, foundCDATA block: Data) { stack.last?.text += String(decoding: block, as: UTF8.self) }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) { _ = stack.popLast() }
}

enum UPnP {
    static let mediaServer = "urn:schemas-upnp-org:device:MediaServer:1"
    static let renderer = "urn:schemas-upnp-org:device:MediaRenderer:1"
    static let transport = "urn:schemas-upnp-org:service:AVTransport:1"
    static let directory = "urn:schemas-upnp-org:service:ContentDirectory:1"
    static let connection = "urn:schemas-upnp-org:service:ConnectionManager:1"
    static let soap = "http://schemas.xmlsoap.org/soap/envelope/"
    static let declaration = "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
    static func features(photo: Bool = false, compatible: Bool = false) -> String {
        let flags = photo ? "00F00000" : "01700000"
        let capabilities = compatible ? "DLNA.ORG_OP=00;DLNA.ORG_CI=1" : "DLNA.ORG_OP=01;DLNA.ORG_CI=0"
        return capabilities + ";DLNA.ORG_FLAGS=" + flags + String(repeating: "0", count: 24)
    }

    static var transportStreamHeader: String {
        transportStreamHeader(subtitleURL: nil)
    }

    static func transportStreamHeader(subtitleURL: String?) -> String {
        // Live MPEG-TS is close-delimited. Its final byte count cannot be known up front.
        let caption = subtitleURL.map { "CaptionInfo.sec: \($0)\r\n" } ?? ""
        return "HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nAccept-Ranges: none\r\n" +
        "transferMode.dlna.org: Streaming\r\ncontentFeatures.dlna.org: \(features(compatible: true))\r\n" +
        caption + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
    }

    static func requestPath(_ target: String, base: String) -> String? {
        let absolute = target.hasPrefix("/") ? base + target : target
        guard absolute.hasPrefix(base + "/dlna/"), let url = URLComponents(string: absolute),
              url.fragment == nil, url.path.hasPrefix("/dlna/") else { return nil }
        return url.path
    }

    static func escape(_ raw: String) -> String {
        let clean = raw.unicodeScalars.filter { $0.value >= 32 && $0.value != 65534 && $0.value != 65535 }
        return String(clean).replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")
    }

    static func envelope(_ inner: String) -> String {
        "\(declaration)<s:Envelope xmlns:s=\"\(soap)\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body>\(inner)</s:Body></s:Envelope>"
    }

    static func action(_ name: String, service: String, fields: [(String, String)]) -> String {
        let body = fields.map { "<\($0.0)>\(escape($0.1))</\($0.0)>" }.joined()
        return envelope("<u:\(name) xmlns:u=\"\(service)\">\(body)</u:\(name)>")
    }

    static func fault(_ code: Int, _ message: String) -> String {
        envelope("""
        <s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail>
        <UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>\(code)</errorCode>
        <errorDescription>\(escape(message))</errorDescription></UPnPError></detail></s:Fault>
        """)
    }

    static func device(id: String, name: String, base: String) -> String {
        let services = [("ContentDirectory", "content"), ("ConnectionManager", "connection")].map { type, path in
            """
            <service><serviceType>urn:schemas-upnp-org:service:\(type):1</serviceType>
            <serviceId>urn:upnp-org:serviceId:\(type)</serviceId>
            <SCPDURL>/dlna/\(path).xml</SCPDURL><controlURL>/dlna/\(path)</controlURL>
            <eventSubURL>/dlna/\(path)/events</eventSubURL></service>
            """
        }.joined()
        return """
        \(declaration)<root xmlns="urn:schemas-upnp-org:device-1-0" xmlns:dlna="urn:schemas-dlna-org:device-1-0">
        <specVersion><major>1</major><minor>0</minor></specVersion><URLBase>\(base)/</URLBase>
        <device><deviceType>\(mediaServer)</deviceType><friendlyName>\(escape(name))</friendlyName>
        <manufacturer>Lumina</manufacturer><modelName>Lumina Media Server</modelName>
        <modelNumber>1</modelNumber><UDN>\(id)</UDN><dlna:X_DLNADOC>DMS-1.50</dlna:X_DLNADOC>
        <serviceList>\(services)</serviceList></device></root>
        """
    }

    static func scpd(content: Bool) -> String {
        typealias Action = (String, [String], [String])
        let actions: [Action] = content ? [
            ("Browse", ["ObjectID", "BrowseFlag", "Filter", "StartingIndex", "RequestedCount", "SortCriteria"],
             ["Result", "NumberReturned", "TotalMatches", "UpdateID"]),
            ("GetSystemUpdateID", [], ["Id"]), ("GetSearchCapabilities", [], ["SearchCaps"]),
            ("GetSortCapabilities", [], ["SortCaps"])
        ] : [
            ("GetProtocolInfo", [], ["Source", "Sink"]), ("GetCurrentConnectionIDs", [], ["ConnectionIDs"]),
            ("GetCurrentConnectionInfo", ["ConnectionID"], ["RcsID", "AVTransportID", "ProtocolInfo",
                "PeerConnectionManager", "PeerConnectionID", "Direction", "Status"])
        ]
        var variables = Set<String>()
        let actionList = actions.map { name, inputs, outputs in
            let args = (inputs + outputs).map { arg in
                variables.insert(arg)
                return "<argument><name>\(arg)</name><direction>\(inputs.contains(arg) ? "in" : "out")</direction><relatedStateVariable>A_ARG_TYPE_\(arg)</relatedStateVariable></argument>"
            }.joined()
            return "<action><name>\(name)</name><argumentList>\(args)</argumentList></action>"
        }.joined()
        let table = variables.sorted().map { variable in
            let type: String
            switch variable {
            case "StartingIndex", "RequestedCount", "NumberReturned", "TotalMatches", "UpdateID", "Id": type = "ui4"
            case "ConnectionID", "PeerConnectionID", "RcsID", "AVTransportID": type = "i4"
            default: type = "string"
            }
            let allowed = variable == "BrowseFlag" ? "<allowedValueList><allowedValue>BrowseMetadata</allowedValue><allowedValue>BrowseDirectChildren</allowedValue></allowedValueList>" : ""
            return "<stateVariable sendEvents=\"no\"><name>A_ARG_TYPE_\(variable)</name><dataType>\(type)</dataType>\(allowed)</stateVariable>"
        }.joined()
        return "\(declaration)<scpd xmlns=\"urn:schemas-upnp-org:service-1-0\"><specVersion><major>1</major><minor>0</minor></specVersion><actionList>\(actionList)</actionList><serviceStateTable>\(table)</serviceStateTable></scpd>"
    }

    static func time(_ seconds: Double) -> String {
        let t = seconds.isFinite ? Int(min(max(0, seconds), 604800)) : 0
        return String(format: "%02d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
    }
}

/// Built only from the normal database. Only explicitly selected source IDs are admitted.
struct DLNACatalog {
    struct Folder {
        let title: String
        let parent: String
        var children: [String] = []
    }
    let version: UInt32
    private(set) var folders: [String: Folder] = [:]
    private(set) var items: [UUID: MediaItem] = [:]
    private var parents: [UUID: String] = [:]

    init(sources: [MediaSource], items: [MediaItem], selected: Set<UUID>, version: Int64) {
        self.version = UInt32(truncatingIfNeeded: version ^ (version >> 32))
        folders["0"] = Folder(title: "Lumina", parent: "-1")
        for source in sources where selected.contains(source.id) {
            let id = source.id.uuidString
            folders["0"]?.children.append(id)
            folders[id] = Folder(title: source.name, parent: "0")
        }
        for item in items where selected.contains(item.sourceId) && item.probeStatus != .downloading && item.fileSize > 0 && (item.mediaKind == .photo || !item.isTempDownloadFile) {
            let source = item.sourceId.uuidString
            guard folders[source] != nil else { continue }
            var parent = source
            var path = ""
            for component in item.relativePath.split(separator: "/").dropLast() {
                path += "/" + component
                let id = source + ":" + Data(path.utf8).base64EncodedString()
                if folders[id] == nil {
                    folders[id] = Folder(title: String(component), parent: parent)
                    folders[parent]?.children.append(id)
                }
                parent = id
            }
            self.items[item.id] = item
            parents[item.id] = parent
            folders[parent]?.children.append(item.id.uuidString)
        }
        let titles = self.items.values.reduce(into: [String: String]()) { $0[$1.id.uuidString] = $1.fileName }
        let names = folders.mapValues(\.title)
        for id in names.keys {
            folders[id]?.children.sort {
                if (names[$0] != nil) != (names[$1] != nil) { return names[$0] != nil }
                return (names[$0] ?? titles[$0] ?? "").localizedStandardCompare(names[$1] ?? titles[$1] ?? "") == .orderedAscending
            }
        }
    }

    static func mime(_ item: MediaItem) -> String {
        item.mediaKind == .photo ? HTTPMediaHelper.photoMimeType(for: item.fileName) : HTTPMediaHelper.videoMimeType(for: item.fileName)
    }

    static func resource(_ item: MediaItem, base: String, compatible: Bool = false, startSeconds: Double = 0) -> String {
        let ext = (item.fileName as NSString).pathExtension.lowercased()
        let suffix = ext.count <= 10 && ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) ? ext : "bin"
        let baseURI = "\(base)/dlna/\(compatible ? "compat" : "media")/\(item.id.uuidString).\(compatible ? "ts" : suffix)"
        if compatible && startSeconds.isFinite && startSeconds >= 1 {
            let ss = Int(min(max(0, startSeconds), 604800))
            return "\(baseURI)?ss=\(ss)"
        }
        return baseURI
    }

    private func entry(_ id: String, base: String, compatible: Bool, startSeconds: Double = 0, subtitleURL: String? = nil) -> String? {
        if let f = folders[id] {
            return """
            <container id="\(id)" parentID="\(f.parent)" restricted="1" childCount="\(f.children.count)"><dc:title>\(UPnP.escape(f.title))</dc:title><upnp:class>object.container.storageFolder</upnp:class></container>
            """
        }
        guard let uuid = UUID(uuidString: id), let item = items[uuid], let parent = parents[uuid] else { return nil }
        let photo = item.mediaKind == .photo
        let mime = compatible ? "video/mp2t" : Self.mime(item)
        let url = Self.resource(item, base: base, compatible: compatible, startSeconds: startSeconds)
        let thumb = item.thumbnailPath == nil ? "" : "<upnp:albumArtURI>\(base)/dlna/art/\(uuid.uuidString).jpg</upnp:albumArtURI>"
        var attrs = compatible ? "" : " size=\"\(item.fileSize)\""
        if !photo && item.duration > 0 { attrs += " duration=\"\(UPnP.time(item.duration)).000\"" }
        if !compatible && item.width > 0 && item.height > 0 { attrs += " resolution=\"\(item.width)x\(item.height)\"" }
        let title = item.mediaKind == .episode ? item.fileName : item.title
        let subTags: String
        if !photo, let subtitleURL, !subtitleURL.isEmpty {
            let escapedSub = UPnP.escape(subtitleURL)
            subTags = """
            <res protocolInfo="http-get:*:text/srt:*">\(escapedSub)</res>
            <sec:CaptionInfoEx sec:type="srt">\(escapedSub)</sec:CaptionInfoEx>
            <sec:CaptionInfo sec:type="srt">\(escapedSub)</sec:CaptionInfo>
            """
        } else {
            subTags = ""
        }
        return """
        <item id="\(uuid.uuidString)" parentID="\(parent)" restricted="1"><dc:title>\(UPnP.escape(title))</dc:title>
        <upnp:class>\(photo ? "object.item.imageItem.photo" : "object.item.videoItem")</upnp:class>\(thumb)
        <res protocolInfo="http-get:*:\(mime):\(UPnP.features(photo: photo, compatible: compatible))"\(attrs)>\(UPnP.escape(url))</res>\(subTags)</item>
        """
    }

    func didl(_ ids: [String], base: String, compatible: Bool = false, startSeconds: Double = 0, subtitleURL: String? = nil) -> String {
        let entries = ids.compactMap { entry($0, base: base, compatible: compatible, startSeconds: startSeconds, subtitleURL: subtitleURL) }.joined()
        let secNS = (subtitleURL != nil && !(subtitleURL ?? "").isEmpty) ? " xmlns:sec=\"http://www.sec.co.kr/\"" : ""
        return """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"\(secNS)>\(entries)</DIDL-Lite>
        """
    }

    func respond(content: Bool, body: Data, base: String) -> (status: String, xml: String) {
        let service = content ? UPnP.directory : UPnP.connection
        func fail(_ code: Int, _ message: String) -> (String, String) {
            ("500 Internal Server Error", UPnP.fault(code, message))
        }
        guard let root = try? UPnPXML.parse(body), root.name == "Envelope",
              let action = root["Body"]?.children.first, action.namespace == service else { return fail(402, "Invalid Args") }
        let fields: [(String, String)]
        switch (content, action.name) {
        case (true, "Browse"):
            guard let id = action["ObjectID"]?.value, let flag = action["BrowseFlag"]?.value,
                  let start = UInt32(action["StartingIndex"]?.value ?? "0"),
                  let count = UInt32(action["RequestedCount"]?.value ?? "0") else { return fail(402, "Invalid Args") }
            let ids: [String]
            switch flag {
            case "BrowseMetadata":
                guard folders[id] != nil || UUID(uuidString: id).flatMap({ items[$0] }) != nil else { return fail(701, "No Such Object") }
                ids = [id]
            case "BrowseDirectChildren":
                guard let folder = folders[id] else { return fail(701, "No Such Object") }
                ids = folder.children
            default: return fail(402, "Invalid Args")
            }
            let page = Array(ids.dropFirst(Int(start)).prefix(count == 0 ? ids.count : Int(count)))
            fields = [("Result", didl(page, base: base)), ("NumberReturned", String(page.count)),
                      ("TotalMatches", String(ids.count)), ("UpdateID", String(version))]
        case (true, "GetSystemUpdateID"): fields = [("Id", String(version))]
        case (true, "GetSearchCapabilities"): fields = [("SearchCaps", "")]
        case (true, "GetSortCapabilities"): fields = [("SortCaps", "")]
        case (false, "GetProtocolInfo"):
            let types = Set(items.values.map(Self.mime)).sorted().map { "http-get:*:\($0):*" }
            fields = [("Source", types.joined(separator: ",")), ("Sink", "")]
        case (false, "GetCurrentConnectionIDs"): fields = [("ConnectionIDs", "0")]
        case (false, "GetCurrentConnectionInfo"):
            guard action["ConnectionID"]?.value == "0" else { return fail(706, "Invalid Connection Reference") }
            fields = [("RcsID", "-1"), ("AVTransportID", "-1"), ("ProtocolInfo", ""),
                      ("PeerConnectionManager", ""), ("PeerConnectionID", "-1"), ("Direction", "Output"), ("Status", "OK")]
        default: return fail(401, "Invalid Action")
        }
        return ("200 OK", UPnP.action(action.name + "Response", service: service, fields: fields))
    }
}

/// Only used for one SOAP request on a close-delimited DLNA connection.
/// Never mix chunked framing with Content-Length or the keep-alive Web API.
final class DLNAChunkedBody: @unchecked Sendable {
    private var wire = Data()
    private var body = Data()
    private var cursor = 0
    private let crlf = Data([13, 10])

    func append(_ part: Data) throws -> Data? {
        guard part.count <= 384 * 1024 - wire.count else { throw DLNAError.invalid }
        wire.append(part)
        while cursor < wire.count {
            guard let end = wire.range(of: crlf, in: cursor..<min(cursor + 130, wire.count)) else {
                if wire.count - cursor > 128 { throw DLNAError.invalid }
                return nil
            }
            let hex = wire[cursor..<end.lowerBound].prefix { $0 != 59 }
            guard !hex.isEmpty, hex.count <= 8, hex.allSatisfy({ ($0 >= 48 && $0 <= 57) ||
                    ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102) }),
                  let size = Int(String(decoding: hex, as: UTF8.self), radix: 16),
                  size <= 256 * 1024 - body.count else { throw DLNAError.invalid }
            let start = end.upperBound
            let next = start + size + 2
            guard next <= wire.count else { return nil }
            guard wire[(next - 2)..<next] == crlf else { throw DLNAError.invalid }
            if size == 0 {
                guard next == wire.count else { throw DLNAError.invalid }
                return body
            }
            body.append(wire[start..<(start + size)])
            cursor = next
        }
        return nil
    }
}
