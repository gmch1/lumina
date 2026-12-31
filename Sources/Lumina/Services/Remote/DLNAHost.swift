import Foundation
import Network
import Combine

struct DLNASubtitleOption: Identifiable, Hashable, Sendable {
    let id: Int
    let label: String
    let language: String?
}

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
    private var activeSub: (peer: String, item: UUID, index: Int)?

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

    func setActiveSubtitle(_ value: (String, UUID, Int)?) {
        permitLock.withLock {
            activeSub = value
        }
    }

    func activeSubtitle(peer: String, item: UUID) -> Int? {
        permitLock.withLock {
            guard let activeSub, activeSub.peer == peer, activeSub.item == item else { return nil }
            return activeSub.index
        }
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
        setActiveSubtitle(nil)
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
    @Published private(set) var reconnecting = false
    @Published private(set) var nextEpisode: MediaItem?
    @Published private(set) var autoNext = false
    private var webOrigin = false
    @Published private(set) var activeSubtitles: [DLNASubtitleOption] = []
    @Published private(set) var activeSubtitleIndex: Int?
    private var refreshNext: Task<Void, Never>?
    private var pendingItem: UUID?
    var activeItemID: UUID? { activeItem }
    private var progressTicket = UUID()
    private var activeItem: UUID?
    private var activeItemSnapshot: MediaItem?
    private var activeFingerprint: String?
    private var confirmedPosition: Double?
    private var lastReport = Date.distantPast
    var lastDeviceID: String? { UserDefaults.standard.string(forKey: "dlna.lastDevice") }

    private func sortDevices() {
        let recent = lastDeviceID
        devices.sort {
            if ($0.id == recent) != ($1.id == recent) { return $0.id == recent }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private var lastPersistedPosition: Double = 0
    private var compatOffset: Double = 0
    private var seekSettleUntil: Date = .distantPast
    private var polling: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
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
    private var missedPolls = 0
    private var controlRevision: UInt64 = 0

    private func markRendererAlive(_ id: String) {
        lastSeen[id] = Date()
        missedPolls = 0
        if reconnecting { reconnecting = false }
    }

    private func stillPolling(_ renderer: DLNARenderer, revision: UInt64) -> Bool {
        !Task.isCancelled && !busy && revision == controlRevision && activeID == renderer.id
            && devices.first(where: { $0.id == renderer.id })?.transport.url == renderer.transport.url
    }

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
                    // During a handoff the running command belongs to the new renderer.
                    if self.pendingItem == nil, let active = self.activeID,
                       !self.devices.contains(where: { $0.id == active }) {
                        self.transportTask?.cancel()
                        self.resetPlayback(persistProgress: true)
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
            self.sortDevices()
        }
    }

    func refreshNextEpisode(sourceID: UUID) {
        guard let playing = activeItemSnapshot, playing.mediaKind == .episode,
              playing.sourceId == sourceID, let endpoint else { return }
        refreshNext?.cancel()
        refreshNext = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let next = await Task.detached(priority: .utility) {
                endpoint.library().flatMap { CastContinuation.next(playing: playing, catalog: $0.catalog.items) }
            }.value
            guard let self, !Task.isCancelled, self.activeItem == playing.id, self.endpoint === endpoint else { return }
            self.nextEpisode = next
            if next == nil { self.autoNext = false }
        }
    }

    func retireItems(_ ids: Set<UUID>) {
        if let nextEpisode, ids.contains(nextEpisode.id) {
            self.nextEpisode = nil
            refreshNextEpisode(sourceID: nextEpisode.sourceId)
        }
        if let pendingItem, ids.contains(pendingItem) { transportTask?.cancel() }
        guard let activeItem, ids.contains(activeItem) else { return }
        transportTask?.cancel()
        resetPlayback()
    }

    private func confirmPosition(_ seconds: Double, force: Bool = false) {
        lastReport = Date()
        confirmedPosition = seconds
        if let id = activeItem {
            let ticket = progressTicket
            DatabaseManager.progressWrites.async {
                PlaybackClaims.shared.confirmCast(id, ticket: ticket, position: seconds)
            }
        }
        position = seconds
        flushCastProgress(force: force)
    }

    private func flushCastProgress(force: Bool = false) {
        guard let itemId = activeItem, let fp = activeFingerprint, let position = confirmedPosition, position > 5 else { return }
        if !force && abs(position - lastPersistedPosition) < 10 { return }
        lastPersistedPosition = position
        RemoteWebServer.shared.recordDLNAPlaybackProgress(
            itemId: itemId, ticket: progressTicket, fingerprint: fp, position: position, duration: duration
        )
    }

    func previewSubtitles(for item: MediaItem) async -> [DLNASubtitleOption] {
        guard let endpoint, item.mediaKind != .photo else { return [] }
        let server = RemoteWebServer.shared
        return await Task.detached(priority: .utility) {
            guard let library = endpoint.library(),
                  let sharedItem = library.catalog.items[item.id],
                  let src = library.sources[sharedItem.sourceId] else { return [] }
            return server.discoverDLNASubtitles(item: sharedItem, source: src)
        }.value
    }

    /// Immediately pins local slider position before sending SOAP Seek so UI sliders never snap back on release.
    func beginOptimisticSeek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let clamped = duration > 1 ? min(max(0, seconds), duration) : max(0, seconds)
        position = clamped
        seekSettleUntil = Date().addingTimeInterval(4.5)
    }

    private func resetPlayback(persistProgress: Bool = false) {
        if persistProgress { flushCastProgress(force: true) }
        polling?.cancel()
        polling = nil
        ticker?.cancel()
        ticker = nil
        endpoint?.allowConversion(nil)
        endpoint?.setActiveSubtitle(nil)
        RemoteWebServer.shared.stopDLNATranscodes()
        activeItem = nil
        activeItemSnapshot = nil
        refreshNext?.cancel()
        refreshNext = nil
        nextEpisode = nil
        autoNext = false
        webOrigin = false
        activeFingerprint = nil
        confirmedPosition = nil
        lastReport = .distantPast
        lastPersistedPosition = 0
        compatOffset = 0
        seekSettleUntil = .distantPast
        position = 0
        paused = false
        missedPolls = 0
        activeID = nil
        reconnecting = false
        playingTitle = ""
        compatible = false
        duration = 0
        activeSubtitles = []
        activeSubtitleIndex = nil
    }

    private func follow(_ deviceID: String, itemId: UUID) {
        polling?.cancel()
        ticker?.cancel()

        // Smooth 1-second local clock between renderer polls so Mac & Web progress bars move fluidly.
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self, !self.busy, !self.paused, !self.reconnecting, Date().timeIntervalSince(self.lastReport) < 6, self.activeID == deviceID else { continue }
                if self.duration > 1 {
                    if self.position < self.duration {
                        self.position = min(self.duration, self.position + 1)
                    }
                } else {
                    self.position += 1
                }
            }
        }

        polling = Task { [weak self] in
            var stoppedStrikes = 0
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                guard let self, !self.busy, self.activeID == deviceID,
                      let renderer = self.devices.first(where: { $0.id == deviceID }) else { continue }
                let revision = self.controlRevision
                let response = try? await renderer.transportState()
                guard self.stillPolling(renderer, revision: revision) else { continue }
                guard let state = response else {
                    stoppedStrikes = 0
                    self.missedPolls += 1
                    if self.missedPolls >= 3 && !self.reconnecting { self.reconnecting = true }
                    continue
                }
                self.markRendererAlive(deviceID)
                if ["STOPPED", "NO_MEDIA_PRESENT"].contains(state) {
                    // Lebo Cast briefly reports STOPPED while switching streams or buffering right after Seek.
                    if Date() < self.seekSettleUntil { continue }
                    stoppedStrikes += 1
                    if stoppedStrikes >= 2 {
                        // An explicit Stop already cancels this poll. Only advance from a
                        // recent, renderer-confirmed position close to the end.
                        let advance = self.autoNext && self.nextEpisode != nil &&
                            CastContinuation.ended(position: self.confirmedPosition, duration: self.duration,
                                age: Date().timeIntervalSince(self.lastReport), paused: self.paused)
                        if advance {
                            Task { @MainActor [weak self] in
                                guard let self, self.controlRevision == revision, self.activeItem == itemId,
                                      self.activeID == deviceID, self.autoNext, !self.busy else { return }
                                do { try await self.control(deviceID: deviceID, action: "next", fromWeb: self.webOrigin) }
                                catch {
                                    if self.activeItem == itemId && self.activeID == deviceID &&
                                        !self.busy && CastContinuation.ownsFailedAdvance(start: revision, current: self.controlRevision) {
                                        self.resetPlayback(persistProgress: true)
                                    }
                                }
                            }
                            stoppedStrikes = 0
                            continue
                        }
                        self.resetPlayback(persistProgress: true)
                        return
                    }
                    continue
                }
                stoppedStrikes = 0
                if state == "PAUSED_PLAYBACK" {
                    if !self.paused {
                        self.paused = true
                        self.flushCastProgress(force: true)
                    }
                } else if state == "PLAYING" {
                    self.paused = false
                }
                guard let info = try? await renderer.position(), self.stillPolling(renderer, revision: revision) else { continue }
                if let reportedDur = info.duration, reportedDur.isFinite, reportedDur > 1, self.duration <= 1 {
                    self.duration = reportedDur
                }
                // Match by item UUID rather than exact URI so Lebo Cast's normalized/query-stripped TrackURI never falsely stops tracking.
                if info.uri.hasPrefix("http"), !info.uri.localizedCaseInsensitiveContains(itemId.uuidString) {
                    self.resetPlayback(persistProgress: true)
                    return
                }
                if let seconds = info.seconds, seconds.isFinite, seconds >= 0 {
                    let reportedTotal = self.compatible ? (self.compatOffset + seconds) : seconds
                    let clamped = self.duration > 1 ? min(reportedTotal, self.duration) : reportedTotal
                    if Date() < self.seekSettleUntil {
                        // Ignore stale RelTime from Lebo Cast while buffering until renderer catches up to seek target.
                        if abs(clamped - self.position) <= 4.5 {
                            self.seekSettleUntil = .distantPast
                            self.confirmPosition(clamped)
                        }
                    } else {
                        self.confirmPosition(clamped)
                    }
                }
            }
        }
    }

    func control(deviceID: String, action: String, itemID: UUID? = nil, fingerprint: String? = nil,
                 mode: String = "auto", seconds: Double = 0, subtitleIndex: Int? = nil, fromWeb: Bool = false) async throws {
        guard let endpoint, !fromWeb || webControl else { throw DLNAError.forbidden }
        guard !busy else { throw DLNAError.busy }
        guard let renderer = devices.first(where: { $0.id == deviceID }) else { throw DLNAError.unavailable }
        guard seconds.isFinite, seconds >= 0, seconds <= 604800 else { throw DLNAError.invalid }
        let advancing = action == "next"
        let starting = action == "cast" || advancing
        let playing = activeItemSnapshot
        if advancing && (activeID != deviceID || playing == nil) { throw DLNAError.unavailable }
        let continueSeries = advancing && autoNext
        let castMode = advancing ? (compatible ? "compat" : "auto") : mode
        if action == "autoOn" || action == "autoOff" {
            guard activeID == deviceID, nextEpisode != nil else { throw DLNAError.unavailable }
            autoNext = action == "autoOn"
            webOrigin = fromWeb
            return
        }
        let run = generation
        controlRevision &+= 1
        // Reserve the target while subtitle lookup and SOAP setup are in flight.
        if starting { lastSeen[renderer.id] = Date() }
        busy = true
        pendingItem = advancing ? playing?.id : (starting ? itemID : nil)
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
            if starting {
                guard ["auto", "direct", "compat"].contains(castMode) else { throw DLNAError.invalid }
                // Reserve the transport before awaiting the catalog so two Next commands
                // cannot race. Never use the cached UI suggestion as the playback target.
                let (library, target) = await Task.detached { () -> (DLNAEndpoint.Library?, MediaItem?) in
                    guard let library = endpoint.library() else { return (nil, nil) }
                    if advancing, let playing {
                        return (library, CastContinuation.next(playing: playing, catalog: library.catalog.items))
                    }
                    return (library, itemID.flatMap { library.catalog.items[$0] })
                }.value
                try Task.checkCancellation()
                guard let library else { throw DLNAError.forbidden }
                if advancing, target == nil, let playing,
                   library.catalog.items[playing.id]?.fileFingerprint == playing.fileFingerprint {
                    self.nextEpisode = nil
                    self.autoNext = false
                    throw DLNAError.rejected("没有可播放的下一集")
                }
                guard let item = target, let src = library.sources[item.sourceId],
                      (advancing || item.fileFingerprint == fingerprint), item.mediaKind != .photo
                else { throw DLNAError.forbidden }
                self.pendingItem = item.id
                let catalog = library.catalog
                let startSeconds = advancing ? (item.isInProgress ? item.playbackPosition : 0) : seconds
                guard startSeconds.isFinite, (0...604800).contains(startSeconds) else { throw DLNAError.invalid }
                let server = RemoteWebServer.shared
                let subs = await Task.detached(priority: .utility) {
                    server.discoverDLNASubtitles(item: item, source: src)
                }.value
                try Task.checkCancellation()
                var convert = castMode == "compat"
                if castMode == "auto" { convert = await renderer.prefersCompatibility(for: item) }
                try Task.checkCancellation()
                guard !fromWeb || self.webControl else { throw DLNAError.forbidden }
                let chosenSub: Int? = {
                    guard !advancing, let requested = subtitleIndex, requested >= 0 else { return nil }
                    return subs.contains(where: { $0.id == requested }) ? requested : nil
                }()
                let base = "http://\(renderer.localIP):\(endpoint.port)"
                let startPos = (convert && startSeconds > 1) ? startSeconds : 0
                let uri = DLNACatalog.resource(item, base: base, compatible: convert, startSeconds: startPos)
                let subURL = chosenSub.map { "\(base)/dlna/sub/\(item.id.uuidString)/\($0).srt" }
                let metadata = catalog.didl([item.id.uuidString], base: base, compatible: convert, startSeconds: startPos, subtitleURL: subURL)
                if let previous = self.devices.first(where: { $0.id == self.activeID }), previous.id != renderer.id {
                    try? await previous.command("stop")
                    try Task.checkCancellation()
                }
                self.resetPlayback(persistProgress: true)
                self.activeItem = item.id
                self.activeItemSnapshot = item
                self.activeFingerprint = item.fileFingerprint
                endpoint.allowConversion(convert ? (renderer.address, item.id) : nil)
                endpoint.setActiveSubtitle(chosenSub.map { (renderer.address, item.id, $0) })
                do {
                    try await renderer.load(uri: uri, metadata: metadata)
                    try Task.checkCancellation()
                } catch {
                    if self.generation == run { self.resetPlayback() }
                    throw error
                }
                UserDefaults.standard.set(renderer.id, forKey: "dlna.lastDevice")
                self.sortDevices()
                if !self.devices.contains(where: { $0.id == renderer.id }) {
                    self.devices.append(renderer)
                    self.sortDevices()
                }
                self.markRendererAlive(renderer.id)
                self.progressTicket = DatabaseManager.progressWrites.sync {
                    PlaybackClaims.shared.begin(item.id, isPrivate: false)
                }
                self.activeID = renderer.id
                // Scans can finish while the renderer is loading. Use the same
                // fresh catalog lookup for startup and subsequent changes.
                self.autoNext = continueSeries
                self.refreshNextEpisode(sourceID: item.sourceId)
                self.webOrigin = fromWeb
                self.playingTitle = item.title
                self.duration = item.duration
                self.compatible = convert
                self.activeSubtitles = subs
                self.activeSubtitleIndex = chosenSub
                self.compatOffset = startPos
                if convert {
                    self.position = startPos
                    self.lastPersistedPosition = startPos
                    self.seekSettleUntil = Date().addingTimeInterval(4.5)
                }
                self.follow(renderer.id, itemId: item.id)
                if startSeconds > 1 && !convert {
                    let resumed = (try? await renderer.resumePlayback(at: startSeconds)) ?? false
                    try Task.checkCancellation()
                    if resumed {
                        self.position = startSeconds
                        self.lastPersistedPosition = startSeconds
                        self.seekSettleUntil = Date().addingTimeInterval(4.5)
                    }
                }
                await self.refreshNext?.value
                try Task.checkCancellation()
            } else if action == "subtitle" {
                guard renderer.id == self.activeID, let activeID = self.activeItem,
                      let library = await Task.detached(operation: { endpoint.library() }).value,
                      let item = library.catalog.items[activeID] ?? self.activeItemSnapshot else {
                    throw DLNAError.unavailable
                }
                let chosenSub: Int? = {
                    guard let requested = subtitleIndex, requested >= 0 else { return nil }
                    return self.activeSubtitles.contains(where: { $0.id == requested }) ? requested : nil
                }()
                let resumeAt = self.position
                let base = "http://\(renderer.localIP):\(endpoint.port)"
                let startPos = (self.compatible && resumeAt > 1) ? resumeAt : 0
                let uri = DLNACatalog.resource(item, base: base, compatible: self.compatible, startSeconds: startPos)
                let subURL = chosenSub.map { "\(base)/dlna/sub/\(item.id.uuidString)/\($0).srt" }
                let metadata = library.catalog.didl([item.id.uuidString], base: base, compatible: self.compatible, startSeconds: startPos, subtitleURL: subURL)
                self.seekSettleUntil = Date().addingTimeInterval(5.0)
                endpoint.setActiveSubtitle(chosenSub.map { (renderer.address, item.id, $0) })
                if self.compatible {
                    endpoint.allowConversion((renderer.address, item.id))
                }
                try await renderer.load(uri: uri, metadata: metadata)
                try Task.checkCancellation()
                self.activeSubtitleIndex = chosenSub
                self.paused = false
                if self.compatible {
                    self.compatOffset = startPos
                    self.position = startPos
                    self.seekSettleUntil = Date().addingTimeInterval(4.5)
                } else if resumeAt > 2 {
                    let resumed = (try? await renderer.resumePlayback(at: resumeAt)) ?? false
                    try Task.checkCancellation()
                    if resumed {
                        self.position = resumeAt
                        self.seekSettleUntil = Date().addingTimeInterval(4.5)
                    }
                }
            } else {
                guard renderer.id == self.activeID else { throw DLNAError.unavailable }
                defer {
                    if action == "stop", self.generation == run { self.resetPlayback(persistProgress: true) }
                }
                if action == "seek" {
                    let target = self.duration > 1 ? min(max(0, seconds), self.duration) : max(0, seconds)
                    self.position = target
                    self.seekSettleUntil = Date().addingTimeInterval(4.5)
                    if self.compatible {
                        guard let activeID = self.activeItem,
                              let library = await Task.detached(operation: { endpoint.library() }).value,
                              let item = library.catalog.items[activeID] ?? self.activeItemSnapshot else {
                            throw DLNAError.unavailable
                        }
                        let base = "http://\(renderer.localIP):\(endpoint.port)"
                        let uri = DLNACatalog.resource(item, base: base, compatible: true, startSeconds: target)
                        let subURL = self.activeSubtitleIndex.map { "\(base)/dlna/sub/\(item.id.uuidString)/\($0).srt" }
                        let metadata = library.catalog.didl([item.id.uuidString], base: base, compatible: true, startSeconds: target, subtitleURL: subURL)
                        endpoint.allowConversion((renderer.address, item.id))
                        try await renderer.load(uri: uri, metadata: metadata)
                        try Task.checkCancellation()
                        self.compatOffset = target
                        self.position = target
                        self.paused = false
                        self.seekSettleUntil = Date().addingTimeInterval(4.5)
                    } else {
                        try await renderer.command("seek", seconds: target)
                        try Task.checkCancellation()
                        self.position = target
                        self.seekSettleUntil = Date().addingTimeInterval(4.5)
                    }
                } else {
                    try await renderer.command(action, seconds: seconds)
                    try Task.checkCancellation()
                    if action == "pause" || action == "play" {
                        self.paused = action == "pause"
                        if self.paused { self.flushCastProgress(force: true) }
                    }
                }
            }
        }
        transportTask = task
        try await task.value
        if generation == run && activeID == deviceID { markRendererAlive(deviceID) }
    }
}
