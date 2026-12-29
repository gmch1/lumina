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
    case deleteFailed(String, String)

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
        case .deleteFailed(let path, let msg):
            return ProtocolErrorTranslator.translateNFS(msg, context: "删除 NFS 文件失败 (\(path))")
        }
    }
}

/// Pure user-space NFSv3 / NFSv4 file reader backed by `libnfs` with async pipelined reads.
/// Never mounts anything to `/Volumes` or Finder.
final class NFSReadHandle {
    private var ctx: OpaquePointer?
    private var fh: OpaquePointer?
    let fileSize: Int64
    let allocatedSize: Int64?
    private let maxReadSize: Int
    private(set) var isHealthy: Bool = true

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

    private final class AsyncNFSReadState {
        var results: [Int32]
        var inFlight: Int = 0
        var firstError: Int32 = 0
        var firstErrorMsg: String?

        init(sliceCount: Int) {
            self.results = Array(repeating: -1, count: sliceCount)
        }
    }

    private final class NFSSliceBox {
        let state: AsyncNFSReadState
        let index: Int
        init(state: AsyncNFSReadState, index: Int) {
            self.state = state
            self.index = index
        }
    }

    func pread(offset: UInt64, length: Int) throws -> Data {
        guard length > 0 else { return Data() }
        guard let ctx, let fh, isHealthy else {
            throw NFSError.readFailed("NFS 连接已失效")
        }
        let fileEnd = UInt64(max(0, fileSize))
        guard offset < fileEnd else { return Data() }
        let clampedLen = Int(min(UInt64(length), fileEnd - offset))
        guard clampedLen > 0 else { return Data() }

        let sliceLimit = max(4096, maxReadSize)
        if clampedLen <= sliceLimit {
            var data = Data(count: clampedLen)
            let bytesRead: Int32 = data.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return nfs_pread(ctx, fh, base, clampedLen, offset)
            }
            if bytesRead < 0 {
                isHealthy = false
                throw NFSError.readFailed(NFSClient.lastError(ctx))
            }
            if Int(bytesRead) < clampedLen {
                data.count = Int(bytesRead)
            }
            return data
        }

