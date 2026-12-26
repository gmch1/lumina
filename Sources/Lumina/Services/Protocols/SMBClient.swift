import Foundation
import CLibSMB2

struct SMBConfig: Sendable {
    let host: String
    let port: Int
    let share: String
    let subpath: String
    let username: String?
    let password: String?

    var serverEndpoint: String {
        port == 445 ? host : "\(host):\(port)"
    }
}

struct SMBFileEntry: Sendable {
    let relativePath: String
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modifiedAt: Date
    let allocatedSize: Int64?
    let isSparse: Bool

    init(
        relativePath: String,
        name: String,
        isDirectory: Bool,
        size: Int64,
        modifiedAt: Date,
        allocatedSize: Int64? = nil,
        isSparse: Bool = false
    ) {
        self.relativePath = relativePath
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
        self.allocatedSize = allocatedSize
        self.isSparse = isSparse
    }
}

enum SMBError: LocalizedError {
    case contextInitFailed
    case connectFailed(String)
    case openDirFailed(String, String)
    case openFileFailed(String, String)
    case readFailed(String)
    case deleteFailed(String, String)

    var errorDescription: String? {
        switch self {
        case .contextInitFailed:
            return "无法初始化 SMB2 客户端上下文"
        case .connectFailed(let msg):
            return ProtocolErrorTranslator.translateSMB(msg, context: "连接 SMB 共享失败")
        case .openDirFailed(let path, let msg):
            let friendly = ProtocolErrorTranslator.translateSMB(msg, context: "打开目录失败")
            return path.isEmpty ? friendly : "\(friendly)（目录：\(path)）"
        case .openFileFailed(let path, let msg):
            return ProtocolErrorTranslator.translateSMB(msg, context: "打开文件失败 (\(path))")
        case .readFailed(let msg):
            return ProtocolErrorTranslator.translateSMB(msg, context: "读取 SMB 数据失败")
        case .deleteFailed(let path, let msg):
            return ProtocolErrorTranslator.translateSMB(msg, context: "删除 SMB 文件失败 (\(path))")
        }
    }
}

/// Pure user-space SMB2/SMB3 file reader backed by libsmb2.
/// Never mounts anything to /Volumes or Finder.
final class SMBReadHandle {
    private var ctx: OpaquePointer?
    private var fh: OpaquePointer?
    let fileSize: Int64
    let isSparseAttribute: Bool
    let maxReadSize: UInt32
    private(set) var isHealthy: Bool = true

    init(config: SMBConfig, relativePath: String) throws {
        guard let smb = smb2_init_context() else {
            throw SMBError.contextInitFailed
        }

        smb2_set_timeout(smb, 15)
        smb2_set_authentication(smb, Int32(SMB2_SEC_NTLMSSP.rawValue))
        smb2_set_security_mode(smb, UInt16(SMB2_NEGOTIATE_SIGNING_ENABLED))

        let user = (config.username?.isEmpty == false) ? config.username! : "guest"
        smb2_set_user(smb, user)
        if let pass = config.password, !pass.isEmpty {
            smb2_set_password(smb, pass)
        }

        let rc = smb2_connect_share(smb, config.serverEndpoint, config.share, user)
        if rc != 0 {
            let msg = SMBClient.lastError(smb)
            smb2_destroy_context(smb)
            throw SMBError.connectFailed(msg)
        }

        let normalized = SMBClient.normalizeSharePath(subpath: config.subpath, relativePath: relativePath)
        guard let handle = smb2_open(smb, normalized, O_RDONLY) else {
            let msg = SMBClient.lastError(smb)
            smb2_disconnect_share(smb)
            smb2_destroy_context(smb)
            throw SMBError.openFileFailed(normalized, msg)
        }

        var st = smb2_stat_64()
        if smb2_fstat(smb, handle, &st) != 0 {
            let msg = SMBClient.lastError(smb)
            smb2_close(smb, handle)
            smb2_disconnect_share(smb)
            smb2_destroy_context(smb)
            throw SMBError.openFileFailed(normalized, msg)
        }

        self.ctx = smb
        self.fh = handle
        self.fileSize = Int64(st.smb2_size)
        self.isSparseAttribute = (st.smb2_attributes & UInt32(SMB2_FILE_ATTRIBUTE_SPARSE_FILE)) != 0
        let negotiatedMax = smb2_get_max_read_size(smb)
        self.maxReadSize = negotiatedMax > 0 ? min(negotiatedMax, 1_048_576) : 65_536
    }

