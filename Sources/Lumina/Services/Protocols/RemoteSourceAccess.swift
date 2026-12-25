import Foundation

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
            return "无权访问该目录：请在 NAS 中确认该账号拥有此共享文件夹的读取权限"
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
            return "HTTPS 证书校验失败：局域网 NAS 请开启「允许局域网自签名证书」，或关闭 HTTPS 改用 HTTP"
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
            return "FTPS 加密握手或证书失败：请开启「允许局域网自签名证书」；若 NAS 仅支持明文 FTP，请切换至 FTP 协议"
        case 7:
            return "连接被拒绝：请确认 NAS 已开启 FTP/FTPS 服务且端口号（常见为 21）正确"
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
        if lower.contains("mnt3err_acces") || lower.contains("permission denied") || lower.contains("not accepted") || lower.contains("access denied") {
            return "NFS 挂载被拒绝：请在 NAS 的 NFS 权限设置中放行本机 IP，并开启「允许非特权端口 / insecure」"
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

    func listDirectory(relativeDir: String) throws -> [SMBFileEntry] {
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
                return SMBFileEntry(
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

    func listFilesRecursive(maxDepth: Int = 6) throws -> [SMBFileEntry] {
        switch self {
        case .local:
            return []
        case .smb(let cfg):
            return try SMBClient.listFilesRecursive(cfg, maxDepth: maxDepth)
        case .webdav(let cfg):
            return try WebDAVClient.listFilesRecursive(cfg, maxDepth: maxDepth)
        case .ftp(let cfg):
            return try FTPClient.listFilesRecursive(cfg, maxDepth: maxDepth)
        case .nfs(let cfg):
            return try NFSClient.listFilesRecursive(cfg, maxDepth: maxDepth)
        }
    }

    func readSmallFile(relativePath: String, maxBytes: Int = 20 * 1024 * 1024, isPrivate: Bool = false) throws -> Data {
        switch self {
        case .local(let rootPath):
            let url = URL(fileURLWithPath: rootPath).appendingPathComponent(relativePath)
            let data = try Data(contentsOf: url)
            return data.count > maxBytes ? data.prefix(maxBytes) : data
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
}
