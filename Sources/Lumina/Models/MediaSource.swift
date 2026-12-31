import Foundation

enum SourceKind: String, Codable, Hashable, CaseIterable, Identifiable {
    case local
    case smb
    case webdav
    case ftps
    case ftp
    case nfs

    var id: String { rawValue }

    var shortBadge: String {
        switch self {
        case .local: return "本地"
        case .smb: return "SMB"
        case .webdav: return "WebDAV"
        case .ftps: return "FTPS"
        case .ftp: return "FTP"
        case .nfs: return "NFS"
        }
    }

    var streamDescription: String {
        switch self {
        case .local: return "本地直读"
        case .smb: return "SMB2/3 免挂载"
        case .webdav: return "WebDAV 直连"
        case .ftps: return "FTPS 加密直连"
        case .ftp: return "FTP 直连"
        case .nfs: return "NFS 免挂载"
        }
    }

    var iconName: String {
        switch self {
        case .local: return "folder"
        case .smb: return "server.rack"
        case .webdav: return "globe"
        case .ftps: return "lock.shield"
        case .ftp: return "network"
        case .nfs: return "externaldrive.connected.to.line.below"
        }
    }

    func defaultPort(useTLS: Bool) -> Int {
        self == .webdav && !useTLS ? 5005 : defaultPort
    }

    func paths(shareOrExport: String, subpath: String) -> (share: String, subpath: String) {
        let root = shareOrExport.trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        switch self {
        case .smb:
            let parts = root.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
            let extra = parts.dropFirst().joined(separator: "/")
            return (parts.first.map(String.init) ?? "", [extra, sub].filter { !$0.isEmpty }.joined(separator: "/"))
        case .nfs:
            guard !root.isEmpty else { return ("", sub) }
            return ("/" + root.trimmingCharacters(in: CharacterSet(charactersIn: "/")), sub)
        default:
            return ("", sub)
        }
    }

    var defaultPort: Int {
        switch self {
        case .local: return 0
        case .smb: return 445
        case .webdav: return 5006
        case .ftps, .ftp: return 21
        case .nfs: return 2049
        }
    }
}

enum LibraryContentType: String, Codable, Hashable, CaseIterable, Identifiable {
    case mixed
    case movies
    case shows
    case homeMedia

    var id: String { rawValue }

    var label: String {
        switch self {
        case .mixed: return "混合影视"
        case .movies: return "电影"
        case .shows: return "剧集"
        case .homeMedia: return "家庭视频与照片"
        }
    }

    var descriptionText: String {
        switch self {
        case .mixed: return "自动归类电影与剧集"
        case .movies: return "按电影归类"
        case .shows: return "按季与集聚合"
        case .homeMedia: return "按时间轴与相册浏览，不联网匹配"
        }
    }

    var allowsOnlineMetadata: Bool {
        self != .homeMedia
    }

    var iconName: String {
        switch self {
        case .mixed: return "square.stack"
        case .movies: return "film"
        case .shows: return "tv"
        case .homeMedia: return "photo.on.rectangle.angled"
        }
    }
}

struct MediaSource: Identifiable, Hashable, Codable {
    let id: UUID
    var name: String
    var kind: SourceKind
    var contentType: LibraryContentType

    // Local source fields
    var localPath: String?
    var bookmarkData: Data?

    // Remote protocol fields (user-space SMB / WebDAV / FTPS / FTP / NFS, never mounted in Finder)
    // - SMB:    smbHost, smbPort (445), smbShare (share name), smbSubpath
    // - WebDAV: smbHost, smbPort (5006/443/80), smbSubpath (base path e.g. /download), useTLS, allowInsecureTLS
    // - FTPS:   smbHost, smbPort (21/990), smbSubpath (root dir), useTLS=true, allowInsecureTLS
    // - FTP:    smbHost, smbPort (21), smbSubpath (root dir), useTLS=false
    // - NFS:    smbHost, smbPort (2049), smbShare (export path e.g. /fs/1000/nfs), smbSubpath (subpath inside export)
    var smbHost: String?
    var smbPort: Int
    var smbShare: String?
    var smbSubpath: String
    var smbUsername: String?
    var keychainAccount: String?
    var useTLS: Bool
    var allowInsecureTLS: Bool

    var createdAt: Date
    var lastScannedAt: Date?

    func hasSameLocation(as other: MediaSource) -> Bool {
        id == other.id && kind == other.kind && localPath == other.localPath
            && smbHost == other.smbHost && smbPort == other.smbPort && smbShare == other.smbShare
            && smbSubpath == other.smbSubpath && smbUsername == other.smbUsername && useTLS == other.useTLS
    }

