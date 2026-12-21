import Darwin
import DaylightPairing
import Foundation
import Network

enum DirectError: Error, Equatable {
    case invalidAddress, network, invalidResponse, untrustedPeer, unavailable, timedOut
}

/// A coordinator can report an observed endpoint, never a hostname to resolve
/// on the user's network. Local-only coordinators are for isolated tests.
package struct DirectEndpoint: Hashable, Sendable {
    let address: IPv4Address
    let port: UInt16

    /// The development directory can run behind a tunnel. Its HTTP origin
    /// does not identify the public UDP endpoint the two Macs must share.
    package static func configured(in environment: [String: String]) -> DirectEndpoint? {
        guard let value = environment["DAYLIGHT_RENDEZVOUS"] else { return nil }
        return parse(value)
    }

    /// Signed builds never use a local test coordinator for account traffic.
    package static func publicEndpoint(_ value: String) -> DirectEndpoint? {
        guard let endpoint = parse(value), endpoint.address != .loopback else { return nil }
        return endpoint
    }

    private static func parse(_ value: String) -> DirectEndpoint? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }),
              let address = IPv4Address(String(parts[0])), let port = UInt16(parts[1]),
              String(port) == parts[1] else { return nil }
        return try? DirectEndpoint(address, port)
    }

    init(_ address: IPv4Address, _ port: UInt16) throws {
        guard port >= 1024, address.interface == nil,
              address == .loopback || Self.isPublic(address) else { throw DirectError.invalidAddress }
        self.address = address
        self.port = port
    }

    private static func isPublic(_ address: IPv4Address) -> Bool {
        let b = [UInt8](address.rawValue)
        switch (b[0], b[1], b[2]) {
        case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _),
             (172, 16...31, _), (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _),
             (198, 18...19, _), (198, 51, 100), (203, 0, 113), (224..., _, _): return false
        default: return true
        }
    }

    init(bytes: Data, coordinator: Self) throws {
        guard bytes.count == 6, let ip = IPv4Address(Data(bytes.prefix(4))),
              (ip == .loopback) == (coordinator.address == .loopback) else { throw DirectError.invalidAddress }
        try self.init(ip, bytes.suffix(2).reduce(UInt16(0)) { ($0 << 8) | UInt16($1) })
        guard self != coordinator else { throw DirectError.invalidAddress }
    }

    var wire: Data { address.rawValue + Data([UInt8(port >> 8), UInt8(truncatingIfNeeded: port)]) }
    var endpoint: NWEndpoint { .hostPort(host: .ipv4(address), port: .init(rawValue: port)!) }
}

/// Claims authenticate an ephemeral transport credential with the certificate
/// pinned during LAN pairing. No certificate or private key goes to the server.
struct DirectClaim: Equatable, Sendable {
    let endpoint: DirectEndpoint
    let session: Data
    let fingerprint: Data

    func signed(by identity: DirectPeerIdentity, at seconds: UInt64) throws -> Data {
        guard session.count == 16, session.contains(where: { $0 != 0 }),
              fingerprint.count == 32, fingerprint.contains(where: { $0 != 0 }) else {
            throw DirectError.invalidResponse
        }
        var payload = endpoint.wire + Data(count: 2)
        withUnsafeBytes(of: seconds.bigEndian) { payload.append(contentsOf: $0) }
        payload.append(session)
        payload.append(fingerprint)
        return payload + (try identity.sign(payload, for: .claim))
    }

    static func verified(_ bytes: Data, by identity: DirectPeerIdentity, coordinator: DirectEndpoint,
                         at seconds: UInt64) throws -> Self {
        let data = Data(bytes)
        guard data.count == 320, data[6] == 0, data[7] == 0 else { throw DirectError.invalidResponse }
        let issued = data[8..<16].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard max(issued, seconds) - min(issued, seconds) <= 30,
              data[16..<32].contains(where: { $0 != 0 }), data[32..<64].contains(where: { $0 != 0 })
        else { throw DirectError.invalidResponse }
        do { try identity.verify(data.prefix(64), signature: Data(data.suffix(256)), for: .claim) }
        catch { throw DirectError.untrustedPeer }
        return try Self(endpoint: DirectEndpoint(bytes: data.prefix(6), coordinator: coordinator),
                        session: Data(data[16..<32]), fingerprint: Data(data[32..<64]))
    }
}

struct DirectRendezvous {
    struct Match {
        let local: NWEndpoint
        let peer: DirectClaim
    }

    let coordinator: DirectEndpoint
    let identity: DirectPeerIdentity
    let fingerprint: Data
    let localAddress: IPv4Address

    private static let size = 408
    private static var now: UInt64 { UInt64(max(0, Date().timeIntervalSince1970)) }
    private static func nonce() -> Data { withUnsafeBytes(of: UUID().uuid) { Data($0) } }

    private func request(registration: Data?) -> Data {
        var data = Data("DLR1".utf8)
        data.append(contentsOf: [registration == nil ? 1 : 3, identity.role.rawValue, 0, 0])
        data.append(Self.nonce())
        data.append(identity.pairID)
        data.append(registration ?? Data(count: Self.size - 56))
        return data
    }