    /// Queries SMB2 `FILE_STANDARD_INFORMATION` on this already-open handle to obtain exact
    /// on-disk `allocation_size` (the exact number macOS Finder shows as "磁盘上的 XXX MB" for sparse BT files).
    func queryAllocatedSize() -> Int64? {
        guard let ctx, let fh, isHealthy, let fileIdPtr = smb2_get_file_id(fh) else {
            return nil
        }

        final class QueryInfoState {
            var done = false
            var allocationSize: Int64?
        }

        var req = smb2_query_info_request()
        req.info_type = UInt8(SMB2_0_INFO_FILE)
        req.file_info_class = UInt8(SMB2_FILE_STANDARD_INFORMATION)
        req.output_buffer_length = 24
        req.file_id = fileIdPtr.pointee

        let state = QueryInfoState()
        let opaque = Unmanaged.passRetained(state).toOpaque()

        guard let pdu = smb2_cmd_query_info_async(
            ctx,
            &req,
            { smbCtx, status, commandData, cbData in
                guard let cbData else { return }
                let st = Unmanaged<QueryInfoState>.fromOpaque(cbData).takeRetainedValue()
                defer { st.done = true }
                guard status == 0, let commandData else { return }
                let reply = commandData.assumingMemoryBound(to: smb2_query_info_reply.self).pointee
                guard let outBuf = reply.output_buffer else { return }
                let stdInfo = outBuf.assumingMemoryBound(to: smb2_file_standard_info.self).pointee
                st.allocationSize = Int64(bitPattern: stdInfo.allocation_size)
                if let smbCtx {
                    smb2_free_data(smbCtx, outBuf)
                }
            },
            opaque
        ) else {
            Unmanaged<QueryInfoState>.fromOpaque(opaque).release()
            return nil
        }

        smb2_queue_pdu(ctx, pdu)

        var iterations = 0
        while !state.done && iterations < 50 {
            iterations += 1
            let fd = smb2_get_fd(ctx)
            if fd < 0 {
                isHealthy = false
                break
            }
            var pfd = pollfd(fd: fd, events: Int16(smb2_which_events(ctx)), revents: 0)
            let prc = Darwin.poll(&pfd, 1, 3_000)
            if prc < 0 {
                if errno == EINTR { continue }
                isHealthy = false
                break
            }
            if prc == 0 {
                isHealthy = false
                break
            }
            if smb2_service(ctx, Int32(pfd.revents)) < 0 {
                isHealthy = false
                break
            }
        }
        return state.allocationSize
    }

    func pread(offset: UInt64, length: Int) throws -> Data {
        guard length > 0 else { return Data() }
        guard let ctx, let fh, isHealthy else {
            throw SMBError.readFailed("SMB2 连接已失效")
        }
        let fileEnd = UInt64(max(0, fileSize))
        guard offset < fileEnd else { return Data() }
        let clampedLen = Int(min(UInt64(length), fileEnd - offset))
        guard clampedLen > 0 else { return Data() }

        let sliceLimit = max(65_536, Int(maxReadSize))
        // Fast path: single SMB2 PDU fits in one request (use async pipelining for multi-slice reads!)
        if clampedLen <= sliceLimit {
            return try preadSingle(ctx: ctx, fh: fh, offset: offset, length: clampedLen)
        }

        // High-throughput multi-credit pipelined async read (up to 8 concurrent SMB2 READs in flight!)
        return try preadPipelined(ctx: ctx, fh: fh, offset: offset, length: clampedLen, sliceSize: sliceLimit)
    }