        // High-throughput async pipelined NFS READ (up to 4 concurrent RPCs in flight!)
        return try preadPipelined(ctx: ctx, fh: fh, offset: offset, length: clampedLen, sliceSize: sliceLimit)
    }

    private func preadPipelined(
        ctx: OpaquePointer,
        fh: OpaquePointer,
        offset: UInt64,
        length: Int,
        sliceSize: Int
    ) throws -> Data {
        let sliceCount = (length + sliceSize - 1) / sliceSize
        let maxInFlight = 8
        var buffer = Data(count: length)
        let state = AsyncNFSReadState(sliceCount: sliceCount)
        var serviceError: NFSError?
        let deadline = Date().addingTimeInterval(15.0)

        buffer.withUnsafeMutableBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress else {
                serviceError = NFSError.readFailed("内存缓冲区初始化失败")
                return
            }

            var nextSlice = 0

            func enqueueWindow() -> Bool {
                while state.inFlight < maxInFlight && nextSlice < sliceCount && state.firstError == 0 {
                    let idx = nextSlice
                    let relOff = idx * sliceSize
                    let count = min(sliceSize, length - relOff)
                    let fileOff = offset + UInt64(relOff)
                    let box = NFSSliceBox(state: state, index: idx)
                    let opaque = Unmanaged.passRetained(box).toOpaque()

                    let rc = nfs_pread_async(
                        ctx,
                        fh,
                        basePtr.advanced(by: relOff),
                        count,
                        fileOff,
                        { err, _, data, priv in
                            guard let priv else { return }
                            let b = Unmanaged<NFSSliceBox>.fromOpaque(priv).takeRetainedValue()
                            b.state.inFlight -= 1
                            b.state.results[b.index] = err
                            if err < 0 && b.state.firstError == 0 {
                                b.state.firstError = err
                                if let data {
                                    b.state.firstErrorMsg = String(cString: data.assumingMemoryBound(to: CChar.self))
                                }
                            }
                        },
                        opaque
                    )
                    if rc != 0 {
                        Unmanaged<NFSSliceBox>.fromOpaque(opaque).release()
                        isHealthy = false
                        serviceError = NFSError.readFailed(NFSClient.lastError(ctx))
                        return false
                    }
                    state.inFlight += 1
                    nextSlice += 1
                }
                return true
            }

            defer {
                // CRITICAL: If exiting while async RPCs are still in flight, synchronously destroy `ctx`
                // BEFORE `buffer` unpins/frees so libnfs can NEVER write delayed replies into freed memory!
                if state.inFlight > 0 {
                    isHealthy = false
                    nfs_destroy_context(ctx)
                    self.ctx = nil
                    self.fh = nil
                }
            }

            guard enqueueWindow() else { return }

            while state.inFlight > 0 {
                if Date() >= deadline {
                    isHealthy = false
                    serviceError = NFSError.readFailed("NFS 读取超时")
                    return
                }
                let fd = nfs_get_fd(ctx)
                if fd < 0 {
                    isHealthy = false
                    serviceError = NFSError.readFailed("NFS 连接已断开")
                    return
                }
                var pfd = pollfd(fd: fd, events: Int16(nfs_which_events(ctx)), revents: 0)
                // libnfs requires periodic `nfs_service(ctx, 0)` calls on poll timeout to drive internal RPC timeouts!
                let prc = Darwin.poll(&pfd, 1, 250)
                if prc < 0 {
                    if errno == EINTR { continue }
                    isHealthy = false
                    serviceError = NFSError.readFailed("NFS poll 错误 (errno=\(errno))")
                    return
                }
                let revents: Int32 = prc == 0 ? 0 : Int32(pfd.revents)
                if nfs_service(ctx, revents) < 0 {
                    isHealthy = false
                    serviceError = NFSError.readFailed(NFSClient.lastError(ctx))
                    return
                }
                if state.firstError == 0 {
                    if !enqueueWindow() { return }
                }
            }
        }

        if let serviceError {
            throw serviceError
        }
        if state.firstError < 0 {
            isHealthy = false
            throw NFSError.readFailed(state.firstErrorMsg ?? "NFS 读取错误 (\(state.firstError))")
        }

        var totalBytes = 0
        for idx in 0..<sliceCount {
            let r = Int(state.results[idx])
            if r <= 0 { break }
            totalBytes += r
            let expected = min(sliceSize, length - idx * sliceSize)
            if r < expected { break }
        }
        if totalBytes < length {
            buffer.count = totalBytes
        }
        return buffer
    }

    private let closeLock = NSLock()
    private static let closeQueue = DispatchQueue(label: "com.lumina.nfs.close", qos: .utility, attributes: .concurrent)

    func close(nonBlocking: Bool = false) {
        closeLock.lock()
        guard let context = ctx else { closeLock.unlock(); return }
        let file = fh
        let healthy = isHealthy
        ctx = nil
        fh = nil
        closeLock.unlock()

        let dispose = {
            if healthy {
                if let file { _ = nfs_close(context, file) }
                _ = nfs_umount(context)
            }
            nfs_destroy_context(context)
        }
        if nonBlocking { Self.closeQueue.async(execute: dispose) } else { dispose() }
    }

    deinit {
        close(nonBlocking: true)
    }
}

final class NFSFileByteReader: RandomAccessByteReader {
    private let handle: NFSReadHandle
    var totalSize: Int64 { handle.fileSize }
    var allocatedSize: Int64? { handle.allocatedSize }
    var isHealthy: Bool { handle.isHealthy }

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

    /// Caches negotiated NFS version (3 vs 4) per export so NFSv4-only NASes don't waste a v3 mount attempt every time.
    private static let versionCacheLock = NSLock()
    private static var negotiatedVersionCache: [String: Int32] = [:]

    static func clearVersionCache() {
        versionCacheLock.lock()
        negotiatedVersionCache.removeAll()
        versionCacheLock.unlock()
    }

    private static func versionCacheKey(_ config: NFSConfig) -> String {
        "\(config.host):\(config.port)|\(config.exportPath)"
    }

    static func cachedVersion(for config: NFSConfig) -> Int32? {
        versionCacheLock.lock()
        defer { versionCacheLock.unlock() }
        return negotiatedVersionCache[versionCacheKey(config)]
    }

    static func setCachedVersion(_ ver: Int32?, for config: NFSConfig) {
        let key = versionCacheKey(config)
        versionCacheLock.lock()
        if let ver {
            negotiatedVersionCache[key] = ver
        } else {
            negotiatedVersionCache.removeValue(forKey: key)
        }
        versionCacheLock.unlock()
    }

