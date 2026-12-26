import Foundation
import Network
import Combine

/// One immutable sharing policy per listener. Disabling or changing the share revokes
/// all open streams, including sockets already handed to the range streamer.
final class DLNAEndpoint: @unchecked Sendable {
    let id: String
    let name: String
    let port: UInt16
    let selected: Set<UUID>
    let links: [DLNALink]
    let stopped = AtomicFlag()
    private let catalogLock = NSLock()
    private var cached: (version: Int64, catalog: DLNACatalog)?
    private let permitLock = NSLock()
    private var conversion: (peer: String, item: UUID, revoked: AtomicFlag)?

    func allowConversion(_ value: (String, UUID)?) {
        permitLock.withLock {
            conversion?.revoked.set()
            conversion = value.map { ($0.0, $0.1, AtomicFlag()) }
        }
    }

    func conversionPermit(peer: String, item: UUID) -> AtomicFlag? {
        permitLock.withLock {
            guard let conversion, conversion.peer == peer, conversion.item == item else { return nil }
            return conversion.revoked
        }
    }

    func permitsConversion(peer: String, item: UUID) -> Bool {
        conversionPermit(peer: peer, item: item) != nil
    }

    @MainActor private let connections = NSHashTable<NWConnection>.weakObjects()

    init(id: String, name: String, port: UInt16, selected: Set<UUID>, links: [DLNALink]) {
        self.id = id
        self.name = name
        self.port = port
        self.selected = selected
        self.links = links
    }

    static func peerIP(_ connection: NWConnection) -> String? {
        guard case .hostPort(.ipv4(let address), _) = connection.endpoint else { return nil }
        return address.rawValue.map { String($0) }.joined(separator: ".")
    }

    @MainActor func accept(_ connection: NWConnection) -> Bool {
        guard !stopped.isSet, let peer = Self.peerIP(connection),
              links.contains(where: { $0.includes(peer) }) else { return false }
        connections.add(connection)
        return true
    }

    @MainActor func revoke() {
        stopped.set()
        allowConversion(nil)
        for connection in connections.allObjects { connection.cancel() }
        connections.removeAllObjects()
    }

    struct Library {
        let catalog: DLNACatalog
        let sources: [UUID: MediaSource]
    }
    private var sharedSources: [UUID: MediaSource] = [:]

    func library() -> Library? {
        catalogLock.lock()
        defer { catalogLock.unlock() }
        guard !stopped.isSet else { return nil }
        let db = DatabaseManager.shared
        let version = db.currentDataVersion()
        if let cached, cached.version == version {
            return Library(catalog: cached.catalog, sources: sharedSources)
        }
        let sources = db.fetchSources().filter { selected.contains($0.id) }
        let items = sources.isEmpty ? [] : db.fetchAllItems()
        let catalog = DLNACatalog(sources: sources, items: items, selected: selected, version: version)
        guard !stopped.isSet else { return nil }
        sharedSources = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        cached = (version, catalog)
        return Library(catalog: catalog, sources: sharedSources)
    }

    func baseURL(host: String?, peer: String) -> String? {
        guard let ip = links.first(where: { $0.includes(peer) && host == "\($0.ip):\(port)" })?.ip else { return nil }
        return "http://\(ip):\(port)"
    }
}

@MainActor
final class DLNAHost: ObservableObject {
    static let shared = DLNAHost()
    private let defaults = UserDefaults.standard
    private let id: String
    @Published private(set) var enabled: Bool
    @Published private(set) var selected: Set<UUID>
    @Published private(set) var webControl: Bool
    @Published private(set) var name: String
    @Published private(set) var status = "未开启"
    @Published private(set) var devices: [DLNARenderer] = []
    @Published private(set) var endpoint: DLNAEndpoint?
    @Published private(set) var activeID: String?
    @Published private(set) var playingTitle = ""
    @Published private(set) var duration = 0.0
    @Published private(set) var compatible = false
    @Published private(set) var busy = false
    @Published private(set) var position = 0.0
    @Published private(set) var paused = false
    private var pendingItem: UUID?
    private var activeItem: UUID?
    private var activeFingerprint: String?
    private var lastPersistedPosition: Double = 0
    private var polling: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retryDelay: UInt64 = 3

