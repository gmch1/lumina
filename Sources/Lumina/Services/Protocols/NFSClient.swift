import Foundation
import CLibNFS

struct NFSConfig: Sendable {
    let host: String
    let port: Int
    let exportPath: String
    let subpath: String
    /// Optional version override (3 or 4). `nil` tries NFSv3 then falls back to NFSv4 automatically.
    let preferredVersion: Int?

    init(host: String, port: Int = 2049, exportPath: String, subpath: String = "", preferredVersion: Int? = nil) {
        self.host = host
        self.port = port
        let trimmed = exportPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            self.exportPath = "/"
        } else if trimmed.hasPrefix("/") {
            self.exportPath = trimmed.count > 1 && trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        } else {
            self.exportPath = "/" + trimmed
        }
        self.subpath = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        self.preferredVersion = preferredVersion
    }
}

enum NFSError: LocalizedError {
    case contextInitFailed
    case mountFailed(String)
    case openDirFailed(String, String)
    case openFileFailed(String, String)
    case readFailed(String)

    var errorDescription: String? {
        switch self {
        case .contextInitFailed:
            return "无法初始化 NFS 客户端上下文"
        case .mountFailed(let msg):
            return ProtocolErrorTranslator.translateNFS(msg, context: "连接 NFS 共享失败")
        case .openDirFailed(let path, let msg):
            let friendly = ProtocolErrorTranslator.translateNFS(msg, context: "打开 NFS 目录失败")
            return path.isEmpty ? friendly : "\(friendly)（目录：\(path)）"
        case .openFileFailed(let path, let msg):
            return ProtocolErrorTranslator.translateNFS(msg, context: "打开 NFS 文件失败 (\(path))")
        case .readFailed(let msg):
            return ProtocolErrorTranslator.translateNFS(msg, context: "读取 NFS 数据失败")
        }
    }
}

/// Pure user-space NFSv3 / NFSv4 file reader backed by `libnfs`.
/// Never mounts anything to `/Volumes` or Finder.
final class NFSReadHandle {
    private var ctx: OpaquePointer?
    private var fh: OpaquePointer?
    let fileSize: Int64
    let allocatedSize: Int64?
    private let maxReadSize: Int

    init(config: NFSConfig, relativePath: String) throws {
        let nfs = try NFSClient.connect(config)
        let fullPath = NFSClient.normalizeNFSPath(subpath: config.subpath, relativePath: relativePath)

        var handle: OpaquePointer?
        let rc = nfs_open(nfs, fullPath, O_RDONLY, &handle)
        if rc != 0 || handle == nil {
            let msg = NFSClient.lastError(nfs)
            nfs_destroy_context(nfs)
            throw NFSError.openFileFailed(fullPath, msg)
        }

        var st = nfs_stat_64()
        if nfs_fstat64(nfs, handle, &st) != 0 {
            let msg = NFSClient.lastError(nfs)
            nfs_close(nfs, handle)
            nfs_destroy_context(nfs)
            throw NFSError.openFileFailed(fullPath, msg)
        }

        self.ctx = nfs
        self.fh = handle
        self.fileSize = Int64(st.nfs_size)
        let usedBytes: Int64 = st.nfs_used > 0 ? Int64(st.nfs_used) : (st.nfs_blocks > 0 ? Int64(st.nfs_blocks) * 512 : -1)
        self.allocatedSize = usedBytes >= 0 ? usedBytes : nil
        let readMax = Int(nfs_get_readmax(nfs))
        self.maxReadSize = readMax > 0 ? min(readMax, 1_048_576) : 65_536
    }

    func pread(offset: UInt64, length: Int) throws -> Data {
        guard let ctx, let fh, length > 0 else { return Data() }
        var result = Data()
        result.reserveCapacity(length)

        var currentOffset = offset
        var remaining = length
        var chunk = [UInt8](repeating: 0, count: min(length, maxReadSize))

        while remaining > 0 {
            let toRead = min(remaining, chunk.count)
            let bytesRead: Int32 = chunk.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return nfs_pread(ctx, fh, base, toRead, currentOffset)
            }
            if bytesRead < 0 {
                throw NFSError.readFailed(NFSClient.lastError(ctx))
            }
            if bytesRead == 0 {
                break
            }
            result.append(contentsOf: chunk[0..<Int(bytesRead)])
            currentOffset += UInt64(bytesRead)
            remaining -= Int(bytesRead)
        }

