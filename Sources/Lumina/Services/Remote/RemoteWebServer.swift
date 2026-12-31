import Foundation
import Network
import Darwin
import IOKit.pwr_mgt
import SystemConfiguration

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

    nonisolated static var allowsRemoteFileDeletion: Bool {
        UserDefaults.standard.bool(forKey: "lumina.remote.allowFileDeletion")
    }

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
            apiState.setAllowWebPrivateAccess(allowWebPrivateAccess)
            if !allowWebPrivateAccess {
                revokeAllPrivateSessions()
            }
        }
    }

    private weak var library: LibraryManager?
    private let listenerQueue = DispatchQueue(label: "com.lumina.remote.web.listener", qos: .userInitiated)
    private var listener: NWListener?
    nonisolated private let transcoderRegistry = RemoteProcessRegistry()
    nonisolated private let dlnaTranscoders = RemoteProcessRegistry()
    nonisolated private let privateTranscoderRegistry = RemoteProcessRegistry()
    nonisolated private let subtitleStreamRegistry = RemoteProcessRegistry()
    nonisolated private let privateSubtitleStreamRegistry = RemoteProcessRegistry()
    private var sleepAssertionID: IOPMAssertionID = 0
    private var appNapActivityToken: NSObjectProtocol?
    // A listener can be starting, waiting for a network, or temporarily down.
    // Only an explicit stop clears the user's intent to serve this port.
    private var requestedPort: UInt16?
    private var pathMonitor: NWPathMonitor?
    private var retryTask: Task<Void, Never>?
    private var retrySeconds: UInt64 = 1

    /// Lock-guarded off-MainActor state store for high-concurrency LAN HTTP APIs,
    /// snapshot/JSON caching, and Private Space session tokens (never blocks Mac UI / MPV rendering!).
    nonisolated private let apiState = RemoteAPIStateStore()

    /// Active HTTP/1.1 Keep-Alive connection sessions (fixed-length responses only; detached for streaming).
    nonisolated private let httpSessionRegistry = HTTPConnectionSessionRegistry()

    nonisolated private static let cssETag: String = makeStaticETag(RemoteWebUI.appCSSData)
    nonisolated private static let jsETag: String = makeStaticETag(RemoteWebUI.appJSData)
    nonisolated private static let cssGzipData: Data? = GzipCompressor.compress(RemoteWebUI.appCSSData)
    nonisolated private static let jsGzipData: Data? = GzipCompressor.compress(RemoteWebUI.appJSData)
    nonisolated private static let htmlGzipData: Data? = GzipCompressor.compress(RemoteWebUI.indexHTMLData)

    nonisolated private static func makeStaticETag(_ data: Data) -> String {
        var hash: UInt64 = 14695981039346656037
        for b in data {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return "\"\(String(hash, radix: 16))-\(data.count)\""
    }

    nonisolated private static var ffmpegPath: String { FFmpegLocator.ffmpegPath }

    private init() {
        let savedPort = UserDefaults.standard.integer(forKey: Self.portKey)
        self.configuredPort = (1024...65535).contains(savedPort) ? savedPort : 8096
        self.isEnabledPreference = UserDefaults.standard.bool(forKey: Self.enabledKey)
        if UserDefaults.standard.object(forKey: Self.preventSleepKey) == nil {
            self.preventSystemSleep = true
        } else {
            self.preventSystemSleep = UserDefaults.standard.bool(forKey: Self.preventSleepKey)
        }
        self.allowWebPrivateAccess = UserDefaults.standard.bool(forKey: Self.allowWebPrivateKey)
        let initialAddrs = NetworkInterfaceHelper.activeLANIPv4Addresses()
        self.lanAddresses = initialAddrs
        self.apiState.syncConfig(
            allowWebPrivateAccess: self.allowWebPrivateAccess,
            activePort: self.activePort,
            lanAddresses: initialAddrs
        )
        // Activate macOS AC/Battery + Low Power + Lid-Close/Sleep monitoring immediately
        _ = PowerStateMonitor.shared
    }

    func attach(library: LibraryManager) {
        self.library = library
        DLNAHost.shared.restart()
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
        let addrs = NetworkInterfaceHelper.activeLANIPv4Addresses()
        lanAddresses = addrs
        apiState.setAddresses(addrs, activePort: isRunning ? activePort : (requestedPort ?? activePort))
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
        if requestedPort != nil || isEnabledPreference {
            start(port: validPort)
        }
    }

    func start(port: UInt16) {
        stop()
        requestedPort = port
        resumeListening()
    }

    private func resumeListening() {
        guard let port = requestedPort, listener == nil, retryTask == nil,
              !PowerStateMonitor.shared.isSystemSleeping else { return }
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            pathMonitor = monitor
            monitor.pathUpdateHandler = { [weak self, weak monitor] _ in
                Task { @MainActor in
                    guard let self, let monitor, self.pathMonitor === monitor else { return }
                    // A wildcard listener survives Wi-Fi/Ethernet changes. Do not
                    // drop existing streams just to update the advertised IPs.
                    self.refreshAddresses()
                    // If the listener had failed into exponential backoff, cancel backoff and retry immediately on path recovery.
                    if self.listener == nil, self.requestedPort != nil,
                       !PowerStateMonitor.shared.isSystemSleeping {
                        self.retryTask?.cancel()
                        self.retryTask = nil
                        self.retrySeconds = 1
                        self.resumeListening()
                    }
                }
            }
            monitor.start(queue: listenerQueue)
        }
        refreshAddresses()
        do {
            // Strictly IPv4-only TCP listener on 0.0.0.0:<port> (no IPv6) with TCP_NODELAY for low-latency LAN headers
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOptions)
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
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                Task { @MainActor in
                    guard let self, let newListener, self.listener === newListener else { return }
                    switch state {
                    case .ready:
                        self.retrySeconds = 1
                        self.activePort = newListener.port?.rawValue ?? port
                        self.isRunning = true
                        self.lastError = nil
                        self.refreshAddresses()
                        self.syncSleepAssertion()
                        print("[RemoteWeb] IPv4 server listening on 0.0.0.0:\(self.activePort)")
                        fflush(stdout)
                    case .waiting(let error):
                        // Network.framework retries waiting listeners itself.
                        self.isRunning = false
                        self.lastError = "正在等待网络恢复：\(error.localizedDescription)"
                        self.syncSleepAssertion()
                    case .failed(let error):
                        self.retryListening(error.localizedDescription)
                    case .cancelled:
                        self.retryListening("监听已中断")
                    default:
                        break
                    }
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleIncomingConnection(connection)
            }

            newListener.service = NWListener.Service(type: "_lumina._tcp")
            self.listener = newListener
            newListener.start(queue: listenerQueue)
        } catch {
            retryListening(error.localizedDescription)
        }
    }

    private func retryListening(_ reason: String) {
        guard let port = requestedPort, retryTask == nil,
              !PowerStateMonitor.shared.isSystemSleeping else { return }
        let failed = listener
        listener = nil
        failed?.cancel()
        isRunning = false
        syncSleepAssertion()
        let delay = retrySeconds
        retrySeconds = min(delay * 2, 60)
        lastError = "端口 \(port) 暂时不可用：\(reason)，\(delay) 秒后重试"
        retryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            self.resumeListening()
        }
    }

    private func pauseListening() {
        retryTask?.cancel()
        retryTask = nil
        retrySeconds = 1
        pathMonitor?.cancel()
        pathMonitor = nil
        let old = listener
        listener = nil
        old?.cancel()
        isRunning = false
        lastError = nil
    }

    func stop() {
        requestedPort = nil
        pauseListening()
        httpSessionRegistry.cancelAll()
        syncSleepAssertion()
        revokeAllPrivateSessions()
        transcoderRegistry.terminateAll()
        subtitleStreamRegistry.terminateAll()
    }

    /// Reacts to AC <-> Battery or macOS Low Power Mode changes in real time.
    func handlePowerStateChanged() {
        syncSleepAssertion()
    }

    /// Only actual system sleep pauses LAN services. A display change alone
    /// (including switching to a docked external display) leaves them intact.
    func handleSystemWillSleep() {
        DLNAHost.shared.stop()
        pauseListening()
        releaseSleepAssertion()
        // Immediately wipe Private Space web sessions, open private DB, plaintext caches & key BEFORE sleep.
        revokeAllPrivateSessions()
        // Terminate all active normal & private ffmpeg transcoders immediately
        transcoderRegistry.terminateAll()
        privateTranscoderRegistry.terminateAll()
        subtitleStreamRegistry.terminateAll()
        privateSubtitleStreamRegistry.terminateAll()
        // Close any remaining Keep-Alive sockets.
        httpSessionRegistry.cancelAll()
    }

    func handleSystemDidWake() {
        DLNAHost.shared.restart()
        if requestedPort != nil && listener == nil && retryTask == nil {
            // Preserve the previous wake policy: old web tokens cannot resume.
            revokeAllPrivateSessions()
            resumeListening()
        }
        syncSleepAssertion()
    }

    func activeTranscodeCount(includePrivate: Bool) -> Int {
        let normal = transcoderRegistry.activeCount()
        let priv = includePrivate ? privateTranscoderRegistry.activeCount() : 0
        return normal + priv + dlnaTranscoders.activeCount()
    }

    /// Immediately revokes all browser Private Space sessions, kills private web transcoders, and closes web private DB handle.
    func revokeAllPrivateSessions() {
        let closedDB = apiState.revokeAllPrivateSessions()
        privateTranscoderRegistry.terminateAll()
        privateSubtitleStreamRegistry.terminateAll()
        SeekThumbnailService.shared.purgePrivateCache()
        SubtitleService.purgePrivateCache()
        BackgroundTaskCenter.shared.purgePrivateTasks()
        closedDB?.close()
        if !(library?.isPrivateMode ?? false) {
            SMBStreamingServer.shared.purgePrivateTargets()
            PrivateSpaceManager.shared.lock()
        }
    }

    private func releaseSleepAssertion() {
        if let token = appNapActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            appNapActivityToken = nil
        }
        if sleepAssertionID != 0 {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
        }
        isPreventingSleep = false
    }

    /// Holds `PreventUserIdleSystemSleep` + disables App Nap ONLY when running, opted in, on AC power,
    /// not in Low Power Mode, and not sleeping. Automatically releases on battery or lid-close sleep.
    func syncSleepAssertion() {
        let power = PowerStateMonitor.shared
        let shouldHold = PowerStateMonitor.shouldAllowPreventSleep(
            isServerRunning: isRunning || DLNAHost.shared.endpoint != nil,
            userOptIn: preventSystemSleep,
            isOnACPower: power.isOnACPower,
            isLowPowerMode: power.isLowPowerMode,
            isSystemSleeping: power.isSystemSleeping
        )
        if shouldHold {
            if appNapActivityToken == nil {
                appNapActivityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.idleSystemSleepDisabled, .userInitiated, .automaticTerminationDisabled, .suddenTerminationDisabled],
                    reason: "Lumina 局域网网页与投屏服务运行中（插电模式）"
                )
            }
            if sleepAssertionID == 0 {
                var id: IOPMAssertionID = 0
                let reason = "Lumina 局域网共享运行中（插电模式）" as CFString
                let rc = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    reason,
                    &id
                )
                if rc == kIOReturnSuccess {
                    sleepAssertionID = id
                }
            }
            isPreventingSleep = (sleepAssertionID != 0 || appNapActivityToken != nil)
        } else {
            releaseSleepAssertion()
        }
    }

    // MARK: - HTTP Connection Handling (HTTP/1.1 Keep-Alive for Fixed-Length Responses)

    nonisolated func acceptDLNA(_ connection: NWConnection, endpoint: DLNAEndpoint) {
        handleIncomingConnection(connection, dlna: endpoint)
    }

    nonisolated func stopDLNATranscodes() { dlnaTranscoders.terminateAll() }

    nonisolated private func handleIncomingConnection(_ connection: NWConnection, dlna: DLNAEndpoint? = nil) {
        let connQueue = DispatchQueue(label: "com.lumina.remote.http.\(UUID().uuidString.prefix(6))", qos: .userInitiated)
        let session = HTTPConnectionSession(connection: connection, queue: connQueue, dlna: dlna)
        httpSessionRegistry.register(session, for: connection)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            if case .cancelled = state {
                if let connection {
                    self?.httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
                    connection.stateUpdateHandler = nil
                }
            } else if case .failed = state {
                if let connection {
                    self?.httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
                    connection.stateUpdateHandler = nil
                }
            }
        }
        connection.start(queue: connQueue)
        armIdleTimeout(session: session)
        receiveHTTPRequest(connection: connection, buffer: Data(), queue: connQueue)
    }

    nonisolated private func armIdleTimeout(session: HTTPConnectionSession) {
        session.scheduleIdleTimeout(seconds: 15) { [weak self, weak session] in
            guard let session else { return }
            let conn = session.connection
            self?.httpSessionRegistry.remove(for: conn)
            conn.cancel()
        }
    }

    nonisolated private func receiveHTTPRequest(connection: NWConnection, buffer: Data, queue: DispatchQueue) {
        // Fast path: handle already-buffered pipelined request without waiting for another socket read
        if let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
            processBufferedHTTPRequest(connection: connection, accumulated: buffer, headerEnd: headerEnd, isComplete: false, queue: queue)
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                self.httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
                connection.cancel()
                return
            }
            var acc = buffer
            if let data { acc.append(data) }

            if let headerEnd = acc.range(of: Data("\r\n\r\n".utf8)) {
                self.processBufferedHTTPRequest(connection: connection, accumulated: acc, headerEnd: headerEnd, isComplete: isComplete, queue: queue)
            } else if isComplete || acc.count > 65536 {
                self.httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
                connection.cancel()
            } else {
                self.receiveHTTPRequest(connection: connection, buffer: acc, queue: queue)
            }
        }
    }

    nonisolated private func processBufferedHTTPRequest(
        connection: NWConnection,
        accumulated acc: Data,
        headerEnd: Range<Data.Index>,
        isComplete: Bool,
        queue: DispatchQueue
    ) {
        let headerData = acc.subdata(in: 0..<headerEnd.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
            sendPlain(connection, status: "400 Bad Request", body: "Bad Request")
            return
        }
        // Strict HTTP/1.1 framing checks prevent Keep-Alive desync / request smuggling
        if let encoding = parseHeader(headerText, name: "transfer-encoding") {
            if httpSessionRegistry.lookup(for: connection)?.dlna != nil,
               headerText.hasPrefix("POST "), encoding.lowercased() == "chunked",
               case .absent = parseStrictContentLength(headerText),
               headerText.components(separatedBy: "\r\n").filter({
                   $0.prefix(while: { $0 != ":" }).trimmingCharacters(in: .whitespaces).lowercased() == "transfer-encoding"
               }).count == 1 {
                receiveDLNAChunks(DLNAChunkedBody(), data: Data(acc[headerEnd.upperBound...]),
                                  connection: connection, header: headerText, complete: isComplete, queue: queue)
                return
            }
            httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
            sendPlain(connection, status: "501 Not Implemented", body: "Transfer-Encoding not supported")
            return
        }
        let contentLength: Int
        switch parseStrictContentLength(headerText) {
        case .absent:
            contentLength = 0
        case .valid(let len):
            if len > 256 * 1024 {
                httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
                sendPlain(connection, status: "413 Payload Too Large", body: "Payload Too Large")
                return
            }
            contentLength = len
        case .invalid:
            httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
            sendPlain(connection, status: "400 Bad Request", body: "Invalid Content-Length")
            return
        }

        let bodyStart = headerEnd.upperBound
        let availableBody = acc.count - bodyStart
        if contentLength > 0 && availableBody < contentLength {
            if isComplete {
                // Client closed before sending full body — abort cleanly without dispatching partial payload
                httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
                connection.cancel()
                return
            }
            let currentBody = acc.subdata(in: bodyStart..<acc.count)
            receiveRemainingBody(
                connection: connection,
                headerText: headerText,
                body: currentBody,
                expectedLength: contentLength,
                queue: queue
            )
            return
        }
        let bodyEnd = bodyStart + contentLength
        let currentBody = contentLength > 0 ? acc.subdata(in: bodyStart..<bodyEnd) : Data()
        let trailing = bodyEnd < acc.count ? acc.subdata(in: bodyEnd..<acc.count) : Data()
        configureSessionForRequest(connection: connection, headerText: headerText, trailing: trailing)
        dispatchHTTPRequest(headerText: headerText, body: currentBody, connection: connection, queue: queue)
    }

    nonisolated private func receiveDLNAChunks(_ decoder: DLNAChunkedBody, data: Data, connection: NWConnection,
                                                 header: String, complete: Bool, queue: DispatchQueue) {
        do {
            if let body = try decoder.append(data) {
                configureSessionForRequest(connection: connection, headerText: header, trailing: Data())
                dispatchHTTPRequest(headerText: header, body: body, connection: connection, queue: queue)
                return
            }
            guard !complete else { throw DLNAError.invalid }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] bytes, _, done, error in
                guard let self, error == nil else { connection.cancel(); return }
                self.receiveDLNAChunks(decoder, data: bytes ?? Data(), connection: connection,
                                       header: header, complete: done, queue: queue)
            }
        } catch {
            sendPlain(connection, status: "400 Bad Request", body: "Invalid DLNA request body")
        }
    }

    nonisolated private func configureSessionForRequest(connection: NWConnection, headerText: String, trailing: Data) {
        guard let session = httpSessionRegistry.lookup(for: connection) else { return }
        session.cancelIdleTimer()
        let firstLine = headerText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let isHead = parts.first.map { $0.uppercased() == "HEAD" } ?? false
        let isHTTP11 = parts.count >= 3 && parts[2].uppercased() == "HTTP/1.1"
        let connHeader = parseHeader(headerText, name: "connection")?.lowercased() ?? ""
        let wantsClose = connHeader.contains("close")
        let acceptsGzip = parseHeader(headerText, name: "accept-encoding")?.lowercased().contains("gzip") ?? false
        session.beginRequest(keepAlive: session.dlna == nil && isHTTP11 && !wantsClose, acceptsGzip: session.dlna == nil && acceptsGzip, isHead: isHead, trailingBuffer: trailing)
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
                self.httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
                connection.cancel()
                return
            }
            var acc = body
            if let data { acc.append(data) }
            if acc.count >= expectedLength {
                let actualBody = acc.count > expectedLength ? acc.subdata(in: 0..<expectedLength) : acc
                let trailing = acc.count > expectedLength ? acc.subdata(in: expectedLength..<acc.count) : Data()
                self.configureSessionForRequest(connection: connection, headerText: headerText, trailing: trailing)
                self.dispatchHTTPRequest(headerText: headerText, body: actualBody, connection: connection, queue: queue)
            } else if isComplete {
                // Truncated request body on client EOF: drop socket cleanly
                self.httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
                connection.cancel()
            } else {
                self.receiveRemainingBody(connection: connection, headerText: headerText, body: acc, expectedLength: expectedLength, queue: queue)
            }
        }
    }

    private enum ContentLengthParseResult {
        case absent
        case valid(Int)
        case invalid
    }

    nonisolated private func parseStrictContentLength(_ headerText: String) -> ContentLengthParseResult {
        var found: Int?
        for line in headerText.components(separatedBy: "\r\n").dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "content-length" {
                    let raw = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    guard !raw.isEmpty, raw.allSatisfy(\.isASCII), raw.allSatisfy(\.isNumber), let val = Int(raw), val >= 0 else {
                        return .invalid
                    }
                    if let prev = found, prev != val { return .invalid }
                    found = val
                }
            }
        }
        return found.map { .valid($0) } ?? .absent
    }

    nonisolated private static func validators(_ header: String) -> [String] {
        header.split(separator: ",").map { part in
            let tag = part.trimmingCharacters(in: .whitespaces)
            return tag.hasPrefix("W/") ? String(tag.dropFirst(2)) : tag
        }
    }

    nonisolated private static func etagMatches(ifNoneMatch: String?, etag: String) -> Bool {
        guard let ifNoneMatch else { return false }
        return validators(ifNoneMatch).contains { $0 == "*" || $0 == etag }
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

    /// Validates the HTTP `Host` header against local/LAN/private IPv4 & `.local` hosts to stop DNS rebinding attacks
    /// while remaining completely transparent (zero-login) for legitimate LAN devices.
    nonisolated internal static func isAllowedHostHeader(
        _ hostHeader: String?,
        activePort: UInt16,
        lanAddresses: [LocalIPv4Address]
    ) -> Bool {
        guard let raw = hostHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let lower = raw.lowercased()
        // Parse host and optional :port (IPv4/hostname only)
        let host: String
        let port: UInt16
        if let colonIdx = lower.lastIndex(of: ":"), !lower.contains("]") {
            let portStr = String(lower[lower.index(after: colonIdx)...])
            guard let parsedPort = UInt16(portStr) else { return false }
            host = String(lower[..<colonIdx])
            port = parsedPort
        } else {
            host = lower
            port = 80
        }
        guard !host.isEmpty else { return false }
        if activePort > 0 && port != activePort { return false }
        if host == "localhost" || host == "127.0.0.1" { return true }
        if lanAddresses.contains(where: { $0.ip.lowercased() == host }) { return true }
        if host.hasSuffix(".local"), host.count > 6,
           host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }) {
            return true
        }
        return isPrivateIPv4Literal(host)
    }

    nonisolated private static func isPrivateIPv4Literal(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for p in parts {
            guard !p.isEmpty, p.allSatisfy(\.isNumber), let v = UInt8(p) else { return false }
            octets.append(v)
        }
        let a = octets[0], b = octets[1]
        if a == 10 { return true }                                  // 10.0.0.0/8
        if a == 127 { return true }                                 // 127.0.0.0/8
        if a == 172 && (16...31).contains(b) { return true }        // 172.16.0.0/12
        if a == 192 && b == 168 { return true }                     // 192.168.0.0/16
        if a == 169 && b == 254 { return true }                     // 169.254.0.0/16 link-local
        if a == 100 && (64...127).contains(b) { return true }       // 100.64.0.0/10 CGNAT / Tailscale
        return false
    }

    /// Blocks cross-site CSRF on state-changing requests (`POST`, `DELETE`, `PUT`, `PATCH`)
    /// by checking `Sec-Fetch-Site` and ensuring `Origin` (or `Referer` if `Origin` is absent) matches `Host`.
    nonisolated internal static func isSameOriginMutation(
        method: String,
        hostHeader: String?,
        originHeader: String?,
        refererHeader: String?,
        secFetchSiteHeader: String? = nil
    ) -> Bool {
        let upper = method.uppercased()
        guard upper == "POST" || upper == "DELETE" || upper == "PUT" || upper == "PATCH" else {
            return true
        }
        if let sfs = secFetchSiteHeader?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           sfs == "cross-site" {
            return false
        }
        guard let hostRaw = hostHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !hostRaw.isEmpty else {
            return false
        }
        let (expectedHost, expectedPort) = parseHostPort(hostRaw, defaultPort: 80)
        guard !expectedHost.isEmpty else { return false }

        if let origin = originHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !origin.isEmpty {
            if origin.lowercased() == "null" { return false }
            guard let url = URL(string: origin),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let originHost = url.host?.lowercased() else {
                return false
            }
            let originPort = url.port ?? (scheme == "https" ? 443 : 80)
            return originHost == expectedHost && originPort == expectedPort
        }

        if let referer = refererHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !referer.isEmpty {
            guard let url = URL(string: referer),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let refHost = url.host?.lowercased() else {
                return false
            }
            let refPort = url.port ?? (scheme == "https" ? 443 : 80)
            return refHost == expectedHost && refPort == expectedPort
        }
        return true
    }

    nonisolated private static func parseHostPort(_ raw: String, defaultPort: Int) -> (String, Int) {
        let lower = raw.lowercased()
        if let colon = lower.lastIndex(of: ":"), !lower.contains("]") {
            let p = Int(lower[lower.index(after: colon)...]) ?? defaultPort
            return (String(lower[..<colon]), p)
        }
        return (lower, defaultPort)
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

        // Transparent LAN security: block DNS rebinding via Host validation & block cross-site CSRF on mutations
        let hostHeader = parseHeader(headerText, name: "host")
        let originHeader = parseHeader(headerText, name: "origin")
        let refererHeader = parseHeader(headerText, name: "referer")
        let secFetchSiteHeader = parseHeader(headerText, name: "sec-fetch-site")
        guard let session = httpSessionRegistry.lookup(for: connection) else { connection.cancel(); return }
        // The independent DLNA listener can never fall through to Web management routes.
        if let endpoint = session.dlna {
            guard let peer = DLNAEndpoint.peerIP(connection),
                  let base = endpoint.baseURL(host: hostHeader, peer: peer),
                  !endpoint.stopped.isSet, originHeader == nil, secFetchSiteHeader == nil else {
                sendPlain(connection, status: "403 Forbidden", body: "Forbidden")
                return
            }
            guard let dlnaPath = UPnP.requestPath(rawTarget, base: base) else {
                sendPlain(connection, status: "400 Bad Request", body: "Invalid DLNA request target")
                return
            }
            serveDLNA(endpoint, base: base, peer: peer, method: method, path: dlnaPath,
                      queryItems: queryItems, body: body, range: parseHeader(headerText, name: "range"),
                      connection: connection, queue: queue)
            return
        }
        let cfgSnap = apiState.infoConfigSnapshot()
        guard Self.isAllowedHostHeader(hostHeader, activePort: cfgSnap.activePort, lanAddresses: cfgSnap.lanAddresses) else {
            sendPlain(connection, status: "403 Forbidden", body: "Forbidden Host")
            return
        }

        if method == "OPTIONS" {
            // Reject cross-origin preflights cleanly without exposing wildcard ACAO
            guard Self.isSameOriginMutation(method: "POST", hostHeader: hostHeader, originHeader: originHeader, refererHeader: refererHeader, secFetchSiteHeader: secFetchSiteHeader) else {
                sendPlain(connection, status: "403 Forbidden", body: "Cross-origin requests are not allowed")
                return
            }
            let session = httpSessionRegistry.lookup(for: connection)
            let keepAlive = session?.shouldKeepAlive ?? false
            var resp = "HTTP/1.1 204 No Content\r\n"
            resp += keepAlive ? "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=100\r\n\r\n" : "Connection: close\r\n\r\n"
            connection.send(content: Data(resp.utf8), completion: .contentProcessed { [weak self] error in
                self?.finishFixedLengthResponse(connection, session: keepAlive ? session : nil, error: error)
            })
            return
        }

        guard Self.isSameOriginMutation(method: method, hostHeader: hostHeader, originHeader: originHeader, refererHeader: refererHeader, secFetchSiteHeader: secFetchSiteHeader) else {
            sendJSON(connection, status: "403 Forbidden", payload: ["error": "已拦截跨站请求（仅允许同源局域网页面操作）"])
            return
        }

        let ifNoneMatch = parseHeader(headerText, name: "if-none-match")

        // Static Web UI Assets (/assets/app.css, /assets/app.js) with ETag / 304 Not Modified + pre-compressed GZIP
        if (method == "GET" || method == "HEAD") && path == "/assets/app.css" {
            if Self.etagMatches(ifNoneMatch: ifNoneMatch, etag: Self.cssETag) {
                sendNotModified(connection, etag: Self.cssETag, cacheControl: "no-cache")
            } else {
                sendData(connection, status: "200 OK", contentType: "text/css; charset=utf-8", data: RemoteWebUI.appCSSData, extraHeaders: "Cache-Control: no-cache\r\nETag: \(Self.cssETag)\r\n", precompressedGzip: Self.cssGzipData)
            }
            return
        }
        if (method == "GET" || method == "HEAD") && path == "/assets/app.js" {
            if Self.etagMatches(ifNoneMatch: ifNoneMatch, etag: Self.jsETag) {
                sendNotModified(connection, etag: Self.jsETag, cacheControl: "no-cache")
            } else {
                sendData(connection, status: "200 OK", contentType: "application/javascript; charset=utf-8", data: RemoteWebUI.appJSData, extraHeaders: "Cache-Control: no-cache\r\nETag: \(Self.jsETag)\r\n", precompressedGzip: Self.jsGzipData)
            }
            return
        }
        if (method == "GET" || method == "HEAD") && (path == "/" || path == "/index.html") {
            sendData(connection, status: "200 OK", contentType: "text/html; charset=utf-8", data: RemoteWebUI.indexHTMLData, extraHeaders: "Cache-Control: no-cache\r\n", precompressedGzip: Self.htmlGzipData)
            return
        }

        let segments = path.split(separator: "/").map(String.init)
        guard segments.first == "api" else {
            // Fallback SPA routing (/watch/:id, /series/:id, /private/..., etc.)
            if method == "GET" || method == "HEAD" {
                sendData(connection, status: "200 OK", contentType: "text/html; charset=utf-8", data: RemoteWebUI.indexHTMLData, extraHeaders: "Cache-Control: no-cache\r\n", precompressedGzip: Self.htmlGzipData)
            } else {
                sendPlain(connection, status: "404 Not Found", body: "Not Found")
            }
            return
        }

        // Route API calls completely off @MainActor so LAN browsing/thumbs/streaming NEVER stall Mac UI or MPV OpenGL!
        let privateTokenHeader = parseHeader(headerText, name: "x-lumina-private-token")
        let rangeHeader = parseHeader(headerText, name: "range")
        let apiSegments = Array(segments.dropFirst())
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else {
                connection.cancel()
                return
            }
            await self.handleAPI(
                method: method,
                segments: apiSegments,
                queryItems: queryItems,
                rangeHeader: rangeHeader,
                ifNoneMatch: ifNoneMatch,
                privateTokenHeader: privateTokenHeader,
                body: body,
                connection: connection,
                queue: queue
            )
        }
    }

    // MARK: - Normal-Space Snapshot (Precomputed Sections, Strictly Isolated from Private Space)

    struct NormalLibrarySnapshot: @unchecked Sendable {
        private(set) var dataVersion: Int64
        let sources: [MediaSource]
        let sourcesById: [UUID: MediaSource]
        private let baseItems: [MediaItem]
        private let offsets: [UUID: Int]
        // SQLite connection counters can repeat after a restart. Only in-place progress
        // patches retain the same base. A new scan or a missed version forces a full GET.
        private let baseID = UUID()
        private let baseVersion: Int64
        private var progress: [UUID: (item: MediaItem, version: Int64)] = [:]
        private var tagPrefix: String { "\"lib-v8-\(baseID.uuidString)-" }
        var libraryETag: String { "\(tagPrefix)\(dataVersion)\"" }

        func changes(since header: String) -> [MediaItem]? {
            // Include all edits since the oldest compatible validator in the list.
            let versions = RemoteWebServer.validators(header).compactMap { tag -> Int64? in
                guard tag.hasPrefix(tagPrefix), tag.hasSuffix("\""),
                      let version = Int64(tag.dropFirst(tagPrefix.count).dropLast()),
                      version >= baseVersion, version < dataVersion else { return nil }
                return version
            }
            guard let version = versions.min() else { return nil }
            let items = progress.values.compactMap { $0.version > version ? $0.item : nil }
            return items.isEmpty || items.count > 256 ? nil : items
        }
        private let homeMediaSourceIds: Set<UUID>
        let cinemaCount: Int
        let homeMediaIds: [UUID]
        let recentlyAddedIds: [UUID]
        let movieIds: [UUID]
        private(set) var continueWatchingItems: [MediaItem]
        private let series: [SeriesGroup]
        var seriesCount: Int { series.count }
        private let fallbackHero: UUID?
        var heroItem: MediaItem? {
            continueWatchingItems.first { !$0.isIncompleteDownload } ?? fallbackHero.flatMap { item(id: $0) }
        }

        struct SourceSummary {
            var videos = 0
            var photos = 0
            var cover: MediaItem?
        }
        let summaries: [UUID: SourceSummary]

        init(dataVersion: Int64, sources: [MediaSource], items: [MediaItem]) {
            self.baseVersion = dataVersion
            self.dataVersion = dataVersion
            self.sources = sources
            self.baseItems = items
            self.sourcesById = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
            self.offsets = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
            var summaries: [UUID: SourceSummary] = [:]
            for item in items {
                var summary = summaries[item.sourceId] ?? SourceSummary()
                if item.mediaKind == .photo { summary.photos += 1 } else { summary.videos += 1 }
                if item.thumbnailPath != nil,
                   summary.cover.map({ item.relativePath.localizedStandardCompare($0.relativePath) == .orderedAscending }) ?? true {
                    summary.cover = item
                }
                summaries[item.sourceId] = summary
            }
            self.summaries = summaries
            let homeIds = Set(sources.filter { $0.contentType == .homeMedia }.map(\.id))
            self.homeMediaSourceIds = homeIds
            let cinema = items.filter { !homeIds.contains($0.sourceId) && $0.mediaKind != .photo }
            self.cinemaCount = cinema.count
            self.homeMediaIds = items
                .filter { homeIds.contains($0.sourceId) || $0.mediaKind == .photo }
                .sorted { ($0.capturedAt ?? $0.modifiedAt) > ($1.capturedAt ?? $1.modifiedAt) }
                .map(\.id)
            let cw = cinema
                .filter(\.isInProgress)
                .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
            self.continueWatchingItems = cw
            let recent = cinema.sorted { $0.modifiedAt > $1.modifiedAt }
            self.recentlyAddedIds = recent.prefix(24).map(\.id)
            self.movieIds = cinema
                .filter { $0.mediaKind != .episode }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                .map(\.id)
            let episodes = cinema.filter { $0.mediaKind == .episode }
            self.series = SeriesGroup.grouped(episodes)

            self.fallbackHero = (recent.first { $0.thumbnailPath != nil && !$0.isIncompleteDownload }
                ?? recent.first { !$0.isIncompleteDownload } ?? recent.first)?.id
        }

        func item(id: UUID) -> MediaItem? {
            progress[id]?.item ?? offsets[id].map { baseItems[$0] }
        }
        func source(for item: MediaItem) -> MediaSource? { sourcesById[item.sourceId] }

        func mapItems<T>(_ transform: (MediaItem) -> T) -> [T] {
            baseItems.map { transform(progress[$0.id]?.item ?? $0) }
        }

        func mapSeries<T>(matching ids: Set<String>? = nil, _ transform: (SeriesGroup) -> T) -> [T] {
            if let ids, ids.isEmpty { return [] }
            return series.compactMap { group -> T? in
                if let ids, !ids.contains(group.id) { return nil }
                guard !progress.isEmpty else { return transform(group) }
                var updated = group
                for (i, episode) in group.episodes.enumerated() {
                    if let change = progress[episode.id]?.item { updated.episodes[i] = change }
                }
                return transform(updated)
            }
        }

        /// Returns a new snapshot with a single item's playback progress patched in-memory (zero SQLite table scan!).
        func patchingProgress(
            itemId: UUID,
            position: Double,
            duration: Double?,
            isWatched: Bool,
            playedAt: Date,
            newVersion: Int64
        ) -> NormalLibrarySnapshot? {
            guard var changed = item(id: itemId) else { return nil }
            changed.playbackPosition = position
            if let duration, duration > 1 { changed.duration = duration }
            changed.isWatched = isWatched
            changed.lastPlayedAt = playedAt
            var next = self
            next.dataVersion = newVersion
            next.progress[itemId] = (changed, newVersion)
            next.continueWatchingItems.removeAll { $0.id == itemId }
            if changed.isInProgress && changed.mediaKind != .photo && !homeMediaSourceIds.contains(changed.sourceId) {
                let i = next.continueWatchingItems.firstIndex {
                    let date = $0.lastPlayedAt ?? .distantPast
                    return date < playedAt || (date == playedAt && (offsets[$0.id] ?? 0) > (offsets[itemId] ?? 0))
                } ?? next.continueWatchingItems.count
                next.continueWatchingItems.insert(changed, at: i)
            }
            return next
        }
    }

    func cancelHeadlessProbes(for sourceIDs: [UUID]) {
        for id in sourceIDs { apiState.cancelHeadlessProbe(sourceId: id) }
    }

    /// Called after the source transaction commits, including Web-only libraries.
    func retireSource(_ id: UUID, itemIDs: [UUID], isPrivate: Bool) {
        if !isPrivate {
            if DLNAHost.shared.selected.contains(id) {
                DLNAHost.shared.select(id, false)
            }
            BackgroundTaskCenter.shared.clearScanWarning(sourceID: id)
        }
        apiState.cancelHeadlessProbe(sourceId: id)
        retireMedia(itemIDs, isPrivate: isPrivate)
    }

    func retireMedia(_ itemIDs: [UUID], isPrivate: Bool) {
        guard !itemIDs.isEmpty else { return }
        if !isPrivate {
            SavedVideos.shared.remove(Set(itemIDs))
        }
        terminateTranscoders(itemIds: itemIDs, isPrivate: isPrivate)
        SMBStreamingServer.shared.prepareForFileDeletion(itemIds: itemIDs, isPrivate: isPrivate)
        SeekThumbnailService.shared.purgeItems(itemIDs, isPrivate: isPrivate)
        SubtitleService.purgeItemCaches(itemIDs)
        WebThumbnailByteCache.shared.clear(isPrivate: isPrivate)
        if isPrivate { PrivateThumbnailCache.shared.clear() }
        else { ThumbnailMemoryCache.shared.clear() }
        invalidateSnapshotCache(isPrivate: isPrivate)
    }

    func terminateTranscoders(itemIds: [UUID], isPrivate: Bool) {
        let registry = isPrivate ? privateTranscoderRegistry : transcoderRegistry
        let subReg = isPrivate ? privateSubtitleStreamRegistry : subtitleStreamRegistry
        let ids = Set(itemIds)
        registry.terminate(itemIds: ids)
        subReg.terminate(itemIds: ids)
        if !isPrivate {
            dlnaTranscoders.terminate(itemIds: ids)
            DLNAHost.shared.retireItems(ids)
        }
    }

    nonisolated func patchLocalProgress(itemId: UUID, position: Double, duration: Double?, watched: Bool,
                                         playedAt: Date, before: Int64, after: Int64) {
        apiState.patchProgressOrInvalidate(isPrivate: false, privateGen: nil, itemId: itemId,
            position: position, duration: duration, isWatched: watched, playedAt: playedAt,
            verBefore: before, verAfter: after)
    }

    nonisolated func invalidateSnapshotCache(isPrivate isPriv: Bool) {
        apiState.invalidateSnapshotCache(isPrivate: isPriv)
    }

    // Separate cold builds by space and payload type. Hot hits never wait on these locks.
    nonisolated private let normalBuild = NSLock()
    nonisolated private let privateBuild = NSLock()
    nonisolated private let normalEncoding = NSLock()
    nonisolated private let privateEncoding = NSLock()

    nonisolated private func normalSnapshot() -> NormalLibrarySnapshot {
        let db = DatabaseManager.shared
        var ver = db.currentDataVersion()
        if let cached = apiState.cachedSnapshot(isPrivate: false, expectedVersion: ver) {
            return cached
        }
        normalBuild.lock()
        defer { normalBuild.unlock() }
        ver = db.currentDataVersion()
        if let cached = apiState.cachedSnapshot(isPrivate: false, expectedVersion: ver) { return cached }
        let snap = NormalLibrarySnapshot(dataVersion: ver, sources: db.fetchSources(), items: db.fetchAllItems())
        apiState.storeSnapshot(snap, isPrivate: false, privateGen: nil)
        return snap
    }

    nonisolated private func resolvePrivateDatabase(privateGen: UInt64) -> DatabaseManager? {
        guard PrivateSpaceManager.shared.isSessionValid(generation: privateGen) else { return nil }
        return apiState.resolvePrivateDatabase(privateGen: privateGen)
    }

    nonisolated private func privateSnapshot(privateGen: UInt64) -> NormalLibrarySnapshot? {
        guard let db = resolvePrivateDatabase(privateGen: privateGen) else { return nil }
        var ver = db.currentDataVersion()
        if let cached = apiState.cachedSnapshot(isPrivate: true, expectedVersion: ver) {
            return cached
        }
        privateBuild.lock()
        defer { privateBuild.unlock() }
        ver = db.currentDataVersion()
        if let cached = apiState.cachedSnapshot(isPrivate: true, expectedVersion: ver) { return cached }
        let snap = NormalLibrarySnapshot(dataVersion: ver, sources: db.fetchSources(), items: db.fetchAllItems())
        guard PrivateSpaceManager.shared.isSessionValid(generation: privateGen) else { return nil }
        apiState.storeSnapshot(snap, isPrivate: true, privateGen: privateGen, database: db)
        return snap
    }

    nonisolated private func buildRemoteAccess(for source: MediaSource, isPrivate: Bool) -> RemoteSourceAccess? {
        let password = source.keychainAccount.flatMap { account in
            isPrivate
                ? PrivateSpaceManager.shared.loadPrivatePassword(account: account)
                : KeychainService.loadPassword(account: account)
        }
        return RemoteSourceAccess.make(for: source, passwordOverride: password)
    }

    nonisolated private func bridgeInputString(for item: MediaItem, source: MediaSource, isPrivate: Bool) -> String? {
        guard let access = buildRemoteAccess(for: source, isPrivate: isPrivate) else { return nil }
        let target = SMBStreamingServer.StreamTarget(access: access, source: source, item: item, isPrivate: isPrivate)
        if case .local(let path) = target.source { return path }
        return SMBStreamingServer.shared.register(itemId: item.id, target: target)?.absoluteString
    }

    nonisolated private func generateSessionToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private func isValidPrivateToken(_ token: String?) -> Bool {
        guard let token, !token.isEmpty else { return false }
        guard PrivateSpaceManager.shared.currentSessionGeneration() != nil else { return false }
        return apiState.isValidPrivateToken(token)
    }

    private struct SpaceAPIContext {
        let snapshot: NormalLibrarySnapshot
        let database: DatabaseManager
        let isPrivate: Bool
        let privateToken: String?
        let privateGen: UInt64?

        var sourceSession: WebSourceSession {
            WebSourceSession(database: database, token: privateToken, generation: privateGen)
        }

        var apiPrefix: String { isPrivate ? "/api/private" : "/api" }
        var mediaCacheHeader: String { isPrivate ? "Cache-Control: no-store, private\r\n" : "Cache-Control: public, max-age=86400\r\n" }
        var previewCacheHeader: String { isPrivate ? "Cache-Control: no-store, private\r\n" : "Cache-Control: public, max-age=3600\r\n" }
        var subtitleCacheHeader: String { isPrivate ? "Cache-Control: no-store, private\r\n" : "" }
    }

    nonisolated private func handleAPI(
        method: String,
        segments: [String],
        queryItems: [URLQueryItem],
        rangeHeader: String?,
        ifNoneMatch: String?,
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
                ifNoneMatch: ifNoneMatch,
                token: token,
                body: body,
                connection: connection,
                queue: queue
            )
            return
        }

        if segments == ["cast"] {
            await handleCast(method: method, body: body, connection: connection)
            return
        }
        let snap = normalSnapshot()

        if method == "POST", segments == ["saved"] {
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let raw = json["item"] as? String, let id = UUID(uuidString: raw),
                  let item = snap.item(id: id), item.mediaKind != .photo,
                  let list = json["list"] as? String, ["favorites", "later"].contains(list),
                  let saved = json["saved"] as? Bool else {
                sendJSON(connection, status: "400 Bad Request", payload: ["error": "影片或列表无效"])
                return
            }
            await MainActor.run { SavedVideos.shared.set(id, list: list, saved: saved) }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // GET /api/info
        if method == "GET" && segments == ["info"] {
            let cfg = apiState.infoConfigSnapshot()
            let uiMeta: (castEnabled: Bool, castTitle: String, castDevice: String, scanWarnings: [String: String], saved: [String: [String]]) = await MainActor.run {
                let h = DLNAHost.shared
                let cast = h.canControlFromWeb ? (true, h.playingTitle, h.activeDeviceName) : (false, "", "")
                return (cast.0, cast.1, cast.2, BackgroundTaskCenter.shared.scanWarnings, SavedVideos.shared.lists)
            }
            let payload: [String: Any] = [
                "name": "Lumina",
                "hostName": cfg.hostName,
                "scanWarnings": uiMeta.scanWarnings,
                "saved": uiMeta.saved,
                "version": AppVersions.appVersion,
                "port": cfg.activePort,
                "webPrivateEnabled": cfg.allowWebPrivateAccess,
                "castEnabled": uiMeta.castEnabled,
                "allowFileDeletion": Self.allowsRemoteFileDeletion,
                "castActiveTitle": uiMeta.castTitle,
                "castActiveDevice": uiMeta.castDevice,
                "ipv4Addresses": cfg.lanAddresses.map { ["interface": $0.interfaceName, "label": $0.displayLabel, "ip": $0.ip, "url": $0.urlString(port: cfg.activePort)] },
                "counts": [
                    "sources": snap.sources.count,
                    "movies": snap.movieIds.count,
                    "shows": snap.seriesCount,
                    "videos": snap.cinemaCount,
                    "homeMedia": snap.homeMediaIds.count
                ]
            ]
            sendJSON(connection, status: "200 OK", payload: payload)
            return
        }

        let ctx = SpaceAPIContext(snapshot: snap, database: .shared, isPrivate: false, privateToken: nil, privateGen: nil)
        await handleSpaceMediaAPI(
            context: ctx,
            method: method,
            segments: segments,
            queryItems: queryItems,
            rangeHeader: rangeHeader,
            ifNoneMatch: ifNoneMatch,
            body: body,
            connection: connection,
            queue: queue
        )
    }

    /// Unified media endpoint handler shared by Normal Space (`/api/...`) and Private Space (`/api/private/...`).
    nonisolated private func handleSpaceMediaAPI(
        context: SpaceAPIContext,
        method: String,
        segments: [String],
        queryItems: [URLQueryItem],
        rangeHeader: String?,
        ifNoneMatch: String?,
        body: Data,
        connection: NWConnection,
        queue: DispatchQueue
    ) async {
        let snap = context.snapshot
        let db = context.database
        let isPriv = context.isPrivate
        let sourceSession = context.sourceSession

        if method == "GET" && segments == ["library"] {
            let etag = snap.libraryETag
            if !isPriv && Self.etagMatches(ifNoneMatch: ifNoneMatch, etag: etag) {
                sendNotModified(connection, etag: etag, cacheControl: "no-cache")
                return
            }
            if !isPriv, queryItems.contains(where: { $0.name == "delta" && $0.value == "1" }),
               let tag = ifNoneMatch, let changes = snap.changes(since: tag) {
                let payload = Self.buildLibraryPayload(snap: snap, changes: changes)
                if let data = try? JSONSerialization.data(withJSONObject: payload) {
                    sendData(connection, status: "200 OK", contentType: "application/json; charset=utf-8",
                             data: data, extraHeaders: "Cache-Control: no-store\r\nETag: \(etag)\r\n")
                    return
                }
            }
            let (data, gzipData) = encodedLibrary(context)
            if isPriv {
                guard let gen = context.privateGen,
                      let tok = context.privateToken,
                      PrivateSpaceManager.shared.isSessionValid(generation: gen),
                      apiState.isValidPrivateToken(tok) else {
                    sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                    return
                }
            }
            let hdrs = isPriv ? "Cache-Control: no-store, private\r\n" : "Cache-Control: no-cache\r\nETag: \(etag)\r\n"
            sendData(connection, status: "200 OK", contentType: "application/json; charset=utf-8", data: data, extraHeaders: hdrs, precompressedGzip: gzipData)
            return
        }

        if method == "POST" && segments == ["clear-progress"] {
            do {
                try apiState.withSourceSession(sourceSession) {
                    DatabaseManager.progressWrites.sync {
                        PlaybackClaims.shared.resetHistory(isPrivate: isPriv)
                        StorageManager.clearPlaybackHistory(database: db)
                    }
                }
            } catch {
                sendJSON(connection, status: "401 Unauthorized", payload: ["error": "隐私会话已失效"])
                return
            }
            invalidateSnapshotCache(isPrivate: isPriv)
            await MainActor.run {
                if let library, library.isPrivateMode == isPriv {
                    library.playbackHistoryCleared()
                }
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // GET /console — Live on-demand memory/runtime telemetry & space-isolated task queue
        if method == "GET" && segments == ["console"] {
            let payload: [String: Any] = await MainActor.run {
                let res = BackgroundTaskCenter.shared.sampleResources(isPrivate: isPriv)
                let tasks = BackgroundTaskCenter.shared.tasks(isPrivate: isPriv)
                let serializedTasks: [[String: Any]] = tasks.prefix(10).map { t in
                    var d: [String: Any] = [
                        "id": t.id.uuidString,
                        "kind": t.kind.rawValue,
                        "shortLabel": t.kind.shortLabel,
                        "title": t.title,
                        "status": t.status.rawValue,
                        "statusLabel": t.statusLabel,
                        "isActive": t.isActive,
                        "completedUnits": t.completedUnits,
                        "totalUnits": t.totalUnits,
                        "failedUnits": t.failedUnits,
                        "detail": t.currentDetail
                    ]
                    if let p = t.progress { d["progress"] = p }
                    return d
                }
                return [
                    "memory": [
                        "appBytes": res.appMemoryBytes,
                        "appFormatted": res.appMemoryFormatted,
                        "systemBytes": res.systemTotalMemoryBytes,
                        "systemFormatted": res.systemMemoryFormatted
                    ],
                    "runtime": [
                        "networkBytesPerSec": res.networkBytesPerSec,
                        "networkFormatted": res.networkSpeedFormatted,
                        "activeTranscodes": res.activeTranscodes,
                        "transcodeLabel": res.transcodeLabel,
                        "webServiceLabel": res.webServiceLabel,
                        "webServerRunning": res.webServerRunning,
                        "pooledSMBHandles": res.pooledSMBHandles,
                        "activeSeekExtracts": res.activeSeekExtracts,
                        "powerLabel": res.powerLabel,
                        "isOnACPower": res.isOnACPower,
                        "isLowPowerMode": res.isLowPowerMode,
                        "isPreventingSleep": res.isPreventingSleep
                    ],
                    "tasks": serializedTasks,
                    "hasActiveTasks": tasks.contains(where: \.isActive)
                ]
            }
            sendJSON(connection, status: "200 OK", payload: payload)
            return
        }

        // POST /tasks/cancel — Cancels active scan/scrape tasks in the current space
        if method == "POST" && segments == ["tasks", "cancel"] {
            await MainActor.run { BackgroundTaskCenter.shared.cancelActiveTasks(isPrivate: isPriv) }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // POST /tasks/clear — Clears completed task history in the current space
        if method == "POST" && segments == ["tasks", "clear"] {
            await MainActor.run { BackgroundTaskCenter.shared.clearCompletedHistory(isPrivate: isPriv) }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // POST /console/trim-memory — Releases non-essential RAM caches cleanly
        if method == "POST" && segments == ["console", "trim-memory"] {
            let (formatted, bytes) = await MainActor.run { () -> (String, UInt64) in
                BackgroundTaskCenter.shared.trimMemoryCaches(isPrivate: isPriv)
                let res = BackgroundTaskCenter.shared.sampleResources(isPrivate: isPriv)
                return (res.appMemoryFormatted, res.appMemoryBytes)
            }
            sendJSON(connection, status: "200 OK", payload: [
                "ok": true,
                "appFormatted": formatted,
                "appBytes": bytes
            ])
            return
        }

        // POST /scan (works in both Normal Space and Private Space)
        if method == "POST" && segments == ["scan"] {
            let handledByActiveLibrary = await MainActor.run { () -> Bool in
                if let library, library.isPrivateMode == isPriv {
                    library.rescanAll()
                    return true
                }
                return false
            }
            if !handledByActiveLibrary {
                let cancellation = await BackgroundTaskCenter.shared.cancellationFlag(isPrivate: isPriv)
                let allSources = db.fetchSources()
                Task.detached(priority: .utility) {
                    for src in allSources {
                        guard !cancellation.isSet else { break }
                        await self.scanAndProbeHeadless(source: src, session: sourceSession, cancellation: cancellation, forceRefresh: false)
                    }
                }
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // POST /scrape — Global one-click scrape (scans files + extracts video/photo covers & metadata locally)
        if method == "POST" && segments == ["scrape"] {
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let force = (json["force"] as? Bool) ?? false
            let handledByActiveLibrary = await MainActor.run { () -> Bool in
                if let library, library.isPrivateMode == isPriv {
                    library.scrapeAll(forceRefresh: force)
                    return true
                }
                return false
            }
            if !handledByActiveLibrary {
                let cancellation = await BackgroundTaskCenter.shared.cancellationFlag(isPrivate: isPriv)
                let allSources = db.fetchSources()
                Task.detached(priority: .utility) {
                    for src in allSources {
                        guard !cancellation.isSet else { break }
                        await self.scanAndProbeHeadless(source: src, session: sourceSession, cancellation: cancellation, forceRefresh: force, retryFailed: true)
                    }
                }
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // POST /sources — Add a new media library from Web (supports SMB/WebDAV/FTPS/FTP/NFS/Local in Normal or Private Space)
        if method == "POST" && segments == ["sources"] {
            await handleSaveSourceFromWeb(existingSource: nil, body: body, session: sourceSession, connection: connection)
            return
        }

        // PUT /sources/:id or POST /sources/:id/update — Full edit of an existing media library from Web
        if (method == "PUT" && segments.count == 2 && segments[0] == "sources")
            || (method == "POST" && segments.count == 3 && segments[0] == "sources" && segments[2] == "update") {
            guard let sourceId = UUID(uuidString: segments[1]),
                  let existing = snap.sourcesById[sourceId] else {
                sendJSON(connection, status: "404 Not Found", payload: ["error": "未找到该媒体库"])
                return
            }
            await handleSaveSourceFromWeb(existingSource: existing, body: body, session: sourceSession, connection: connection)
            return
        }

        // POST /sources/:id/rename — Rename a media library's custom display name without touching its SMB/NAS path
        if method == "POST" && segments.count == 3 && segments[0] == "sources" && segments[2] == "rename" {
            guard let sourceId = UUID(uuidString: segments[1]),
                  var src = snap.sourcesById[sourceId] else {
                sendJSON(connection, status: "404 Not Found", payload: ["error": "未找到该媒体库"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let rawName = json["name"] as? String else {
                sendJSON(connection, status: "400 Bad Request", payload: ["error": "请输入新的媒体库名称"])
                return
            }
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                sendJSON(connection, status: "400 Bad Request", payload: ["error": "名称不能为空"])
                return
            }
            src.name = trimmed
            do {
                let saved = try apiState.withSourceSession(sourceSession) {
                    db.saveSource(src, expected: snap.sourcesById[sourceId])
                }
                guard saved else {
                    sendJSON(connection, status: "409 Conflict", payload: ["error": "媒体库已被修改或删除，请刷新后重试"])
                    return
                }
            } catch {
                sendJSON(connection, status: "401 Unauthorized", payload: ["error": "隐私空间已锁定"])
                return
            }
            invalidateSnapshotCache(isPrivate: isPriv)
            await MainActor.run {
                if let library, library.isPrivateMode == isPriv {
                    library.applySourceRename(id: sourceId, name: trimmed)
                }
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true, "name": trimmed])
            return
        }

        // POST /sources/:id/scan or /sources/:id/scrape — Rescan or one-click scrape a specific source
        if method == "POST" && segments.count == 3 && segments[0] == "sources" && (segments[2] == "scan" || segments[2] == "scrape") {
            guard let sourceId = UUID(uuidString: segments[1]),
                  let src = snap.sourcesById[sourceId] else {
                sendJSON(connection, status: "404 Not Found", payload: ["error": "未找到该媒体库"])
                return
            }
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let isScrapeAction = (segments[2] == "scrape")
            let force = isScrapeAction ? ((json["force"] as? Bool) ?? false) : false
            let handledByActiveLibrary = await MainActor.run { () -> Bool in
                if let library, library.isPrivateMode == isPriv {
                    if isScrapeAction {
                        library.scrapeSource(src, forceRefresh: force)
                    } else {
                        library.rescanAll()
                    }
                    return true
                }
                return false
            }
            if !handledByActiveLibrary {
                let cancellation = await BackgroundTaskCenter.shared.cancellationFlag(isPrivate: isPriv)
                Task.detached(priority: .utility) { await self.scanAndProbeHeadless(source: src, session: sourceSession, cancellation: cancellation, forceRefresh: force, retryFailed: isScrapeAction) }
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // DELETE /sources/:id or POST /sources/:id/delete — Remove a media library and clean up its cache
        if (method == "DELETE" && segments.count == 2 && segments[0] == "sources")
            || (method == "POST" && segments.count == 3 && segments[0] == "sources" && segments[2] == "delete") {
            guard let sourceId = UUID(uuidString: segments[1]),
                  let src = snap.sourcesById[sourceId] else {
                sendJSON(connection, status: "404 Not Found", payload: ["error": "未找到该媒体库"])
                return
            }
            let removedItemIds: [UUID]
            do {
                guard let removed = try apiState.withSourceSession(sourceSession, {
                    db.deleteSource(id: src.id, expected: src)
                }) else {
                    sendJSON(connection, status: "409 Conflict", payload: ["error": "媒体库已变更或移除失败，请刷新后重试"])
                    return
                }
                removedItemIds = removed
            } catch {
                sendJSON(connection, status: "401 Unauthorized", payload: ["error": "隐私会话已失效，请重新解锁"])
                return
            }
            await MainActor.run {
                if let library, library.isPrivateMode == isPriv {
                    library.finishSourceRemoval(src, removedItemIds: removedItemIds)
                } else {
                    self.retireSource(src.id, itemIDs: removedItemIds, isPrivate: isPriv)
                }
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        if method == "GET" && segments.count == 2 && segments[0] == "preview" {
            let privateGen: UInt64? = isPriv ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
            if isPriv && privateGen == nil {
                sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                return
            }
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.item(id: itemId),
                  let src = snap.source(for: item),
                  let inputSource = bridgeInputString(for: item, source: src, isPrivate: isPriv) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let rawT = Double(queryItems.first(where: { $0.name == "t" })?.value ?? "0") ?? 0
            let t = rawT.isFinite ? min(max(0, rawT), 86_400 * 7) : 0
            let dur = item.duration
            let cacheHdr = context.previewCacheHeader
            Task { [weak self] in
                guard let self else { return }
                if let jpeg = await SeekThumbnailService.shared.fetchPreviewJPEG(
                    itemId: itemId,
                    input: inputSource,
                    seconds: t,
                    duration: dur,
                    isPrivate: isPriv,
                    cancelPrevious: true
                ) {
                    if isPriv, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                        self.sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                        return
                    }
                    self.sendData(connection, status: "200 OK", contentType: "image/jpeg", data: jpeg, extraHeaders: cacheHdr)
                } else {
                    self.sendPlain(connection, status: "404 Not Found", body: "Preview unavailable")
                }
            }
            return
        }

        if (method == "GET" || method == "HEAD") && segments.count == 2 && segments[0] == "thumb" {
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.item(id: itemId),
                  let thumbPath = item.thumbnailPath else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            // Never cache a replacement image under an old versioned URL.
            let versions = queryItems.filter { $0.name == "v" }
            if versions.count > 1 || versions.contains(where: { UUID(uuidString: $0.value ?? "") != item.webThumbnailVersion }) {
                sendPlain(connection, status: "404 Not Found", body: "Cover changed")
                return
            }
            let cache = WebThumbnailByteCache.shared
            let cacheHdr = context.mediaCacheHeader
            let respond: @Sendable (WebThumbnailByteCache.Entry) -> Void = { [weak self] entry in
                guard let self else { return }
                guard self.apiState.isCurrent(sourceSession) else {
                    self.sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                    return
                }
                if !isPriv && Self.etagMatches(ifNoneMatch: ifNoneMatch, etag: entry.etag) {
                    self.sendNotModified(connection, etag: entry.etag, cacheControl: "public, max-age=86400")
                    return
                }
                let hdrs = isPriv ? cacheHdr : "\(cacheHdr)ETag: \(entry.etag)\r\n"
                self.sendData(connection, status: "200 OK", contentType: "image/jpeg", data: entry.data, extraHeaders: hdrs)
            }
            if let hit = cache.entry(forPath: thumbPath, isPrivate: isPriv) {
                respond(hit)
                return
            }
            ThumbnailWork.enqueue(path: thumbPath) { [weak self] in
                guard let self else { return }
                if let hit = cache.entry(forPath: thumbPath, isPrivate: isPriv) {
                    respond(hit)
                    return
                }
                guard self.apiState.isCurrent(sourceSession) else {
                    self.sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                    return
                }
                guard let raw = try? Data(contentsOf: URL(fileURLWithPath: thumbPath)) else {
                    self.sendPlain(connection, status: "404 Not Found", body: "Not found")
                    return
                }
                if isPriv {
                    let space = PrivateSpaceManager.shared
                    guard let generation = sourceSession.generation, let jpeg = space.decryptData(raw) else {
                        if self.apiState.isCurrent(sourceSession) {
                            self.sendPlain(connection, status: "404 Not Found", body: "Cover unavailable")
                        } else {
                            self.sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                        }
                        return
                    }
                    // Hash outside the session locks. Never let a late decode repopulate
                    // a locked vault or clear a newer session's covers.
                    let entry = WebThumbnailByteCache.makeEntry(jpeg)
                    do {
                        try self.apiState.withSourceSession(sourceSession) {
                            try space.withSession(generation: generation) {
                                cache.store(entry, forPath: thumbPath, isPrivate: true)
                            }
                        }
                    } catch {
                        self.sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                        return
                    }
                    respond(entry)
                } else {
                    respond(cache.store(raw, forPath: thumbPath, isPrivate: false))
                }
            }
            return
        }

        if method == "GET" && segments.count == 2 && segments[0] == "photo" {
            let privateGen: UInt64? = isPriv ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
            if isPriv && privateGen == nil {
                sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                return
            }
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.item(id: itemId),
                  let src = snap.source(for: item) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let access = buildRemoteAccess(for: src, isPrivate: isPriv)
            let mime = HTTPMediaHelper.photoMimeType(for: item.fileName)
            let cacheHdr = context.mediaCacheHeader
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                if let data = PhotoProbeService.loadFullPhotoData(item: item, access: access, isPrivate: isPriv) {
                    if isPriv, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                        self.sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                        return
                    }
                    self.sendData(connection, status: "200 OK", contentType: mime, data: data, extraHeaders: cacheHdr)
                } else {
                    self.sendPlain(connection, status: "404 Not Found", body: "Failed to read photo")
                }
            }
            return
        }

        if method == "GET" && segments.count == 2 && segments[0] == "subtitles" {
            let privateGen: UInt64? = isPriv ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
            if isPriv && privateGen == nil {
                sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                return
            }
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.item(id: itemId),
                  let src = snap.source(for: item) else {
                sendJSON(connection, status: "404 Not Found", payload: ["subtitles": []])
                return
            }
            let access = buildRemoteAccess(for: src, isPrivate: isPriv)
            let inputSource = item.mediaKind == .photo ? nil : bridgeInputString(for: item, source: src, isPrivate: isPriv)
            let subs = await Task.detached(priority: .utility) {
                SubtitleService.discoverSubtitlesInMemory(item: item, access: access, database: db, isPrivate: isPriv, inputSource: inputSource)
            }.value
            if isPriv, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                return
            }
            let allowDLNAEmbedded = (!isPriv && (src.kind == .local || item.fileSize <= 1_500_000_000))
            let ptSuffix = context.privateToken.map { "?pt=\($0)" } ?? ""
            let list: [[String: Any]] = subs.enumerated().map { idx, track in
                [
                    "index": idx,
                    "label": cleanSubtitleLabel(track.fileName),
                    "language": track.language ?? "",
                    "embedded": track.isEmbedded,
                    "dlnaSupported": !isPriv && (!track.isEmbedded || allowDLNAEmbedded),
                    "url": "\(context.apiPrefix)/subtitles/\(itemId.uuidString)/\(idx).vtt\(ptSuffix)"
                ]
            }
            sendJSON(connection, status: "200 OK", payload: ["subtitles": list])
            return
        }

        if method == "GET" && segments.count == 3 && segments[0] == "subtitles" {
            let privateGen: UInt64? = isPriv ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
            if isPriv && privateGen == nil {
                sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                return
            }
            guard let itemId = UUID(uuidString: segments[1]),
                  let item = snap.item(id: itemId),
                  let src = snap.source(for: item),
                  let idx = Int(segments[2].replacingOccurrences(of: ".vtt", with: "")) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let access = buildRemoteAccess(for: src, isPrivate: isPriv)
            let inputSource = item.mediaKind == .photo ? nil : bridgeInputString(for: item, source: src, isPrivate: isPriv)
            let subs = await Task.detached(priority: .utility) {
                SubtitleService.discoverSubtitlesInMemory(item: item, access: access, database: db, isPrivate: isPriv, inputSource: inputSource)
            }.value
            if isPriv, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                return
            }
            guard subs.indices.contains(idx) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let track = subs[idx]
            let rawOffset = Double(queryItems.first(where: { $0.name == "offset" })?.value ?? "0") ?? 0
            let safeOffset = (rawOffset.isFinite && rawOffset > 0.1) ? min(rawOffset, 604800) : 0
            let wantsLive = queryItems.first(where: { $0.name == "live" })?.value == "1"
            let copyTS = queryItems.first(where: { $0.name == "copyts" })?.value == "1"
            let clientSid = queryItems.first(where: { $0.name == "sid" })?.value
            if let streamIdx = track.embeddedStreamIndex, let inputSource,
               (wantsLive || (src.kind != .local && item.fileSize > 1_500_000_000)) {
                httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
                serveLiveEmbeddedWebVTT(
                    itemId: itemId,
                    clientSessionId: clientSid,
                    inputArg: inputSource,
                    isHTTPInput: src.kind != .local,
                    streamIndex: streamIdx,
                    startSeconds: safeOffset,
                    copyTimestamps: copyTS,
                    isPrivate: isPriv,
                    privateGen: privateGen,
                    connection: connection,
                    queue: queue
                )
                return
            }
            let loaded: (text: String, ext: String)? = await Task.detached(priority: .utility) {
                SubtitleService.loadSubtitleTextInMemory(
                    itemId: itemId,
                    track: track,
                    inputSource: inputSource,
                    isPrivate: isPriv,
                    privateGen: privateGen
                )
            }.value
            if isPriv, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                return
            }
            guard let loaded else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            var vtt = Self.convertToWebVTT(loaded.text, ext: loaded.ext)
            if safeOffset > 0.1 {
                vtt = Self.shiftWebVTT(vtt, offsetSeconds: safeOffset)
            }
            sendData(connection, status: "200 OK", contentType: "text/vtt; charset=utf-8", data: Data(vtt.utf8), extraHeaders: context.subtitleCacheHeader)
            return
        }

        if method == "POST", segments.count == 3, segments[0] == "items",
           ["session", "progress", "watched", "reset-progress"].contains(segments[2]) {
            guard let itemId = UUID(uuidString: segments[1]), let item = snap.item(id: itemId) else {
                sendJSON(connection, status: "404 Not Found", payload: ["error": "媒体已移除，请刷新媒体库"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let fingerprint = json["fingerprint"] as? String, fingerprint == item.fileFingerprint else {
                sendJSON(connection, status: "409 Conflict", payload: ["error": "文件已变更，请刷新页面后重试"])
                return
            }
            if segments[2] == "session" {
                do {
                    let requestKey = (json["request"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
                    let result: (ticket: UUID, resume: Double)? = try apiState.withSourceSession(sourceSession) {
                        DatabaseManager.progressWrites.sync {
                            guard let ticket = PlaybackClaims.shared.resumeOrBegin(itemId, isPrivate: isPriv,
                                request: requestKey,
                                retry: json["retry"] as? Bool == true) else { return nil }
                            let resume = db.fetchResumePosition(itemId: itemId, fingerprint: fingerprint)
                                ?? (item.isInProgress ? item.playbackPosition : 0)
                            return (ticket, resume)
                        }
                    }
                    guard let result else {
                        sendJSON(connection, status: "200 OK", payload: ["superseded": true])
                        return
                    }
                    sendJSON(connection, status: "200 OK", payload: ["ticket": result.ticket.uuidString,
                        "resume": result.resume])
                } catch { sendPlain(connection, status: "401 Unauthorized", body: "Locked") }
                return
            }
            let position: Double
            let duration: Double?
            let watched: Bool
            switch segments[2] {
            case "progress":
                guard let pos = json["position"] as? Double, pos.isFinite, pos >= 0 else {
                    sendJSON(connection, status: "400 Bad Request", payload: ["error": "播放进度无效"])
                    return
                }
                let dur = (json["duration"] as? Double) ?? item.duration
                duration = dur.isFinite && dur > 1 ? dur : nil
                watched = dur > 10 && pos / dur >= 0.94
                position = watched ? 0 : pos
            case "watched":
                watched = (json["watched"] as? Bool) ?? !item.isWatched
                position = watched ? 0 : item.playbackPosition
                duration = nil
            default:
                watched = false
                position = 0
                duration = nil
            }
            let hasTicket = json["ticket"] != nil && !(json["ticket"] is NSNull)
            let supplied = (json["ticket"] as? String).flatMap(UUID.init(uuidString:))
            let sequence = json["sequence"] as? Int
            var decision = PlaybackClaims.Decision.write
            var writtenAt = Date()
            do {
                let saved = try apiState.withSourceSession(sourceSession) {
                    DatabaseManager.progressWrites.sync {
                        let claims = PlaybackClaims.shared
                        var ticket = supplied
                        if segments[2] == "progress" {
                            // pagehide cannot await an outstanding session response. Resolve the
                            // same client request atomically without displacing a newer player.
                            if !hasTicket, let raw = json["request"] as? String, !raw.isEmpty {
                                ticket = claims.resumeOrBegin(itemId, isPrivate: isPriv,
                                    request: String(raw.prefix(80)), retry: true)
                                if ticket == nil { decision = .superseded; return false }
                            }
                            decision = hasTicket && ticket == nil ? .superseded :
                                claims.decision(itemId, isPrivate: isPriv, ticket: ticket, sequence: sequence)
                            guard decision == .write else { return false }
                        }
                        let verBefore = db.currentDataVersion()
                        let now = claims.nextTimestamp()
                        guard db.updatePlaybackProgress(itemId: itemId, fingerprint: fingerprint, position: position,
                                                        duration: duration, isWatched: watched, playedAt: now) else { return false }
                        writtenAt = now
                        if segments[2] != "progress" { claims.invalidate(itemId, isPrivate: isPriv) }
                        else if let ticket { _ = claims.accepts(itemId, isPrivate: isPriv, ticket: ticket, sequence: sequence) }
                        else { claims.notePlayback() }
                        apiState.patchProgressOrInvalidate(
                            isPrivate: isPriv, privateGen: context.privateGen, itemId: itemId, position: position,
                            duration: duration, isWatched: watched, playedAt: now,
                            verBefore: verBefore, verAfter: db.currentDataVersion()
                        )
                        return true
                    }
                }
                if decision != .write {
                    sendJSON(connection, status: "200 OK", payload: ["ok": true, "superseded": decision == .superseded, "expired": decision == .expired])
                    return
                }
                guard saved else {
                    sendJSON(connection, status: "409 Conflict", payload: ["error": "进度未保存，请刷新媒体库后重试"])
                    return
                }
            } catch {
                sendJSON(connection, status: "401 Unauthorized", payload: ["error": "隐私会话已失效"])
                return
            }
            let appliedAt = writtenAt
            await MainActor.run {
                if let library, library.isPrivateMode == isPriv, self.apiState.isCurrent(sourceSession) {
                    library.applyExternalPlaybackProgress(itemId: itemId, fingerprint: fingerprint,
                        position: position, duration: duration, isWatched: watched, playedAt: appliedAt)
                }
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true, "isWatched": watched])
            return
        }

        // Jellyfin-style permanent media file deletion:
        // Supports both batch `POST /items/delete` (`{"itemIds": [...]}`) and RESTful `DELETE /items/:id`.
        let isBatchDelete = (method == "POST" && segments.count == 2 && segments[0] == "items" && segments[1] == "delete")
        let isSingleDelete = (method == "DELETE" && segments.count == 2 && segments[0] == "items")
        if isBatchDelete || isSingleDelete {
            guard Self.allowsRemoteFileDeletion else {
                sendJSON(connection, status: "403 Forbidden", payload: ["error": "Mac 未开启远程删除原文件"])
                return
            }
            let privateGen: UInt64? = isPriv ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
            if isPriv && privateGen == nil {
                sendJSON(connection, status: "401 Unauthorized", payload: ["error": "隐私空间已锁定"])
                return
            }

            var requestedIds: [UUID] = []
            if isSingleDelete {
                if let uid = UUID(uuidString: segments[1]) {
                    requestedIds = [uid]
                }
            } else if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let rawIds = json["itemIds"] as? [String] {
                requestedIds = rawIds.compactMap(UUID.init(uuidString:))
                guard requestedIds.count == rawIds.count else {
                    sendJSON(connection, status: "400 Bad Request", payload: ["error": "媒体编号无效"])
                    return
                }
                // Old clients send only IDs. Check the entire selection before stopping
                // playback or touching files if the caller supplied snapshot fingerprints.
                if let rawFingerprints = json["fingerprints"] {
                    guard let fingerprints = rawFingerprints as? [String: String],
                          requestedIds.allSatisfy({ id in
                              guard let item = snap.item(id: id) else { return false }
                              return fingerprints[id.uuidString] == item.fileFingerprint
                          }) else {
                        sendJSON(connection, status: "409 Conflict", payload: ["error": "文件已变更，请刷新后重新选择"])
                        return
                    }
                }
            }
            guard !requestedIds.isEmpty else {
                sendJSON(connection, status: "400 Bad Request", payload: ["error": "请指定要删除的媒体文件"])
                return
            }

            // Deduplicate while preserving order
            var seenIds = Set<UUID>()
            let uniqueIds = requestedIds.filter { seenIds.insert($0).inserted }
            var targetItems: [MediaItem] = []
            for uid in uniqueIds {
                if let item = snap.item(id: uid) {
                    targetItems.append(item)
                }
            }
            guard !targetItems.isEmpty, targetItems.count == uniqueIds.count else {
                sendJSON(connection, status: "404 Not Found", payload: ["error": "媒体库已变更，请刷新后重新选择"])
                return
            }

            var accessBySource: [UUID: RemoteSourceAccess] = [:]
            for item in targetItems {
                if accessBySource[item.sourceId] == nil,
                   let src = snap.source(for: item),
                   let acc = buildRemoteAccess(for: src, isPrivate: isPriv) {
                    accessBySource[item.sourceId] = acc
                }
            }

            let targetIds = targetItems.map(\.id)
            await terminateTranscoders(itemIds: targetIds, isPrivate: isPriv)
            SMBStreamingServer.shared.prepareForFileDeletion(itemIds: targetIds, isPrivate: isPriv)
            SeekThumbnailService.shared.purgeItems(targetIds, isPrivate: isPriv)

            let apiState = self.apiState
            let outcome = await Task.detached(priority: .userInitiated) { () -> (deleted: [UUID], failed: [[String: String]]) in
                var deleted: [UUID] = []
                var failed: [[String: String]] = []

                for item in targetItems {
                    guard Self.allowsRemoteFileDeletion else {
                        failed.append(["id": item.id.uuidString, "title": item.title, "error": "远程删除已关闭"])
                        continue
                    }
                    if isPriv && (!apiState.isCurrent(sourceSession) || (privateGen.map { !PrivateSpaceManager.shared.isSessionValid(generation: $0) } ?? true)) {
                        failed.append(["id": item.id.uuidString, "title": item.title, "error": "隐私空间已锁定"])
                        continue
                    }
                    guard let access = accessBySource[item.sourceId] else {
                        failed.append(["id": item.id.uuidString, "title": item.title, "error": "找不到媒体库连接配置"])
                        continue
                    }
                    do {
                        try access.deleteMedia(item, isPrivate: isPriv) {
                            Self.allowsRemoteFileDeletion && apiState.isCurrent(sourceSession)
                        }
                        // Immediately remove succeeded item from SQLite & caches before moving to the next item
                        // so a mid-batch Private Space lock cannot leave already-deleted NAS files as DB ghosts!
                        let removedThumbs = try apiState.withSourceSession(sourceSession) {
                            db.deleteItems(ids: [item.id])
                        }
                        SubtitleService.purgeItemCache(itemId: item.id)
                        for tp in removedThumbs {
                            if isPriv { PrivateThumbnailCache.shared.remove(forPath: tp) }
                            else { ThumbnailMemoryCache.shared.remove(for: tp) }
                        }
                        deleted.append(item.id)
                    } catch {
                        failed.append(["id": item.id.uuidString, "title": item.title, "error": error.localizedDescription])
                    }
                }
                return (deleted, failed)
            }.value

            if isPriv && (!apiState.isCurrent(sourceSession) || (privateGen.map { !PrivateSpaceManager.shared.isSessionValid(generation: $0) } ?? true)) {
                sendJSON(connection, status: "401 Unauthorized", payload: ["error": "隐私空间已锁定"])
                return
            }

            if !outcome.deleted.isEmpty {
                invalidateSnapshotCache(isPrivate: isPriv)
                let delIds = outcome.deleted
                await MainActor.run {
                    self.library?.applyExternalItemDeletion(ids: delIds, isPrivate: isPriv)
                }
            }

            let payload: [String: Any] = [
                "ok": outcome.failed.isEmpty,
                "deletedIds": outcome.deleted.map(\.uuidString),
                "failed": outcome.failed
            ]
            sendJSON(connection, status: "200 OK", payload: payload)
            return
        }

        if (method == "GET" || method == "HEAD") && segments.count == 2 && segments[0] == "direct" {
            let privateGen: UInt64? = isPriv ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
            if isPriv && privateGen == nil {
                sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                return
            }
            let idPart = segments[1].components(separatedBy: ".").first ?? segments[1]
            guard let itemId = UUID(uuidString: idPart),
                  let item = snap.item(id: itemId),
                  let src = snap.source(for: item),
                  let access = buildRemoteAccess(for: src, isPrivate: isPriv) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            if method == "GET", let previewInput = bridgeInputString(for: item, source: src, isPrivate: isPriv) {
                SeekThumbnailService.shared.prewarmTimeline(itemId: item.id, input: previewInput, duration: item.duration, isPrivate: isPriv)
            }
            serveOriginal(method: method, access: access, source: src, item: item, isPriv: isPriv, privateGen: privateGen,
                          rangeHeader: rangeHeader, connection: connection, queue: queue)
            return
        }

        if method == "GET", segments.count == 2, segments[0] == "audio-tracks" {
            guard let id = UUID(uuidString: segments[1]), let item = snap.item(id: id),
                  item.mediaKind != .photo, let source = snap.source(for: item),
                  let input = bridgeInputString(for: item, source: source, isPrivate: isPriv) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let tracks = await SubtitleService.discoverAudioTracksInMemory(
                itemId: item.id,
                fingerprint: item.fileFingerprint,
                input: input,
                isPrivate: isPriv,
                privateGen: context.privateGen
            )
            if isPriv {
                guard let gen = context.privateGen, let token = context.privateToken,
                      PrivateSpaceManager.shared.isSessionValid(generation: gen), apiState.isValidPrivateToken(token) else {
                    sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                    return
                }
            }
            sendJSON(connection, status: "200 OK", payload: ["tracks": tracks])
            return
        }

        if (method == "GET" || method == "HEAD") && segments.count == 2 && segments[0] == "transcode" {
            let privateGen: UInt64? = isPriv ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
            if isPriv && privateGen == nil {
                sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                return
            }
            let idPart = segments[1].components(separatedBy: ".").first ?? segments[1]
            guard let itemId = UUID(uuidString: idPart),
                  let item = snap.item(id: itemId),
                  let src = snap.source(for: item),
                  let inputSource = bridgeInputString(for: item, source: src, isPrivate: isPriv) else {
                sendPlain(connection, status: "404 Not Found", body: "Not found")
                return
            }
            let startSec = max(0, Double(queryItems.first(where: { $0.name == "ss" })?.value ?? "0") ?? 0)
            guard let audioIndex = Int(queryItems.first(where: { $0.name == "audio" })?.value ?? "0"),
                  (0..<64).contains(audioIndex) else {
                sendPlain(connection, status: "400 Bad Request", body: "Invalid audio track")
                return
            }
            let qualityParam = queryItems.first(where: { $0.name == "q" })?.value ?? "original"
            let clientSupportsHEVC = (queryItems.first(where: { $0.name == "hevc" })?.value == "1")
            let clientSessionId = queryItems.first(where: { $0.name == "sid" })?.value.flatMap { $0.isEmpty ? nil : $0 }
            let canRemuxVideo = (qualityParam == "original") && Self.isBrowserVideoRemuxable(item: item, supportsHEVC: clientSupportsHEVC)
            let isHEVCRemux = canRemuxVideo && Self.isHEVCVideoCodec(item.videoCodec)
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
            let srcWidth = item.width
            let srcHeight = item.height
            let srcFPS = item.frameRate ?? 30
            let playModeHeader = canRemuxVideo ? "remux" : "transcode"
            let transcodeReasonHeader: String = {
                if canRemuxVideo { return isHEVCRemux ? "remux_hevc" : "remux_h264" }
                if qualityParam != "original" && qualityParam != "auto" { return "quality_limit" }
                if item.needsTimelineFix { return "timeline_fix" }
                if Self.isDolbyVision(item.hdrType) { return "dolby_vision" }
                if (item.frameRate ?? 30) > 65 { return "high_fps" }
                if Self.isHEVCVideoCodec(item.videoCodec) && !clientSupportsHEVC { return "hevc_fallback" }
                return "codec_unsupported"
            }()
            if method == "GET" {
                SeekThumbnailService.shared.prewarmTimeline(itemId: item.id, input: inputSource, duration: item.duration, isPrivate: isPriv)
            }
            // Live fMP4 transcode streams have no Content-Length and always close on completion/cancel
            httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
            queue.async { [weak self] in
                if isPriv, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                    self?.sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                    return
                }
                self?.serveLiveTranscode(
                    method: method,
                    itemId: itemId,
                    clientSessionId: clientSessionId,
                    inputArg: inputSource,
                    audioIndex: audioIndex,
                    isHTTPInput: isHTTPInput,
                    remuxVideoCopy: canRemuxVideo,
                    isHEVCRemux: isHEVCRemux,
                    sourceWidth: srcWidth,
                    sourceHeight: srcHeight,
                    sourceFPS: srcFPS,
                    maxHeight: maxH,
                    bitrateKbps: bitrateKbps,
                    startSeconds: startSec,
                    playModeHeader: playModeHeader,
                    transcodeReasonHeader: transcodeReasonHeader,
                    isPrivate: isPriv,
                    privateGen: privateGen,
                    connection: connection,
                    queue: queue
                )
            }
            return
        }

        sendJSON(connection, status: "404 Not Found", payload: ["error": "Endpoint not found"])
    }

    // MARK: - Isolated Web Private Space API (/api/private/...) — Zero Logs, Per-Tab Token Gated

    nonisolated private func handlePrivateAPI(
        method: String,
        subSegments: [String],
        queryItems: [URLQueryItem],
        rangeHeader: String?,
        ifNoneMatch: String?,
        token: String?,
        body: Data,
        connection: NWConnection,
        queue: DispatchQueue
    ) async {
        guard apiState.allowWebPrivateAccess else {
            sendJSON(connection, status: "403 Forbidden", payload: ["error": "Mac 端已关闭网页隐私空间访问"])
            return
        }

        // GET /api/private/status
        if method == "GET" && subSegments == ["status"] {
            let configured = await MainActor.run { () -> Bool in
                PrivateSpaceManager.shared.refreshConfiguredState()
                return PrivateSpaceManager.shared.isConfigured
            }
            sendJSON(connection, status: "200 OK", payload: [
                "enabled": apiState.allowWebPrivateAccess,
                "configured": configured,
                "cooldownSeconds": PrivateSpaceManager.shared.remainingCooldownSeconds(),
                "unlocked": isValidPrivateToken(token)
            ])
            return
        }

        if method == "POST" && subSegments == ["setup"] {
            sendJSON(connection, status: "403 Forbidden", payload: ["error": "请先在 Mac 上设置隐私空间密码"])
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
                if let gen = PrivateSpaceManager.shared.currentSessionGeneration() {
                    apiState.insertPrivateToken(newToken)
                    _ = resolvePrivateDatabase(privateGen: gen)
                    sendJSON(connection, status: "200 OK", payload: ["ok": true, "token": newToken])
                } else {
                    sendJSON(connection, status: "401 Unauthorized", payload: ["error": "隐私空间已锁定，请重新输入密码"])
                }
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
            let (isEmpty, dbToClose) = apiState.removePrivateToken(token)
            if isEmpty {
                privateTranscoderRegistry.terminateAll()
                SeekThumbnailService.shared.purgePrivateCache()
                SubtitleService.purgePrivateCache()
                dbToClose?.close()
                let macInPrivate = await MainActor.run { self.library?.isPrivateMode ?? false }
                // Re-check token count after MainActor hop in case another browser tab unlocked concurrently.
                if !macInPrivate && !apiState.hasPrivateTokens {
                    await MainActor.run {
                        BackgroundTaskCenter.shared.purgePrivateTasks()
                    }
                    SMBStreamingServer.shared.purgePrivateTargets()
                    PrivateSpaceManager.shared.lock()
                }
            }
            sendJSON(connection, status: "200 OK", payload: ["ok": true])
            return
        }

        // All endpoints below require a valid in-memory browser session token & live session generation!
        guard let validToken = token,
              let privateGen = PrivateSpaceManager.shared.currentSessionGeneration(),
              apiState.isValidPrivateToken(validToken),
              let snap = privateSnapshot(privateGen: privateGen),
              let privDB = resolvePrivateDatabase(privateGen: privateGen),
              PrivateSpaceManager.shared.isSessionValid(generation: privateGen) else {
            sendJSON(connection, status: "401 Unauthorized", payload: ["error": "隐私空间未解锁或会话已失效"])
            return
        }

        let ctx = SpaceAPIContext(snapshot: snap, database: privDB, isPrivate: true, privateToken: validToken, privateGen: privateGen)
        await handleSpaceMediaAPI(
            context: ctx,
            method: method,
            segments: subSegments,
            queryItems: queryItems,
            rangeHeader: rangeHeader,
            ifNoneMatch: ifNoneMatch,
            body: body,
            connection: connection,
            queue: queue
        )
    }

    // MARK: - Web Source Creation / Editing & Headless Space Scan/Probe

    nonisolated private func handleSaveSourceFromWeb(
        existingSource: MediaSource?,
        body: Data,
        session: WebSourceSession,
        connection: NWConnection
    ) async {
        let db = session.database
        let isPriv = db.isPrivate
        guard apiState.isCurrent(session) else {
            sendJSON(connection, status: "401 Unauthorized", payload: ["error": "隐私会话已失效，请重新解锁"])
            return
        }
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let kindStr = json["kind"] as? String,
              let kind = SourceKind(rawValue: kindStr) else {
            sendJSON(connection, status: "400 Bad Request", payload: ["error": "参数格式错误，请选择有效的媒体库协议"])
            return
        }

        let contentTypeRaw = (json["contentType"] as? String) ?? LibraryContentType.mixed.rawValue
        let contentType = LibraryContentType(rawValue: contentTypeRaw) ?? .mixed
        let customName = ((json["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let sourceId = existingSource?.id ?? UUID()
        let candidate: MediaSource
        let suppliedPassword = (json["password"] as? String) ?? ""
        let existingSavedPassword: String? = existingSource?.keychainAccount.flatMap { account in
            isPriv
                ? PrivateSpaceManager.shared.loadPrivatePassword(account: account)
                : KeychainService.loadPassword(account: account)
        }
        let effectivePassword: String = {
            if !suppliedPassword.isEmpty { return suppliedPassword }
            if existingSource != nil, kind != .local && kind != .nfs {
                return existingSavedPassword ?? ""
            }
            return ""
        }()

        if kind == .local || existingSource?.kind == .local {
            sendJSON(connection, status: "403 Forbidden", payload: ["error": "出于安全考虑，Mac 本地目录仅支持在 Mac 端应用中管理"])
            return
        }

        let cleanHost = ((json["host"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else {
            sendJSON(connection, status: "400 Bad Request", payload: ["error": "请填写主机 / IP 地址"])
            return
        }

        let useTLS: Bool
        if kind == .ftps {
            useTLS = true
        } else if kind == .webdav {
            useTLS = (json["useTLS"] as? Bool) ?? true
        } else {
            useTLS = false
        }
        let allowInsecureTLS = (json["allowInsecureTLS"] as? Bool) ?? existingSource?.allowInsecureTLS ?? false

        let defaultPort = (kind == .webdav) ? (useTLS ? 5006 : 5005) : kind.defaultPort
        let parsedPort = (json["port"] as? Int) ?? Int((json["port"] as? String) ?? "") ?? defaultPort
        let effectivePort = parsedPort > 0 ? parsedPort : defaultPort

        var cleanShareOrExport = ((json["shareOrExport"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var cleanSubpath = ((json["subpath"] as? String) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))

        if kind == .smb {
            let parts = cleanShareOrExport
                .replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            guard let first = parts.first else {
                sendJSON(connection, status: "400 Bad Request", payload: ["error": "请填写 NAS 的 SMB 共享文件夹名（如 download）"])
                return
            }
            cleanShareOrExport = first
            let extraSub = parts.dropFirst().joined(separator: "/")
            if !extraSub.isEmpty {
                cleanSubpath = cleanSubpath.isEmpty ? extraSub : "\(extraSub)/\(cleanSubpath)"
            }
        } else if kind == .nfs {
            guard !cleanShareOrExport.isEmpty else {
                sendJSON(connection, status: "400 Bad Request", payload: ["error": "请填写 NFS 导出路径（如 /volume1/video）"])
                return
            }
            if !cleanShareOrExport.hasPrefix("/") {
                cleanShareOrExport = "/\(cleanShareOrExport)"
            }
            if cleanShareOrExport.count > 1 && cleanShareOrExport.hasSuffix("/") {
                cleanShareOrExport.removeLast()
            }
        }

        let cleanUser = ((json["username"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName: String = {
            if !customName.isEmpty { return customName }
            if !cleanSubpath.isEmpty { return cleanSubpath.split(separator: "/").last.map(String.init) ?? cleanHost }
            if !cleanShareOrExport.isEmpty { return cleanShareOrExport.split(separator: "/").last.map(String.init) ?? cleanHost }
            return "\(kind.shortBadge) (\(cleanHost))"
        }()

        candidate = MediaSource(
            id: sourceId,
            name: displayName,
            kind: kind,
            contentType: contentType,
            smbHost: cleanHost,
            smbPort: effectivePort,
            smbShare: cleanShareOrExport.isEmpty ? nil : cleanShareOrExport,
            smbSubpath: cleanSubpath,
            smbUsername: cleanUser.isEmpty ? nil : cleanUser,
            keychainAccount: kind == .nfs ? nil : existingSource?.keychainAccount,
            useTLS: useTLS,
            allowInsecureTLS: allowInsecureTLS,
            lastScannedAt: existingSource?.lastScannedAt
        )

        guard let access = RemoteSourceAccess.make(for: candidate, passwordOverride: effectivePassword.isEmpty ? nil : effectivePassword) else {
            sendJSON(connection, status: "400 Bad Request", payload: ["error": "连接配置不完整"])
            return
        }

        let cancellation = await BackgroundTaskCenter.shared.cancellationFlag(isPrivate: isPriv)
        do {
            let scan = try await LibraryManager.scanForSave(candidate, replacing: existingSource,
                                                           password: suppliedPassword, access: access)
            let needsScan = scan != nil
            guard !cancellation.isSet else { throw CancellationError() }
            try Task.checkCancellation()
            if let existingSource, !candidate.hasSameLocation(as: existingSource) {
                await MainActor.run {
                    guard self.apiState.isCurrent(session) else { return }
                    if let library, library.isPrivateMode == isPriv { library.stopProbing() }
                    self.apiState.cancelHeadlessProbe(sourceId: existingSource.id)
                }
            }
            let (savedSource, retiredIDs) = try apiState.withSourceSession(session) {
                try db.persistRemoteSource(candidate, replacing: existingSource, password: suppliedPassword, scan: scan)
            }
            let itemCount = scan?.items.count ?? db.itemCount(sourceId: savedSource.id)
            invalidateSnapshotCache(isPrivate: isPriv)

            let handledByActiveLibrary = await MainActor.run { () -> Bool in
                if !isPriv && needsScan {
                    BackgroundTaskCenter.shared.recordScan(savedSource, error: nil)
                }
                if existingSource?.hasSameLocation(as: candidate) == false {
                    if let library, library.isPrivateMode == isPriv { library.stopProbing() }
                    self.retireSource(savedSource.id, itemIDs: retiredIDs, isPrivate: isPriv)
                } else {
                    self.retireMedia(retiredIDs, isPrivate: isPriv)
                }
                if let library, library.isPrivateMode == isPriv {
                    if needsScan { library.reloadFromDatabase(probe: cancellation) }
                    else { library.applySourceRename(id: savedSource.id, name: savedSource.name) }
                    return true
                }
                return false
            }
            if !handledByActiveLibrary && needsScan && !cancellation.isSet {
                Task.detached(priority: .utility) { await self.probePendingHeadless(source: savedSource, session: session, cancellation: cancellation) }
            }

            sendJSON(connection, status: "200 OK", payload: [
                "ok": true,
                "id": savedSource.id.uuidString,
                "name": savedSource.name,
                "itemCount": itemCount,
                "skippedCount": scan?.skipped.count ?? 0,
                "updated": existingSource != nil
            ])
        } catch {
            if !apiState.isCurrent(session) || (isPriv && error is CancellationError) {
                sendJSON(connection, status: "401 Unauthorized", payload: ["error": "隐私会话已失效，请重新解锁"])
            } else if error is CancellationError {
                sendJSON(connection, status: "409 Conflict", payload: ["error": "保存已取消"])
            } else if (error as NSError).domain == "LuminaSource" {
                sendJSON(connection, status: "409 Conflict", payload: ["error": error.localizedDescription])
            } else {
                sendJSON(connection, status: "502 Bad Gateway", payload: ["error": error.localizedDescription])
            }
        }
    }

    nonisolated private func scanAndProbeHeadless(source: MediaSource, session: WebSourceSession, cancellation: AtomicFlag,
                                                  forceRefresh: Bool = false, retryFailed: Bool = false) async {
        let db = session.database
        let isPriv = db.isPrivate
        guard !cancellation.isSet, apiState.isCurrent(session), !Task.isCancelled,
              db.fetchSources().contains(where: { $0.hasSameScanConfiguration(as: source) }),
              let access = buildRemoteAccess(for: source, isPrivate: isPriv) else { return }
        let scanTaskId = UUID()
        let worker = await MainActor.run { () -> Task<ScanSnapshot, Error>? in
            guard !cancellation.isSet, !PowerStateMonitor.shared.isSystemSleeping, self.apiState.isCurrent(session), !Task.isCancelled else { return nil }
            // The worker inherits MainActor, so registration completes before its first instruction.
            let task = Task { () throws -> ScanSnapshot in
                guard self.apiState.isCurrent(session) else { throw CancellationError() }
                return try await LibraryManager.scanItems(for: source, access: access)
            }
            BackgroundTaskCenter.shared.registerTask(
                id: scanTaskId, kind: forceRefresh ? .forceScrape : .scan,
                title: "\(forceRefresh ? "重新生成媒体信息" : "扫描")「\(source.name)」",
                isPrivate: isPriv, status: .running, detail: "正在扫描目录...",
                onCancel: { task.cancel() }
            )
            return task
        }
        guard let worker else { return }
        do {
            let scan = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            try Task.checkCancellation()
            var removed: [UUID] = []
            try apiState.withSourceSession(session) {
                guard !cancellation.isSet, !worker.isCancelled else { throw CancellationError() }
                guard db.upsertScannedItems(sourceId: source.id, items: scan.items, scannedAt: Date(),
                                            expected: source, skipped: scan.skipped,
                                            forceRefresh: forceRefresh, retryFailed: retryFailed, onReplaced: { removed = $0 })
                else { throw CocoaError(.fileWriteUnknown) }
            }
            if !removed.isEmpty { await retireMedia(removed, isPrivate: isPriv) }
            if forceRefresh {
                WebThumbnailByteCache.shared.clear(isPrivate: isPriv)
                if isPriv { PrivateThumbnailCache.shared.clear() }
                else { ThumbnailMemoryCache.shared.clear() }
            }
            invalidateSnapshotCache(isPrivate: isPriv)
            await MainActor.run {
                if !isPriv { BackgroundTaskCenter.shared.recordScan(source, error: nil) }
                BackgroundTaskCenter.shared.finishTask(id: scanTaskId, isPrivate: isPriv, status: .completed,
                                                       detail: "共索引 \(scan.items.count) 项" + scan.summarySuffix)
            }
            await probePendingHeadless(source: source, session: session, cancellation: cancellation)
        } catch {
            let cancelled = error is CancellationError || worker.isCancelled || Task.isCancelled || !apiState.isCurrent(session)
            await MainActor.run {
                if !cancelled && !isPriv { BackgroundTaskCenter.shared.recordScan(source, error: error) }
                BackgroundTaskCenter.shared.finishTask(id: scanTaskId, isPrivate: isPriv,
                                                       status: cancelled ? .cancelled : .failed,
                                                       detail: cancelled ? "已取消" : "扫描失败")
            }
        }
    }

    nonisolated private func probePendingHeadless(source: MediaSource, session: WebSourceSession, cancellation: AtomicFlag) async {
        let db = session.database
        let isPriv = db.isPrivate
        let cancelled = AtomicFlag()
        guard apiState.beginHeadlessProbe(sourceId: source.id, flag: cancelled) else { return }
        defer { apiState.endHeadlessProbe(sourceId: source.id, flag: cancelled) }
        guard !cancellation.isSet, apiState.isCurrent(session),
              db.fetchSources().contains(where: { $0.hasSameScanConfiguration(as: source) }) else { return }

        let sourceId = source.id
        let pending: [MediaItem] = db.pendingItems(sourceId: sourceId)
        guard !pending.isEmpty else { return }
        let access = buildRemoteAccess(for: source, isPrivate: isPriv)
        let taskId = await MainActor.run { () -> UUID? in
            guard !cancelled.isSet, !cancellation.isSet, !PowerStateMonitor.shared.isSystemSleeping,
                  self.apiState.isCurrent(session) else { return nil }
            return BackgroundTaskCenter.shared.registerTask(
                kind: .probe,
                title: "解析「\(source.name)」",
                isPrivate: isPriv,
                status: .running,
                totalUnits: pending.count,
                detail: "待处理 \(pending.count) 项"
            ) {
                cancelled.set()
            }
        }

        let maxConcurrency = LibraryProbeQueue.configureConcurrency()
        guard let taskId else { return }
        var report = ProbeWriteReport()

        await withTaskGroup(of: (MediaItem, MediaProbeResult?).self) { group in
            var nextIdx = 0

            @Sendable func isSpaceStillValid() -> Bool {
                !cancellation.isSet && apiState.isCurrent(session)
            }

            func enqueueNext() {
                while nextIdx < pending.count && !cancelled.isSet && isSpaceStillValid() {
                    let item = pending[nextIdx]
                    nextIdx += 1
                    guard let input = self.bridgeInputString(for: item, source: source, isPrivate: isPriv) else {
                        report.skipped += 1
                        continue
                    }
                    if cancelled.isSet {
                        SMBStreamingServer.shared.unregister(itemIds: [item.id])
                        return
                    }
                    enqueue(item, input: input)
                    break
                }
            }

            func enqueue(_ item: MediaItem, input: String) {
                group.addTask(priority: .utility) {
                    let res = await LibraryProbeQueue.probe(item, input: input, access: access, isPrivate: isPriv) {
                        !cancelled.isSet && isSpaceStillValid()
                    }
                    return (item, res)
                }
            }

            var pendingBatch: [DatabaseManager.ProbeUpdateBatchItem] = []
            var lastFlushAt = CFAbsoluteTimeGetCurrent()

            func flushHeadlessBatch(force: Bool) async {
                let now = CFAbsoluteTimeGetCurrent()
                guard !pendingBatch.isEmpty, !cancelled.isSet, isSpaceStillValid(),
                      force || pendingBatch.count >= 8 || now - lastFlushAt >= 1.2 else { return }
                let batch = pendingBatch
                lastFlushAt = now
                guard let written = try? await ProbeWriteReport.write({
                    guard !cancelled.isSet, !cancellation.isSet else { throw CancellationError() }
                    return try self.apiState.withSourceSession(session) { db.batchUpdateProbeResults(batch) }
                }) else {
                    cancelled.set()
                    return
                }
                pendingBatch.removeAll(keepingCapacity: true)
                report.record(batch, written: written)
                if !written.isEmpty { invalidateSnapshotCache(isPrivate: isPriv) }
                let snapshot = report
                await MainActor.run {
                    BackgroundTaskCenter.shared.updateTask(
                        id: taskId, isPrivate: isPriv, completedUnits: snapshot.saved,
                        failedUnits: snapshot.failed, detail: snapshot.detail
                    )
                }
            }

            for _ in 0..<min(maxConcurrency, pending.count) {
                enqueueNext()
            }

            for await (item, result) in group {
                if cancelled.isSet || !isSpaceStillValid() {
                    group.cancelAll()
                    break
                }
                pendingBatch.append(.init(item: item, result: result))
                enqueueNext()
                await flushHeadlessBatch(force: false)
            }
            await flushHeadlessBatch(force: true)
        }

        let final = report
        let wasCancelled = cancelled.isSet || cancellation.isSet || Task.isCancelled || !apiState.isCurrent(session)
        await MainActor.run {
            BackgroundTaskCenter.shared.updateTask(id: taskId, isPrivate: isPriv, completedUnits: final.saved,
                                                   failedUnits: final.failed)
            BackgroundTaskCenter.shared.finishTask(
                id: taskId, isPrivate: isPriv,
                status: wasCancelled ? .cancelled : (final.failed > 0 ? .failed : .completed),
                detail: wasCancelled ? "已取消" : final.detail
            )
        }
    }

    // MARK: - Library JSON Serialization (Zero Credentials Exposed)

    nonisolated private func encodedLibrary(_ context: SpaceAPIContext) -> (Data, Data?) {
        let snap = context.snapshot
        let isPriv = context.isPrivate
        let token = context.privateToken
        if let cached = apiState.cachedLibraryJSON(isPrivate: isPriv, version: snap.dataVersion, token: token) {
            return cached
        }
        let gate = isPriv ? privateEncoding : normalEncoding
        gate.lock()
        defer { gate.unlock() }
        if let cached = apiState.cachedLibraryJSON(isPrivate: isPriv, version: snap.dataVersion, token: token) {
            return cached
        }
        guard apiState.isCurrent(context.sourceSession) else { return (Data(), nil) }
        let payload = Self.buildLibraryPayload(snap: snap, privateToken: token)
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        let gzip = GzipCompressor.compress(data)
        apiState.storeLibraryJSON(data: data, gzip: gzip, isPrivate: isPriv, version: snap.dataVersion,
                                  token: token, privateGen: context.privateGen)
        return (data, gzip)
    }

    nonisolated static func buildLibraryPayload(
        snap: NormalLibrarySnapshot, privateToken: String? = nil, changes: [MediaItem]? = nil
    ) -> [String: Any] {
        let sourceMap = snap.sourcesById

        func serializeItem(_ item: MediaItem) -> [String: Any] {
            let src = sourceMap[item.sourceId]
            let directPlayable = Self.isBrowserDirectPlayable(item: item, supportsHEVC: false)
            let remuxable = !directPlayable && Self.isBrowserVideoRemuxable(item: item, supportsHEVC: false)
            let directPlayableHEVC = Self.isBrowserDirectPlayable(item: item, supportsHEVC: true)
            let remuxableHEVC = !directPlayableHEVC && Self.isBrowserVideoRemuxable(item: item, supportsHEVC: true)
            var dict: [String: Any] = [
                "id": item.id.uuidString,
                "sourceId": item.sourceId.uuidString,
                "sourceName": src?.name ?? "",
                "sourceKind": src?.kind.shortBadge ?? "",
                "relativePath": item.relativePath,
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
                "lastPlayedAt": item.lastPlayedAt?.timeIntervalSince1970 ?? 0,
                "isDownloading": item.isIncompleteDownload,
                "isTempDownload": item.isTempDownloadFile,
                "hasThumbnail": item.thumbnailPath != nil,
                "thumbUrl": item.webThumbnailURL(privateToken: privateToken),
                "fingerprint": item.fileFingerprint,
                "technicalBadges": item.technicalBadges,
                "resolutionBadge": item.resolutionBadge ?? "",
                "directPlayable": directPlayable,
                "remuxable": remuxable,
                "directPlayableHEVC": directPlayableHEVC,
                "remuxableHEVC": remuxableHEVC,
                "needsTimelineFix": item.needsTimelineFix,
                "addedAt": item.addedAt.timeIntervalSince1970,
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
            if item.mediaKind == .episode { dict["seriesKey"] = item.seriesGroupID }
            if let cap = item.capturedAt { dict["capturedAt"] = cap.timeIntervalSince1970 }
            if let cam = item.cameraModel { dict["cameraModel"] = cam }
            return dict
        }

        let seriesIDs = changes.map { items in
            Set(items.filter { $0.mediaKind == .episode }.map(\.seriesGroupID))
        }
        let serializedSeries: [[String: Any]] = snap.mapSeries(matching: seriesIDs) { group in
            let nextEp = group.nextUpEpisode ?? group.episodes.first
            var d: [String: Any] = [
                "id": group.id,
                "title": group.title,
                "episodeCount": group.episodes.count,
                "episodeCountText": group.episodeCountText,
                "seasons": group.seasons,
                "resolutionBadge": group.resolutionBadge ?? "",
                "thumbUrl": group.episodes.first(where: { $0.thumbnailPath != nil })?.webThumbnailURL(privateToken: privateToken) ?? "",
                "episodeIds": group.episodes.map { $0.id.uuidString }
            ]
            let secParts: [String] = [
                group.episodes.first.flatMap { sourceMap[$0.sourceId]?.name },
                group.secondaryTitle
            ].compactMap { $0 }
            if !secParts.isEmpty {
                d["secondaryTitle"] = secParts.joined(separator: " · ")
            }
            if let year = group.year { d["year"] = year }
            if let follow = group.followUp {
                d["followUpId"] = follow.episode.id.uuidString
                d["followUpDate"] = follow.date.timeIntervalSince1970
            }
            if let nextEp { d["nextUpId"] = nextEp.id.uuidString }
            return d
        }

        if let changes {
            var delta: [String: Any] = [
                "progressItems": changes.map(serializeItem),
                "continueWatchingIds": snap.continueWatchingItems.map { $0.id.uuidString },
                "series": serializedSeries
            ]
            if let hero = snap.heroItem { delta["heroId"] = hero.id.uuidString }
            return delta
        }

        let serializedSources: [[String: Any]] = snap.sources.map { src in
            let summary = snap.summaries[src.id] ?? NormalLibrarySnapshot.SourceSummary()
            let coverItem = summary.cover
            let videoCount = summary.videos
            let photoCount = summary.photos
            return [
                "id": src.id.uuidString,
                "name": src.name,
                "kind": src.kind.shortBadge,
                "kindRaw": src.kind.rawValue,
                "contentType": src.contentType.rawValue,
                "contentTypeLabel": src.contentType.label,
                "host": src.smbHost ?? "",
                "port": src.smbPort,
                "share": src.smbShare ?? "",
                "subpath": src.smbSubpath,
                "username": src.smbUsername ?? "",
                "useTLS": src.useTLS,
                "allowInsecureTLS": src.allowInsecureTLS,
                "hasPassword": src.keychainAccount != nil,
                "itemCount": videoCount + photoCount,
                "videoCount": videoCount,
                "photoCount": photoCount,
                "thumbUrl": coverItem?.webThumbnailURL(privateToken: privateToken) ?? ""
            ]
        }

        // Deduplicated library payload: serialize every MediaItem strictly ONCE in `allItems`,
        // and send lightweight UUID index lists for sections & series (~70% smaller JSON!).
        var root: [String: Any] = [
            "progressSessions": true,
            "sources": serializedSources,
            "continueWatchingIds": snap.continueWatchingItems.map { $0.id.uuidString },
            "recentlyAddedIds": snap.recentlyAddedIds.map(\.uuidString),
            "movieIds": snap.movieIds.map(\.uuidString),
            "series": serializedSeries,
            "homeMediaIds": snap.homeMediaIds.map(\.uuidString),
            "allItems": snap.mapItems(serializeItem)
        ]
        if let hero = snap.heroItem {
            root["heroId"] = hero.id.uuidString
        }
        return root
    }

    nonisolated static func isHEVCVideoCodec(_ codec: String?) -> Bool {
        let vc = (codec ?? "").uppercased()
        return vc == "HEVC" || vc == "H.265" || vc == "H265" || vc == "X265"
    }

    nonisolated static func isDolbyVision(_ hdrType: String?) -> Bool {
        let hdr = (hdrType ?? "").uppercased()
        return hdr == "DV" || hdr.contains("DOLBY")
    }

    nonisolated static func isBrowserDirectPlayable(item: MediaItem, supportsHEVC: Bool = false) -> Bool {
        if item.needsTimelineFix { return false }
        let ext = URL(fileURLWithPath: item.fileName).pathExtension.lowercased()
        guard ext == "mp4" || ext == "m4v" || ext == "webm" else { return false }
        let vc = (item.videoCodec ?? "").uppercased()
        let ac = (item.audioCodec ?? "").uppercased()
        let hevcOK = supportsHEVC && ext != "webm" && isHEVCVideoCodec(vc) && !isDolbyVision(item.hdrType)
        let videoOK = vc == "H.264" || vc == "AVC" || vc == "VP9" || vc == "AV1" || hevcOK
        let audioOK = ac.isEmpty || ac == "AAC" || ac == "OPUS" || ac == "MP3"
        return videoOK && audioOK
    }

    /// True when video stream can be copied losslessly (`-c:v copy`, ~0% CPU) into Fragmented MP4 while transcoding only incompatible audio (DTS/EAC3/AC3 -> AAC).
    /// Supports both H.264 and non-Dolby-Vision HEVC (`-tag:v hvc1`) when the client browser advertises native HEVC decoding.
    nonisolated static func isBrowserVideoRemuxable(item: MediaItem, supportsHEVC: Bool = false) -> Bool {
        if item.needsTimelineFix { return false }
        let ext = URL(fileURLWithPath: item.fileName).pathExtension.lowercased()
        let vc = (item.videoCodec ?? "").uppercased()
        let isH264 = (vc == "H.264" || vc == "AVC")
        // Restrict HEVC lossless copy to containers with clean out-of-band extradata (avoid Annex-B TS/AVI glitches)
        let cleanHEVCContainer = (ext == "mkv" || ext == "mp4" || ext == "m4v" || ext == "mov")
        let isSafeHEVC = supportsHEVC && cleanHEVCContainer && isHEVCVideoCodec(vc) && !isDolbyVision(item.hdrType)
        let normalFPS = (item.frameRate ?? 30) <= 65
        return (isH264 || isSafeHEVC) && normalFPS
    }

    // MARK: - Direct Range Streaming (Local / SMB / WebDAV / FTP / NFS)

    nonisolated private func serveOriginal(
        method: String, access: RemoteSourceAccess, source: MediaSource, item: MediaItem, isPriv: Bool, privateGen: UInt64?,
        rangeHeader: String?, connection: NWConnection, queue: DispatchQueue,
        directDiagHeaders: String = "X-Lumina-Play-Mode: direct\r\nX-Lumina-Transcode-Reason: direct_play\r\n"
    ) {
        let knownSize = item.fileSize
        let relPath = item.relativePath
        let fileName = item.fileName
        // Streaming responses always use dedicated Connection: close sockets (never Keep-Alive reuse)
        httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
        queue.async { [weak self] in
            if isPriv, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
                self?.sendPlain(connection, status: "401 Unauthorized", body: "Locked")
                return
            }
            if case .local = access {
                self?.serveDirectRange(
                    method: method,
                    access: access,
                    relativePath: relPath,
                    knownSize: knownSize,
                    fileName: fileName,
                    isPrivate: isPriv,
                    rangeHeader: rangeHeader,
                    extraHeaders: directDiagHeaders,
                    connection: connection,
                    queue: queue
                )
            } else {
                let target = SMBStreamingServer.StreamTarget(access: access, source: source, item: item, isPrivate: isPriv)
                SMBStreamingServer.shared.serveTarget(target, method: method, isPreview: false,
                    rangeHeader: rangeHeader, extraHeaders: directDiagHeaders, connection: connection, queue: queue)
            }
        }
    }

    nonisolated private func serveDirectRange(
        method: String,
        access: RemoteSourceAccess,
        relativePath: String,
        knownSize: Int64,
        fileName: String,
        isPrivate: Bool = false,
        rangeHeader: String?,
        extraHeaders: String = "",
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        guard let reader = access.makeByteReader(relativePath: relativePath, knownFileSize: knownSize > 0 ? knownSize : nil, isPrivate: isPrivate),
              reader.totalSize > 0 else {
            sendPlain(connection, status: "502 Bad Gateway", body: "Cannot open media stream")
            return
        }

        let totalSize = reader.totalSize
        guard let (start, end, isPartial) = HTTPMediaHelper.parseByteRange(rangeHeader, totalSize: totalSize) else {
            let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let contentLength = end - start + 1
        var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(HTTPMediaHelper.videoMimeType(for: fileName))\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Content-Length: \(contentLength)\r\n"
        if isPartial {
            header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
        }
        header += extraHeaders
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
        SMBStreamingServer.shared.recordExternalTransferBytes(chunk.count)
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

    // MARK: - Live Apple Silicon Hardware Transcoding for Browser fMP4 and DLNA MPEG-TS

    nonisolated private func serveLiveTranscode(
        method: String,
        itemId: UUID,
        clientSessionId: String? = nil,
        inputArg: String,
        audioIndex: Int = 0,
        isHTTPInput: Bool,
        remuxVideoCopy: Bool,
        isHEVCRemux: Bool = false,
        sourceWidth: Int = 0,
        sourceHeight: Int,
        sourceFPS: Double,
        maxHeight: Int,
        bitrateKbps: Int,
        startSeconds: Double,
        playModeHeader: String = "transcode",
        transcodeReasonHeader: String = "codec_unsupported",
        isPrivate: Bool = false,
        privateGen: UInt64? = nil,
        conversionRevoked: AtomicFlag? = nil,
        dlnaSubtitleURL: String? = nil,
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        let dlna = conversionRevoked != nil
        guard conversionRevoked?.isSet != true else { connection.cancel(); return }
        let header = dlna ? UPnP.transportStreamHeader(subtitleURL: dlnaSubtitleURL) : "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nCache-Control: no-store\r\nX-Lumina-Play-Mode: \(playModeHeader)\r\nX-Lumina-Transcode-Reason: \(transcodeReasonHeader)\r\nConnection: close\r\n\r\n"
        if method == "HEAD" {
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let registry = dlna ? dlnaTranscoders : (isPrivate ? privateTranscoderRegistry : transcoderRegistry)
        // Kill any previous transcode for this SAME browser tab session (or same item if legacy caller omits `sid`)
        // so rapid seeking never stacks competing VideoToolbox encoders while multi-device playback of the same movie stays unaffected!
        if let sid = clientSessionId {
            registry.terminate(sessionId: sid, itemId: itemId)
        } else {
            registry.terminate(itemIds: [itemId])
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.ffmpegPath)
        // Tighten probe budget on mid-file seeks (codec/layout already known) while preserving safe budgets for initial 4K/remux.
        let useLargeProbe = remuxVideoCopy || sourceHeight >= 2000
        let isMidFileSeek = startSeconds > 0.5
        let probeSizeArg: String = {
            if useLargeProbe { return isMidFileSeek ? "1000000" : "2000000" }
            return isMidFileSeek ? "512000" : "1000000"
        }()
        let analyzeDurArg: String = {
            if useLargeProbe { return isMidFileSeek ? "500000" : "1000000" }
            return isMidFileSeek ? "250000" : "500000"
        }()
        var args: [String] = [
            "-nostdin", "-hide_banner", "-loglevel", "error",
            "-probesize", probeSizeArg,
            "-analyzeduration", analyzeDurArg,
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
        args += ["-i", inputArg, "-map", "0:v:0", "-map", "0:a:\(audioIndex)?", "-map_chapters", "-1"]

        if remuxVideoCopy {
            // Lossless video remux (-c:v copy): 100% original picture quality, <1% CPU!
            // Safari & Chrome strictly require `hvc1` sample entry tag (not `hev1`) for HEVC fMP4 playback.
            args += [
                "-c:v", "copy",
                "-avoid_negative_ts", "make_zero"
            ]
            if isHEVCRemux {
                args += ["-tag:v", "hvc1"]
            }
        } else {
            // Skip redundant CPU software scaling when source resolution is even & fits target tier!
            var vfParts: [String] = []
            let dimsEvenAndFit = sourceWidth > 0 && sourceHeight > 0
                && sourceHeight <= maxHeight
                && (sourceWidth % 2 == 0)
                && (sourceHeight % 2 == 0)
            if !dimsEvenAndFit {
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
                "-prio_speed", "1",
                "-bf", "0",
                "-g", "24",
                "-keyint_min", "24",
                "-profile:v", "main",
                "-pix_fmt", "yuv420p",
                "-b:v", "\(bitrateKbps)k",
                "-maxrate", "\(Int(Double(bitrateKbps) * 1.3))k",
                "-bufsize", "\(bitrateKbps * 2)k"
            ]
        }

        args += ["-c:a", "aac", "-ac", "2", "-b:a", "192k", "-flush_packets", "1"]
        if dlna {
            args += ["-muxdelay", "0", "-muxpreload", "0", "-mpegts_flags", "+resend_headers", "-f", "mpegts"]
        } else {
            args += ["-frag_duration", "500000", "-muxdelay", "0", "-muxpreload", "0",
                     "-movflags", "frag_keyframe+empty_moov+default_base_moof", "-f", "mp4"]
        }
        args.append("pipe:1")
        process.arguments = args

        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        let procId = UUID()
        do {
            try process.run()
            // Close parent-side write end immediately so EOF propagates cleanly on child exit
            try? pipe.fileHandleForWriting.close()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            sendPlain(connection, status: "500 Internal Server Error", body: "Failed to start transcoder")
            return
        }

        registry.register(id: procId, itemId: itemId, sessionId: clientSessionId, process: process, maxConcurrent: 4)

        // Guard against Private Space lock racing with process launch before registry registration
        if conversionRevoked?.isSet == true || (isPrivate && privateGen.map {
            !PrivateSpaceManager.shared.isSessionValid(generation: $0)
        } == true) {
            if process.isRunning { process.terminate() }
            try? pipe.fileHandleForReading.close()
            registry.unregister(id: procId)
            sendPlain(connection, status: "401 Unauthorized", body: "Locked")
            return
        }

        let cancelled = RemoteFlag()
        let cleanedUp = RemoteFlag()
        let streamerLock = NSLock()
        var activeStreamer: NonBlockingPipeStreamer?

        let cleanupProcess: () -> Void = {
            if !cancelled.isSet { cancelled.set() }
            guard cleanedUp.claimOnce() else { return }
            if process.isRunning { process.terminate() }
            registry.unregister(id: procId)
        }

        let cleanup: () -> Void = {
            cleanupProcess()
            streamerLock.lock()
            let s = activeStreamer
            activeStreamer = nil
            streamerLock.unlock()
            if let s {
                // NonBlockingPipeStreamer's cancelHandler owns closing `readHandle` exclusively
                s.stop()
            }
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

        connection.send(content: Data(header.utf8), completion: .contentProcessed { error in
            if error != nil || cancelled.isSet {
                cleanupProcess()
                try? pipe.fileHandleForReading.close()
                connection.cancel()
                return
            }
            let streamer = NonBlockingPipeStreamer(
                readHandle: pipe.fileHandleForReading,
                connection: connection,
                queue: queue,
                onBytesSent: { n in SMBStreamingServer.shared.recordExternalTransferBytes(n) },
                onFinish: cleanupProcess
            )
            streamerLock.lock()
            if cancelled.isSet {
                streamerLock.unlock()
                streamer.stop()
                connection.cancel()
                return
            }
            activeStreamer = streamer
            streamerLock.unlock()
            streamer.start()
        })
    }

    // MARK: - Live Embedded Subtitle Streaming (Zero-SSD-Write, Sub-Second WebVTT for Huge MKVs)

    nonisolated private func serveLiveEmbeddedWebVTT(
        itemId: UUID,
        clientSessionId: String?,
        inputArg: String,
        isHTTPInput: Bool,
        streamIndex: Int,
        startSeconds: Double,
        copyTimestamps: Bool,
        isPrivate: Bool,
        privateGen: UInt64?,
        connection: NWConnection,
        queue: DispatchQueue
    ) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/vtt; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        let subReg = isPrivate ? privateSubtitleStreamRegistry : subtitleStreamRegistry
        if let sid = clientSessionId {
            subReg.terminate(sessionId: sid, itemId: itemId)
        } else {
            subReg.terminate(itemIds: [itemId])
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.ffmpegPath)
        var args: [String] = [
            "-nostdin", "-hide_banner", "-loglevel", "error",
            "-probesize", "1000000",
            "-analyzeduration", "500000",
            // Burst the next 30s of subtitles immediately (<1s), then gently read ahead at 2.5x without competing with video!
            "-readrate", "2.5",
            "-readrate_initial_burst", "30"
        ]
        if startSeconds > 0.5 {
            args += ["-ss", String(format: "%.2f", startSeconds)]
        }
        if isHTTPInput {
            args += ["-multiple_requests", "0"]
        }
        args += [
            "-i", inputArg,
            "-vn", "-an", "-dn",
            "-map", "0:s:\(streamIndex)",
            "-c:s", "webvtt",
            "-f", "webvtt",
            "-flush_packets", "1"
        ]
        if copyTimestamps {
            args += ["-copyts"]
        }
        args.append("pipe:1")
        process.arguments = args

        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        let procId = UUID()
        do {
            try process.run()
            try? pipe.fileHandleForWriting.close()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            sendPlain(connection, status: "500 Internal Server Error", body: "Failed to stream subtitle")
            return
        }

        subReg.register(id: procId, itemId: itemId, sessionId: clientSessionId, process: process, maxConcurrent: 4)
        if isPrivate, let gen = privateGen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) {
            if process.isRunning { process.terminate() }
            try? pipe.fileHandleForReading.close()
            subReg.unregister(id: procId)
            sendPlain(connection, status: "401 Unauthorized", body: "Locked")
            return
        }

        let cancelled = RemoteFlag()
        let cleanedUp = RemoteFlag()
        let streamerLock = NSLock()
        var activeStreamer: NonBlockingPipeStreamer?

        let cleanupProcess: () -> Void = {
            if !cancelled.isSet { cancelled.set() }
            guard cleanedUp.claimOnce() else { return }
            if process.isRunning { process.terminate() }
            subReg.unregister(id: procId)
        }
        let cleanup: () -> Void = {
            cleanupProcess()
            streamerLock.lock()
            let s = activeStreamer
            activeStreamer = nil
            streamerLock.unlock()
            s?.stop()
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

        connection.send(content: Data(header.utf8), completion: .contentProcessed { error in
            if error != nil || cancelled.isSet {
                cleanupProcess()
                try? pipe.fileHandleForReading.close()
                connection.cancel()
                return
            }
            let streamer = NonBlockingPipeStreamer(
                readHandle: pipe.fileHandleForReading,
                connection: connection,
                queue: queue,
                onBytesSent: { _ in },
                onFinish: cleanupProcess
            )
            streamerLock.lock()
            if cancelled.isSet {
                streamerLock.unlock()
                streamer.stop()
            } else {
                activeStreamer = streamer
                streamerLock.unlock()
                streamer.start()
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

    /// Shifts all WebVTT cue timestamps backward by `offsetSeconds` so subtitles stay locked in sync
    /// when a transcoded/remuxed fMP4 stream starts at `ss = offsetSeconds` (`video.currentTime == 0`).
    nonisolated static func shiftWebVTT(_ vtt: String, offsetSeconds: Double) -> String {
        guard offsetSeconds > 0.05 else { return vtt }
        let normalized = vtt
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var outBlocks: [String] = []
        outBlocks.reserveCapacity(blocks.count)

        for (index, rawBlock) in blocks.enumerated() {
            let trimmed = rawBlock.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if index == 0 && trimmed.hasPrefix("WEBVTT") {
                outBlocks.append(trimmed)
                continue
            }
            let lines = rawBlock.components(separatedBy: "\n")
            guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else {
                if trimmed.hasPrefix("STYLE") || trimmed.hasPrefix("NOTE") || trimmed.hasPrefix("REGION") {
                    outBlocks.append(trimmed)
                }
                continue
            }
            let timingLine = lines[arrowIdx]
            let arrowParts = timingLine.components(separatedBy: "-->")
            guard arrowParts.count == 2 else { continue }
            let startToken = arrowParts[0].trimmingCharacters(in: .whitespaces)
            let rightTrimmed = arrowParts[1].trimmingCharacters(in: .whitespaces)
            let rightParts = rightTrimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let endTokenSub = rightParts.first,
                  let startSec = parseVTTTimestamp(startToken),
                  let endSec = parseVTTTimestamp(String(endTokenSub)) else {
                continue
            }
            let shiftedEnd = endSec - offsetSeconds
            if shiftedEnd <= 0.01 { continue }
            let shiftedStart = max(0, startSec - offsetSeconds)
            let cueSettings = rightParts.count > 1 ? " " + String(rightParts[1]) : ""
            var rebuilt = lines
            rebuilt[arrowIdx] = "\(formatVTTTimestamp(shiftedStart)) --> \(formatVTTTimestamp(shiftedEnd))\(cueSettings)"
            outBlocks.append(rebuilt.joined(separator: "\n"))
        }

        if outBlocks.isEmpty || !outBlocks[0].hasPrefix("WEBVTT") {
            outBlocks.insert("WEBVTT", at: 0)
        }
        return outBlocks.joined(separator: "\n\n") + "\n"
    }

    nonisolated private static func parseVTTTimestamp(_ token: String) -> Double? {
        let clean = token.replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":")
        if parts.count == 3 {
            guard let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
            return h * 3600 + m * 60 + s
        } else if parts.count == 2 {
            guard let m = Double(parts[0]), let s = Double(parts[1]) else { return nil }
            return m * 60 + s
        }
        return nil
    }

    nonisolated private static func formatVTTTimestamp(_ seconds: Double) -> String {
        let totalMs = max(0, Int((seconds * 1000.0).rounded()))
        let h = totalMs / 3_600_000
        let m = (totalMs % 3_600_000) / 60_000
        let s = (totalMs % 60_000) / 1000
        let ms = totalMs % 1000
        return String(format: "%02d:%02d:%02d.%03d", h, m, s, ms)
    }

    nonisolated private func cleanSubtitleLabel(_ fileName: String) -> String {
        var name = fileName
        for prefix in ["local-", "smb-", "webdav-", "ftp-", "ftps-", "nfs-"] {
            if name.hasPrefix(prefix) {
                name = String(name.dropFirst(prefix.count))
                break
            }
        }
        return name
    }

    // MARK: - HTTP Response Helpers (Keep-Alive + GZIP Compression)

    nonisolated private static func isCompressibleContentType(_ contentType: String) -> Bool {
        let lower = contentType.lowercased()
        return lower.hasPrefix("application/json")
            || lower.hasPrefix("text/html")
            || lower.hasPrefix("text/css")
            || lower.hasPrefix("application/javascript")
            || lower.hasPrefix("text/vtt")
    }

    nonisolated private func finishFixedLengthResponse(_ connection: NWConnection, session: HTTPConnectionSession?, error: NWError?) {
        guard error == nil, let session, session.completeRequestAndCheckKeepAlive() else {
            httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
            connection.cancel()
            return
        }
        let nextBuffer = session.takeTrailingBuffer()
        armIdleTimeout(session: session)
        session.queue.async { [weak self] in
            self?.receiveHTTPRequest(connection: connection, buffer: nextBuffer, queue: session.queue)
        }
    }

    nonisolated private func sendJSON(_ connection: NWConnection, status: String, payload: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data("{}".utf8)
        sendData(connection, status: status, contentType: "application/json; charset=utf-8", data: data, extraHeaders: "Cache-Control: no-store\r\n")
    }

    nonisolated private func sendPlain(_ connection: NWConnection, status: String, body: String) {
        sendData(connection, status: status, contentType: "text/plain; charset=utf-8", data: Data(body.utf8))
    }

    nonisolated private func sendNotModified(_ connection: NWConnection, etag: String, cacheControl: String) {
        let session = httpSessionRegistry.lookup(for: connection)
        let keepAlive = session?.shouldKeepAlive ?? false
        var resp = "HTTP/1.1 304 Not Modified\r\nETag: \(etag)\r\nCache-Control: \(cacheControl)\r\nVary: Accept-Encoding\r\n"
        resp += keepAlive ? "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=100\r\n\r\n" : "Connection: close\r\n\r\n"
        connection.send(content: Data(resp.utf8), completion: .contentProcessed { [weak self] error in
            self?.finishFixedLengthResponse(connection, session: keepAlive ? session : nil, error: error)
        })
    }

    nonisolated private func sendData(
        _ connection: NWConnection,
        status: String,
        contentType: String,
        data: Data,
        extraHeaders: String = "",
        precompressedGzip: Data? = nil
    ) {
        let session = httpSessionRegistry.lookup(for: connection)
        let keepAlive = session?.shouldKeepAlive ?? false
        let acceptsGzip = session?.acceptsGzip ?? false
        let isHead = session?.isHead ?? false

        var bodyToSend = data
        var encodingHeader = ""
        if acceptsGzip && data.count >= 1024 && Self.isCompressibleContentType(contentType) {
            if let pre = precompressedGzip {
                bodyToSend = pre
                encodingHeader = "Content-Encoding: gzip\r\nVary: Accept-Encoding\r\n"
            } else if let gz = GzipCompressor.compress(data) {
                bodyToSend = gz
                encodingHeader = "Content-Encoding: gzip\r\nVary: Accept-Encoding\r\n"
            }
        }

        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(bodyToSend.count)\r\n"
        header += encodingHeader
        header += extraHeaders
        header += keepAlive ? "Connection: keep-alive\r\nKeep-Alive: timeout=15, max=100\r\n\r\n" : "Connection: close\r\n\r\n"
        let headerData = Data(header.utf8)
        if isHead || bodyToSend.isEmpty {
            connection.send(content: headerData, completion: .contentProcessed { [weak self] error in
                self?.finishFixedLengthResponse(connection, session: keepAlive ? session : nil, error: error)
            })
        } else if bodyToSend.count > 65_536 {
            // Coalesce header + large body into a single TCP writev without duplicating multi-MB heap buffers
            connection.batch {
                connection.send(content: headerData, completion: .idempotent)
                connection.send(content: bodyToSend, completion: .contentProcessed { [weak self] error in
                    self?.finishFixedLengthResponse(connection, session: keepAlive ? session : nil, error: error)
                })
            }
        } else {
            var full = Data(capacity: headerData.count + bodyToSend.count)
            full.append(headerData)
            full.append(bodyToSend)
            connection.send(content: full, completion: .contentProcessed { [weak self] error in
                self?.finishFixedLengthResponse(connection, session: keepAlive ? session : nil, error: error)
            })
        }
    }

    nonisolated private static func videoMimeType(for fileName: String) -> String {
        HTTPMediaHelper.videoMimeType(for: fileName)
    }

    nonisolated private static func photoMimeType(for fileName: String) -> String {
        HTTPMediaHelper.photoMimeType(for: fileName)
    }
}

private final class RemoteReaderBox: @unchecked Sendable {
    let reader: RandomAccessByteReader
    init(_ reader: RandomAccessByteReader) { self.reader = reader }
}

private typealias RemoteFlag = AtomicFlag

/// Tracks per-socket HTTP/1.1 Keep-Alive state, idle timeout, and pipelined trailing bytes.
private final class HTTPConnectionSession: @unchecked Sendable {
    let connection: NWConnection
    let queue: DispatchQueue

    private let lock = NSLock()
    private var _keepAlive = false
    private var _acceptsGzip = false
    private var _isHead = false
    private var _requestsHandled = 0
    private var _trailingBuffer = Data()
    private var _idleWorkItem: DispatchWorkItem?
    private static let maxRequestsPerConnection = 100

    let dlna: DLNAEndpoint?

    init(connection: NWConnection, queue: DispatchQueue, dlna: DLNAEndpoint?) {
        self.dlna = dlna
        self.connection = connection
        self.queue = queue
    }

    var shouldKeepAlive: Bool {
        lock.lock()
        defer { lock.unlock() }
        // Request #100 (`_requestsHandled == 99`) must advertise `Connection: close` so client & server agree
        return _keepAlive && (_requestsHandled + 1) < Self.maxRequestsPerConnection
    }

    var acceptsGzip: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _acceptsGzip
    }

    var isHead: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isHead
    }

    func beginRequest(keepAlive: Bool, acceptsGzip: Bool, isHead: Bool, trailingBuffer: Data) {
        lock.lock()
        _keepAlive = keepAlive
        _acceptsGzip = acceptsGzip
        _isHead = isHead
        _trailingBuffer = trailingBuffer
        lock.unlock()
    }

    func completeRequestAndCheckKeepAlive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        _requestsHandled += 1
        return _keepAlive && _requestsHandled < Self.maxRequestsPerConnection
    }

    func takeTrailingBuffer() -> Data {
        lock.lock()
        defer { lock.unlock() }
        let buf = _trailingBuffer
        _trailingBuffer = Data()
        return buf
    }

    func scheduleIdleTimeout(seconds: Double, onTimeout: @escaping () -> Void) {
        lock.lock()
        _idleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.clearIdleWorkItem()
            onTimeout()
        }
        _idleWorkItem = work
        lock.unlock()
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func clearIdleWorkItem() {
        lock.lock()
        _idleWorkItem = nil
        lock.unlock()
    }

    func cancelIdleTimer() {
        lock.lock()
        _idleWorkItem?.cancel()
        _idleWorkItem = nil
        lock.unlock()
    }
}

private final class HTTPConnectionSessionRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: HTTPConnectionSession] = [:]

    func register(_ session: HTTPConnectionSession, for connection: NWConnection) {
        lock.lock()
        sessions[ObjectIdentifier(connection)] = session
        lock.unlock()
    }

    func lookup(for connection: NWConnection) -> HTTPConnectionSession? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[ObjectIdentifier(connection)]
    }

    @discardableResult
    func remove(for connection: NWConnection) -> HTTPConnectionSession? {
        lock.lock()
        defer { lock.unlock() }
        return sessions.removeValue(forKey: ObjectIdentifier(connection))
    }

    func cancelAll() {
        lock.lock()
        let active = sessions.values.filter { $0.dlna == nil }
        sessions = sessions.filter { $0.value.dlna != nil }
        lock.unlock()
        for session in active {
            session.cancelIdleTimer()
            session.connection.cancel()
        }
    }
}

private final class RemoteProcessRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [UUID: (itemId: UUID, sessionId: String?, process: Process, startedAt: Date)] = [:]

    func register(id: UUID, itemId: UUID, sessionId: String? = nil, process: Process, maxConcurrent: Int = 4) {
        var evicted: [Process] = []
        lock.lock()
        // Prune already-exited processes first
        processes = processes.filter { $0.value.process.isRunning }
        while processes.count >= maxConcurrent,
              let oldest = processes.min(by: { $0.value.startedAt < $1.value.startedAt }) {
            evicted.append(oldest.value.process)
            processes.removeValue(forKey: oldest.key)
        }
        processes[id] = (itemId, sessionId, process, Date())
        lock.unlock()
        for proc in evicted where proc.isRunning {
            proc.terminate()
        }
    }

    func unregister(id: UUID) {
        lock.lock()
        processes.removeValue(forKey: id)
        lock.unlock()
    }

    func activeCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return processes.values.filter { $0.process.isRunning }.count
    }

    func terminate(sessionId: String, itemId: UUID) {
        var procs: [Process] = []
        lock.lock()
        for (id, entry) in processes where entry.sessionId == sessionId && entry.itemId == itemId {
            procs.append(entry.process)
            processes.removeValue(forKey: id)
        }
        lock.unlock()
        for proc in procs where proc.isRunning {
            proc.terminate()
        }
    }

    func terminate(itemIds: Set<UUID>) {
        guard !itemIds.isEmpty else { return }
        var procs: [Process] = []
        lock.lock()
        for (id, entry) in processes where itemIds.contains(entry.itemId) {
            procs.append(entry.process)
            processes.removeValue(forKey: id)
        }
        lock.unlock()
        for proc in procs where proc.isRunning {
            proc.terminate()
        }
    }

    func terminateAll() {
        lock.lock()
        let procs = processes.values.map(\.process)
        processes.removeAll()
        lock.unlock()
        for proc in procs where proc.isRunning {
            proc.terminate()
        }
    }
}

/// Keep the original browser identity across network awaits without retaining a library snapshot.
struct WebSourceSession: @unchecked Sendable {
    let database: DatabaseManager
    let token: String?
    let generation: UInt64?
}

/// Lock-guarded off-MainActor state store for `RemoteWebServer` HTTP APIs, snapshot/JSON caches,
/// and Private Space session tokens — keeps all LAN API traffic completely off `@MainActor`.
final class RemoteAPIStateStore: @unchecked Sendable {
    // Acquire privateWrites before lock when changing session ownership. Ordinary
    // reads and snapshot/cache operations only need lock, never the SQLite gate.
    private let privateWrites = NSLock()
    private let lock = NSLock()
    private var _allowWebPrivateAccess = false
    private var _activePort: UInt16 = 8096
    private var _lanAddresses: [LocalIPv4Address] = []
    private let cachedHostName: String

    private var privateSessionTokens: [String: Date] = [:]
    private static let privateTokenTTL: TimeInterval = 24 * 3600
    private static let maxPrivateTokens = 32
    private var webPrivateDatabase: DatabaseManager?
    private var cachedNormalSnapshot: (version: Int64, snap: RemoteWebServer.NormalLibrarySnapshot)?
    private var cachedPrivateSnapshot: (version: Int64, snap: RemoteWebServer.NormalLibrarySnapshot)?
    private var cachedNormalLibraryJSON: (version: Int64, data: Data, gzip: Data?)?
    private var cachedPrivateLibraryJSON: (version: Int64, token: String, data: Data, gzip: Data?)?
    private var headlessProbes: [UUID: AtomicFlag] = [:]

    init() {
        // Read macOS computer name via SystemConfiguration (0ms, never stalls on mDNS/DNS like Host.current().localizedName!)
        if let cfName = SCDynamicStoreCopyComputerName(nil, nil) as String?, !cfName.isEmpty {
            self.cachedHostName = cfName
        } else {
            self.cachedHostName = ProcessInfo.processInfo.hostName
        }
    }

    var allowWebPrivateAccess: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _allowWebPrivateAccess
    }

    func setAllowWebPrivateAccess(_ allow: Bool) {
        privateWrites.lock()
        defer { privateWrites.unlock() }
        lock.lock()
        _allowWebPrivateAccess = allow
        lock.unlock()
    }

    func syncConfig(allowWebPrivateAccess: Bool, activePort: UInt16, lanAddresses: [LocalIPv4Address]) {
        privateWrites.lock()
        defer { privateWrites.unlock() }
        lock.lock()
        _allowWebPrivateAccess = allowWebPrivateAccess
        _activePort = activePort
        _lanAddresses = lanAddresses
        lock.unlock()
    }

    func setAddresses(_ addresses: [LocalIPv4Address], activePort: UInt16) {
        lock.lock()
        _lanAddresses = addresses
        _activePort = activePort
        lock.unlock()
    }

    func infoConfigSnapshot() -> (hostName: String, activePort: UInt16, allowWebPrivateAccess: Bool, lanAddresses: [LocalIPv4Address]) {
        lock.lock()
        defer { lock.unlock() }
        return (cachedHostName, _activePort, _allowWebPrivateAccess, _lanAddresses)
    }

    @discardableResult
    private func pruneExpiredTokensUnsafe(now: Date = Date()) -> DatabaseManager? {
        let cutoff = now.addingTimeInterval(-Self.privateTokenTTL)
        let hadTokens = !privateSessionTokens.isEmpty
        privateSessionTokens = privateSessionTokens.filter { $0.value >= cutoff }
        if hadTokens && privateSessionTokens.isEmpty {
            cachedPrivateSnapshot = nil
            cachedPrivateLibraryJSON = nil
            let db = webPrivateDatabase
            webPrivateDatabase = nil
            return db
        }
        return nil
    }

    func insertPrivateToken(_ token: String) {
        privateWrites.lock()
        defer { privateWrites.unlock() }
        let now = Date()
        lock.lock()
        let expiredDB = pruneExpiredTokensUnsafe(now: now)
        if privateSessionTokens.count >= Self.maxPrivateTokens,
           let oldestKey = privateSessionTokens.min(by: { $0.value < $1.value })?.key {
            privateSessionTokens.removeValue(forKey: oldestKey)
        }
        privateSessionTokens[token] = now
        lock.unlock()
        expiredDB?.close()
    }

    var hasPrivateTokens: Bool {
        privateWrites.lock()
        defer { privateWrites.unlock() }
        lock.lock()
        let expiredDB = pruneExpiredTokensUnsafe()
        let result = !privateSessionTokens.isEmpty
        lock.unlock()
        expiredDB?.close()
        return result
    }

    func isValidPrivateToken(_ token: String) -> Bool {
        lock.lock()
        guard _allowWebPrivateAccess, let lastSeen = privateSessionTokens[token] else {
            lock.unlock()
            return false
        }
        let now = Date()
        if now.timeIntervalSince(lastSeen) > Self.privateTokenTTL {
            lock.unlock()
            _ = hasPrivateTokens // Prune under the session gate, closing the last expired DB.
            return false
        }
        privateSessionTokens[token] = now
        lock.unlock()
        return true
    }

    func removePrivateToken(_ token: String?) -> (isEmpty: Bool, dbToClose: DatabaseManager?) {
        privateWrites.lock()
        defer { privateWrites.unlock() }
        lock.lock()
        defer { lock.unlock() }
        if let token {
            privateSessionTokens.removeValue(forKey: token)
        }
        let expiredDB = pruneExpiredTokensUnsafe()
        if privateSessionTokens.isEmpty {
            cachedPrivateSnapshot = nil
            cachedPrivateLibraryJSON = nil
            let db = webPrivateDatabase ?? expiredDB
            webPrivateDatabase = nil
            return (true, db)
        }
        return (false, expiredDB)
    }

    func revokeAllPrivateSessions() -> DatabaseManager? {
        privateWrites.lock()
        defer { privateWrites.unlock() }
        lock.lock()
        defer { lock.unlock() }
        privateSessionTokens.removeAll()
        cachedPrivateSnapshot = nil
        cachedPrivateLibraryJSON = nil
        let db = webPrivateDatabase
        webPrivateDatabase = nil
        return db
    }

    func resolvePrivateDatabase(privateGen: UInt64) -> DatabaseManager? {
        guard PrivateSpaceManager.shared.isSessionValid(generation: privateGen) else { return nil }
        if let db = lock.withLock({ webPrivateDatabase }) { return db }
        privateWrites.lock()
        defer { privateWrites.unlock() }
        if let db = lock.withLock({ webPrivateDatabase }) { return db }
        guard lock.withLock({ _allowWebPrivateAccess && !privateSessionTokens.isEmpty }),
              PrivateSpaceManager.shared.isSessionValid(generation: privateGen) else { return nil }
        let db = DatabaseManager(
            baseDirectory: PrivateSpaceManager.shared.privateRootDirectory,
            dbFileName: "private.sqlite",
            isPrivate: true
        )
        guard PrivateSpaceManager.shared.isSessionValid(generation: privateGen) else { return nil }
        lock.withLock { webPrivateDatabase = db }
        StorageManager.scheduleThumbnailCleanup(database: db)
        return db
    }

    /// No network I/O or re-entry into session mutation methods inside body.
    func withSourceSession<T>(_ session: WebSourceSession, _ body: () throws -> T) throws -> T {
        guard session.database.isPrivate else { return try body() }
        privateWrites.lock()
        defer { privateWrites.unlock() }
        guard isCurrent(session) else { throw CancellationError() }
        return try body()
    }

    func isCurrent(_ session: WebSourceSession) -> Bool {
        guard session.database.isPrivate else { return true }
        guard let token = session.token, let generation = session.generation,
              PrivateSpaceManager.shared.isSessionValid(generation: generation) else { return false }
        return lock.withLock {
            guard _allowWebPrivateAccess, webPrivateDatabase === session.database,
                  let lastSeen = privateSessionTokens[token] else { return false }
            return Date().timeIntervalSince(lastSeen) <= Self.privateTokenTTL
        }
    }

    func invalidateSnapshotCache(isPrivate: Bool) {
        lock.lock()
        if isPrivate {
            cachedPrivateSnapshot = nil
            cachedPrivateLibraryJSON = nil
        } else {
            cachedNormalSnapshot = nil
            cachedNormalLibraryJSON = nil
        }
        lock.unlock()
    }

    func cachedSnapshot(isPrivate: Bool, expectedVersion: Int64) -> RemoteWebServer.NormalLibrarySnapshot? {
        lock.lock()
        defer { lock.unlock() }
        if isPrivate {
            if let c = cachedPrivateSnapshot, c.version == expectedVersion { return c.snap }
            return nil
        } else {
            if let c = cachedNormalSnapshot, c.version == expectedVersion { return c.snap }
            return nil
        }
    }

    func storeSnapshot(_ snap: RemoteWebServer.NormalLibrarySnapshot, isPrivate: Bool, privateGen: UInt64?, database: DatabaseManager? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if isPrivate {
            guard let gen = privateGen, let database, webPrivateDatabase === database,
                  PrivateSpaceManager.shared.isSessionValid(generation: gen),
                  !privateSessionTokens.isEmpty else { return }
            if let cur = cachedPrivateSnapshot, cur.version > snap.dataVersion { return }
            cachedPrivateSnapshot = (snap.dataVersion, snap)
        } else {
            if let cur = cachedNormalSnapshot, cur.version > snap.dataVersion { return }
            cachedNormalSnapshot = (snap.dataVersion, snap)
        }
    }

    /// Patches a single item's playback progress directly in RAM and advances `version` atomically
    /// when `verAfter == verBefore + 1` (eliminating full-table SQLite scans every 25 seconds!).
    func patchProgressOrInvalidate(
        isPrivate: Bool,
        privateGen: UInt64?,
        itemId: UUID,
        position: Double,
        duration: Double?,
        isWatched: Bool,
        playedAt: Date,
        verBefore: Int64,
        verAfter: Int64
    ) {
        lock.lock()
        let existing = isPrivate ? cachedPrivateSnapshot : cachedNormalSnapshot
        if isPrivate { cachedPrivateLibraryJSON = nil } else { cachedNormalLibraryJSON = nil }
        lock.unlock()
        guard let existing, existing.version == verBefore, verAfter == verBefore + 1 else { return }
        let patched = existing.snap.patchingProgress(
            itemId: itemId, position: position, duration: duration, isWatched: isWatched,
            playedAt: playedAt, newVersion: verAfter
        )
        guard let patched else { return }
        lock.lock()
        defer { lock.unlock() }
        if isPrivate {
            guard let gen = privateGen, PrivateSpaceManager.shared.isSessionValid(generation: gen),
                  cachedPrivateSnapshot?.version == verBefore else { return }
            cachedPrivateSnapshot = (verAfter, patched)
        } else if cachedNormalSnapshot?.version == verBefore {
            cachedNormalSnapshot = (verAfter, patched)
        }
    }

    func cachedLibraryJSON(isPrivate: Bool, version: Int64, token: String?) -> (data: Data, gzip: Data?)? {
        lock.lock()
        defer { lock.unlock() }
        if isPrivate {
            guard let tok = token, let c = cachedPrivateLibraryJSON, c.version == version && c.token == tok else { return nil }
            return (c.data, c.gzip)
        } else {
            guard let c = cachedNormalLibraryJSON, c.version == version else { return nil }
            return (c.data, c.gzip)
        }
    }

    func storeLibraryJSON(data: Data, gzip: Data?, isPrivate: Bool, version: Int64, token: String?, privateGen: UInt64?) {
        lock.lock()
        defer { lock.unlock() }
        if isPrivate {
            guard let gen = privateGen, let tok = token,
                  PrivateSpaceManager.shared.isSessionValid(generation: gen),
                  privateSessionTokens[tok] != nil else {
                return
            }
            cachedPrivateLibraryJSON = (version, tok, data, gzip)
        } else {
            cachedNormalLibraryJSON = (version, data, gzip)
        }
    }

    func beginHeadlessProbe(sourceId: UUID, flag: AtomicFlag) -> Bool {
        lock.withLock {
            guard headlessProbes[sourceId] == nil else { return false }
            headlessProbes[sourceId] = flag
            return true
        }
    }

    func cancelHeadlessProbe(sourceId: UUID) {
        lock.withLock { headlessProbes.removeValue(forKey: sourceId)?.set() }
    }

    func endHeadlessProbe(sourceId: UUID, flag: AtomicFlag) {
        lock.withLock {
            if headlessProbes[sourceId] === flag { headlessProbes[sourceId] = nil }
        }
    }
}

// MARK: - Read-only DLNA listener and same-origin Web remote
extension RemoteWebServer {
    nonisolated func discoverDLNASubtitles(item: MediaItem, source: MediaSource) -> [DLNASubtitleOption] {
        guard item.mediaKind != .photo else { return [] }
        let access = buildRemoteAccess(for: source, isPrivate: false)
        // Only probe embedded tracks for DLNA static .srt delivery when file is local or <= 1.5 GB
        // so receivers never time out waiting for a full 20 GB NAS MKV demux. Sidecar/saved subtitles always work.
        let allowEmbedded = (source.kind == .local || item.fileSize <= 1_500_000_000)
        let inputSource = allowEmbedded ? bridgeInputString(for: item, source: source, isPrivate: false) : nil
        let tracks = SubtitleService.discoverSubtitlesInMemory(
            item: item,
            access: access,
            database: .shared,
            isPrivate: false,
            inputSource: inputSource
        )
        return tracks.enumerated().compactMap { idx, track in
            if track.isEmbedded && !allowEmbedded { return nil }
            return DLNASubtitleOption(id: idx, label: cleanSubtitleLabel(track.fileName), language: track.language)
        }
    }

    nonisolated private func serveDLNA(_ endpoint: DLNAEndpoint, base: String, peer: String, method: String,
                                      path: String, queryItems: [URLQueryItem], body: Data, range: String?,
                                      connection: NWConnection, queue: DispatchQueue) {
        let headers = "Server: \(SSDP.agent)\r\nCache-Control: no-store\r\nEXT:\r\n"
        func xml(_ document: String, status: String = "200 OK") {
            sendData(connection, status: status, contentType: "text/xml; charset=\"utf-8\"",
                     data: Data(document.utf8), extraHeaders: headers)
        }
        func reject() { sendPlain(connection, status: "404 Not Found", body: "Not shared") }
        if method == "GET" || method == "HEAD" {
            switch path {
            case "/dlna/device.xml": xml(UPnP.device(id: endpoint.id, name: endpoint.name, base: base)); return
            case "/dlna/content.xml", "/dlna/connection.xml": xml(UPnP.scpd(content: path == "/dlna/content.xml")); return
            default: break
            }
            let parts = path.split(separator: "/")
            // External / embedded text subtitles served purely from RAM as UTF-8 SRT: /dlna/sub/<itemId>/<idx>.srt
            if parts.count == 4, parts[0] == "dlna", parts[1] == "sub",
               let id = UUID(uuidString: String(parts[2])),
               let idx = Int(String(parts[3]).replacingOccurrences(of: ".srt", with: "")),
               idx >= 0,
               let library = endpoint.library(), let item = library.catalog.items[id],
               item.mediaKind != .photo,
               let src = library.sources[item.sourceId], !endpoint.stopped.isSet {
                let access = buildRemoteAccess(for: src, isPrivate: false)
                let inputSource = bridgeInputString(for: item, source: src, isPrivate: false)
                Task.detached(priority: .utility) { [weak self] in
                    guard let self, !endpoint.stopped.isSet else { connection.cancel(); return }
                    let subs = SubtitleService.discoverSubtitlesInMemory(
                        item: item, access: access, database: .shared, isPrivate: false, inputSource: inputSource
                    )
                    guard subs.indices.contains(idx),
                          let loaded = SubtitleService.loadSubtitleTextInMemory(
                              itemId: id, track: subs[idx], inputSource: inputSource, isPrivate: false, privateGen: nil
                          ) else {
                        self.sendPlain(connection, status: "404 Not Found", body: "Subtitle not found")
                        return
                    }
                    let srt = SubtitleService.convertToSRT(loaded.text, ext: loaded.ext)
                    let data = Data(srt.utf8)
                    let extra = headers + "transferMode.dlna.org: Interactive\r\n"
                    if method == "HEAD" {
                        let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/srt; charset=utf-8\r\nContent-Length: \(data.count)\r\n\(extra)Connection: close\r\n\r\n"
                        connection.send(content: Data(resp.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    } else {
                        self.sendData(connection, status: "200 OK", contentType: "text/srt; charset=utf-8", data: data, extraHeaders: extra)
                    }
                }
                return
            }

            guard parts.count == 3, parts[0] == "dlna", ["media", "compat", "art"].contains(String(parts[1])),
                  let raw = parts[2].split(separator: ".").first, let id = UUID(uuidString: String(raw)),
                  let library = endpoint.library(), let item = library.catalog.items[id],
                  let src = library.sources[item.sourceId], !endpoint.stopped.isSet else { reject(); return }
            if parts[1] == "art" {
                guard let file = item.thumbnailPath, file.hasSuffix(".jpg"),
                      let data = try? Data(contentsOf: URL(fileURLWithPath: file)) else { reject(); return }
                sendData(connection, status: "200 OK", contentType: "image/jpeg", data: data, extraHeaders: headers)
                return
            }
            guard let access = buildRemoteAccess(for: src, isPrivate: false) else { reject(); return }
            let subURL: String? = (item.mediaKind != .photo)
                ? endpoint.activeSubtitle(peer: peer, item: id).map { "\(base)/dlna/sub/\(id.uuidString)/\($0).srt" }
                : nil
            if parts[1] == "compat" {
                guard let revoked = endpoint.conversionPermit(peer: peer, item: id), item.mediaKind != .photo,
                      let input = bridgeInputString(for: item, source: src, isPrivate: false) else { reject(); return }
                let rawSS = Double(queryItems.first(where: { $0.name == "ss" })?.value ?? "0") ?? 0
                let ss = rawSS.isFinite ? min(max(0, rawSS), 604800) : 0
                httpSessionRegistry.remove(for: connection)?.cancelIdleTimer()
                serveLiveTranscode(method: method, itemId: id, clientSessionId: "dlna-" + peer,
                    inputArg: input, isHTTPInput: src.kind != .local, remuxVideoCopy: false,
                    sourceWidth: item.width, sourceHeight: item.height, sourceFPS: item.frameRate ?? 0,
                    maxHeight: 1080, bitrateKbps: 8000, startSeconds: ss, conversionRevoked: revoked,
                    dlnaSubtitleURL: subURL, connection: connection, queue: queue)
                return
            }
            let transfer = item.mediaKind == .photo ? "Interactive" : "Streaming"
            let captionHeader = subURL.map { "CaptionInfo.sec: \($0)\r\n" } ?? ""
            serveOriginal(method: method, access: access, source: src, item: item, isPriv: false, privateGen: nil,
                rangeHeader: range, connection: connection, queue: queue,
                directDiagHeaders: headers + "transferMode.dlna.org: \(transfer)\r\ncontentFeatures.dlna.org: \(UPnP.features(photo: item.mediaKind == .photo))\r\n" + captionHeader)
            return
        }
        guard method == "POST", path == "/dlna/content" || path == "/dlna/connection",
              let library = endpoint.library() else { reject(); return }
        let reply = library.catalog.respond(content: path == "/dlna/content", body: body, base: base)
        xml(reply.xml, status: reply.status)
    }

    @MainActor
    func recordDLNAPlaybackProgress(itemId: UUID, ticket: UUID, fingerprint: String, position: Double, duration: Double) {
        guard position.isFinite, position > 5 else { return }
        let validDur: Double? = (duration.isFinite && duration > 1) ? duration : nil
        let watched = (validDur ?? 0) > 10 && (position / (validDur ?? 1)) >= 0.94
        let storedPos = watched ? 0 : position
        let db = DatabaseManager.shared
        let apiState = self.apiState
        DatabaseManager.progressWrites.async { [weak self] in
            let verBefore = db.currentDataVersion()
            let now = PlaybackClaims.shared.nextTimestamp()
            guard PlaybackClaims.shared.accepts(itemId, isPrivate: false, ticket: ticket),
                  db.updatePlaybackProgress(itemId: itemId, fingerprint: fingerprint, position: storedPos,
                                            duration: validDur, isWatched: watched, playedAt: now) else { return }
            apiState.patchProgressOrInvalidate(
                isPrivate: false, privateGen: nil, itemId: itemId, position: storedPos,
                duration: validDur, isWatched: watched, playedAt: now,
                verBefore: verBefore, verAfter: db.currentDataVersion()
            )
            Task { @MainActor [weak self] in
                guard let library = self?.library, !library.isPrivateMode else { return }
                library.applyExternalPlaybackProgress(itemId: itemId, fingerprint: fingerprint,
                                                      position: storedPos, duration: validDur,
                                                      isWatched: watched, playedAt: now)
            }
        }
    }

    nonisolated private func handleCast(method: String, body: Data, connection: NWConnection) async {
        guard await DLNAHost.shared.canControlFromWeb else {
            sendJSON(connection, status: "403 Forbidden", payload: ["error": "请在 Mac「设置 → 投屏」中开启局域网网页控制"])
            return
        }
        do {
            if method == "POST" {
                guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let action = json["action"] as? String else { throw DLNAError.invalid }
                if action == "refresh" {
                    await DLNAHost.shared.refresh()
                } else {
                    guard let device = json["device"] as? String else { throw DLNAError.invalid }
                    let rawSub: Int? = {
                        if let i = json["subtitle"] as? Int { return i }
                        if let n = json["subtitle"] as? NSNumber { return n.intValue }
                        return nil
                    }()
                    try await DLNAHost.shared.control(deviceID: device, action: action,
                        itemID: (json["item"] as? String).flatMap(UUID.init(uuidString:)),
                        fingerprint: json["fingerprint"] as? String, mode: json["mode"] as? String ?? "auto",
                        seconds: json["seconds"] as? Double ?? 0, subtitleIndex: rawSub, fromWeb: true)
                }
            } else if method != "GET" { throw DLNAError.invalid }
            let payload = await MainActor.run { () -> [String: Any]? in
                let host = DLNAHost.shared
                guard host.canControlFromWeb else { return nil }
                return ["devices": host.devices.map { ["id": $0.id, "name": $0.name, "address": $0.address] },
                        "sources": host.selected.map(\.uuidString), "active": host.activeID ?? "",
                        "activeItem": host.activeItemID?.uuidString ?? "", "activeDeviceName": host.activeDeviceName, "recentDevice": host.lastDeviceID ?? "",
                        "title": host.playingTitle, "duration": host.duration, "compatible": host.compatible,
                        "paused": host.paused, "reconnecting": host.reconnecting, "position": host.position,
                        "nextTitle": host.nextEpisode?.title ?? "", "autoNext": host.autoNext,
                        "subtitles": host.activeSubtitles.map { ["index": $0.id, "label": $0.label, "language": $0.language ?? ""] },
                        "subtitle": host.activeSubtitleIndex ?? -1]
            }
            guard let payload else {
                sendJSON(connection, status: "403 Forbidden", payload: ["error": "请在 Mac「设置 → 投屏」中开启局域网网页控制"])
                return
            }
            sendJSON(connection, status: "200 OK", payload: payload)
        } catch {
            sendJSON(connection, status: "409 Conflict", payload: ["error": error.localizedDescription])
        }
    }
}