    static func connect(_ config: NFSConfig) throws -> OpaquePointer {
        let versionsToTry: [Int32]
        let usedCachedVersion: Bool
        if let pref = config.preferredVersion {
            versionsToTry = [Int32(pref)]
            usedCachedVersion = false
        } else if let cached = cachedVersion(for: config) {
            let other: Int32 = cached == 3 ? 4 : 3
            versionsToTry = [cached, other]
            usedCachedVersion = true
        } else {
            versionsToTry = [3, 4]
            usedCachedVersion = false
        }

        var lastErrMsg = "无法连接"
        for (idx, ver) in versionsToTry.enumerated() {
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
                if config.preferredVersion == nil {
                    setCachedVersion(ver, for: config)
                }
                return nfs
            }
            if usedCachedVersion && idx == 0 {
                // Evict stale cached version if the NAS switched protocol
                setCachedVersion(nil, for: config)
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

    static func listDirectory(_ config: NFSConfig, relativeDir: String) throws -> [MediaFileEntry] {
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

        var entries: [MediaFileEntry] = []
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
            entries.append(MediaFileEntry(
                relativePath: rel,
                name: name,
                isDirectory: isDir,
                size: Int64(ent.size),
                modifiedAt: Date(timeIntervalSince1970: TimeInterval(ent.mtime.tv_sec))
            ))
        }
        return entries
    }

    static func listFilesRecursive(_ config: NFSConfig, maxDepth: Int = RemoteDirectoryWalk.depthLimit, onSkipped: ((String) -> Void)? = nil) throws -> [MediaFileEntry] {
        let nfs = try connect(config)
        defer {
            nfs_umount(nfs)
            nfs_destroy_context(nfs)
        }

        return try RemoteDirectoryWalk.collect(maxDepth: maxDepth, onSkipped: onSkipped) { relDir in
            let fullDir = normalizeNFSPath(subpath: config.subpath, relativePath: relDir)
            var dir: OpaquePointer?
            let rc = nfs_opendir(nfs, fullDir, &dir)
            if !relDir.isEmpty && (rc == -EACCES || rc == -EPERM) { throw CocoaError(.fileReadNoPermission) }
            guard rc == 0, let dir else {
                throw NFSError.openDirFailed(fullDir, lastError(nfs))
            }
            defer { nfs_closedir(nfs, dir) }
            var collected: [MediaFileEntry] = []
            var subdirs: [String] = []
            while let entPtr = nfs_readdir(nfs, dir) {
                try Task.checkCancellation()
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
                    collected.append(MediaFileEntry(
                        relativePath: childRel,
                        name: name,
                        isDirectory: false,
                        size: Int64(ent.size),
                        modifiedAt: Date(timeIntervalSince1970: TimeInterval(ent.mtime.tv_sec)),
                        allocatedSize: alloc
                    ))
                }
            }
            return (subdirs, collected)
        }
    }

    static func readSmallFile(_ config: NFSConfig, relativePath: String, maxBytes: Int = 20 * 1024 * 1024) throws -> Data {
        let handle = try NFSReadHandle(config: config, relativePath: relativePath)
        defer { handle.close() }
        let len = min(Int(handle.fileSize), maxBytes)
        return try handle.pread(offset: 0, length: len)
    }

    /// Permanently deletes a single file over NFSv3/v4 (`nfs_unlink`, idempotent on `ENOENT`).
    static func deleteFile(_ config: NFSConfig, relativePath: String) throws {
        let safeRel = try RemoteSourceAccess.validateRelativeFilePath(relativePath)
        let nfs = try connect(config)
        defer {
            nfs_umount(nfs)
            nfs_destroy_context(nfs)
        }
        let fullPath = normalizeNFSPath(subpath: config.subpath, relativePath: safeRel)
        guard fullPath != "/" else {
            throw NFSError.deleteFailed(relativePath, "文件路径无效")
        }
        let rc = nfs_unlink(nfs, fullPath)
        if rc == 0 || rc == -ENOENT { return }
        let msg = lastError(nfs)
        let lower = msg.lowercased()
        if lower.contains("no such file") || lower.contains("nfs3err_noent") || lower.contains("nfs4err_noent") {
            return
        }
        throw NFSError.deleteFailed(fullPath, msg)
    }
}