        return result
    }

    func close() {
        if let ctx, let fh {
            nfs_close(ctx, fh)
            self.fh = nil
        }
        if let ctx {
            nfs_umount(ctx)
            nfs_destroy_context(ctx)
            self.ctx = nil
        }
    }

    deinit {
        close()
    }
}

final class NFSFileByteReader: RandomAccessByteReader {
    private let handle: NFSReadHandle
    var totalSize: Int64 { handle.fileSize }
    var allocatedSize: Int64? { handle.allocatedSize }

    init?(config: NFSConfig, relativePath: String) {
        guard let h = try? NFSReadHandle(config: config, relativePath: relativePath),
              h.fileSize >= 16 else {
            return nil
        }
        self.handle = h
    }

    deinit {
        handle.close()
    }

    func read(at offset: Int64, count: Int) -> Data? {
        guard offset >= 0, offset < totalSize, count > 0 else { return nil }
        let clamped = Int(min(Int64(count), totalSize - offset))
        return try? handle.pread(offset: UInt64(offset), length: clamped)
    }
}

enum NFSClient {
    static func lastError(_ ctx: OpaquePointer) -> String {
        if let cStr = nfs_get_error(ctx) {
            return String(cString: cStr)
        }
        return "未知错误"
    }

    static func normalizeNFSPath(subpath: String, relativePath: String) -> String {
        let parts = [subpath, relativePath]
            .flatMap { $0.split(separator: "/").map(String.init) }
            .filter { !$0.isEmpty }
        return "/" + parts.joined(separator: "/")
    }

    static func connect(_ config: NFSConfig) throws -> OpaquePointer {
        let versionsToTry: [Int32]
        if let pref = config.preferredVersion {
            versionsToTry = [Int32(pref)]
        } else {
            versionsToTry = [3, 4]
        }

        var lastErrMsg = "无法连接"
        for ver in versionsToTry {
            guard let nfs = nfs_init_context() else {
                throw NFSError.contextInitFailed
            }
            nfs_set_timeout(nfs, 15_000)
            nfs_set_version(nfs, ver)
            if config.port > 0 && config.port != 2049 {
                nfs_set_nfsport(nfs, Int32(config.port))
            }
            let rc = nfs_mount(nfs, config.host, config.exportPath)
            if rc == 0 {
                return nfs
            }
            lastErrMsg = lastError(nfs)
            nfs_destroy_context(nfs)
        }
        throw NFSError.mountFailed(lastErrMsg)
    }

    static func testConnection(_ config: NFSConfig) throws -> Int {
        let nfs = try connect(config)
        defer {
            nfs_umount(nfs)
            nfs_destroy_context(nfs)
        }
        let dirPath = normalizeNFSPath(subpath: config.subpath, relativePath: "")
        var dir: OpaquePointer?
        guard nfs_opendir(nfs, dirPath, &dir) == 0, let dir else {
            throw NFSError.openDirFailed(dirPath, lastError(nfs))
        }
        defer { nfs_closedir(nfs, dir) }

        var count = 0
        while let entPtr = nfs_readdir(nfs, dir) {
            guard let namePtr = entPtr.pointee.name else { continue }
            let name = String(cString: namePtr)
            if name == "." || name == ".." { continue }
            count += 1
        }
        return count
    }

