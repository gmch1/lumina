import Foundation
import Network

struct DiscoveredSMBServer: Identifiable, Hashable {
    let id: String
    let name: String
    let host: String
    let port: Int
}

@MainActor
final class SMBBonjourBrowser: ObservableObject {
    @Published var servers: [DiscoveredSMBServer] = []
    @Published var isSearching = false

    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "com.lumina.smb.bonjour")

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
                    self.resolve(name: name, type: type, domain: domain)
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
        isSearching = false
    }

    private nonisolated func resolve(name: String, type: String, domain: String) {
        let conn = NWConnection(to: .service(name: name, type: type, domain: domain, interface: nil), using: .tcp)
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
                conn.cancel()
            case .failed, .cancelled:
                conn.cancel()
            default:
                break
            }
        }
        conn.start(queue: queue)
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
