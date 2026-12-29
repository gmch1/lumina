import Foundation

struct MediaFileEntry: Sendable {
    let relativePath: String
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modifiedAt: Date
    let allocatedSize: Int64?

    init(
        relativePath: String,
        name: String,
        isDirectory: Bool,
        size: Int64,
        modifiedAt: Date,
        allocatedSize: Int64? = nil
    ) {
        self.relativePath = relativePath
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
        self.allocatedSize = allocatedSize
    }
}

struct ScanSnapshot: Sendable {
    let items: [MediaItem]
    let skipped: Set<String>

    var summarySuffix: String {
        skipped.isEmpty ? "" : "，跳过 \(skipped.count) 个不可访问的路径，已保留原记录"
    }

    static func isMissing(_ error: Error) -> Bool {
        let e = error as NSError
        return (e.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(e.code))
            || (e.domain == NSPOSIXErrorDomain && e.code == Int(ENOENT))
    }

    static func isDenied(_ error: Error) -> Bool {
        let e = error as NSError
        return (e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoPermissionError)
            || (e.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(e.code))
    }

    static func protects(_ path: String, skipped: Set<String>) -> Bool {
        guard !skipped.isEmpty else { return false }
        var prefix = ""
        for part in path.split(separator: "/") {
            if !prefix.isEmpty { prefix += "/" }
            prefix += part
            if skipped.contains(prefix) { return true }
        }
        return false
    }
}

enum RemoteDirectoryWalk {
    static let depthLimit = 256

    static func collect(
        maxDepth: Int = depthLimit,
        maxDirectories: Int = 250_000,
        onSkipped: ((String) -> Void)? = nil,
        list: (String) throws -> ([String], [MediaFileEntry])
    ) throws -> [MediaFileEntry] {
        var pending = [("", 0)]
        var visited: Set<String> = [""]
        var files: [MediaFileEntry] = []
        while let (path, depth) = pending.popLast() {
            try Task.checkCancellation()
            let listing: ([String], [MediaFileEntry])
            do {
                listing = try list(path)
            } catch {
                guard !path.isEmpty, let onSkipped, ScanSnapshot.isDenied(error) else { throw error }
                onSkipped(path)
                continue
            }
            files.append(contentsOf: listing.1)
            for child in listing.0.reversed() {
                try Task.checkCancellation()
                guard !visited.contains(child) else { continue }
                let prefix = path.isEmpty ? "" : path + "/"
                let name = String(child.dropFirst(prefix.count))
                guard child.hasPrefix(prefix), !name.isEmpty, name != ".", name != "..",
                      !name.contains("/"), !name.contains("\0") else { throw CocoaError(.fileReadCorruptFile) }
                if DownloadCompletenessDetector.isIgnoredDirectory(name) { continue }
                guard visited.count < maxDirectories else {
                    throw NSError(domain: "LuminaScan", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "目录数量超过扫描上限，已保留原有索引"
                    ])
                }
                visited.insert(child)
                guard depth < maxDepth else {
                    if let onSkipped { onSkipped(child); continue }
                    throw NSError(domain: "LuminaScan", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "目录层级超过扫描上限，已保留原有索引"
                    ])
                }
                pending.append((child, depth + 1))
            }
        }
        try Task.checkCancellation()
        return files
    }
}