    /// Display names and timestamps do not affect which files a scan should index.
    func hasSameScanConfiguration(as other: MediaSource) -> Bool {
        hasSameLocation(as: other) && contentType == other.contentType
            && allowInsecureTLS == other.allowInsecureTLS && keychainAccount == other.keychainAccount
    }

    /// Build the same connection for Mac, Web and Android, preserving identity on edits.
    static func remote(replacing old: MediaSource?, kind: SourceKind, name: String,
                       contentType: LibraryContentType, host: String, port: Int?,
                       shareOrExport: String, subpath: String, username: String,
                       useTLS: Bool, allowInsecureTLS: Bool) throws -> MediaSource {
        func invalid(_ message: String) -> NSError {
            NSError(domain: "LuminaSource", code: 400, userInfo: [NSLocalizedDescriptionKey: message])
        }
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind != .local, old?.kind != .local, !host.isEmpty else { throw invalid("请填写主机或 IP 地址") }
        let tls = kind == .ftps || (kind == .webdav && useTLS)
        let port = port ?? kind.defaultPort(useTLS: tls)
        guard (1...65535).contains(port) else { throw invalid("端口范围为 1–65535") }
        let (share, sub) = kind.paths(shareOrExport: shareOrExport, subpath: subpath)
        if kind == .smb && share.isEmpty { throw invalid("请填写 SMB 共享文件夹名") }
        if kind == .nfs && share.isEmpty { throw invalid("请填写 NFS 导出路径") }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let custom = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let inferred = (sub.isEmpty ? share : sub).split(separator: "/").last.map(String.init)
        let label = custom.isEmpty ? old?.name ?? inferred ?? "\(kind.shortBadge) (\(host))" : custom
        return MediaSource(id: old?.id ?? UUID(), name: label, kind: kind, contentType: contentType,
                           smbHost: host, smbPort: port, smbShare: share.isEmpty ? nil : share, smbSubpath: sub,
                           smbUsername: kind == .nfs || user.isEmpty ? nil : user,
                           keychainAccount: kind == .nfs ? nil : old?.keychainAccount,
                           useTLS: tls, allowInsecureTLS: tls && allowInsecureTLS,
                           createdAt: old?.createdAt ?? Date(), lastScannedAt: old?.lastScannedAt)
    }

    /// A path or display name can change without changing the credential destination.
    func validatePassword(_ password: String, replacing previous: MediaSource?) throws {
        guard password.isEmpty, let old = previous, old.keychainAccount != nil, kind != .nfs else { return }
        guard kind == old.kind, smbHost == old.smbHost, smbPort == old.smbPort,
              smbUsername == old.smbUsername, (kind != .webdav || useTLS == old.useTLS),
              !allowInsecureTLS || old.allowInsecureTLS else {
            throw NSError(domain: "LuminaSource", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "连接地址、账号或安全设置已更改，请重新输入密码"
            ])
        }
    }

    func needsScan(replacing previous: MediaSource?, password: String) -> Bool {
        previous?.hasSameScanConfiguration(as: self) != true || !password.isEmpty
    }

    init(
        id: UUID = UUID(),
        name: String,
        kind: SourceKind,
        contentType: LibraryContentType = .mixed,
        localPath: String? = nil,
        bookmarkData: Data? = nil,
        smbHost: String? = nil,
        smbPort: Int = 445,
        smbShare: String? = nil,
        smbSubpath: String = "",
        smbUsername: String? = nil,
        keychainAccount: String? = nil,
        useTLS: Bool = true,
        allowInsecureTLS: Bool = false,
        createdAt: Date = Date(),
        lastScannedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.contentType = contentType
        self.localPath = localPath
        self.bookmarkData = bookmarkData
        self.smbHost = smbHost
        self.smbPort = smbPort
        self.smbShare = smbShare
        self.smbSubpath = smbSubpath
        self.smbUsername = smbUsername
        self.keychainAccount = keychainAccount
        self.useTLS = useTLS
        self.allowInsecureTLS = allowInsecureTLS
        self.createdAt = createdAt
        self.lastScannedAt = lastScannedAt
    }

    var displaySubtitle: String {
        let host = smbHost ?? ""
        let sub = smbSubpath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        switch kind {
        case .local:
            return localPath ?? ""
        case .smb:
            let share = smbShare ?? ""
            let portPart = smbPort == 445 ? "" : ":\(smbPort)"
            return sub.isEmpty
                ? "smb://\(host)\(portPart)/\(share)"
                : "smb://\(host)\(portPart)/\(share)/\(sub)"
        case .webdav:
            let scheme = useTLS ? "https" : "http"
            let defaultPort = useTLS ? 443 : 80
            let portPart = smbPort == defaultPort ? "" : ":\(smbPort)"
            return sub.isEmpty
                ? "\(scheme)://\(host)\(portPart)"
                : "\(scheme)://\(host)\(portPart)/\(sub)"
        case .ftps:
            let portPart = smbPort == 21 ? "" : ":\(smbPort)"
            return sub.isEmpty
                ? "ftps://\(host)\(portPart)"
                : "ftps://\(host)\(portPart)/\(sub)"
        case .ftp:
            let portPart = smbPort == 21 ? "" : ":\(smbPort)"
            return sub.isEmpty
                ? "ftp://\(host)\(portPart)"
                : "ftp://\(host)\(portPart)/\(sub)"
        case .nfs:
            let exportPath = (smbShare ?? "/").hasPrefix("/") ? (smbShare ?? "/") : "/\(smbShare ?? "")"
            let cleanExport = exportPath.count > 1 && exportPath.hasSuffix("/")
                ? String(exportPath.dropLast())
                : exportPath
            return sub.isEmpty
                ? "nfs://\(host)\(cleanExport)"
                : "nfs://\(host)\(cleanExport)/\(sub)"
        }
    }

    var iconName: String {
        kind.iconName
    }
}