    // Ignore duplicates and delayed responses from earlier transactions.
    static func response(_ data: Data, to query: Data) -> Bool {
        guard data.count == size, query.count == size, data.prefix(4) == query.prefix(4),
              data[5..<56] == query[5..<56] else { return false }
        switch (query[4], data[4]) {
        case (1, 2): return data[56..<88].contains { $0 != 0 } && data[94...].allSatisfy { $0 == 0 }
        case (3, 4): return data[56..<88].allSatisfy { $0 == 0 }
        case (3, 5): return data[56...].allSatisfy { $0 == 0 }
        default: return false
        }
    }

    /// Probe, register and punch from one UDP port. A direct response from
    /// the current attempt avoids handing stale peer registrations to QUIC.
    /// Punches provide reachability only. Mutual TLS is still mandatory.
    func match(timeout: Duration) async throws -> Match {
        try Task.checkCancellation()
        guard timeout > .zero, (coordinator.address == .loopback) == (localAddress == .loopback)
        else { throw DirectError.invalidAddress }
        let socket = try RendezvousSocket(address: localAddress)
        defer { socket.close() }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let session = Self.nonce()
        var registration: Data?
        var observed: DirectEndpoint?
        var refresh = ContinuousClock.now
        var poll = refresh
        var punch = refresh
        var outstanding: Data?
        var candidate: DirectClaim?
        let host = identity.role == .host
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            if now >= refresh {
                registration = nil
                outstanding = nil
                poll = now
                refresh = now.advanced(by: .seconds(15))
            }
            if now >= poll {
                let query = request(registration: registration)
                try socket.send(query, to: coordinator)
                outstanding = query
                poll = now.advanced(by: host && candidate == nil ? .seconds(1) : .milliseconds(400))
            }
            if let candidate, now >= punch {
                let message = Self.punch(host: host, own: session, other: candidate.session)
                try socket.send(message, to: candidate.endpoint)
                punch = now.advanced(by: .milliseconds(150))
            }
            // Bound work on an untrusted socket, even under continuous input.
            for _ in 0..<16 {
                guard let (from, data) = try socket.receive() else { break }
                if let candidate, from == candidate.endpoint,
                   data == Self.punch(host: !host, own: candidate.session, other: session) {
                    // Help the peer finish even if its first probes were lost.
                    let reply = Self.punch(host: host, own: session, other: candidate.session)
                    for _ in 0..<3 { try socket.send(reply, to: from) }
                    return Match(local: socket.local, peer: candidate)
                }
                guard from == coordinator, let query = outstanding, Self.response(data, to: query) else { continue }
                outstanding = nil
                switch data[4] {
                case 2:
                    let endpoint = try DirectEndpoint(bytes: data[88..<94], coordinator: coordinator)
                    let claim = DirectClaim(endpoint: endpoint, session: session, fingerprint: fingerprint)
                    registration = try Data(data[56..<88]) + claim.signed(by: identity, at: Self.now)
                    if observed != endpoint { candidate = nil }
                    observed = endpoint
                    poll = now
                case 4:
                    let peer = try DirectClaim.verified(data.suffix(320), by: identity, coordinator: coordinator,
                                                        at: Self.now)
                    guard peer.endpoint != observed, peer.session != session, peer.fingerprint != fingerprint
                    else { throw DirectError.untrustedPeer }
                    candidate = peer
                default: break
                }
            }
            try await Task.sleep(for: candidate == nil && outstanding == nil && poll > now
                                 ? .milliseconds(100) : .milliseconds(15))
        }
        throw DirectError.timedOut
    }

    private static func punch(host: Bool, own: Data, other: Data) -> Data {
        Data("DLP1".utf8) + Data([host ? 1 : 2]) + own + other
    }
}

/// An unconnected socket is required so coordinator traffic and peer probes
/// share the same mapping. Only the owning task accesses this descriptor.
private final class RendezvousSocket {
    private let fd: Int32
    let local: NWEndpoint

    init(address: IPv4Address) throws {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw DirectError.network }
        var bound = Self.address(address, 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard ok, fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: bound.sin_port)), port != .any else {
            Darwin.close(fd)
            throw DirectError.network
        }
        self.fd = fd
        local = .hostPort(host: .ipv4(address), port: port)
    }

    func close() { Darwin.close(fd) }

    private static func address(_ ip: IPv4Address, _ port: UInt16) -> sockaddr_in {
        var raw = sockaddr_in()
        raw.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        raw.sin_family = sa_family_t(AF_INET)
        raw.sin_addr.s_addr = ip.rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        raw.sin_port = port.bigEndian
        return raw
    }

    func send(_ data: Data, to destination: DirectEndpoint) throws {
        var target = Self.address(destination.address, destination.port)
        let sent = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                data.withUnsafeBytes {
                    Darwin.sendto(fd, $0.baseAddress, $0.count, 0, ptr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == data.count || (sent < 0 && [EINTR, EAGAIN, ENOBUFS].contains(errno))
        else { throw DirectError.network }
    }

    func receive() throws -> (DirectEndpoint, Data)? {
        var source = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        // The extra byte prevents oversized datagrams from parsing as a valid prefix.
        var data = Data(count: 409)
        let received = withUnsafeMutablePointer(to: &source) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                data.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, 0, ptr, &length) }
            }
        }
        if received < 0 {
            if errno == EAGAIN || errno == EINTR { return nil }
            throw DirectError.network
        }
        guard let ip = IPv4Address(withUnsafeBytes(of: source.sin_addr.s_addr) { Data($0) }),
              let sender = try? DirectEndpoint(ip, UInt16(bigEndian: source.sin_port)) else { return nil }
        data.count = received
        return (sender, data)
    }
}