/// Translates raw C / libsmb2 / libcurl / libnfs / NSURLError codes into clear, actionable Chinese messages.
enum ProtocolErrorTranslator {
    static func translateSMB(_ raw: String, context: String = "连接 SMB 共享失败") -> String {
        let lower = raw.lowercased()
        if lower.contains("status_logon_failure") || lower.contains("0xc000006d") {
            return "登录失败：用户名或密码不正确（若留空未填账号，说明该 NAS 不允许访客登录，请填写有效账号密码）"
        }
        if lower.contains("status_wrong_password") || lower.contains("0xc000006a") {
            return "密码错误，请重新输入 NAS 账号密码"
        }
        if lower.contains("status_no_such_user") || lower.contains("0xc0000064") {
            return "用户名不存在，请检查 NAS 账号拼写是否正确"
        }
        if lower.contains("status_account_locked_out") || lower.contains("0xc0000234") {
            return "该账号因多次失败已被 NAS 暂时锁定，请稍后再试或在 NAS 后台解锁"
        }
        if lower.contains("status_account_disabled") || lower.contains("0xc0000072") {
            return "该 NAS 账号已被禁用，请换用其他账号或联系管理员"
        }
        if lower.contains("status_bad_network_name") || lower.contains("0xc00000cc") {
            return "找不到该共享文件夹：请确认「共享文件夹」填写的是 NAS 上的实际共享名（如 download，不要包含子目录）"
        }
        if lower.contains("status_access_denied") || lower.contains("0xc0000022") {
            return "无操作权限：请在 NAS 中确认该账号拥有此共享文件夹的读写/删除权限"
        }
        if lower.contains("status_sharing_violation") || lower.contains("0xc0000043") {
            return "文件正被其他程序或设备占用，请稍后再试"
        }
        if lower.contains("status_media_write_protected") || lower.contains("read-only") || lower.contains("erofs") {
            return "目标共享为只读模式，无法执行删除操作"
        }
        if lower.contains("status_object_name_not_found") || lower.contains("0xc0000034")
            || lower.contains("status_object_path_not_found") || lower.contains("0xc000003a") {
            return "共享已连上，但找不到指定的「子目录」：请检查子目录路径拼写，或先留空测试根目录"
        }
        if let net = translateNetwork(raw, protocolLabel: "SMB") {
            return net
        }
        return "\(context)：\(raw)"
    }

    static func translateWebDAV(httpCode: Int? = nil, raw: String) -> String {
        if let code = httpCode {
            switch code {
            case 401:
                return "WebDAV 登录失败：用户名或密码不正确"
            case 403:
                return "WebDAV 无访问权限：请确认该账号在 NAS 中已开通 WebDAV 权限及目录读写权限"
            case 404:
                return "找不到该 WebDAV 目录（HTTP 404）：请检查「远程目录」路径是否正确，或留空测试根目录"
            case 405:
                return "目标端口不支持 WebDAV 协议（HTTP 405）：请检查端口号是否正确（群晖/飞牛常见为 5006/5005）"
            case 500...599:
                return "NAS WebDAV 服务内部错误（HTTP \(code)），请检查 NAS 服务状态"
            default:
                return "WebDAV 服务返回错误（HTTP \(code)）：\(raw)"
            }
        }
        let lower = raw.lowercased()
        if lower.contains("certificate") || lower.contains("ssl") || lower.contains("tls")
            || lower.contains("secure connection") || lower.contains("-1200") || lower.contains("-1202") {
            return "HTTPS 证书验证失败，请检查 NAS 的证书及访问域名。"
        }
        if let net = translateNetwork(raw, protocolLabel: "WebDAV") {
            return net
        }
        return "连接 WebDAV 失败：\(raw)"
    }

    static func translateFTP(curlCode: Int, raw: String) -> String {
        switch curlCode {
        case 67:
            return "FTP/FTPS 登录失败：用户名或密码不正确"
        case 9:
            return "FTP 目录不存在或无访问权限：请检查「远程目录」路径，或留空测试根目录"
        case 35, 51, 58, 60:
            return "FTPS 连接失败，请检查端口、加密模式和服务器证书。"
        case 7:
            return "连接被拒绝：请确认 NAS 已开启 FTP/FTPS 服务且端口号（常见为 21）正确"
        case 21:
            return "FTP 远程删除被拒绝：请确认该 NAS 账号具备目标目录的写入与删除权限"
        case 28:
            return "连接超时：无法连上 FTP 服务，请检查 IP、端口或防火墙设置"
        case 6:
            return "无法解析主机名：建议直接填写设备的局域网 IP（如 192.168.1.100）"
        default:
            if let net = translateNetwork(raw, protocolLabel: "FTP/FTPS") {
                return net
            }
            return "FTP/FTPS 连接失败（错误码 \(curlCode)）：\(raw)"
        }
    }

