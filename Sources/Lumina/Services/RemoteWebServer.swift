import Foundation
import Network
import Darwin
import IOKit.pwr_mgt

struct LocalIPv4Address: Identifiable, Hashable {
    let interfaceName: String
    let displayLabel: String
    let ip: String

    var id: String { "\(interfaceName)-\(ip)" }

    func urlString(port: UInt16) -> String {
        "http://\(ip):\(port)"
    }
}

enum NetworkInterfaceHelper {
    /// Enumerates active non-loopback IPv4 LAN addresses only (strictly `AF_INET`, excludes IPv6 and link-local 169.254.x.x).
    static func activeLANIPv4Addresses() -> [LocalIPv4Address] {
        var result: [LocalIPv4Address] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return result }
        defer { freeifaddrs(ifaddrPtr) }

        var seenIPs: Set<String> = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && isRunning && !isLoopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                // Prefer physical Wi-Fi / Ethernet interfaces; skip utun/bridge/awdl virtual tunnels unless nothing else exists
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let rc = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if rc == 0 {
                    let ip = String(cString: hostname)
                    if !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") && !seenIPs.contains(ip) {
                        seenIPs.insert(ip)
                        let isPreferred = name.hasPrefix("en")
                        if isPreferred || result.isEmpty {
                            let label: String
                            if name == "en0" {
                                label = "局域网 (Wi-Fi / 主网卡)"
                            } else if name.hasPrefix("en") {
                                label = "有线以太网 (\(name))"
                            } else {
                                label = "网络接口 (\(name))"
                            }
                            result.append(LocalIPv4Address(interfaceName: name, displayLabel: label, ip: ip))
                        }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }

        // Put physical en* interfaces first
        return result.sorted { a, b in
            let aEn = a.interfaceName.hasPrefix("en")
            let bEn = b.interfaceName.hasPrefix("en")
            if aEn != bEn { return aEn }
            return a.interfaceName < b.interfaceName
        }
    }
}

/// IPv4-only LAN Jellyfin-style Web Media Server built into Lumina.
/// - Strictly binds `0.0.0.0:<port>` (`AF_INET` / IPv4 only, zero IPv6 sockets).
/// - No login / auth required (per user design for trusted LAN use).
/// - Streams directly from Local / SMB / WebDAV / FTPS / FTP / NFS via Lumina's unified streaming bridge,
///   with live Apple Silicon VideoToolbox hardware transcoding to browser-compatible Fragmented MP4.
@MainActor
final class RemoteWebServer: ObservableObject {
    static let shared = RemoteWebServer()

    private static let enabledKey = "lumina.remote.enabled"
    private static let portKey = "lumina.remote.port"
    private static let preventSleepKey = "lumina.remote.preventSleep"
    private static let allowWebPrivateKey = "lumina.remote.allowWebPrivate"

    @Published private(set) var isRunning = false
    @Published private(set) var isPreventingSleep = false
    @Published private(set) var activePort: UInt16 = 8096
    @Published private(set) var lanAddresses: [LocalIPv4Address] = []
    @Published private(set) var lastError: String?
    @Published var configuredPort: Int {
        didSet {
            UserDefaults.standard.set(configuredPort, forKey: Self.portKey)
        }
    }
    @Published var isEnabledPreference: Bool {
        didSet {
            UserDefaults.standard.set(isEnabledPreference, forKey: Self.enabledKey)
        }
    }
    @Published var preventSystemSleep: Bool {
        didSet {
            UserDefaults.standard.set(preventSystemSleep, forKey: Self.preventSleepKey)
            syncSleepAssertion()
        }
    }
    @Published var allowWebPrivateAccess: Bool {
        didSet {
            UserDefaults.standard.set(allowWebPrivateAccess, forKey: Self.allowWebPrivateKey)
            if !allowWebPrivateAccess {
                revokeAllPrivateSessions()
            }
        }
    }

    private weak var library: LibraryManager?
    private let listenerQueue = DispatchQueue(label: "com.lumina.remote.web.listener", qos: .userInitiated)
    private var listener: NWListener?
    private let transcoderRegistry = RemoteProcessRegistry()
    private let privateTranscoderRegistry = RemoteProcessRegistry()
    private var sleepAssertionID: IOPMAssertionID = 0
    private var wasRunningBeforeSleep = false
    private var wakeResumeTask: Task<Void, Never>?
    /// In-memory per-browser-tab session tokens for Web Private Space (never persisted to disk).
    private var privateSessionTokens: Set<String> = []
    private var webPrivateDatabase: DatabaseManager?

    nonisolated private static let ffmpegPath: String = {
        for candidate in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return "ffmpeg"
    }()

    private init() {
        let savedPort = UserDefaults.standard.integer(forKey: Self.portKey)
        self.configuredPort = (1024...65535).contains(savedPort) ? savedPort : 8096
        self.isEnabledPreference = UserDefaults.standard.bool(forKey: Self.enabledKey)
        if UserDefaults.standard.object(forKey: Self.preventSleepKey) == nil {
            self.preventSystemSleep = true
        } else {
            self.preventSystemSleep = UserDefaults.standard.bool(forKey: Self.preventSleepKey)
        }
        if UserDefaults.standard.object(forKey: Self.allowWebPrivateKey) == nil {
            self.allowWebPrivateAccess = true
        } else {
            self.allowWebPrivateAccess = UserDefaults.standard.bool(forKey: Self.allowWebPrivateKey)
        }
        self.lanAddresses = NetworkInterfaceHelper.activeLANIPv4Addresses()
        // Activate macOS AC/Battery + Low Power + Lid-Close/Sleep monitoring immediately
        _ = PowerStateMonitor.shared
    }

    func attach(library: LibraryManager) {
        self.library = library
        refreshAddresses()
        // Auto-start if user previously enabled Remote Access (or via env flag for verification)
        let envEnable = ProcessInfo.processInfo.environment["LUMINA_ENABLE_REMOTE"] == "1"
        if isEnabledPreference || envEnable {
            if let envPortStr = ProcessInfo.processInfo.environment["LUMINA_REMOTE_PORT"],
               let envPort = Int(envPortStr), (1024...65535).contains(envPort) {
                configuredPort = envPort
            }
            start(port: UInt16(configuredPort))
        }
    }

    func refreshAddresses() {
        lanAddresses = NetworkInterfaceHelper.activeLANIPv4Addresses()
    }

    func setEnabled(_ enabled: Bool) {
        isEnabledPreference = enabled
        if enabled {
            let validPort = (1024...65535).contains(configuredPort) ? UInt16(configuredPort) : 8096
            start(port: validPort)
        } else {
            stop()
        }
    }

    func restartWithConfiguredPort() {
        let validPort = (1024...65535).contains(configuredPort) ? UInt16(configuredPort) : 8096
        configuredPort = Int(validPort)
        if isRunning || isEnabledPreference {
            stop()
            start(port: validPort)
        }
    }

