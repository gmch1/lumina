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
}

enum SMBError: LocalizedError {
    case contextInitFailed
    case connectFailed(String)
    case openDirFailed(String, String)
    case openFileFailed(String, String)
    case readFailed(String)

    var errorDescription: String? {
        switch self {
        case .contextInitFailed:
            return "无法初始化 SMB2 客户端上下文"
        case .connectFailed(let msg):
            return "连接 SMB 共享失败：\(msg)"
        case .openDirFailed(let path, let msg):
            return "打开目录失败 (\(path))：\(msg)"
        case .openFileFailed(let path, let msg):
            return "打开文件失败 (\(path))：\(msg)"
        case .readFailed(let msg):
            return "读取 SMB 数据失败：\(msg)"
        }
    }
}

/// Pure user-space SMB2/SMB3 file reader backed by libsmb2.
/// Never mounts anything to /Volumes or Finder.
final class SMBReadHandle {
    private var ctx: OpaquePointer?
    private var fh: OpaquePointer?
    let fileSize: Int64
    private let maxReadSize: UInt32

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
        let negotiatedMax = smb2_get_max_read_size(smb)
        self.maxReadSize = negotiatedMax > 0 ? min(negotiatedMax, 1_048_576) : 65_536
    }

    func pread(offset: UInt64, length: Int) throws -> Data {
        guard let ctx, let fh, length > 0 else { return Data() }
        var result = Data()
        result.reserveCapacity(length)

        var currentOffset = offset
        var remaining = length
        var chunk = [UInt8](repeating: 0, count: min(length, Int(maxReadSize)))

        while remaining > 0 {
            let toRead = UInt32(min(remaining, chunk.count))
            let bytesRead: Int32 = chunk.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                return smb2_pread(ctx, fh, base, toRead, currentOffset)
            }
            if bytesRead < 0 {
                throw SMBError.readFailed(SMBClient.lastError(ctx))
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
            smb2_close(ctx, fh)
            self.fh = nil
        }
        if let ctx {
            smb2_disconnect_share(ctx)
            smb2_destroy_context(ctx)
            self.ctx = nil
        }
    }

    deinit {
        close()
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
    static func listFilesRecursive(_ config: SMBConfig, maxDepth: Int = 6) throws -> [SMBFileEntry] {
        let smb = try connect(config)
        defer {
            smb2_disconnect_share(smb)
            smb2_destroy_context(smb)
        }

        var collected: [SMBFileEntry] = []

        func walk(relDir: String, depth: Int) {
            guard depth <= maxDepth else { return }
            let fullDir = normalizeSharePath(subpath: config.subpath, relativePath: relDir)
            guard let dir = smb2_opendir(smb, fullDir) else {
                return
            }

            var subdirs: [String] = []
            while let entPtr = smb2_readdir(smb, dir) {
                let ent = entPtr.pointee
                guard let namePtr = ent.name else { continue }
                let name = String(cString: namePtr)
                if name == "." || name == ".." || name.hasPrefix("._") || name == ".DS_Store" || name == "@eaDir" || name == "#recycle" {
                    continue
                }
                let childRel = relDir.isEmpty ? name : "\(relDir)/\(name)"
                let isDir = ent.st.smb2_type == SMB2_TYPE_DIRECTORY
                if isDir {
                    subdirs.append(childRel)
                } else if ent.st.smb2_type == SMB2_TYPE_FILE {
                    let modDate = Date(timeIntervalSince1970: TimeInterval(ent.st.smb2_mtime))
                    collected.append(
                        SMBFileEntry(
                            relativePath: childRel,
                            name: name,
                            isDirectory: false,
                            size: Int64(ent.st.smb2_size),
                            modifiedAt: modDate
                        )
                    )
                }
            }
            smb2_closedir(smb, dir)

            for sub in subdirs {
                walk(relDir: sub, depth: depth + 1)
            }
        }

        walk(relDir: "", depth: 0)
        return collected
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
}