    static func translateNFS(_ raw: String, context: String = "连接 NFS 共享失败") -> String {
        let lower = raw.lowercased()
        if lower.contains("mnt3err_acces") || lower.contains("permission denied") || lower.contains("not accepted") || lower.contains("access denied") || lower.contains("eacces") || lower.contains("eperm") {
            return "NFS 权限被拒绝：请在 NAS 的 NFS 权限设置中放行本机 IP 并开启读写权限（以及「允许非特权端口 / insecure」）"
        }
        if lower.contains("rofs") || lower.contains("read-only") {
            return "NFS 共享为只读模式，请在 NAS 后台修改为读写权限后再删除"
        }
        if lower.contains("mnt3err_noent") || lower.contains("no such file or directory") {
            return "找不到该 NFS 导出路径：请核对 NAS 后台显示的完整路径（需以 / 开头，如 /volume1/video）"
        }
        if lower.contains("rpc") || lower.contains("portmap") || lower.contains("program not registered") {
            return "无法连接 NFS 服务：请确认 NAS 已开启 NFS（v3 或 v4）服务"
        }
        if let net = translateNetwork(raw, protocolLabel: "NFS") {
            return net
        }
        return "\(context)：\(raw)"
    }

    static func translateNetwork(_ raw: String, protocolLabel: String) -> String? {
        let lower = raw.lowercased()
        if lower.contains("connection refused") || lower.contains("econnrefused") || lower.contains("failed to connect") || lower.contains("could not connect") {
            return "连接被拒绝：请确认目标设备已开启 \(protocolLabel) 服务，且主机 IP 与端口号正确"
        }
        if lower.contains("timed out") || lower.contains("timeout") || lower.contains("etimedout") {
            return "连接超时：无法访问该设备，请检查设备是否开机、IP 是否正确且与当前 Mac 在同一局域网"
        }
        if lower.contains("no route to host") || lower.contains("host is down") || lower.contains("network is unreachable") || lower.contains("ehostunreach") {
            return "无法到达该 IP 地址：请确认局域网连接正常，且主机 IP 填写无误"
        }
        if lower.contains("could not resolve") || lower.contains("nodename nor servname") || lower.contains("cannot find host") {
            return "无法解析主机名：建议直接填写设备的局域网 IP（例如 192.168.1.100）"
        }
        return nil
    }
}

/// Protocol-agnostic user-space file access wrapper across Local, SMB2/3, WebDAV, FTPS, FTP, and NFS.
enum RemoteSourceAccess: Sendable {
    case local(rootPath: String)
    case smb(SMBConfig)
    case webdav(WebDAVConfig)
    case ftp(FTPConfig)
    case nfs(NFSConfig)

    static func make(for source: MediaSource, passwordOverride: String?) -> RemoteSourceAccess? {
        switch source.kind {
        case .local:
            guard let path = source.localPath else { return nil }
            return .local(rootPath: path)
        case .smb:
            guard let host = source.smbHost, let share = source.smbShare else { return nil }
            return .smb(SMBConfig(
                host: host,
                port: source.smbPort > 0 ? source.smbPort : 445,
                share: share,
                subpath: source.smbSubpath,
                username: source.smbUsername,
                password: passwordOverride
            ))
        case .webdav:
            guard let host = source.smbHost else { return nil }
            return .webdav(WebDAVConfig(
                host: host,
                port: source.smbPort > 0 ? source.smbPort : (source.useTLS ? 443 : 80),
                subpath: source.smbSubpath,
                username: source.smbUsername,
                password: passwordOverride,
                useTLS: source.useTLS,
                allowInsecureTLS: source.allowInsecureTLS
            ))
        case .ftps, .ftp:
            guard let host = source.smbHost else { return nil }
            return .ftp(FTPConfig(
                host: host,
                port: source.smbPort > 0 ? source.smbPort : 21,
                subpath: source.smbSubpath,
                username: source.smbUsername,
                password: passwordOverride,
                useTLS: source.kind == .ftps,
                allowInsecureTLS: source.allowInsecureTLS
            ))
        case .nfs:
            guard let host = source.smbHost else { return nil }
            let exportPath = source.smbShare ?? "/"
            return .nfs(NFSConfig(
                host: host,
                port: source.smbPort > 0 ? source.smbPort : 2049,
                exportPath: exportPath,
                subpath: source.smbSubpath
            ))
        }
    }

