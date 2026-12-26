import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Restrict discovery, outbound renderer requests, and inbound sharing to a directly
/// connected private IPv4 network. Never advertise loopback, VPN or public addresses.
struct DLNALink: Equatable, Sendable {
    let ip: String
    let mask: UInt32

    static func number(_ ip: String) -> UInt32? {
        var address = in_addr()
        guard inet_pton(AF_INET, ip, &address) == 1 else { return nil }
        return UInt32(bigEndian: address.s_addr)
    }

    static func isPrivate(_ ip: String) -> Bool {
        guard let v = number(ip) else { return false }
        return v >> 24 == 10 || v >> 20 == 0xac1 || v >> 16 == 0xc0a8
    }

    func includes(_ peer: String) -> Bool {
        guard Self.isPrivate(peer), let address = Self.number(peer), let local = Self.number(ip) else { return false }
        return (address & mask) == (local & mask) && address != (local | ~mask) && address != (local & mask)
    }

    static func active() -> [Self] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return [] }
        defer { freeifaddrs(head) }
        var links: [Self] = []
        var cursor = first
        while let ptr = cursor {
            let nic = ptr.pointee
            cursor = nic.ifa_next
            let name = String(cString: nic.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") || name.hasPrefix("eth") || name.hasPrefix("wl"),
                  nic.ifa_flags & UInt32(IFF_UP) != 0, nic.ifa_flags & UInt32(IFF_MULTICAST) != 0,
                  let address = nic.ifa_addr, let mask = nic.ifa_netmask,
                  Int32(address.pointee.sa_family) == AF_INET else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { String(cString: inet_ntoa($0.pointee.sin_addr)) }
            let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if bits != 0, isPrivate(ip), !links.contains(where: { $0.ip == ip }) {
                links.append(Self(ip: ip, mask: bits))
            }
        }
        return links.sorted { $0.ip < $1.ip }
    }
}

enum SSDP {
    static let group = "239.255.255.250"
    static let agent = "Darwin/23 UPnP/1.0 Lumina/1.0"
    static func targets(_ id: String) -> [String] {
        ["upnp:rootdevice", id, UPnP.mediaServer, UPnP.directory, UPnP.connection]
    }

    static func search(_ target: String) -> String {
        "M-SEARCH * HTTP/1.1\r\nHOST: \(group):1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(target)\r\n\r\n"
    }

    static func packet(id: String, target: String, location: String, notification: String? = nil) -> String {
        let usn = id == target ? id : "\(id)::\(target)"
        var fields: [String]
        if let notification {
            fields = ["NOTIFY * HTTP/1.1", "HOST: \(group):1900", "NT: \(target)", "NTS: ssdp:\(notification)"]
        } else {
            fields = ["HTTP/1.1 200 OK", "EXT:", "ST: \(target)"]
        }
        if notification != "byebye" {
            fields += ["CACHE-CONTROL: max-age=1800", "LOCATION: \(location)", "SERVER: \(agent)"]
        }
        fields.append("USN: \(usn)")
        return fields.joined(separator: "\r\n") + "\r\n\r\n"
    }

    static func headers(_ packet: String) -> [String: String] {
        var headers = [String: String]()
        for line in packet.split(whereSeparator: \.isNewline).dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return headers
    }
}