    private func preadSingle(ctx: OpaquePointer, fh: OpaquePointer, offset: UInt64, length: Int) throws -> Data {
        var data = Data(count: length)
        let bytesRead: Int32 = data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return -1
            }
            return smb2_pread(ctx, fh, base, UInt32(length), offset)
        }
        if bytesRead < 0 {
            isHealthy = false
            throw SMBError.readFailed(SMBClient.lastError(ctx))
        }
        if Int(bytesRead) < length {
            data.count = Int(bytesRead)
        }
        return data
    }

    private final class AsyncPipelineState {
        var results: [Int32]
        var inFlight: Int = 0
        var firstError: Int32 = 0

        init(sliceCount: Int) {
            self.results = Array(repeating: -1, count: sliceCount)
        }
    }

    private final class SliceCallbackBox {
        let state: AsyncPipelineState
        let index: Int
        init(state: AsyncPipelineState, index: Int) {
            self.state = state
            self.index = index
        }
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
        let state = AsyncPipelineState(sliceCount: sliceCount)

        var serviceError: SMBError?

        buffer.withUnsafeMutableBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                serviceError = SMBError.readFailed("内存缓冲区初始化失败")
                return
            }

            var nextSlice = 0

            func enqueueUpToWindow() -> Bool {
                while state.inFlight < maxInFlight && nextSlice < sliceCount && state.firstError == 0 {
                    let idx = nextSlice
                    let relOff = idx * sliceSize
                    let count = min(sliceSize, length - relOff)
                    let fileOff = offset + UInt64(relOff)
                    let tag = SliceCallbackBox(state: state, index: idx)
                    let opaqueTag = Unmanaged.passRetained(tag).toOpaque()

                    let rc = smb2_pread_async(
                        ctx,
                        fh,
                        basePtr.advanced(by: relOff),
                        UInt32(count),
                        fileOff,
                        { _, status, _, cbData in
                            guard let cbData else { return }
                            let box = Unmanaged<SliceCallbackBox>.fromOpaque(cbData).takeRetainedValue()
                            box.state.inFlight -= 1
                            box.state.results[box.index] = status
                            if status < 0 && box.state.firstError == 0 {
                                box.state.firstError = status
                            }
                        },
                        opaqueTag
                    )
                    if rc != 0 {
                        Unmanaged<SliceCallbackBox>.fromOpaque(opaqueTag).release()
                        isHealthy = false
                        serviceError = SMBError.readFailed(SMBClient.lastError(ctx))
                        return false
                    }
                    state.inFlight += 1
                    nextSlice += 1
                }
                return true
            }

            defer {
                // CRITICAL: If exiting while async READ PDUs are still in flight, destroy the SMB2 context
                // BEFORE `buffer` is unpinned/freed so libsmb2 aborts pending PDUs synchronously and can NEVER
                // write delayed NAS replies into freed heap memory (prevents heap UAF / SIGSEGV).
                if state.inFlight > 0 {
                    isHealthy = false
                    smb2_destroy_context(ctx)
                    self.ctx = nil
                    self.fh = nil
                }
            }

            if !enqueueUpToWindow() {
                return
            }

            while state.inFlight > 0 {
                let fd = smb2_get_fd(ctx)
                if fd < 0 {
                    isHealthy = false
                    serviceError = SMBError.readFailed("SMB2 连接已断开")
                    return
                }
                var pfd = pollfd(fd: fd, events: Int16(smb2_which_events(ctx)), revents: 0)
                let prc = Darwin.poll(&pfd, 1, 15_000)
                if prc < 0 {
                    if errno == EINTR { continue }
                    isHealthy = false
                    serviceError = SMBError.readFailed("SMB2 poll 错误 (errno=\(errno))")
                    return
                }
                if prc == 0 {
                    isHealthy = false
                    serviceError = SMBError.readFailed("SMB2 读取超时")
                    return
                }
                if smb2_service(ctx, Int32(pfd.revents)) < 0 {
                    isHealthy = false
                    serviceError = SMBError.readFailed(SMBClient.lastError(ctx))
                    return
                }
                if state.firstError == 0 {
                    if !enqueueUpToWindow() { return }
                }
            }
        }

        if let serviceError {
            throw serviceError
        }
        if state.firstError < 0 {
            isHealthy = false
            throw SMBError.readFailed(SMBClient.lastError(ctx))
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

    /// Fires multiple scattered fixed-size reads (e.g. 17 × 4 KB zero-hole completeness checks)
    /// in a single pipelined SMB2 async poll loop (1-2 RTTs instead of 17 serial RTTs!).
    /// Uses a single contiguous pinned slab so C pointers stay valid for the entire async poll loop.
    func preadBatch(offsets: [UInt64], length: Int) -> [Data?] {
        guard let ctx, let fh, length > 0, isHealthy, !offsets.isEmpty else {
            return Array(repeating: nil, count: offsets.count)
        }
        let fileEnd = UInt64(max(0, fileSize))
        let sliceLimit = min(length, Int(maxReadSize))
        return preadBatchFlatSlab(ctx: ctx, fh: fh, offsets: offsets, fileEnd: fileEnd, sliceLimit: sliceLimit, maxInFlight: 8)
    }

    private func preadBatchFlatSlab(
        ctx: OpaquePointer,
        fh: OpaquePointer,
        offsets: [UInt64],
        fileEnd: UInt64,
        sliceLimit: Int,
        maxInFlight: Int
    ) -> [Data?] {
        var lengths: [Int] = []
        var slabOffsets: [Int] = []
        var totalSlabBytes = 0
        lengths.reserveCapacity(offsets.count)
        slabOffsets.reserveCapacity(offsets.count)

        for off in offsets {
            slabOffsets.append(totalSlabBytes)
            if off < fileEnd {
                let c = Int(min(UInt64(sliceLimit), fileEnd - off))
                lengths.append(max(0, c))
                totalSlabBytes += max(0, c)
            } else {
                lengths.append(0)
            }
        }
        guard totalSlabBytes > 0 else {
            return Array(repeating: nil, count: offsets.count)
        }

        let validIndices = lengths.indices.filter { lengths[$0] > 0 }
        var slab = [UInt8](repeating: 0, count: totalSlabBytes)
        let state = AsyncPipelineState(sliceCount: offsets.count)

        slab.withUnsafeMutableBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var nextPos = 0

            func enqueueWindow() -> Bool {
                while state.inFlight < maxInFlight && nextPos < validIndices.count && state.firstError == 0 {
                    let idx = validIndices[nextPos]
                    nextPos += 1
                    let count = lengths[idx]
                    let dstPtr = basePtr.advanced(by: slabOffsets[idx])
                    let tag = SliceCallbackBox(state: state, index: idx)
                    let opaqueTag = Unmanaged.passRetained(tag).toOpaque()

                    let rc = smb2_pread_async(
                        ctx,
                        fh,
                        dstPtr,
                        UInt32(count),
                        offsets[idx],
                        { _, status, _, cbData in
                            guard let cbData else { return }
                            let box = Unmanaged<SliceCallbackBox>.fromOpaque(cbData).takeRetainedValue()
                            box.state.inFlight -= 1
                            box.state.results[box.index] = status
                            if status < 0 && box.state.firstError == 0 {
                                box.state.firstError = status
                            }
                        },
                        opaqueTag
                    )
                    if rc != 0 {
                        Unmanaged<SliceCallbackBox>.fromOpaque(opaqueTag).release()
                        isHealthy = false
                        return false
                    }
                    state.inFlight += 1
                }
                return true
            }

            defer {
                // CRITICAL: Abort any pending async READ PDUs synchronously while `slab` is still pinned!
                if state.inFlight > 0 {
                    isHealthy = false
                    smb2_destroy_context(ctx)
                    self.ctx = nil
                    self.fh = nil
                }
            }

            guard enqueueWindow() else { return }
            while state.inFlight > 0 {
                let fd = smb2_get_fd(ctx)
                if fd < 0 { isHealthy = false; return }
                var pfd = pollfd(fd: fd, events: Int16(smb2_which_events(ctx)), revents: 0)
                let prc = Darwin.poll(&pfd, 1, 10_000)
                if prc < 0 {
                    if errno == EINTR { continue }
                    isHealthy = false
                    return
                }
                if prc == 0 {
                    isHealthy = false
                    return
                }
                if smb2_service(ctx, Int32(pfd.revents)) < 0 {
                    isHealthy = false
                    return
                }
                if state.firstError == 0 {
                    if !enqueueWindow() { return }
                }
            }
        }

        if state.firstError < 0 {
            isHealthy = false
        }

        return offsets.indices.map { idx in
            let r = Int(state.results[idx])
            guard r > 0, lengths[idx] > 0 else { return nil }
            let start = slabOffsets[idx]
            let end = min(start + r, start + lengths[idx])
            return Data(slab[start..<end])
        }
    }

    private static let asyncCloseQueue = DispatchQueue(label: "com.lumina.smb.asyncClose", qos: .utility, attributes: .concurrent)
    private let closeLock = NSLock()

    /// Closes this SMB handle without blocking the caller when the handle is unhealthy or expired.
    /// For expired/evicted idle handles, tears down the socket off the caller's critical path (avoids up to 15s stalls!).
    func close(nonBlocking: Bool = false) {
        closeLock.lock()
        guard let c = ctx else {
            closeLock.unlock()
            return
        }
        let f = fh
        let healthy = isHealthy
        self.ctx = nil
        self.fh = nil
        closeLock.unlock()

        if !healthy {
            // Unhealthy/timed-out socket: skip blocking synchronous SMB2 CLOSE/DISCONNECT roundtrips immediately
            smb2_destroy_context(c)
            return
        }
        if nonBlocking {
            Self.asyncCloseQueue.async {
                if let f { smb2_close(c, f) }
                smb2_disconnect_share(c)
                smb2_destroy_context(c)
            }
        } else {
            if let f { smb2_close(c, f) }
            smb2_disconnect_share(c)
            smb2_destroy_context(c)
        }
    }

    deinit {
        close(nonBlocking: true)
    }
}