    func testConnection() throws -> Int {
        switch self {
        case .local(let rootPath):
            let items = try FileManager.default.contentsOfDirectory(atPath: rootPath)
            return items.count
        case .smb(let cfg):
            return try SMBClient.testConnection(cfg)
        case .webdav(let cfg):
            return try WebDAVClient.testConnection(cfg)
        case .ftp(let cfg):
            return try FTPClient.testConnection(cfg)
        case .nfs(let cfg):
            return try NFSClient.testConnection(cfg)
        }
    }

    func listDirectory(relativeDir: String) throws -> [MediaFileEntry] {
        switch self {
        case .local(let rootPath):
            let dirURL = relativeDir.isEmpty
                ? URL(fileURLWithPath: rootPath, isDirectory: true)
                : URL(fileURLWithPath: rootPath, isDirectory: true).appendingPathComponent(relativeDir, isDirectory: true)
            let urls = try FileManager.default.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
            return urls.compactMap { u in
                let vals = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                let name = u.lastPathComponent
                let rel = relativeDir.isEmpty ? name : "\(relativeDir)/\(name)"
                return MediaFileEntry(
                    relativePath: rel,
                    name: name,
                    isDirectory: vals?.isDirectory ?? false,
                    size: Int64(vals?.fileSize ?? 0),
                    modifiedAt: vals?.contentModificationDate ?? Date()
                )
            }
        case .smb(let cfg):
            return try SMBClient.listDirectory(cfg, relativeDir: relativeDir)
        case .webdav(let cfg):
            return try WebDAVClient.listDirectory(cfg, relativeDir: relativeDir)
        case .ftp(let cfg):
            return try FTPClient.listDirectory(cfg, relativeDir: relativeDir)
        case .nfs(let cfg):
            return try NFSClient.listDirectory(cfg, relativeDir: relativeDir)
        }
    }

    func listFilesRecursive(includePhotos: Bool = true, maxDepth: Int = RemoteDirectoryWalk.depthLimit, onSkipped: ((String) -> Void)? = nil) throws -> [MediaFileEntry] {
        switch self {
        case .local:
            return []
        case .smb(let cfg):
            return try SMBClient.listFilesRecursive(cfg, maxDepth: maxDepth, onSkipped: onSkipped)
        case .webdav(let cfg):
            return try WebDAVClient.listFilesRecursive(cfg, includePhotos: includePhotos, maxDepth: maxDepth, onSkipped: onSkipped)
        case .ftp(let cfg):
            return try FTPClient.listFilesRecursive(cfg, maxDepth: maxDepth, onSkipped: onSkipped)
        case .nfs(let cfg):
            return try NFSClient.listFilesRecursive(cfg, maxDepth: maxDepth, onSkipped: onSkipped)
        }
    }

