import Foundation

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

    func readSmallFile(relativePath: String, maxBytes: Int = 20 * 1024 * 1024) throws -> Data {
        switch self {
        case .local(let rootPath):
            let url = URL(fileURLWithPath: rootPath).appendingPathComponent(relativePath)
            let data = try Data(contentsOf: url)
            return data.count > maxBytes ? data.prefix(maxBytes) : data
        case .smb(let cfg):
            return try SMBClient.readSmallFile(cfg, relativePath: relativePath, maxBytes: maxBytes)
        case .webdav(let cfg):
            return try WebDAVClient.readSmallFile(cfg, relativePath: relativePath, maxBytes: maxBytes)
        case .ftp(let cfg):
            return try FTPClient.readSmallFile(cfg, relativePath: relativePath, maxBytes: maxBytes)
        case .nfs(let cfg):
            return try NFSClient.readSmallFile(cfg, relativePath: relativePath, maxBytes: maxBytes)
        }
    }

    func makeByteReader(relativePath: String, knownFileSize: Int64? = nil) -> RandomAccessByteReader? {
        switch self {
        case .local(let rootPath):
            let path = URL(fileURLWithPath: rootPath).appendingPathComponent(relativePath).path
            return LocalFileByteReader(path: path)
        case .smb(let cfg):
            return SMBFileByteReader(config: cfg, relativePath: relativePath)
        case .webdav(let cfg):
            return WebDAVFileByteReader(config: cfg, relativePath: relativePath, knownFileSize: knownFileSize)
        case .ftp(let cfg):
            return FTPFileByteReader(config: cfg, relativePath: relativePath, knownFileSize: knownFileSize)
        case .nfs(let cfg):
            return NFSFileByteReader(config: cfg, relativePath: relativePath)
        }
    }
}