    static func listDirectory(_ config: NFSConfig, relativeDir: String) throws -> [SMBFileEntry] {
        let nfs = try connect(config)
        defer {
            nfs_umount(nfs)
            nfs_destroy_context(nfs)
        }
        let dirPath = normalizeNFSPath(subpath: config.subpath, relativePath: relativeDir)
        var dir: OpaquePointer?
        guard nfs_opendir(nfs, dirPath, &dir) == 0, let dir else {
            throw NFSError.openDirFailed(dirPath, lastError(nfs))
        }
        defer { nfs_closedir(nfs, dir) }

        var entries: [SMBFileEntry] = []
        while let entPtr = nfs_readdir(nfs, dir) {
            let ent = entPtr.pointee
            guard let namePtr = ent.name else { continue }
            let name = String(cString: namePtr)
            if name == "." || name == ".." || name.hasPrefix("._") || name == ".DS_Store" || DownloadCompletenessDetector.isIgnoredDirectory(name) {
                continue
            }
            let rel = relativeDir.isEmpty ? name : "\(relativeDir)/\(name)"
            let isDir = (ent.type == NF3DIR.rawValue) || ((ent.mode & UInt32(S_IFMT)) == UInt32(S_IFDIR))
            let isFile = (ent.type == NF3REG.rawValue) || ((ent.mode & UInt32(S_IFMT)) == UInt32(S_IFREG))
            guard isDir || isFile else { continue }
            entries.append(SMBFileEntry(
                relativePath: rel,
                name: name,
                isDirectory: isDir,
                size: Int64(ent.size),
                modifiedAt: Date(timeIntervalSince1970: TimeInterval(ent.mtime.tv_sec))
            ))
        }
        return entries
    }

    static func listFilesRecursive(_ config: NFSConfig, maxDepth: Int = 6) throws -> [SMBFileEntry] {
        let nfs = try connect(config)
        defer {
            nfs_umount(nfs)
            nfs_destroy_context(nfs)
        }

        var collected: [SMBFileEntry] = []

        func walk(relDir: String, depth: Int) throws {
            guard depth <= maxDepth else { return }
            let fullDir = normalizeNFSPath(subpath: config.subpath, relativePath: relDir)
            var dir: OpaquePointer?
            guard nfs_opendir(nfs, fullDir, &dir) == 0, let dir else {
                if depth == 0 {
                    throw NFSError.openDirFailed(fullDir, lastError(nfs))
                }
                return
            }

            var subdirs: [String] = []
            while let entPtr = nfs_readdir(nfs, dir) {
                let ent = entPtr.pointee
                guard let namePtr = ent.name else { continue }
                let name = String(cString: namePtr)
                if name == "." || name == ".." || name.hasPrefix("._") || name == ".DS_Store" || DownloadCompletenessDetector.isIgnoredDirectory(name) {
                    continue
                }
                let childRel = relDir.isEmpty ? name : "\(relDir)/\(name)"
                let isDir = (ent.type == NF3DIR.rawValue) || ((ent.mode & UInt32(S_IFMT)) == UInt32(S_IFDIR))
                let isFile = (ent.type == NF3REG.rawValue) || ((ent.mode & UInt32(S_IFMT)) == UInt32(S_IFREG))
                if isDir {
                    subdirs.append(childRel)
                } else if isFile {
                    let alloc: Int64? = ent.used > 0 ? Int64(ent.used) : (ent.blocks > 0 ? Int64(ent.blocks) * 512 : nil)
                    collected.append(SMBFileEntry(
                        relativePath: childRel,
                        name: name,
                        isDirectory: false,
                        size: Int64(ent.size),
                        modifiedAt: Date(timeIntervalSince1970: TimeInterval(ent.mtime.tv_sec)),
                        allocatedSize: alloc
                    ))
                }
            }
            nfs_closedir(nfs, dir)

            for sub in subdirs {
                try walk(relDir: sub, depth: depth + 1)
            }
        }

        try walk(relDir: "", depth: 0)
        return collected
    }

    static func readSmallFile(_ config: NFSConfig, relativePath: String, maxBytes: Int = 20 * 1024 * 1024) throws -> Data {
        let handle = try NFSReadHandle(config: config, relativePath: relativePath)
        defer { handle.close() }
        let len = min(Int(handle.fileSize), maxBytes)
        return try handle.pread(offset: 0, length: len)
    }
}