enum SMBClient {
    static func lastError(_ ctx: OpaquePointer) -> String {
        if let cStr = smb2_get_error(ctx) {
            return String(cString: cStr)
        }
        return "未知错误"
    }

    static func normalizeSharePath(subpath: String, relativePath: String) -> String {
        let parts = [subpath, relativePath]
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/\\")) }
            .filter { !$0.isEmpty }
        return parts.joined(separator: "/")
    }

    private static func connect(_ config: SMBConfig) throws -> OpaquePointer {
        guard let smb = smb2_init_context() else {
            throw SMBError.contextInitFailed
        }
        smb2_set_timeout(smb, 15)
        smb2_set_authentication(smb, Int32(SMB2_SEC_NTLMSSP.rawValue))
        smb2_set_security_mode(smb, UInt16(SMB2_NEGOTIATE_SIGNING_ENABLED))

        let user = (config.username?.isEmpty == false) ? config.username! : "guest"
        smb2_set_user(smb, user)
        if let pass = config.password, !pass.isEmpty {
            smb2_set_password(smb, pass)
        }

        let rc = smb2_connect_share(smb, config.serverEndpoint, config.share, user)
        if rc != 0 {
            let msg = lastError(smb)
            smb2_destroy_context(smb)
            throw SMBError.connectFailed(msg)
        }
        return smb
    }