    var canControlFromWeb: Bool { webControl && enabled && endpoint != nil }
    var activeDeviceName: String {
        guard let activeID else { return "" }
        return devices.first(where: { $0.id == activeID })?.name ?? "投屏设备"
    }

    private var listener: NWListener?
    private var discovery: DLNADiscovery?
    private var monitor: NWPathMonitor?
    private var timer: Timer?
    private var lastSeen: [String: Date] = [:]
    private var pending = Set<String>()
    private var lastAttempt: [String: Date] = [:]
    private var transportTask: Task<Void, Error>?
    private var webCommand = false
    private var generation = UUID()

    private init() {
        let uuid = defaults.string(forKey: "dlna.uuid").flatMap(UUID.init(uuidString:)) ?? UUID()
        id = "uuid:" + uuid.uuidString.lowercased()
        defaults.set(uuid.uuidString, forKey: "dlna.uuid")
        enabled = defaults.bool(forKey: "dlna.enabled")
        webControl = defaults.bool(forKey: "dlna.webControl")
        selected = Set((defaults.stringArray(forKey: "dlna.sources") ?? []).compactMap(UUID.init(uuidString:)))
        name = defaults.string(forKey: "dlna.name") ?? "Lumina"
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        retryDelay = 3
        defaults.set(value, forKey: "dlna.enabled")
        restart()
    }

    func setWebControl(_ value: Bool) {
        webControl = value
        if !value && webCommand { transportTask?.cancel() }
        defaults.set(value, forKey: "dlna.webControl")
    }

    func select(_ source: UUID, _ value: Bool) {
        if value { selected.insert(source) } else { selected.remove(source) }
        defaults.set(selected.map(\.uuidString), forKey: "dlna.sources")
        if enabled { restart() }
    }

    /// One-click opt-in from the Cast sheet: enables DLNA and shares the requested normal source immediately.
    func enableAndShare(sourceID: UUID) {
        let wasEnabled = enabled
        let wasSelected = selected.contains(sourceID)
        selected.insert(sourceID)
        defaults.set(selected.map(\.uuidString), forKey: "dlna.sources")
        enabled = true
        retryDelay = 3
        defaults.set(true, forKey: "dlna.enabled")
        if !wasEnabled || !wasSelected || endpoint == nil {
            restart()
        } else {
            refresh()
        }
    }

    func rename(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        name = trimmed.isEmpty ? "Lumina" : String(trimmed.prefix(64))
        defaults.set(name, forKey: "dlna.name")
        if enabled { restart() }
    }

    func stop() {
        retry?.cancel()
        retry = nil
        generation = UUID()
        monitor?.cancel()
        monitor = nil
        closeServices()
        status = "未开启"
    }

    private func closeServices() {
        timer?.invalidate()
        timer = nil
        transportTask?.cancel()
        transportTask = nil
        pendingItem = nil
        webCommand = false
        busy = false
        discovery?.stop()
        discovery = nil
        endpoint?.revoke()
        endpoint = nil
        RemoteWebServer.shared.syncSleepAssertion()
        listener?.cancel()
        listener = nil
        devices.removeAll()
        pending.removeAll()
        lastSeen.removeAll()
        lastAttempt.removeAll()
        resetPlayback()
    }