    func readSmallFile(relativePath: String, maxBytes: Int = 20 * 1024 * 1024, isPrivate: Bool = false) throws -> Data {
        switch self {
        case .local(let rootPath):
            let url = URL(fileURLWithPath: rootPath).appendingPathComponent(relativePath)
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            return try file.read(upToCount: max(0, maxBytes)) ?? Data()
        case .smb(let cfg):
            return try SMBClient.readSmallFile(cfg, relativePath: relativePath, maxBytes: maxBytes)
        case .webdav(let cfg):
            return try WebDAVClient.readSmallFile(cfg, relativePath: relativePath, maxBytes: maxBytes, isPrivate: isPrivate)
        case .ftp(let cfg):
            return try FTPClient.readSmallFile(cfg, relativePath: relativePath, maxBytes: maxBytes)
        case .nfs(let cfg):
            return try NFSClient.readSmallFile(cfg, relativePath: relativePath, maxBytes: maxBytes)
        }
    }

    func makeByteReader(relativePath: String, knownFileSize: Int64? = nil, isPrivate: Bool = false) -> RandomAccessByteReader? {
        switch self {
        case .local(let rootPath):
            let path = URL(fileURLWithPath: rootPath).appendingPathComponent(relativePath).path
            return LocalFileByteReader(path: path)
        case .smb(let cfg):
            return SMBFileByteReader(config: cfg, relativePath: relativePath)
        case .webdav(let cfg):
            return WebDAVFileByteReader(config: cfg, relativePath: relativePath, knownFileSize: knownFileSize, isPrivate: isPrivate)
        case .ftp(let cfg):
            return FTPFileByteReader(config: cfg, relativePath: relativePath, knownFileSize: knownFileSize)
        case .nfs(let cfg):
            return NFSFileByteReader(config: cfg, relativePath: relativePath)
        }
    }