    static func testConnection(_ config: SMBConfig) throws -> Int {
        let smb = try connect(config)
        defer {
            smb2_disconnect_share(smb)
            smb2_destroy_context(smb)
        }
        let dirPath = config.subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        guard let dir = smb2_opendir(smb, dirPath) else {
            throw SMBError.openDirFailed(dirPath.isEmpty ? "/" : dirPath, lastError(smb))
        }
        defer { smb2_closedir(smb, dir) }

        var count = 0
        while let entry = smb2_readdir(smb, dir) {
            guard let namePtr = entry.pointee.name else { continue }
            let name = String(cString: namePtr)
            if name == "." || name == ".." { continue }
            count += 1
        }
        return count
    }

    /// Recursively enumerates all files under config.subpath (up to maxDepth).
    static func listFilesRecursive(_ config: SMBConfig, maxDepth: Int = RemoteDirectoryWalk.depthLimit, onSkipped: ((String) -> Void)? = nil) throws -> [SMBFileEntry] {
        let smb = try connect(config)
        defer {
            smb2_disconnect_share(smb)
            smb2_destroy_context(smb)
        }

        return try RemoteDirectoryWalk.collect(maxDepth: maxDepth, onSkipped: onSkipped) { relDir in
            let fullDir = normalizeSharePath(subpath: config.subpath, relativePath: relDir)
            guard let dir = smb2_opendir(smb, fullDir) else {
                let message = lastError(smb)
                if !relDir.isEmpty && ["status_access_denied", "0xc0000022", "permission denied", "access denied"]
                    .contains(where: { message.lowercased().contains($0) }) {
                    throw CocoaError(.fileReadNoPermission)
                }
                throw SMBError.openDirFailed(fullDir, message)
            }
            defer { smb2_closedir(smb, dir) }
            var collected: [SMBFileEntry] = []
            var subdirs: [String] = []
            while let entPtr = smb2_readdir(smb, dir) {
                try Task.checkCancellation()
                let ent = entPtr.pointee
                guard let namePtr = ent.name else { continue }
                let name = String(cString: namePtr)
                if name == "." || name == ".." || name.hasPrefix("._") || name == ".DS_Store" || DownloadCompletenessDetector.isIgnoredDirectory(name) {
                    continue
                }
                let childRel = relDir.isEmpty ? name : "\(relDir)/\(name)"
                let isDir = ent.st.smb2_type == SMB2_TYPE_DIRECTORY
                if isDir {
                    subdirs.append(childRel)
                } else if ent.st.smb2_type == SMB2_TYPE_FILE {
                    let modDate = Date(timeIntervalSince1970: TimeInterval(ent.st.smb2_mtime))
                    let isSparse = (ent.st.smb2_attributes & UInt32(SMB2_FILE_ATTRIBUTE_SPARSE_FILE)) != 0
                    collected.append(
                        SMBFileEntry(
                            relativePath: childRel,
                            name: name,
                            isDirectory: false,
                            size: Int64(ent.st.smb2_size),
                            modifiedAt: modDate,
                            allocatedSize: nil,
                            isSparse: isSparse
                        )
                    )
                }
            }
            return (subdirs, collected)
        }
    }