    private func retryStart(_ message: String, run: UUID) {
        guard run == generation, enabled, retry == nil else { return }
        // Keep the path monitor running. Permissions can also change without a path change.
        closeServices()
        let delay = retryDelay
        retryDelay = min(delay * 2, 60)
        status = "\(message)，\(delay) 秒后重试"
        retry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) } catch { return }
            guard let self, self.generation == run, self.enabled else { return }
            self.restart()
        }
    }

    func restart() {
        stop()
        guard enabled, !PowerStateMonitor.shared.isSystemSleeping else { return }
        let links = DLNALink.active()
        let run = generation
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self, run == self.generation else { return }
                if links != DLNALink.active() { self.restart() }
            }
        }
        monitor.start(queue: .global(qos: .utility))
        self.monitor = monitor
        guard !links.isEmpty else { status = "等待 Wi-Fi 或有线局域网连接"; return }
        status = "正在启动…"
        do {
            let params = NWParameters.tcp
            (params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
            let tcp = try NWListener(using: params, on: .any)
            tcp.stateUpdateHandler = { [weak self, weak tcp] state in
                Task { @MainActor in
                    guard let self, let tcp, self.listener === tcp, self.generation == run else { return }
                    switch state {
                    case .ready:
                        if let port = tcp.port?.rawValue { self.ready(port: port, links: links, run: run) }
                    case .failed(let error):
                        self.retryStart("DLNA 启动失败：\(error.localizedDescription)", run: run)
                    default: break
                    }
                }
            }
            tcp.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, run == self.generation, let endpoint = self.endpoint,
                          endpoint.accept(connection) else { connection.cancel(); return }
                    RemoteWebServer.shared.acceptDLNA(connection, endpoint: endpoint)
                }
            }
            listener = tcp
            tcp.start(queue: .global(qos: .userInitiated))
        } catch { retryStart("无法启动 DLNA：\(error.localizedDescription)", run: run) }
    }

    private func ready(port: UInt16, links: [DLNALink], run: UUID) {
        guard endpoint == nil else { return }
        let discovery = DLNADiscovery(id: id, port: port) { [weak self] raw, peer, link in
            Task { @MainActor in
                guard let self, run == self.generation else { return }
                self.inspect(raw, peer: peer, link: link, run: run)
            }
        }
        do {
            try discovery.start(links: links)
            self.discovery = discovery
            endpoint = DLNAEndpoint(id: id, name: name, port: port, selected: selected, links: links)
            retryDelay = 3
            RemoteWebServer.shared.syncSleepAssertion()
            status = "已开启 · \(links[0].ip):\(port)"
            let housekeeping = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == run else { return }
                    let seen = self.lastSeen
                    self.devices.removeAll { Date().timeIntervalSince(seen[$0.id] ?? .distantPast) > 155 }
                    if let active = self.activeID, !self.devices.contains(where: { $0.id == active }) {
                        self.transportTask?.cancel()
                        self.resetPlayback()
                    }
                    self.lastAttempt = self.lastAttempt.filter { Date().timeIntervalSince($0.value) < 30 }
                    self.lastSeen = self.lastSeen.filter { Date().timeIntervalSince($0.value) < 155 }
                }
            }
            housekeeping.tolerance = 5
            timer = housekeeping
        } catch {
            retryStart("无法搜索局域网设备，请检查系统「本地网络」权限", run: run)
        }
    }

    func refresh() {
        guard enabled else { return }
        if discovery == nil { restart() }
        else { lastAttempt.removeAll(); discovery?.refresh() }
    }

    private func inspect(_ raw: String, peer: String, link: DLNALink, run: UUID) {
        guard endpoint != nil, let url = DLNARenderer.pinnedURL(raw, peer: peer) else { return }
        let key = url.absoluteString
        guard pending.count < 12, lastAttempt.count < 128, !pending.contains(key),
              Date().timeIntervalSince(lastAttempt[key] ?? .distantPast) > 8 else { return }
        pending.insert(key)
        lastAttempt[key] = Date()
        Task {
            let renderer = try? await DLNARenderer.discover(location: url, peer: peer, localIP: link.ip)
            guard self.generation == run, self.endpoint != nil else { return }
            self.pending.remove(key)
            guard let renderer else { return }
            self.lastSeen[renderer.id] = Date()
            self.devices.removeAll { $0.id == renderer.id }
            self.devices.append(renderer)
            self.devices.sort { $0.name < $1.name }
        }
    }

    func retireItems(_ ids: Set<UUID>) {
        if let pendingItem, ids.contains(pendingItem) { transportTask?.cancel() }
        guard let activeItem, ids.contains(activeItem) else { return }
        transportTask?.cancel()
        resetPlayback()
    }

    private func flushCastProgress(force: Bool = false) {
        guard let itemId = activeItem, let fp = activeFingerprint, position > 5 else { return }
        if !force && abs(position - lastPersistedPosition) < 15 { return }
        lastPersistedPosition = position
        RemoteWebServer.shared.recordDLNAPlaybackProgress(
            itemId: itemId, fingerprint: fp, position: position, duration: duration
        )
    }

    private func resetPlayback(persistProgress: Bool = false) {
        if persistProgress { flushCastProgress(force: true) }
        polling?.cancel()
        polling = nil
        endpoint?.allowConversion(nil)
        RemoteWebServer.shared.stopDLNATranscodes()
        activeItem = nil
        activeFingerprint = nil
        lastPersistedPosition = 0
        position = 0
        paused = false
        activeID = nil
        playingTitle = ""
        compatible = false
        duration = 0
    }

    private func follow(_ renderer: DLNARenderer, uri: String) {
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                guard let self, !self.busy, self.activeID == renderer.id else { continue }
                guard let state = try? await renderer.transportState(), !Task.isCancelled, !self.busy else { continue }
                if ["STOPPED", "NO_MEDIA_PRESENT"].contains(state) {
                    self.resetPlayback(persistProgress: true)
                    return
                }
                self.paused = state == "PAUSED_PLAYBACK"
                guard let info = try? await renderer.position(), !Task.isCancelled, !self.busy else { continue }
                if info.uri.hasPrefix("http"), info.uri != uri {
                    self.resetPlayback(persistProgress: true)
                    return
                }
                if let seconds = info.seconds, seconds.isFinite, seconds >= 0 {
                    self.position = seconds
                    self.flushCastProgress(force: false)
                }
            }
        }
    }

    func control(deviceID: String, action: String, itemID: UUID? = nil, fingerprint: String? = nil,
                 mode: String = "auto", seconds: Double = 0, fromWeb: Bool = false) async throws {
        guard let endpoint, !fromWeb || webControl else { throw DLNAError.forbidden }
        guard !busy else { throw DLNAError.busy }
        guard let renderer = devices.first(where: { $0.id == deviceID }) else { throw DLNAError.unavailable }
        guard seconds.isFinite, seconds >= 0, seconds <= 604800 else { throw DLNAError.invalid }
        let run = generation
        busy = true
        pendingItem = action == "cast" ? itemID : nil
        webCommand = fromWeb
        defer {
            if run == generation {
                busy = false
                webCommand = false
                pendingItem = nil
                transportTask = nil
            }
        }
        let task = Task<Void, Error> {
            try Task.checkCancellation()
            if action == "cast" {
                guard let itemID, ["auto", "direct", "compat"].contains(mode) else { throw DLNAError.invalid }
                let library = await Task.detached { endpoint.library() }.value
                guard let catalog = library?.catalog, let item = catalog.items[itemID],
                      item.fileFingerprint == fingerprint, item.mediaKind != .photo else { throw DLNAError.forbidden }
                var convert = mode == "compat"
                if mode == "auto" { convert = await renderer.prefersCompatibility(for: item) }
                try Task.checkCancellation()
                guard !fromWeb || self.webControl else { throw DLNAError.forbidden }
                let base = "http://\(renderer.localIP):\(endpoint.port)"
                let uri = DLNACatalog.resource(item, base: base, compatible: convert)
                let metadata = catalog.didl([item.id.uuidString], base: base, compatible: convert)
                if let previous = self.devices.first(where: { $0.id == self.activeID }), previous.id != renderer.id {
                    try? await previous.command("stop")
                    try Task.checkCancellation()
                }
                self.resetPlayback(persistProgress: true)
                self.activeItem = item.id
                self.activeFingerprint = item.fileFingerprint
                endpoint.allowConversion(convert ? (renderer.address, item.id) : nil)
                do {
                    try await renderer.load(uri: uri, metadata: metadata)
                    try Task.checkCancellation()
                } catch {
                    if self.generation == run { self.resetPlayback() }
                    throw error
                }
                self.activeID = renderer.id
                self.playingTitle = item.title
                self.duration = item.duration
                self.compatible = convert
                self.follow(renderer, uri: uri)
                if seconds > 1 && !convert {
                    try? await renderer.resumePlayback(at: seconds)
                    try Task.checkCancellation()
                    self.position = seconds
                    self.lastPersistedPosition = seconds
                }
            } else {
                guard renderer.id == self.activeID else { throw DLNAError.unavailable }
                if action == "seek" && self.compatible { throw DLNAError.rejected("兼容模式暂不支持跳转进度") }
                defer {
                    if action == "stop", self.generation == run { self.resetPlayback(persistProgress: true) }
                }
                try await renderer.command(action, seconds: seconds)
                try Task.checkCancellation()
                if action == "pause" || action == "play" { self.paused = action == "pause" }
                if action == "seek" {
                    self.position = seconds
                    self.flushCastProgress(force: true)
                }
            }
        }
        transportTask = task
        try await task.value
    }
}