    /// Validates a library-relative file path against empty strings, control chars, and `..`/`.` traversal segments.
    static func validateRelativeFilePath(_ relativePath: String) throws -> String {
        guard relativePath.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw NSError(
                domain: "LuminaDelete",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "目标文件路径包含非法控制字符，已拦截删除"]
            )
        }
        let segments = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !relativePath.contains("\\"),
              !segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw NSError(domain: "LuminaDelete", code: 403,
                          userInfo: [NSLocalizedDescriptionKey: "文件路径有歧义，已取消删除"])
        }
        return relativePath
    }

    private static func accessibleRoot(_ root: String) throws -> URL {
        let unavailable = NSError(domain: "LuminaDelete", code: 409, userInfo: [
            NSLocalizedDescriptionKey: "媒体库目录不可用，请检查磁盘连接后重试"
        ])
        guard !root.isEmpty, let resolved = realpath(root, nil) else { throw unavailable }
        defer { free(resolved) }
        var info = stat()
        guard stat(resolved, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw unavailable }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    // Walk parents individually so a dangling symlink cannot look like an absent leaf.
    static func localDeletionURL(root: String, relativePath: String) throws -> URL {
        let path = try validateRelativeFilePath(relativePath)
        let base = try accessibleRoot(root)
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        let components = path.split(separator: "/")
        var parent = base
        for part in components.dropLast() {
            let next = parent.appendingPathComponent(String(part), isDirectory: true)
            var st = stat()
            if lstat(next.path, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    guard let resolved = realpath(next.path, nil) else { throw CocoaError(.fileReadNoPermission) }
                    defer { free(resolved) }
                    parent = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
                } else { parent = next }
            } else if errno == ENOENT { parent = next }
            else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            guard parent.path == base.path || parent.path.hasPrefix(prefix) else {
                throw NSError(domain: "LuminaDelete", code: 403, userInfo: [
                    NSLocalizedDescriptionKey: "目标路径超出媒体库，已取消删除"
                ])
            }
        }
        return parent.appendingPathComponent(String(components.last!))
    }

    /// Check the current object rather than comparing two copies of the same index.
    /// Only deletion pays for a fresh metadata request. A path-based unlink can
    /// still race a replacement after this check on protocols without conditional deletes.
    func deleteMedia(_ item: MediaItem, isPrivate: Bool, authorized: () -> Bool) throws {
        let path = try Self.validateRelativeFilePath(item.relativePath)
        func checkAuthorization() throws {
            guard !Task.isCancelled, authorized() else { throw CancellationError() }
        }
        try checkAuthorization()
        let changed = NSError(domain: "LuminaDelete", code: 409, userInfo: [
            NSLocalizedDescriptionKey: "文件已变化或无法核实，请重新扫描后再删除"
        ])
        let size: Int64
        let modified: Date
        if case .local(let root) = self {
            let url = try Self.localDeletionURL(root: root, relativePath: path)
            let attrs: [FileAttributeKey: Any]
            do { attrs = try FileManager.default.attributesOfItem(atPath: url.path) }
            catch where ScanSnapshot.isMissing(error) {
                _ = try Self.accessibleRoot(root)
                try checkAuthorization()
                return
            }
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let bytes = attrs[.size] as? NSNumber, let date = attrs[.modificationDate] as? Date else { throw changed }
            size = bytes.int64Value
            modified = date
        } else {
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            let entries: [MediaFileEntry]
            if case .webdav(let config) = self {
                entries = try WebDAVClient.listDirectory(config, relativeDir: parent, sizes: .deletion(path))
            } else {
                entries = try listDirectory(relativeDir: parent)
            }
            try checkAuthorization()
            let matches = entries.filter { $0.relativePath == path }
            if matches.isEmpty { return }
            guard matches.count == 1, let current = matches.first, !current.isDirectory,
                  current.relativePath.utf8.elementsEqual(path.utf8),
                  current.modifiedAt.timeIntervalSince1970 != 0 else { throw changed }
            size = current.size
            modified = current.modifiedAt
        }
        guard size == item.fileSize, Int(modified.timeIntervalSince1970) == Int(item.modifiedAt.timeIntervalSince1970)
        else { throw changed }
        try checkAuthorization()
        try deleteFile(relativePath: path, isPrivate: isPrivate)
    }

    /// Deletes a single media file on disk or NAS.
    /// - Local disk: moves the file to macOS Trash or reports the failure.
    /// - NAS protocols (SMB / WebDAV / NFS / FTPS / FTP): permanently unlinks the remote file.
    /// - Idempotent: if the file is already gone on disk/NAS, succeeds cleanly so orphan DB records can be purged.
    func deleteFile(
        relativePath: String, isPrivate: Bool = false,
        trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) throws {
        let safeRel = try Self.validateRelativeFilePath(relativePath)
        switch self {
        case .local(let rootPath):
            let safeTargetURL = try Self.localDeletionURL(root: rootPath, relativePath: safeRel)
            var st = stat()
            if lstat(safeTargetURL.path, &st) != 0 {
                if errno == ENOENT {
                    _ = try Self.accessibleRoot(rootPath)
                    return
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            // Refuse to delete directories via single-file delete API
            guard (st.st_mode & S_IFMT) != S_IFDIR else {
                throw NSError(
                    domain: "LuminaDelete",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "目标是文件夹而非媒体文件，已拦截删除"]
                )
            }
            // A failed Trash operation never authorizes permanent deletion.
            do {
                try trash(safeTargetURL)
            } catch {
                if ScanSnapshot.isMissing(error), lstat(safeTargetURL.path, &st) != 0, errno == ENOENT {
                    _ = try Self.accessibleRoot(rootPath)
                    return
                }
                throw NSError(domain: "LuminaDelete", code: 500, userInfo: [
                    NSLocalizedDescriptionKey: "无法移至废纸篓，请检查磁盘是否支持废纸篓以及文件权限。未执行永久删除。",
                    NSUnderlyingErrorKey: error
                ])
            }
        case .smb(let cfg):
            try SMBClient.deleteFile(cfg, relativePath: safeRel)
        case .webdav(let cfg):
            try WebDAVClient.deleteFile(cfg, relativePath: safeRel, isPrivate: isPrivate)
        case .ftp(let cfg):
            try FTPClient.deleteFile(cfg, relativePath: safeRel)
        case .nfs(let cfg):
            try NFSClient.deleteFile(cfg, relativePath: safeRel)
        }
    }
}