    func start(port: UInt16) {
        stop()
        lastError = nil
        refreshAddresses()

        do {
            // Strictly IPv4-only TCP listener on 0.0.0.0:<port> (no IPv6)
            let params = NWParameters.tcp
            if let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
                ipOptions.version = .v4
            }
            params.allowLocalEndpointReuse = true
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                lastError = "无效的端口号：\(port)"
                return
            }
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.any), port: nwPort)

            let newListener = try NWListener(using: params)
            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.activePort = newListener.port?.rawValue ?? port
                        self.isRunning = true
                        self.lastError = nil
                        self.refreshAddresses()
                        self.syncSleepAssertion()
                        print("[RemoteWeb] IPv4 server listening on 0.0.0.0:\(self.activePort)")
                        fflush(stdout)
                    case .failed(let err):
                        self.isRunning = false
                        self.syncSleepAssertion()
                        self.lastError = "启动远程访问失败（端口 \(port) 可能已被占用）：\(err.localizedDescription)"
                        self.listener?.cancel()
                        self.listener = nil
                    case .cancelled:
                        self.isRunning = false
                        self.syncSleepAssertion()
                    default:
                        break
                    }
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleIncomingConnection(connection)
            }

            newListener.start(queue: listenerQueue)
            self.listener = newListener
        } catch {
            self.isRunning = false
            self.lastError = "无法绑定 IPv4 端口 \(port)：\(error.localizedDescription)"
        }
    }

    func stop() {
        wakeResumeTask?.cancel()
        wakeResumeTask = nil
        wasRunningBeforeSleep = false
        listener?.cancel()
        listener = nil
        isRunning = false
        syncSleepAssertion()
        revokeAllPrivateSessions()
        transcoderRegistry.terminateAll()
    }

    /// Reacts to AC <-> Battery or macOS Low Power Mode changes in real time.
    func handlePowerStateChanged() {
        syncSleepAssertion()
    }

    /// Invoked immediately on `NSWorkspace.willSleepNotification` (MacBook lid close or system sleep).
    /// Releases sleep assertion, stops all active transcoders, and pauses the HTTP listener cleanly so
    /// the laptop sleeps cool with zero dark-wake battery drain.
    func handleSystemWillSleep() {
        wakeResumeTask?.cancel()
        wakeResumeTask = nil
        wasRunningBeforeSleep = isRunning || isEnabledPreference
        // Release sleep assertion first so macOS can sleep with zero resistance
        releaseSleepAssertion()
        // Terminate all active normal & private ffmpeg transcoders immediately
        transcoderRegistry.terminateAll()
        privateTranscoderRegistry.terminateAll()
        // Pause listener cleanly while sleeping (user preference stays intact for wake resume)
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    /// Invoked on `NSWorkspace.didWakeNotification` (MacBook lid reopened / system awake).
    /// Waits briefly for Wi-Fi to re-associate, refreshes LAN IPv4 addresses, and resumes if enabled.
    func handleSystemDidWake() {
        let shouldResume = wasRunningBeforeSleep && isEnabledPreference
        wasRunningBeforeSleep = false
        wakeResumeTask?.cancel()
        wakeResumeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.refreshAddresses()
            if shouldResume && !self.isRunning && self.isEnabledPreference {
                let validPort = (1024...65535).contains(self.configuredPort) ? UInt16(self.configuredPort) : 8096
                self.start(port: validPort)
            } else {
                self.syncSleepAssertion()
            }
        }
    }

    /// Immediately revokes all browser Private Space sessions, kills private web transcoders, and closes web private DB handle.
    func revokeAllPrivateSessions() {
        privateSessionTokens.removeAll()
        privateTranscoderRegistry.terminateAll()
        SeekThumbnailService.shared.purgePrivateCache()
        webPrivateDatabase?.close()
        webPrivateDatabase = nil
        if !(library?.isPrivateMode ?? false) {
            PrivateSpaceManager.shared.lock()
        }
    }

    private func releaseSleepAssertion() {
        if sleepAssertionID != 0 {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
        }
        isPreventingSleep = false
    }

    /// Holds `PreventUserIdleSystemSleep` ONLY when running, opted in, on AC power, not in Low Power Mode, and not sleeping.
    /// Automatically releases on MacBook battery power or lid-close sleep so the Mac never overheats or drains battery.
    private func syncSleepAssertion() {
        let power = PowerStateMonitor.shared
        let shouldHold = PowerStateMonitor.shouldAllowPreventSleep(
            isServerRunning: isRunning,
            userOptIn: preventSystemSleep,
            isOnACPower: power.isOnACPower,
            isLowPowerMode: power.isLowPowerMode,
            isSystemSleeping: power.isSystemSleeping
        )
        if shouldHold {
            guard sleepAssertionID == 0 else { return }
            var id: IOPMAssertionID = 0
            let reason = "Lumina 局域网网页服务运行中（插电模式）" as CFString
            let rc = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason,
                &id
            )
            if rc == kIOReturnSuccess {
                sleepAssertionID = id
                isPreventingSleep = true
            }
        } else {
            releaseSleepAssertion()
        }
    }

    // MARK: - HTTP Connection Handling

    nonisolated private func handleIncomingConnection(_ connection: NWConnection) {
        let connQueue = DispatchQueue(label: "com.lumina.remote.http.\(UUID().uuidString.prefix(6))", qos: .userInitiated)
        connection.start(queue: connQueue)
        receiveHTTPRequest(connection: connection, buffer: Data(), queue: connQueue)
    }

    nonisolated private func receiveHTTPRequest(connection: NWConnection, buffer: Data, queue: DispatchQueue) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var acc = buffer
            if let data { acc.append(data) }

            if let headerEnd = acc.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = acc.subdata(in: 0..<headerEnd.lowerBound)
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    self.sendPlain(connection, status: "400 Bad Request", body: "Bad Request")
                    return
                }
                let bodyStart = headerEnd.upperBound
                let contentLength = self.parseContentLength(headerText)
                let currentBody = acc.subdata(in: bodyStart..<acc.count)
                if contentLength > 0 && currentBody.count < contentLength && !isComplete {
                    self.receiveRemainingBody(
                        connection: connection,
                        headerText: headerText,
                        body: currentBody,
                        expectedLength: min(contentLength, 256 * 1024),
                        queue: queue
                    )
                } else {
                    self.dispatchHTTPRequest(headerText: headerText, body: currentBody, connection: connection, queue: queue)
                }
            } else if isComplete || acc.count > 65536 {
                connection.cancel()
            } else {
                self.receiveHTTPRequest(connection: connection, buffer: acc, queue: queue)
            }
        }
    }

    nonisolated private func receiveRemainingBody(
        connection: NWConnection,
        headerText: String,
        body: Data,
        expectedLength: Int,
        queue: DispatchQueue
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var acc = body
            if let data { acc.append(data) }
            if acc.count >= expectedLength || isComplete {
                self.dispatchHTTPRequest(headerText: headerText, body: acc, connection: connection, queue: queue)
            } else {
                self.receiveRemainingBody(connection: connection, headerText: headerText, body: acc, expectedLength: expectedLength, queue: queue)
            }
        }
    }

    nonisolated private func parseContentLength(_ headerText: String) -> Int {
        for line in headerText.components(separatedBy: "\r\n").dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "content-length" {
                    return Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) ?? 0
                }
            }
        }
        return 0
    }

    nonisolated private func parseHeader(_ headerText: String, name: String) -> String? {
        let lower = name.lowercased()
        for line in headerText.components(separatedBy: "\r\n").dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if key == lower {
                    return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return nil
    }

    // MARK: - Router

    nonisolated private func dispatchHTTPRequest(headerText: String, body: Data, connection: NWConnection, queue: DispatchQueue) {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else {
            sendPlain(connection, status: "400 Bad Request", body: "Invalid request")
            return
        }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendPlain(connection, status: "400 Bad Request", body: "Invalid request line")
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let comps = URLComponents(string: "http://127.0.0.1\(rawTarget)")
        let path = comps?.path ?? rawTarget.components(separatedBy: "?").first ?? "/"
        let queryItems = comps?.queryItems ?? []

        if method == "OPTIONS" {
            let resp = "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, Range, X-Lumina-Private-Token\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        // Static SPA Home Page
        if method == "GET" && (path == "/" || path == "/index.html") {
            let html = RemoteWebUI.indexHTML
            sendData(connection, status: "200 OK", contentType: "text/html; charset=utf-8", data: Data(html.utf8))
            return
        }

        let segments = path.split(separator: "/").map(String.init)
        guard segments.first == "api" else {
            // Fallback SPA routing
            if method == "GET" {
                let html = RemoteWebUI.indexHTML
                sendData(connection, status: "200 OK", contentType: "text/html; charset=utf-8", data: Data(html.utf8))
            } else {
                sendPlain(connection, status: "404 Not Found", body: "Not Found")
            }
            return
        }

        // Route API calls
        let privateTokenHeader = parseHeader(headerText, name: "x-lumina-private-token")
        Task { @MainActor [weak self] in
            guard let self else {
                connection.cancel()
                return
            }
            await self.handleAPI(
                method: method,
                segments: Array(segments.dropFirst()),
                queryItems: queryItems,
                rangeHeader: self.parseHeader(headerText, name: "range"),
                privateTokenHeader: privateTokenHeader,
                body: body,
                connection: connection,
                queue: queue
            )
        }
    }

    // MARK: - Normal-Space Snapshot (Strictly Isolated from Private Space)

    private struct NormalLibrarySnapshot {
        let sources: [MediaSource]
        let items: [MediaItem]

        var homeMediaSourceIds: Set<UUID> {
            Set(sources.filter { $0.contentType == .homeMedia }.map(\.id))
        }

        var cinemaItems: [MediaItem] {
            let homeIds = homeMediaSourceIds
            return items.filter { !homeIds.contains($0.sourceId) && $0.mediaKind != .photo }
        }

        var homeMediaItems: [MediaItem] {
            let homeIds = homeMediaSourceIds
            return items
                .filter { homeIds.contains($0.sourceId) || $0.mediaKind == .photo }
                .sorted { ($0.capturedAt ?? $0.modifiedAt) > ($1.capturedAt ?? $1.modifiedAt) }
        }

        var continueWatchingItems: [MediaItem] {
            cinemaItems
                .filter(\.isInProgress)
                .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
        }

        var recentlyAddedItems: [MediaItem] {
            cinemaItems.sorted { $0.modifiedAt > $1.modifiedAt }
        }

        var movieItems: [MediaItem] {
            cinemaItems
                .filter { $0.mediaKind != .episode }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }

        var seriesGroups: [SeriesGroup] {
            let episodes = cinemaItems.filter { $0.mediaKind == .episode }
            let grouped = Dictionary(grouping: episodes) { item in
                item.seriesKey ?? item.seriesName?.lowercased() ?? item.title.lowercased()
            }
            return grouped.compactMap { key, eps -> SeriesGroup? in
                guard let first = eps.first else { return nil }
                let sortedEps = eps.sorted {
                    ($0.seasonNumber ?? 1, $0.episodeNumber ?? 0, $0.fileName) <
                    ($1.seasonNumber ?? 1, $1.episodeNumber ?? 0, $1.fileName)
                }
                return SeriesGroup(
                    id: key,
                    title: eps.compactMap(\.seriesName).first ?? first.title,
                    secondaryTitle: eps.compactMap(\.secondaryTitle).first,
                    year: eps.compactMap(\.year).first,
                    episodes: sortedEps
                )
            }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }

        var heroItem: MediaItem? {
            if let cw = continueWatchingItems.first { return cw }
            if let withThumb = recentlyAddedItems.first(where: { $0.thumbnailPath != nil }) { return withThumb }
            return recentlyAddedItems.first
        }

        func items(for sourceId: UUID) -> [MediaItem] {
            items
                .filter { $0.sourceId == sourceId }
                .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        }

        func source(for item: MediaItem) -> MediaSource? {
            sources.first(where: { $0.id == item.sourceId })
        }
    }

    /// Always reads strictly from Normal Space (`DatabaseManager.shared`), NEVER touching Private Space even when unlocked on Mac.
    private func normalSnapshot() -> NormalLibrarySnapshot {
        let db = DatabaseManager.shared
        return NormalLibrarySnapshot(sources: db.fetchSources(), items: db.fetchAllItems())
    }

    private func resolvePrivateDatabase() -> DatabaseManager? {
        guard PrivateSpaceManager.shared.isUnlocked else { return nil }
        if let webPrivateDatabase { return webPrivateDatabase }
        let db = DatabaseManager(
            baseDirectory: PrivateSpaceManager.shared.privateRootDirectory,
            dbFileName: "private.sqlite",
            isPrivate: true
        )
        webPrivateDatabase = db
        return db
    }

    private func privateSnapshot() -> NormalLibrarySnapshot? {
        guard let db = resolvePrivateDatabase() else { return nil }
        return NormalLibrarySnapshot(sources: db.fetchSources(), items: db.fetchAllItems())
    }

    private func buildRemoteAccess(for source: MediaSource, isPrivate: Bool) -> RemoteSourceAccess? {
        let password = source.keychainAccount.flatMap { account in
            isPrivate
                ? PrivateSpaceManager.shared.loadPrivatePassword(account: account)
                : KeychainService.loadPassword(account: account)
        }
        switch source.kind {
        case .local:
            guard let path = source.localPath else { return nil }
            return .local(rootPath: path)
        case .smb:
            guard let host = source.smbHost, let share = source.smbShare else { return nil }
            return .smb(SMBConfig(host: host, port: source.smbPort > 0 ? source.smbPort : 445, share: share, subpath: source.smbSubpath, username: source.smbUsername, password: password))
        case .webdav:
            guard let host = source.smbHost else { return nil }
            return .webdav(WebDAVConfig(host: host, port: source.smbPort > 0 ? source.smbPort : (source.useTLS ? 443 : 80), subpath: source.smbSubpath, username: source.smbUsername, password: password, useTLS: source.useTLS, allowInsecureTLS: source.allowInsecureTLS))
        case .ftps, .ftp:
            guard let host = source.smbHost else { return nil }
            return .ftp(FTPConfig(host: host, port: source.smbPort > 0 ? source.smbPort : 21, subpath: source.smbSubpath, username: source.smbUsername, password: password, useTLS: source.kind == .ftps || source.useTLS, allowInsecureTLS: source.allowInsecureTLS))
        case .nfs:
            guard let host = source.smbHost else { return nil }
            return .nfs(NFSConfig(host: host, port: source.smbPort > 0 ? source.smbPort : 2049, exportPath: source.smbShare ?? "/", subpath: source.smbSubpath))
        }
    }

    private func bridgeInputString(for item: MediaItem, source: MediaSource, isPrivate: Bool) -> String? {
        guard let access = buildRemoteAccess(for: source, isPrivate: isPrivate) else { return nil }
        switch access {
        case .local(let base):
            return URL(fileURLWithPath: base).appendingPathComponent(item.relativePath).path
        case .smb(let cfg):
            let t = SMBStreamingServer.StreamTarget(config: cfg, relativePath: item.relativePath, fileName: item.fileName, fileSize: item.fileSize, isPrivate: isPrivate)
            return SMBStreamingServer.shared.register(itemId: item.id, target: t)?.absoluteString
        case .webdav(let cfg):
            let t = SMBStreamingServer.StreamTarget(webdavConfig: cfg, relativePath: item.relativePath, fileName: item.fileName, fileSize: item.fileSize, isPrivate: isPrivate)
            return SMBStreamingServer.shared.register(itemId: item.id, target: t)?.absoluteString
        case .ftp(let cfg):
            let t = SMBStreamingServer.StreamTarget(ftpConfig: cfg, relativePath: item.relativePath, fileName: item.fileName, fileSize: item.fileSize, isPrivate: isPrivate)
            return SMBStreamingServer.shared.register(itemId: item.id, target: t)?.absoluteString
        case .nfs(let cfg):
            let t = SMBStreamingServer.StreamTarget(nfsConfig: cfg, relativePath: item.relativePath, fileName: item.fileName, fileSize: item.fileSize, isPrivate: isPrivate)
            return SMBStreamingServer.shared.register(itemId: item.id, target: t)?.absoluteString
        }
    }

    private func generateSessionToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func isValidPrivateToken(_ token: String?) -> Bool {
        guard allowWebPrivateAccess,
              PrivateSpaceManager.shared.isUnlocked,
              let token, !token.isEmpty else { return false }
        return privateSessionTokens.contains(token)
    }

    private func handleAPI(
        method: String,
        segments: [String],
        queryItems: [URLQueryItem],
        rangeHeader: String?,
        privateTokenHeader: String?,
        body: Data,
        connection: NWConnection,
        queue: DispatchQueue
    ) async {
        // Private Space API Namespace (/api/private/...) — strictly isolated & silent (zero logging)
        if segments.first == "private" {
            let queryToken = queryItems.first(where: { $0.name == "pt" })?.value
            let token = privateTokenHeader ?? queryToken
            await handlePrivateAPI(
                method: method,
                subSegments: Array(segments.dropFirst()),
                queryItems: queryItems,
                rangeHeader: rangeHeader,
                token: token,
                body: body,
                connection: connection,
                queue: queue
            )
            return
        }

        let snap = normalSnapshot()

        // GET /api/info
        if method == "GET" && segments == ["info"] {
            let hostName = Host.current().localizedName ?? "Mac"
            let payload: [String: Any] = [
                "name": "Lumina",
                "hostName": hostName,
                "version": AppVersions.appVersion,
                "port": activePort,
                "webPrivateEnabled": allowWebPrivateAccess,
                "ipv4Addresses": lanAddresses.map { ["interface": $0.interfaceName, "label": $0.displayLabel, "ip": $0.ip, "url": $0.urlString(port: activePort)] },
                "counts": [
                    "sources": snap.sources.count,
                    "movies": snap.movieItems.count,
                    "shows": snap.seriesGroups.count,
                    "videos": snap.cinemaItems.count,
                    "homeMedia": snap.homeMediaItems.count
                ]
            ]
            sendJSON(connection, status: "200 OK", payload: payload)
            return
        }

        // GET /api/library
        if method == "GET" && segments == ["library"] {
            let payload = buildLibraryPayload(snap: snap)
            sendJSON(connection, status: "200 OK", payload: payload)
            return
        }

        // POST /api/scan
        if method == "POST" && segments == ["scan"] {
            if let library, !library.isPrivateMode {
                library.rescanAll()
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // POST /api/clear-progress — 1-click clear normal watch history from browser
        if method == "POST" && segments == ["clear-progress"] {
            StorageManager.clearPlaybackHistory(database: .shared)
            if let library, !library.isPrivateMode {
                library.reloadFromDatabase()
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // GET /api/preview/<itemId>?t=<seconds> — fast RAM-cached hover seek preview thumbnail (240px JPEG)
        if method == "GET" && segments.count == 2 && segments[0] == "preview" {
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item),
                  let inputSource = bridgeInputString(for: item, source: src, isPrivate: false) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let t = max(0, Double(queryItems.first(where: { $0.name == "t" })?.value ?? "0") ?? 0)
            let dur = item.duration
            Task { [weak self] in
                guard let self else { return }
                if let jpeg = await SeekThumbnailService.shared.fetchPreviewJPEG(
                    itemId: itemId,
                    input: inputSource,
                    seconds: t,
                    duration: dur,
                    isPrivate: false,
                    cancelPrevious: true
                ) {
                    self.sendData(
                        connection,
                        status: "200 OK",
                        contentType: "image/jpeg",
                        data: jpeg,
                        extraHeaders: "Cache-Control: public, max-age=3600\r\n"
                    )
                } else {
                    self.sendPlain(connection, status: "404 Not Found", body: "Preview unavailable")
                }
            }
            return
        }

        // GET /api/thumb/<itemId>
        if method == "GET" && segments.count == 2 && segments[0] == "thumb" {
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let thumbPath = item.thumbnailPath,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: thumbPath)) else {
                sendPlain(connection, status: "404 Not Found", body: "No thumbnail")
                return
            }
            sendData(
                connection,
                status: "200 OK",
                contentType: "image/jpeg",
                data: data,
                extraHeaders: "Cache-Control: public, max-age=86400\r\n"
            )
            return
        }

        // GET /api/photo/<itemId>
        if method == "GET" && segments.count == 2 && segments[0] == "photo" {
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item) else {
                sendPlain(connection, status: "404 Not Found", body: "Photo not found")
                return
            }
            let access = buildRemoteAccess(for: src, isPrivate: false)
            let mime = Self.photoMimeType(for: item.fileName)
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                if let data = PhotoProbeService.loadFullPhotoData(item: item, access: access) {
                    self.sendData(
                        connection,
                        status: "200 OK",
                        contentType: mime,
                        data: data,
                        extraHeaders: "Cache-Control: public, max-age=86400\r\n"
                    )
                } else {
                    self.sendPlain(connection, status: "404 Not Found", body: "Failed to read photo")
                }
            }
            return
        }

        // GET /api/subtitles/<itemId>
        if method == "GET" && segments.count == 2 && segments[0] == "subtitles" {
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item) else {
                sendJSON(connection, status: "404 Not Found", payload: ["subtitles": []])
                return
            }
            let access = buildRemoteAccess(for: src, isPrivate: false)
            let prefix = src.kind.rawValue
            let subs = await Task.detached(priority: .utility) {
                SubtitleService.discoverSidecarSubtitles(item: item, access: access, prefix: prefix, database: .shared, isPrivate: false)
            }.value
            let list: [[String: Any]] = subs.enumerated().map { idx, url in
                [
                    "index": idx,
                    "label": cleanSubtitleLabel(url.lastPathComponent),
                    "url": "/api/subtitles/\(itemId.uuidString)/\(idx).vtt"
                ]
            }
            sendJSON(connection, status: "200 OK", payload: ["subtitles": list])
            return
        }

        // GET /api/subtitles/<itemId>/<idx>.vtt
        if method == "GET" && segments.count == 3 && segments[0] == "subtitles" {
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item),
                  let idx = Int(segments[2].replacingOccurrences(of: ".vtt", with: "")) else {
                sendPlain(connection, status: "404 Not Found", body: "Subtitle not found")
                return
            }
            let access = buildRemoteAccess(for: src, isPrivate: false)
            let prefix = src.kind.rawValue
            let subs = await Task.detached(priority: .utility) {
                SubtitleService.discoverSidecarSubtitles(item: item, access: access, prefix: prefix, database: .shared, isPrivate: false)
            }.value
            guard subs.indices.contains(idx),
                  let rawData = try? Data(contentsOf: subs[idx]) else {
                sendPlain(connection, status: "404 Not Found", body: "Subtitle file missing")
                return
            }
            let utf8 = SubtitleService.normalizeToUTF8(rawData)
            let text = String(data: utf8, encoding: .utf8) ?? ""
            let ext = subs[idx].pathExtension.lowercased()
            let vtt = Self.convertToWebVTT(text, ext: ext)
            sendData(connection, status: "200 OK", contentType: "text/vtt; charset=utf-8", data: Data(vtt.utf8))
            return
        }

        // POST /api/items/<itemId>/progress
        if method == "POST" && segments.count == 3 && segments[0] == "items" && segments[2] == "progress" {
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let pos = json["position"] as? Double else {
                sendJSON(connection, status: "400 Bad Request", payload: ["error": "Invalid progress payload"])
                return
            }
            let dur = (json["duration"] as? Double) ?? item.duration
            let watched = dur > 10 && (pos / dur) >= 0.94
            DatabaseManager.shared.updatePlaybackProgress(
                itemId: itemId,
                position: watched ? 0 : pos,
                duration: dur > 1 ? dur : nil,
                isWatched: watched,
                playedAt: Date()
            )
            if let library, !library.isPrivateMode {
                library.reloadFromDatabase()
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // POST /api/items/<itemId>/watched
        if method == "POST" && segments.count == 3 && segments[0] == "items" && segments[2] == "watched" {
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }) else {
                sendJSON(connection, status: "404 Not Found", payload: ["error": "Item not found"])
                return
            }
            let newWatched = !item.isWatched
            DatabaseManager.shared.updatePlaybackProgress(
                itemId: itemId,
                position: newWatched ? 0 : item.playbackPosition,
                duration: nil,
                isWatched: newWatched,
                playedAt: Date()
            )
            if let library, !library.isPrivateMode {
                library.reloadFromDatabase()
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true, "isWatched": newWatched])
            return
        }

        // GET/HEAD /api/direct/<itemId>[.ext] — direct Range stream for browser-compatible MP4
        if (method == "GET" || method == "HEAD") && segments.count == 2 && segments[0] == "direct" {
            let idPart = segments[1].components(separatedBy: ".").first ?? segments[1]
            guard let itemId = UUID(uuidString: idPart),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item),
                  let access = buildRemoteAccess(for: src, isPrivate: false) else {
                sendPlain(connection, status: "404 Not Found", body: "Media not found")
                return
            }
            let knownSize = item.fileSize
            let relPath = item.relativePath
            let fileName = item.fileName
            if method == "GET", let previewInput = bridgeInputString(for: item, source: src, isPrivate: false) {
                SeekThumbnailService.shared.prewarmTimeline(itemId: item.id, input: previewInput, duration: item.duration, isPrivate: false)
            }
            queue.async { [weak self] in
                self?.serveDirectRange(
                    method: method,
                    access: access,
                    relativePath: relPath,
                    knownSize: knownSize,
                    fileName: fileName,
                    rangeHeader: rangeHeader,
                    connection: connection,
                    queue: queue
                )
            }
            return
        }

        // GET/HEAD /api/transcode/<itemId>.mp4?ss=<sec>&q=<quality>
        // Supports:
        //  - q=original: zero-loss video Remux (-c:v copy + AAC) for H.264 MKV, or full original-res (up to 4K 25M) VideoToolbox HW transcode!
        //  - q=1080p_12m / 1080p_6m / 720p_3m / 480p_1.5m: VideoToolbox HW bitrate transcode.
        if (method == "GET" || method == "HEAD") && segments.count == 2 && segments[0] == "transcode" {
            let idPart = segments[1].components(separatedBy: ".").first ?? segments[1]
            guard let itemId = UUID(uuidString: idPart),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item),
                  let inputSource = bridgeInputString(for: item, source: src, isPrivate: false) else {
                sendPlain(connection, status: "404 Not Found", body: "Media not found")
                return
            }
            let startSec = max(0, Double(queryItems.first(where: { $0.name == "ss" })?.value ?? "0") ?? 0)
            let qualityParam = queryItems.first(where: { $0.name == "q" })?.value ?? "original"
            let canRemuxVideo = (qualityParam == "original") && Self.isBrowserVideoRemuxable(item: item)

            let (maxH, bitrateKbps): (Int, Int) = {
                switch qualityParam {
                case "original", "auto":
                    let is4K = item.height >= 2000 || item.width >= 3800
                    return is4K ? (2160, 25000) : (1080, 16000)
                case "1080p_12m": return (1080, 12000)
                case "1080p_6m": return (1080, 6000)
                case "720p_3m": return (720, 3000)
                case "480p_1.5m": return (480, 1500)
                default: return (1080, 12000)
                }
            }()
            let isHTTPInput = inputSource.hasPrefix("http://")
            let srcHeight = item.height
            let srcFPS = item.frameRate ?? 30
            if method == "GET" {
                SeekThumbnailService.shared.prewarmTimeline(itemId: item.id, input: inputSource, duration: item.duration, isPrivate: false)
            }
            queue.async { [weak self] in
                self?.serveBrowserTranscodeFMP4(
                    method: method,
                    inputArg: inputSource,
                    isHTTPInput: isHTTPInput,
                    remuxVideoCopy: canRemuxVideo,
                    sourceHeight: srcHeight,
                    sourceFPS: srcFPS,
                    maxHeight: maxH,
                    bitrateKbps: bitrateKbps,
                    startSeconds: startSec,
                    connection: connection,
                    queue: queue
                )
            }
            return
        }

        sendJSON(connection, status: "404 Not Found", payload: ["error": "Endpoint not found"])
    }

    // MARK: - Isolated Web Private Space API (/api/private/...) — Zero Logs, Per-Tab Token Gated

    private func handlePrivateAPI(
        method: String,
        subSegments: [String],
        queryItems: [URLQueryItem],
        rangeHeader: String?,
        token: String?,
        body: Data,
        connection: NWConnection,
        queue: DispatchQueue
    ) async {
        guard allowWebPrivateAccess else {
            sendJSON(connection, status: "403 Forbidden", payload: ["error": "Mac 端已关闭网页隐私空间访问"])
            return
        }

        // GET /api/private/status
        if method == "GET" && subSegments == ["status"] {
            PrivateSpaceManager.shared.refreshConfiguredState()
            sendJSON(connection, status: "200 OK", payload: [
                "enabled": allowWebPrivateAccess,
                "configured": PrivateSpaceManager.shared.isConfigured,
                "cooldownSeconds": PrivateSpaceManager.shared.remainingCooldownSeconds(),
                "unlocked": isValidPrivateToken(token)
            ])
            return
        }

        // POST /api/private/setup { "pin": "1234" }
        if method == "POST" && subSegments == ["setup"] {
            guard !PrivateSpaceManager.shared.isConfigured else {
                sendJSON(connection, status: "409 Conflict", payload: ["error": "隐私空间已初始化，请直接输入密码解锁"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let pin = json["pin"] as? String else {
                sendJSON(connection, status: "400 Bad Request", payload: ["error": "请输入 4 位数字密码"])
                return
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try PrivateSpaceManager.shared.setupNewSpace(pin: pin)
                }.value
                let newToken = generateSessionToken()
                privateSessionTokens.insert(newToken)
                _ = resolvePrivateDatabase()
                sendJSON(connection, status: "200 OK", payload: ["ok": true, "token": newToken])
            } catch {
                sendJSON(connection, status: "400 Bad Request", payload: ["error": error.localizedDescription])
            }
            return
        }

        // POST /api/private/unlock { "pin": "1234" }
        if method == "POST" && subSegments == ["unlock"] {
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let pin = json["pin"] as? String else {
                sendJSON(connection, status: "400 Bad Request", payload: ["error": "请输入 4 位数字密码"])
                return
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try PrivateSpaceManager.shared.unlock(pin: pin)
                }.value
                let newToken = generateSessionToken()
                privateSessionTokens.insert(newToken)
                _ = resolvePrivateDatabase()
                sendJSON(connection, status: "200 OK", payload: ["ok": true, "token": newToken])
            } catch let err as PrivatePinError {
                if case .lockedOut(let secs) = err {
                    sendJSON(connection, status: "429 Too Many Requests", payload: ["error": err.localizedDescription, "cooldownSeconds": secs])
                } else {
                    sendJSON(connection, status: "401 Unauthorized", payload: ["error": err.localizedDescription])
                }
            } catch {
                sendJSON(connection, status: "401 Unauthorized", payload: ["error": error.localizedDescription])
            }
            return
        }

        // POST /api/private/lock
        if method == "POST" && subSegments == ["lock"] {
            if let token {
                privateSessionTokens.remove(token)
            }
            if privateSessionTokens.isEmpty {
                privateTranscoderRegistry.terminateAll()
                SeekThumbnailService.shared.purgePrivateCache()
                webPrivateDatabase?.close()
                webPrivateDatabase = nil
                if !(library?.isPrivateMode ?? false) {
                    SMBStreamingServer.shared.purgePrivateTargets()
                    PrivateSpaceManager.shared.lock()
                }
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // All endpoints below require a valid in-memory browser session token!
        guard isValidPrivateToken(token), let validToken = token, let snap = privateSnapshot(), let privDB = resolvePrivateDatabase() else {
            sendJSON(connection, status: "401 Unauthorized", payload: ["error": "隐私空间未解锁或会话已失效"])
            return
        }

        // GET /api/private/library
        if method == "GET" && subSegments == ["library"] {
            let payload = buildLibraryPayload(snap: snap, privateToken: validToken)
            sendJSON(connection, status: "200 OK", payload: payload)
            return
        }

        // POST /api/private/clear-progress — 1-click clear private playback progress from browser!
        if method == "POST" && subSegments == ["clear-progress"] {
            StorageManager.clearPlaybackHistory(database: privDB)
            if let library, library.isPrivateMode {
                library.reloadFromDatabase()
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // GET /api/private/preview/<itemId>?t=<seconds>&pt=<token> — RAM-only private hover preview (no browser cache)
        if method == "GET" && subSegments.count == 2 && subSegments[0] == "preview" {
            guard let itemId = UUID(uuidString: subSegments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item),
                  let inputSource = bridgeInputString(for: item, source: src, isPrivate: true) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let t = max(0, Double(queryItems.first(where: { $0.name == "t" })?.value ?? "0") ?? 0)
            let dur = item.duration
            Task { [weak self] in
                guard let self else { return }
                if let jpeg = await SeekThumbnailService.shared.fetchPreviewJPEG(
                    itemId: itemId,
                    input: inputSource,
                    seconds: t,
                    duration: dur,
                    isPrivate: true,
                    cancelPrevious: true
                ) {
                    self.sendData(
                        connection,
                        status: "200 OK",
                        contentType: "image/jpeg",
                        data: jpeg,
                        extraHeaders: "Cache-Control: no-store, private\r\n"
                    )
                } else {
                    self.sendPlain(connection, status: "404 Not Found", body: "Not found")
                }
            }
            return
        }

        // GET /api/private/thumb/<itemId> — decrypts .enc thumbnail in RAM, NEVER caches on browser disk!
        if method == "GET" && subSegments.count == 2 && subSegments[0] == "thumb" {
            guard let itemId = UUID(uuidString: subSegments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let thumbPath = item.thumbnailPath,
                  let raw = try? Data(contentsOf: URL(fileURLWithPath: thumbPath)) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let jpegData = thumbPath.hasSuffix(".enc") ? PrivateSpaceManager.shared.decryptData(raw) : raw
            guard let jpegData else {
                sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                return
            }
            sendData(
                connection,
                status: "200 OK",
                contentType: "image/jpeg",
                data: jpegData,
                extraHeaders: "Cache-Control: no-store, private\r\n"
            )
            return
        }

        // GET /api/private/photo/<itemId>
        if method == "GET" && subSegments.count == 2 && subSegments[0] == "photo" {
            guard let itemId = UUID(uuidString: subSegments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let access = buildRemoteAccess(for: src, isPrivate: true)
            let mime = Self.photoMimeType(for: item.fileName)
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                if let data = PhotoProbeService.loadFullPhotoData(item: item, access: access) {
                    self.sendData(
                        connection,
                        status: "200 OK",
                        contentType: mime,
                        data: data,
                        extraHeaders: "Cache-Control: no-store, private\r\n"
                    )
                } else {
                    self.sendPlain(connection, status: "404 Not Found", body: "Not found")
                }
            }
            return
        }

        // GET /api/private/subtitles/<itemId>
        if method == "GET" && subSegments.count == 2 && subSegments[0] == "subtitles" {
            guard let itemId = UUID(uuidString: subSegments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item) else {
                sendJSON(connection, status: "404 Not Found", payload: ["subtitles": []])
                return
            }
            let access = buildRemoteAccess(for: src, isPrivate: true)
            let prefix = src.kind.rawValue
            let subs = await Task.detached(priority: .utility) {
                SubtitleService.discoverSidecarSubtitles(item: item, access: access, prefix: prefix, database: privDB, isPrivate: true)
            }.value
            let list: [[String: Any]] = subs.enumerated().map { idx, url in
                [
                    "index": idx,
                    "label": cleanSubtitleLabel(url.lastPathComponent),
                    "url": "/api/private/subtitles/\(itemId.uuidString)/\(idx).vtt?pt=\(validToken)"
                ]
            }
            sendJSON(connection, status: "200 OK", payload: ["subtitles": list])
            return
        }

        // GET /api/private/subtitles/<itemId>/<idx>.vtt
        if method == "GET" && subSegments.count == 3 && subSegments[0] == "subtitles" {
            guard let itemId = UUID(uuidString: subSegments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item),
                  let idx = Int(subSegments[2].replacingOccurrences(of: ".vtt", with: "")) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let access = buildRemoteAccess(for: src, isPrivate: true)
            let prefix = src.kind.rawValue
            let subs = await Task.detached(priority: .utility) {
                SubtitleService.discoverSidecarSubtitles(item: item, access: access, prefix: prefix, database: privDB, isPrivate: true)
            }.value
            guard subs.indices.contains(idx),
                  let rawData = try? Data(contentsOf: subs[idx]) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let utf8 = SubtitleService.normalizeToUTF8(rawData)
            let text = String(data: utf8, encoding: .utf8) ?? ""
            let ext = subs[idx].pathExtension.lowercased()
            let vtt = Self.convertToWebVTT(text, ext: ext)
            sendData(connection, status: "200 OK", contentType: "text/vtt; charset=utf-8", data: Data(vtt.utf8), extraHeaders: "Cache-Control: no-store, private\r\n")
            return
        }

        // POST /api/private/items/<itemId>/progress
        if method == "POST" && subSegments.count == 3 && subSegments[0] == "items" && subSegments[2] == "progress" {
            guard let itemId = UUID(uuidString: subSegments[1]),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let pos = json["position"] as? Double else {
                sendJSON(connection, status: "400 Bad Request", payload: ["error": "Invalid payload"])
                return
            }
            let dur = (json["duration"] as? Double) ?? item.duration
            let watched = dur > 10 && (pos / dur) >= 0.94
            privDB.updatePlaybackProgress(
                itemId: itemId,
                position: watched ? 0 : pos,
                duration: dur > 1 ? dur : nil,
                isWatched: watched,
                playedAt: Date()
            )
            if let library, library.isPrivateMode {
                library.reloadFromDatabase()
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // GET/HEAD /api/private/direct/<itemId>.<ext>
        if (method == "GET" || method == "HEAD") && subSegments.count == 2 && subSegments[0] == "direct" {
            let idPart = subSegments[1].components(separatedBy: ".").first ?? subSegments[1]
            guard let itemId = UUID(uuidString: idPart),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item),
                  let access = buildRemoteAccess(for: src, isPrivate: true) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let knownSize = item.fileSize
            let relPath = item.relativePath
            let fileName = item.fileName
            if method == "GET", let previewInput = bridgeInputString(for: item, source: src, isPrivate: true) {
                SeekThumbnailService.shared.prewarmTimeline(itemId: item.id, input: previewInput, duration: item.duration, isPrivate: true)
            }
            queue.async { [weak self] in
                self?.serveDirectRange(
                    method: method,
                    access: access,
                    relativePath: relPath,
                    knownSize: knownSize,
                    fileName: fileName,
                    rangeHeader: rangeHeader,
                    connection: connection,
                    queue: queue
                )
            }
            return
        }

        // GET/HEAD /api/private/transcode/<itemId>.mp4
        if (method == "GET" || method == "HEAD") && subSegments.count == 2 && subSegments[0] == "transcode" {
            let idPart = subSegments[1].components(separatedBy: ".").first ?? subSegments[1]
            guard let itemId = UUID(uuidString: idPart),
                  let item = snap.items.first(where: { $0.id == itemId }),
                  let src = snap.source(for: item),
                  let inputSource = bridgeInputString(for: item, source: src, isPrivate: true) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let startSec = max(0, Double(queryItems.first(where: { $0.name == "ss" })?.value ?? "0") ?? 0)
            let qualityParam = queryItems.first(where: { $0.name == "q" })?.value ?? "original"
            let canRemuxVideo = (qualityParam == "original") && Self.isBrowserVideoRemuxable(item: item)
            let (maxH, bitrateKbps): (Int, Int) = {
                switch qualityParam {
                case "original", "auto":
                    let is4K = item.height >= 2000 || item.width >= 3800
                    return is4K ? (2160, 25000) : (1080, 16000)
                case "1080p_12m": return (1080, 12000)
                case "1080p_6m": return (1080, 6000)
                case "720p_3m": return (720, 3000)
                case "480p_1.5m": return (480, 1500)
                default: return (1080, 12000)
                }
            }()
            let isHTTPInput = inputSource.hasPrefix("http://")
            let srcHeight = item.height
            let srcFPS = item.frameRate ?? 30
            if method == "GET" {
                SeekThumbnailService.shared.prewarmTimeline(itemId: item.id, input: inputSource, duration: item.duration, isPrivate: true)
            }
            queue.async { [weak self] in
                self?.serveBrowserTranscodeFMP4(
                    method: method,
                    inputArg: inputSource,
                    isHTTPInput: isHTTPInput,
                    remuxVideoCopy: canRemuxVideo,
                    sourceHeight: srcHeight,
                    sourceFPS: srcFPS,
                    maxHeight: maxH,
                    bitrateKbps: bitrateKbps,
                    startSeconds: startSec,
                    isPrivate: true,
                    connection: connection,
                    queue: queue
                )
            }
            return
        }

        sendJSON(connection, status: "404 Not Found", payload: ["error": "Not found"])
    }

    // MARK: - Library JSON Serialization (Zero Credentials Exposed)

    private func buildLibraryPayload(snap: NormalLibrarySnapshot, privateToken: String? = nil) -> [String: Any] {
        let sourceMap = Dictionary(uniqueKeysWithValues: snap.sources.map { ($0.id, $0) })

        func thumbURL(for itemId: UUID) -> String {
            if let pt = privateToken {
                return "/api/private/thumb/\(itemId.uuidString)?pt=\(pt)"
            }
            return "/api/thumb/\(itemId.uuidString)"
        }

        func serializeItem(_ item: MediaItem) -> [String: Any] {
            let src = sourceMap[item.sourceId]
            let directPlayable = Self.isBrowserDirectPlayable(item: item)
            let remuxable = !directPlayable && Self.isBrowserVideoRemuxable(item: item)
            var dict: [String: Any] = [
                "id": item.id.uuidString,
                "sourceId": item.sourceId.uuidString,
                "sourceName": src?.name ?? "",
                "sourceKind": src?.kind.shortBadge ?? "",
                "title": item.title,
                "mediaKind": item.mediaKind.rawValue,
                "duration": item.duration,
                "formattedDuration": item.formattedDuration,
                "width": item.width,
                "height": item.height,
                "fileSize": item.fileSize,
                "formattedFileSize": item.formattedFileSize,
                "playbackPosition": item.playbackPosition,
                "progress": item.progress,
                "isInProgress": item.isInProgress,
                "isWatched": item.isWatched,
                "hasThumbnail": item.thumbnailPath != nil,
                "thumbUrl": item.thumbnailPath != nil ? thumbURL(for: item.id) : "",
                "technicalBadges": item.technicalBadges,
                "resolutionBadge": item.resolutionBadge ?? "",
                "directPlayable": directPlayable,
                "remuxable": remuxable,
                "needsTimelineFix": item.needsTimelineFix,
                "modifiedAt": item.modifiedAt.timeIntervalSince1970
            ]
            if let sec = item.secondaryTitle { dict["secondaryTitle"] = sec }
            if let year = item.year { dict["year"] = year }
            if let codec = item.videoCodec { dict["videoCodec"] = codec }
            if let acodec = item.audioCodec { dict["audioCodec"] = acodec }
            if let fps = item.frameRate { dict["frameRate"] = fps }
            if let hdr = item.hdrType { dict["hdrType"] = hdr }
            if let epCode = item.displayEpisodeCode { dict["episodeCode"] = epCode }
            if let season = item.seasonNumber { dict["seasonNumber"] = season }
            if let episode = item.episodeNumber { dict["episodeNumber"] = episode }
            if let seriesName = item.seriesName { dict["seriesName"] = seriesName }
            if let seriesKey = item.seriesKey { dict["seriesKey"] = seriesKey }
            if let cap = item.capturedAt { dict["capturedAt"] = cap.timeIntervalSince1970 }
            if let cam = item.cameraModel { dict["cameraModel"] = cam }
            return dict
        }

        let serializedSources: [[String: Any]] = snap.sources.map { src in
            [
                "id": src.id.uuidString,
                "name": src.name,
                "kind": src.kind.shortBadge,
                "contentType": src.contentType.rawValue,
                "contentTypeLabel": src.contentType.label,
                "itemCount": snap.items(for: src.id).count
            ]
        }

        let serializedSeries: [[String: Any]] = snap.seriesGroups.map { group in
            let nextEp = group.nextUpEpisode ?? group.episodes.first
            var d: [String: Any] = [
                "id": group.id,
                "title": group.title,
                "episodeCount": group.episodes.count,
                "episodeCountText": group.episodeCountText,
                "seasons": group.seasons,
                "resolutionBadge": group.resolutionBadge ?? "",
                "thumbUrl": group.episodes.first(where: { $0.thumbnailPath != nil }).map { thumbURL(for: $0.id) } ?? "",
                "episodes": group.episodes.map(serializeItem)
            ]
            if let sec = group.secondaryTitle { d["secondaryTitle"] = sec }
            if let year = group.year { d["year"] = year }
            if let nextEp { d["nextUpId"] = nextEp.id.uuidString }
            return d
        }

        var root: [String: Any] = [
            "sources": serializedSources,
            "continueWatching": snap.continueWatchingItems.map(serializeItem),
            "recentlyAdded": Array(snap.recentlyAddedItems.prefix(24)).map(serializeItem),
            "movies": snap.movieItems.map(serializeItem),
            "series": serializedSeries,
            "homeMedia": snap.homeMediaItems.map(serializeItem),
            "allItems": snap.items.map(serializeItem)
        ]
        if let hero = snap.heroItem {
            root["hero"] = serializeItem(hero)
        }
        return root
    }

    static func isBrowserDirectPlayable(item: MediaItem) -> Bool {
        if item.needsTimelineFix { return false }
        let ext = URL(fileURLWithPath: item.fileName).pathExtension.lowercased()
        guard ext == "mp4" || ext == "m4v" || ext == "webm" else { return false }
        let vc = (item.videoCodec ?? "").uppercased()
        let ac = (item.audioCodec ?? "").uppercased()
        let videoOK = vc == "H.264" || vc == "AVC" || vc == "VP9" || vc == "AV1"
        let audioOK = ac.isEmpty || ac == "AAC" || ac == "OPUS" || ac == "MP3"
        return videoOK && audioOK
    }

    /// True when video stream can be copied losslessly (`-c:v copy`, ~0% CPU) into Fragmented MP4 while transcoding only incompatible audio (DTS/EAC3/AC3 -> AAC).
    static func isBrowserVideoRemuxable(item: MediaItem) -> Bool {
        if item.needsTimelineFix { return false }
        let vc = (item.videoCodec ?? "").uppercased()
        let isH264 = (vc == "H.264" || vc == "AVC")
        let normalFPS = (item.frameRate ?? 30) <= 65
        return isH264 && normalFPS
    }

    // MARK: - Direct Range Streaming (Local / SMB / WebDAV / FTP / NFS)

    nonisolated private func serveDirectRange(
        method: String,
        access: RemoteSourceAccess,
        relativePath: String,
        knownSize: Int64,
        fileName: String,
        rangeHeader: String?,
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        guard let reader = access.makeByteReader(relativePath: relativePath, knownFileSize: knownSize > 0 ? knownSize : nil),
              reader.totalSize > 0 else {
            sendPlain(connection, status: "502 Bad Gateway", body: "Cannot open media stream")
            return
        }

        let totalSize = reader.totalSize
        let (start, end, isPartial): (Int64, Int64, Bool)
        if let rangeHeader, rangeHeader.lowercased().hasPrefix("bytes=") {
            let spec = rangeHeader.dropFirst(6).components(separatedBy: ",").first ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if bounds.count == 2 {
                let s = Int64(bounds[0]) ?? 0
                let e = bounds[1].isEmpty ? (totalSize - 1) : min(Int64(bounds[1]) ?? (totalSize - 1), totalSize - 1)
                if s >= 0 && s <= e && s < totalSize {
                    (start, end, isPartial) = (s, e, true)
                } else {
                    let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
            } else {
                (start, end, isPartial) = (0, totalSize - 1, false)
            }
        } else {
            (start, end, isPartial) = (0, totalSize - 1, false)
        }

        let contentLength = end - start + 1
        var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(Self.videoMimeType(for: fileName))\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Content-Length: \(contentLength)\r\n"
        if isPartial {
            header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        if method == "HEAD" {
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let cancelled = RemoteFlag()
        connection.stateUpdateHandler = { state in
            if case .cancelled = state { cancelled.set() }
            if case .failed = state { cancelled.set() }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
            if isComplete || error != nil {
                cancelled.set()
                connection.cancel()
            }
        }

        let readerBox = RemoteReaderBox(reader)
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil || cancelled.isSet {
                connection.cancel()
                return
            }
            self?.streamReaderLoop(connection: connection, readerBox: readerBox, offset: start, endInclusive: end, isFirstChunk: true, cancelled: cancelled, queue: queue)
        })
    }

    nonisolated private func streamReaderLoop(
        connection: NWConnection,
        readerBox: RemoteReaderBox,
        offset: Int64,
        endInclusive: Int64,
        isFirstChunk: Bool,
        cancelled: RemoteFlag,
        queue: DispatchQueue
    ) {
        if cancelled.isSet || offset > endInclusive {
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        // First chunk 256 KB for instant startup; steady state 4 MB to saturate 4x async SMB2 pipelining over Wi-Fi 6E/7!
        let chunkCap: Int64 = isFirstChunk ? (256 * 1024) : (4 * 1024 * 1024)
        let toRead = Int(min(chunkCap, endInclusive - offset + 1))
        guard let chunk = readerBox.reader.read(at: offset, count: toRead), !chunk.isEmpty, !cancelled.isSet else {
            connection.cancel()
            return
        }
        let nextOffset = offset + Int64(chunk.count)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error != nil || cancelled.isSet {
                connection.cancel()
                return
            }
            queue.async {
                self?.streamReaderLoop(connection: connection, readerBox: readerBox, offset: nextOffset, endInclusive: endInclusive, isFirstChunk: false, cancelled: cancelled, queue: queue)
            }
        })
    }

    // MARK: - Live Apple Silicon Hardware Transcoding to Browser Fragmented MP4

    nonisolated private func serveBrowserTranscodeFMP4(
        method: String,
        inputArg: String,
        isHTTPInput: Bool,
        remuxVideoCopy: Bool,
        sourceHeight: Int,
        sourceFPS: Double,
        maxHeight: Int,
        bitrateKbps: Int,
        startSeconds: Double,
        isPrivate: Bool = false,
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        if method == "HEAD" {
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.ffmpegPath)
        var args: [String] = [
            "-nostdin", "-hide_banner", "-loglevel", "error",
            "-probesize", "2000000",
            "-analyzeduration", "1000000",
            "-fflags", "+genpts+discardcorrupt",
            // Burst first 12s at full speed for instant playback start, then pace at 1.6x so transcode
            // doesn't run far ahead and bloat browser memory!
            "-readrate", "1.6",
            "-readrate_initial_burst", "12"
        ]
        if !remuxVideoCopy {
            args += ["-hwaccel", "videotoolbox"]
        }
        if startSeconds > 0.5 {
            args += ["-ss", String(format: "%.2f", startSeconds)]
        }
        if isHTTPInput {
            args += ["-multiple_requests", "0"]
        }
        args += ["-i", inputArg, "-map", "0:v:0", "-map", "0:a:0?"]

        if remuxVideoCopy {
            // Lossless video remux (-c:v copy): 100% original picture quality, <1% CPU!
            args += [
                "-c:v", "copy",
                "-avoid_negative_ts", "make_zero"
            ]
        } else {
            // Skip redundant CPU software scaling when source resolution & FPS already fit target tier!
            var vfParts: [String] = []
            if sourceHeight <= 0 || sourceHeight > maxHeight {
                vfParts.append("scale=-2:'min(ih,\(maxHeight))':flags=fast_bilinear")
            }
            if sourceFPS > 60.5 {
                vfParts.append("fps=fps=min(source_fps\\,60)")
            }
            if !vfParts.isEmpty {
                args += ["-vf", vfParts.joined(separator: ",")]
            }
            args += [
                "-c:v", "h264_videotoolbox",
                "-realtime", "1",
                "-g", "48",
                "-keyint_min", "24",
                "-profile:v", "high",
                "-pix_fmt", "yuv420p",
                "-b:v", "\(bitrateKbps)k",
                "-maxrate", "\(Int(Double(bitrateKbps) * 1.3))k",
                "-bufsize", "\(bitrateKbps * 2)k"
            ]
        }

        args += [
            "-c:a", "aac",
            "-ac", "2",
            "-b:a", "192k",
            "-movflags", "frag_keyframe+empty_moov+default_base_moof",
            "-f", "mp4",
            "pipe:1"
        ]
        process.arguments = args

        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        let procId = UUID()
        do {
            try process.run()
        } catch {
            sendPlain(connection, status: "500 Internal Server Error", body: "Failed to start transcoder")
            return
        }

        let registry = isPrivate ? privateTranscoderRegistry : transcoderRegistry
        registry.register(id: procId, process: process)

        let cancelled = RemoteFlag()
        let cleanedUp = RemoteFlag()
        let cleanup: () -> Void = {
            if !cancelled.isSet { cancelled.set() }
            guard cleanedUp.claimOnce() else { return }
            if process.isRunning { process.terminate() }
            try? pipe.fileHandleForReading.close()
            registry.unregister(id: procId)
        }

        connection.stateUpdateHandler = { state in
            if case .cancelled = state { cleanup() }
            if case .failed = state { cleanup() }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
            if isComplete || error != nil {
                cleanup()
                connection.cancel()
            }
        }

        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil || cancelled.isSet {
                cleanup()
                connection.cancel()
                return
            }
            self?.streamProcessPipeLoop(
                connection: connection,
                readHandle: pipe.fileHandleForReading,
                cancelled: cancelled,
                cleanup: cleanup,
                queue: queue
            )
        })
    }

    nonisolated private func streamProcessPipeLoop(
        connection: NWConnection,
        readHandle: FileHandle,
        cancelled: RemoteFlag,
        cleanup: @escaping () -> Void,
        queue: DispatchQueue
    ) {
        if cancelled.isSet {
            cleanup()
            connection.cancel()
            return
        }
        let chunk = (try? readHandle.read(upToCount: 131_072)) ?? Data()
        if chunk.isEmpty || cancelled.isSet {
            cleanup()
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error != nil || cancelled.isSet {
                cleanup()
                connection.cancel()
                return
            }
            queue.async {
                self?.streamProcessPipeLoop(connection: connection, readHandle: readHandle, cancelled: cancelled, cleanup: cleanup, queue: queue)
            }
        })
    }

    // MARK: - Subtitle -> WebVTT Converter

    nonisolated static func convertToWebVTT(_ text: String, ext: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if ext == "vtt" || normalized.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("WEBVTT") {
            return normalized
        }
        if ext == "ass" || ext == "ssa" {
            var out = "WEBVTT\n\n"
            for line in normalized.components(separatedBy: "\n") where line.hasPrefix("Dialogue:") {
                let payload = String(line.dropFirst("Dialogue:".count))
                let fields = payload.split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false).map(String.init)
                guard fields.count == 10 else { continue }
                let start = normalizeASSTime(fields[1].trimmingCharacters(in: .whitespaces))
                let end = normalizeASSTime(fields[2].trimmingCharacters(in: .whitespaces))
                let rawText = fields[9]
                    .replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: "\\N", with: "\n")
                    .replacingOccurrences(of: "\\n", with: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawText.isEmpty {
                    out += "\(start) --> \(end)\n\(rawText)\n\n"
                }
            }
            return out
        }
        // Standard SRT -> WebVTT (replace comma milliseconds with dot)
        let srtConverted = normalized.replacingOccurrences(
            of: #"(\d{2}:\d{2}:\d{2}),(\d{3})"#,
            with: "$1.$2",
            options: .regularExpression
        )
        return "WEBVTT\n\n" + srtConverted
    }

    nonisolated private static func normalizeASSTime(_ t: String) -> String {
        // ASS: H:MM:SS.cc -> VTT: HH:MM:SS.cc0
        let parts = t.split(separator: ":")
        guard parts.count == 3 else { return "00:00:00.000" }
        let h = String(format: "%02d", Int(parts[0]) ?? 0)
        let m = String(parts[1])
        let secParts = parts[2].split(separator: ".")
        let s = String(secParts.first ?? "00")
        let cs = secParts.count > 1 ? String(secParts[1]).padding(toLength: 3, withPad: "0", startingAt: 0) : "000"
        return "\(h):\(m):\(s).\(cs)"
    }

    private func cleanSubtitleLabel(_ fileName: String) -> String {
        var name = fileName
        for prefix in ["local-", "smb-", "webdav-", "ftp-", "ftps-", "nfs-"] {
            if name.hasPrefix(prefix) {
                name = String(name.dropFirst(prefix.count))
                break
            }
        }
        return name
    }

    // MARK: - HTTP Response Helpers

    nonisolated private func sendJSON(_ connection: NWConnection, status: String, payload: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data("{}".utf8)
        sendData(connection, status: status, contentType: "application/json; charset=utf-8", data: data, extraHeaders: "Cache-Control: no-store\r\n")
    }

    nonisolated private func sendPlain(_ connection: NWConnection, status: String, body: String) {
        sendData(connection, status: status, contentType: "text/plain; charset=utf-8", data: Data(body.utf8))
    }

    nonisolated private func sendData(
        _ connection: NWConnection,
        status: String,
        contentType: String,
        data: Data,
        extraHeaders: String = ""
    ) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(data.count)\r\n"
        header += "Access-Control-Allow-Origin: *\r\n"
        header += extraHeaders
        header += "Connection: close\r\n\r\n"
        var full = Data(header.utf8)
        full.append(data)
        connection.send(content: full, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    nonisolated private static func videoMimeType(for fileName: String) -> String {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "webm": return "video/webm"
        case "mkv": return "video/x-matroska"
        case "mov": return "video/quicktime"
        default: return "application/octet-stream"
        }
    }

    nonisolated private static func photoMimeType(for fileName: String) -> String {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "heic", "heif": return "image/heic"
        default: return "application/octet-stream"
        }
    }
}

private final class RemoteReaderBox: @unchecked Sendable {
    let reader: RandomAccessByteReader
    init(_ reader: RandomAccessByteReader) { self.reader = reader }
}

private final class RemoteFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    func claimOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if flag { return false }
        flag = true
        return true
    }
}

private final class RemoteProcessRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [UUID: Process] = [:]

    func register(id: UUID, process: Process) {
        lock.lock()
        processes[id] = process
        lock.unlock()
    }

    func unregister(id: UUID) {
        lock.lock()
        processes.removeValue(forKey: id)
        lock.unlock()
    }

    func terminateAll() {
        lock.lock()
        let procs = Array(processes.values)
        processes.removeAll()
        lock.unlock()
        for proc in procs where proc.isRunning {
            proc.terminate()
        }
    }
}