    /// Lists files in a specific directory (non-recursive), useful for finding sidecar subtitles.
    static func listDirectory(_ config: SMBConfig, relativeDir: String) throws -> [SMBFileEntry] {
        let smb = try connect(config)
        defer {
            smb2_disconnect_share(smb)
            smb2_destroy_context(smb)
        }
        let fullDir = normalizeSharePath(subpath: config.subpath, relativePath: relativeDir)
        guard let dir = smb2_opendir(smb, fullDir) else {
            throw SMBError.openDirFailed(fullDir, lastError(smb))
        }
        defer { smb2_closedir(smb, dir) }

        var entries: [SMBFileEntry] = []
        while let entPtr = smb2_readdir(smb, dir) {
            let ent = entPtr.pointee
            guard let namePtr = ent.name else { continue }
            let name = String(cString: namePtr)
            if name == "." || name == ".." || name.hasPrefix("._") { continue }
            let rel = relativeDir.isEmpty ? name : "\(relativeDir)/\(name)"
            entries.append(
                SMBFileEntry(
                    relativePath: rel,
                    name: name,
                    isDirectory: ent.st.smb2_type == SMB2_TYPE_DIRECTORY,
                    size: Int64(ent.st.smb2_size),
                    modifiedAt: Date(timeIntervalSince1970: TimeInterval(ent.st.smb2_mtime))
                )
            )
        }
        return entries
    }

    /// Downloads a small file (such as an external .srt / .ass subtitle) into memory.
    static func readSmallFile(_ config: SMBConfig, relativePath: String, maxBytes: Int = 20 * 1024 * 1024) throws -> Data {
        let handle = try SMBReadHandle(config: config, relativePath: relativePath)
        defer { handle.close() }
        let len = min(Int(handle.fileSize), maxBytes)
        return try handle.pread(offset: 0, length: len)
    }

    /// Permanently deletes a single file on the SMB2/3 share (idempotent if already missing).
    static func deleteFile(_ config: SMBConfig, relativePath: String) throws {
        let safeRel = try RemoteSourceAccess.validateRelativeFilePath(relativePath)
        let smb = try connect(config)
        defer {
            smb2_disconnect_share(smb)
            smb2_destroy_context(smb)
        }
        let smbPath = normalizeSharePath(subpath: config.subpath, relativePath: safeRel)
        guard !smbPath.isEmpty else {
            throw SMBError.deleteFailed(relativePath, "文件路径无效")
        }
        let rc = smb2_unlink(smb, smbPath)
        if rc == 0 { return }
        let errMsg = lastError(smb)
        let lower = errMsg.lowercased()
        // Treat already-deleted file as success so orphan library entries clean up cleanly
        if rc == -ENOENT
            || lower.contains("status_object_name_not_found")
            || lower.contains("status_object_path_not_found")
            || lower.contains("0xc0000034")
            || lower.contains("0xc000003a")
            || lower.contains("no such file") {
            return
        }
        throw SMBError.deleteFailed(smbPath, errMsg)
    }
}