/// One multicast receiver plus one ephemeral search/reply socket per interface.
/// All descriptor work is serialized, including delayed M-SEARCH replies and teardown.
final class DLNADiscovery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.lumina.dlna.ssdp", qos: .utility)
    private let id: String
    private let port: UInt16
    private var sockets: [(DLNALink, Int32)] = []
    private var readers: [DispatchSourceRead] = []
    private var timer: DispatchSourceTimer?
    private var lastReply: [String: Date] = [:]
    private var tick = 0
    private let found: @Sendable (String, String, DLNALink) -> Void

    init(id: String, port: UInt16, found: @escaping @Sendable (String, String, DLNALink) -> Void) {
        self.id = id
        self.port = port
        self.found = found
    }

    private static func address(_ ip: String, port: UInt16) -> sockaddr_in {
        var result = sockaddr_in()
        #if canImport(Darwin)
        result.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        result.sin_family = sa_family_t(AF_INET)
        result.sin_addr.s_addr = inet_addr(ip)
        result.sin_port = port.bigEndian
        return result
    }

    private func udp(_ ip: String, _ port: UInt16) throws -> Int32 {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw POSIXError(.ENOTSOCK) }
        var yes: Int32 = 1
        let n = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, n)
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, n)
        var addr = Self.address(ip, port: port)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0, fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        return fd
    }

    func start(links: [DLNALink]) throws {
        try queue.sync {
            let listener = try udp("0.0.0.0", 1900)
            watch(listener)
            for link in links {
                var membership = ip_mreq()
                membership.imr_multiaddr.s_addr = inet_addr(SSDP.group)
                membership.imr_interface.s_addr = inet_addr(link.ip)
                guard setsockopt(listener, Int32(IPPROTO_IP), IP_ADD_MEMBERSHIP, &membership,
                                 socklen_t(MemoryLayout<ip_mreq>.size)) == 0,
                      let fd = try? udp(link.ip, 0) else { continue }
                var local = membership.imr_interface
                var ttl: UInt8 = 2
                setsockopt(fd, Int32(IPPROTO_IP), IP_MULTICAST_IF, &local, socklen_t(MemoryLayout<in_addr>.size))
                setsockopt(fd, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &ttl, 1)
                sockets.append((link, fd))
                watch(fd)
            }
            guard !sockets.isEmpty else { shutdownSockets(); throw POSIXError(.ENETUNREACH) }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            self.timer = timer
            timer.schedule(deadline: .now(), repeating: 60, leeway: .seconds(2))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if self.tick % 10 == 0 { self.announce("alive") }
                self.tick += 1
                self.search()
                self.lastReply.removeAll()
            }
            timer.resume()
        }
    }

    func refresh() { queue.async { [weak self] in self?.search() } }

    func stop() {
        queue.sync {
            announce("byebye")
            shutdownSockets()
        }
    }

    private func shutdownSockets() {
        timer?.cancel()
        timer = nil
        readers.forEach { $0.cancel() }
        readers.removeAll()
        sockets.removeAll()
    }

    private func send(_ text: String, fd: Int32, to address: sockaddr_in) {
        var dest = address
        text.utf8CString.withUnsafeBufferPointer { bytes in
            withUnsafePointer(to: &dest) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = sendto(fd, bytes.baseAddress, bytes.count - 1, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func search() {
        for (_, fd) in sockets {
            for target in [UPnP.renderer, UPnP.transport, "ssdp:all"] {
                send(SSDP.search(target), fd: fd, to: Self.address(SSDP.group, port: 1900))
            }
        }
    }

    private func location(_ link: DLNALink) -> String { "http://\(link.ip):\(port)/dlna/device.xml" }

    private func announce(_ kind: String) {
        for (link, fd) in sockets {
            for target in SSDP.targets(id) {
                send(SSDP.packet(id: id, target: target, location: location(link), notification: kind),
                     fd: fd, to: Self.address(SSDP.group, port: 1900))
            }
        }
    }

    private func watch(_ fd: Int32) {
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        reader.setCancelHandler { close(fd) }
        reader.setEventHandler { [weak self] in
            guard let self else { return }
            var bytes = [UInt8](repeating: 0, count: 8192)
            var src = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &src) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &bytes, bytes.count, 0, $0, &size) }
            }
            guard n > 0, n < bytes.count,
                  let packet = String(bytes: bytes.prefix(n), encoding: .utf8) ?? String(bytes: bytes.prefix(n), encoding: .isoLatin1) else { return }
            self.receive(packet, from: src)
        }
        readers.append(reader)
        reader.resume()
    }

    private func receive(_ packet: String, from src: sockaddr_in) {
        let peer = String(cString: inet_ntoa(src.sin_addr))
        guard !sockets.contains(where: { $0.0.ip == peer }),
              let (link, fd) = sockets.first(where: { $0.0.includes(peer) }) else { return }
        let headers = SSDP.headers(packet)
        if packet.hasPrefix("M-SEARCH ") {
            guard headers["man"]?.lowercased().contains("ssdp:discover") == true,
                  let st = headers["st"], src.sin_port.bigEndian >= 1024 else { return }
            let targets = SSDP.targets(id).filter { st == "ssdp:all" || $0 == st }
            let key = peer + ":" + String(src.sin_port) + st
            guard !targets.isEmpty, lastReply.count < 500, Date().timeIntervalSince(lastReply[key] ?? .distantPast) > 0.5 else { return }
            lastReply[key] = Date()
            queue.asyncAfter(deadline: .now() + Double.random(in: 0.01...0.25)) { [weak self] in
                guard let self, !self.sockets.isEmpty else { return }
                for target in targets {
                    self.send(SSDP.packet(id: self.id, target: target, location: self.location(link)), fd: fd, to: src)
                }
            }
        } else if packet.hasPrefix("HTTP/1.1 200") || packet.hasPrefix("HTTP/1.0 200") || headers["nts"]?.lowercased() == "ssdp:alive" {
            let type = (headers["st"] ?? headers["nt"] ?? "").lowercased()
            guard type.contains(":mediarenderer:") || type.contains(":avtransport:"),
                  let url = headers["location"] else { return }
            found(url, peer, link)
        }
    }
}