/// Unified URL parser for SMB, WebDAV (http/https/dav/davs), FTPS, FTP, and NFS quick-paste URLs.
struct ParsedRemoteURL: Equatable {
    let kind: SourceKind
    let host: String
    let port: Int
    let shareOrExport: String
    let subpath: String
    let username: String
    let useTLS: Bool
    let suggestedName: String
}

enum RemoteURLParser {
    static func parse(_ raw: String) -> ParsedRemoteURL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host, !host.isEmpty else {
            return nil
        }

        let user = comps.user ?? ""
        let rawPath = comps.path

        switch scheme {
        case "smb":
            let parts = rawPath.split(separator: "/").map(String.init)
            let share = parts.first ?? ""
            let sub = parts.count > 1 ? parts.dropFirst().joined(separator: "/") : ""
            return ParsedRemoteURL(
                kind: .smb,
                host: host,
                port: comps.port ?? 445,
                shareOrExport: share,
                subpath: sub,
                username: user,
                useTLS: false,
                suggestedName: parts.last ?? host
            )

        case "https", "davs":
            let sub = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let lastName = sub.split(separator: "/").last.map(String.init)
            return ParsedRemoteURL(
                kind: .webdav,
                host: host,
                port: comps.port ?? 443,
                shareOrExport: "",
                subpath: sub,
                username: user,
                useTLS: true,
                suggestedName: lastName ?? "WebDAV (\(host))"
            )

        case "http", "dav":
            let sub = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let lastName = sub.split(separator: "/").last.map(String.init)
            return ParsedRemoteURL(
                kind: .webdav,
                host: host,
                port: comps.port ?? 80,
                shareOrExport: "",
                subpath: sub,
                username: user,
                useTLS: false,
                suggestedName: lastName ?? "WebDAV (\(host))"
            )

        case "ftps":
            let sub = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let lastName = sub.split(separator: "/").last.map(String.init)
            return ParsedRemoteURL(
                kind: .ftps,
                host: host,
                port: comps.port ?? 21,
                shareOrExport: "",
                subpath: sub,
                username: user,
                useTLS: true,
                suggestedName: lastName ?? "FTPS (\(host))"
            )

        case "ftp":
            let sub = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let lastName = sub.split(separator: "/").last.map(String.init)
            return ParsedRemoteURL(
                kind: .ftp,
                host: host,
                port: comps.port ?? 21,
                shareOrExport: "",
                subpath: sub,
                username: user,
                useTLS: false,
                suggestedName: lastName ?? "FTP (\(host))"
            )

        case "nfs", "nfs4":
            let exportPath = rawPath.isEmpty ? "/" : rawPath
            let cleanExport = exportPath.count > 1 && exportPath.hasSuffix("/")
                ? String(exportPath.dropLast())
                : exportPath
            let lastName = cleanExport.split(separator: "/").last.map(String.init)
            return ParsedRemoteURL(
                kind: .nfs,
                host: host,
                port: comps.port ?? 2049,
                shareOrExport: cleanExport,
                subpath: "",
                username: "",
                useTLS: false,
                suggestedName: lastName ?? "NFS (\(host))"
            )

        default:
            return nil
        }
    }
}
