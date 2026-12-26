import Foundation
import Network

struct DiscoveredSMBServer: Identifiable, Hashable {
    let id: String
    let name: String
    let host: String
    let port: Int
}

private final class BonjourResolverState: @unchecked Sendable {
    private let lock = NSLock()
    private var resolvedOrPendingKeys: Set<String> = []
    private var activeConnections: [String: NWConnection] = [:]

    func claimOrSkip(key: String, makeConnection: () -> NWConnection) -> NWConnection? {
        lock.lock()
        defer { lock.unlock() }
        guard !resolvedOrPendingKeys.contains(key) else { return nil }
        resolvedOrPendingKeys.insert(key)
        let conn = makeConnection()
        activeConnections[key] = conn
        return conn
    }

    func finish(key: String, expected conn: NWConnection) -> NWConnection? {
        lock.lock()
        defer { lock.unlock() }
        guard activeConnections[key] === conn else { return nil }
        return activeConnections.removeValue(forKey: key)
    }

    func expireIfStillPending(key: String, expected conn: NWConnection) -> NWConnection? {
        lock.lock()
        defer { lock.unlock() }
        guard activeConnections[key] === conn else { return nil }
        activeConnections.removeValue(forKey: key)
        resolvedOrPendingKeys.remove(key)
        return conn
    }

    func cancelAll() -> [NWConnection] {
        lock.lock()
        let pending = Array(activeConnections.values)
        activeConnections.removeAll()
        resolvedOrPendingKeys.removeAll()
        lock.unlock()
        return pending
    }
}

@MainActor
final class SMBBonjourBrowser: ObservableObject {
    @Published var servers: [DiscoveredSMBServer] = []
    @Published var isSearching = false

    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "com.lumina.smb.bonjour")
    nonisolated private let resolverState = BonjourResolverState()

    func start() {
        stop()
        isSearching = true
        let params = NWParameters()
        params.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: "local."), using: params)

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            for result in results {
                if case let .service(name, type, domain, _) = result.endpoint {
                    self.resolveIfNeeded(name: name, type: type, domain: domain)
                }
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { @MainActor in self?.isSearching = false }
            }
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        for conn in resolverState.cancelAll() {
            conn.cancel()
        }
        isSearching = false
    }

    private nonisolated func resolveIfNeeded(name: String, type: String, domain: String) {
        let key = "\(name)|\(type)|\(domain)"
        guard let conn = resolverState.claimOrSkip(key: key, makeConnection: {
            NWConnection(to: .service(name: name, type: type, domain: domain, interface: nil), using: .tcp)
        }) else {
            return
        }

        let finish: () -> Void = { [weak self] in
            self?.resolverState.finish(key: key, expected: conn)?.cancel()
        }

        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let remote = conn.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remote {
                    let hostStr = Self.cleanHost(host)
                    let portInt = Int(port.rawValue)
                    let server = DiscoveredSMBServer(
                        id: "\(name)-\(hostStr)",
                        name: name,
                        host: hostStr,
                        port: portInt == 0 ? 445 : portInt
                    )
                    Task { @MainActor in
                        guard let self else { return }
                        if !self.servers.contains(where: { $0.host == server.host }) {
                            self.servers.append(server)
                        }
                    }
                }
                finish()
            case .failed, .cancelled:
                finish()
            default:
                break
            }
        }
        conn.start(queue: queue)

        // Prevent `.waiting` connections from leaking indefinitely if a Bonjour host is unreachable
        queue.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            self?.resolverState.expireIfStillPending(key: key, expected: conn)?.cancel()
        }
    }

    private nonisolated static func cleanHost(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let addr):
            return "\(addr)".components(separatedBy: "%").first ?? "\(addr)"
        case .ipv6(let addr):
            return "\(addr)".components(separatedBy: "%").first ?? "\(addr)"
        case .name(let name, _):
            return name
        @unknown default:
            return "\(host)"
        }
    }
}
