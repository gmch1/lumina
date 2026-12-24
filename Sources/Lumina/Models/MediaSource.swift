import Foundation

enum SourceKind: String, Codable, Hashable {
    case local
    case smb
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
        case .shows: return "电视剧"
        case .homeMedia: return "家庭视频与照片"
        }
    }

    var descriptionText: String {
        switch self {
        case .mixed: return "自动识别电影与剧集，支持智能刮削与字幕匹配"
        case .movies: return "按电影刮削归类，支持智能抽帧与字幕匹配"
        case .shows: return "按剧集 / 季 / 集自动聚合与连播"
        case .homeMedia: return "本地时间轴与相册浏览，绝不联网刮削或匹配在线字幕"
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

    // SMB source fields (user-space libsmb2, never mounted in Finder)
    var smbHost: String?
    var smbPort: Int
    var smbShare: String?
    var smbSubpath: String
    var smbUsername: String?
    var keychainAccount: String?

    var createdAt: Date
    var lastScannedAt: Date?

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
        self.createdAt = createdAt
        self.lastScannedAt = lastScannedAt
    }

    var displaySubtitle: String {
        switch kind {
        case .local:
            return localPath ?? ""
        case .smb:
            let host = smbHost ?? ""
            let share = smbShare ?? ""
            let sub = smbSubpath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if sub.isEmpty {
                return "smb://\(host)/\(share)"
            }
            return "smb://\(host)/\(share)/\(sub)"
        }
    }

    var iconName: String {
        switch kind {
        case .local: return "folder.fill"
        case .smb: return "externaldrive.connected.to.line.below.fill"
        }
    }
}
