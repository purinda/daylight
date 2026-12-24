import Darwin
import DaylightPairing
import Foundation
import Network

/// Two paired devices on different networks finding a direct UDP path. Each
/// asks a STUN server for the public address of one socket. The client sends
/// its address in a signed invitation and the host replies with its own, both
/// relayed by the account directory. Then each sends from that same socket to
/// the other's address, so that both routers let the other's packets in.
///
/// This provides reachability only. Mutual TLS is still mandatory.
struct DirectMeeting {
    struct Match {
        /// The socket's local address, which QUIC takes over.
        let local: NWEndpoint
        let peer: DirectEndpoint
        let fingerprint: Data
    }

    let identity: DirectPeerIdentity
    /// Names this end's certificate for the attempt.
    let fingerprint: Data
    let stun: StunServer
    let localAddress: IPv4Address
    let deadline: ContinuousClock.Instant

    /// - Parameter exchange: hands the invitation to the host and returns its reply.
    func invite(_ host: UUID, _ exchange: (Data) async throws -> Data) async throws -> Match {
        let socket = try open()
        defer { socket.close() }
        let own = try await observe(socket)
        let invitation = try DirectInvitation(by: identity, to: host, at: own, fingerprint: fingerprint)
        let reply = try await exchange(invitation.wire)
        // A reply that arrives after the attempt ended goes no further.
        try Task.checkCancellation()
        let acceptance = try DirectAcceptance(wire: reply, to: invitation, for: identity)
        guard own.canMeet(acceptance.endpoint) else { throw DirectError.invalidAddress }
        try await punch(socket, to: acceptance.endpoint, in: acceptance.meeting)
        return Match(local: socket.local, peer: acceptance.endpoint, fingerprint: acceptance.fingerprint)
    }

    /// - Parameter reply: hands this host's acceptance to the client.
    func accept(_ invitation: DirectInvitation, _ reply: (Data) async throws -> Void) async throws -> Match {
        let socket = try open()
        defer { socket.close() }
        let own = try await observe(socket)
        guard own.canMeet(invitation.endpoint) else { throw DirectError.invalidAddress }
        let acceptance = try DirectAcceptance(of: invitation, by: identity, at: own, fingerprint: fingerprint)
        try await reply(acceptance.wire)
        try await punch(socket, to: invitation.endpoint, in: acceptance.meeting)
        return Match(local: socket.local, peer: invitation.endpoint, fingerprint: invitation.fingerprint)
    }

    private func open() throws -> MeetingSocket {
        try Task.checkCancellation()
        guard stun.isLoopback == (localAddress == .loopback) else { throw DirectError.invalidAddress }
        return try MeetingSocket(address: localAddress)
    }

    /// Learns the public address of `socket`, asking again until an answer
    /// arrives.
    private func observe(_ socket: MeetingSocket) async throws -> DirectEndpoint {
        let server = try await stun.resolve()
        let binding = try StunBinding()
        var asks = ContinuousClock.now
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            if now >= asks {
                try socket.send(binding.request, to: server)
                asks = now.advanced(by: .milliseconds(400))
            }
            for _ in 0..<Self.batch {
                guard let (from, data) = try socket.receive() else { break }
                guard from == server, let mapping = binding.mapping(in: data) else { continue }
                let own = try DirectEndpoint(mapping.address, mapping.port)
                guard own.isLoopback == stun.isLoopback else { throw DirectError.invalidAddress }
                return own
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw DirectError.timedOut
    }

    /// Sends to the peer until one of its own packets arrives. Each names the
    /// meeting, so nothing from an earlier attempt or another sender counts.
    private func punch(_ socket: MeetingSocket, to peer: DirectEndpoint, in meeting: Data) async throws {
        let own = Self.punch(from: identity.role, in: meeting)
        let expected = Self.punch(from: identity.role == .host ? .client : .host, in: meeting)
        var punches = ContinuousClock.now
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            if now >= punches {
                try socket.send(own, to: peer)
                punches = now.advanced(by: .milliseconds(150))
            }
            for _ in 0..<Self.batch {
                guard let (from, data) = try socket.receive() else { break }
                guard from == peer, data == expected else { continue }
                // Help the peer finish even if its first packets were lost.
                for _ in 0..<3 { try socket.send(own, to: peer) }
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw DirectError.timedOut
    }

    private static func punch(from role: DirectPeerIdentity.Role, in meeting: Data) -> Data {
        Data("DLP2".utf8) + Data([role.rawValue]) + meeting
    }

    /// Bounds the work on an untrusted socket, even under continuous input.
    private static let batch = 16
}

/// One unconnected socket for the STUN server and the peer, as a router gives
/// each socket its own public port. Only the owning task accesses this
/// descriptor.
private final class MeetingSocket {
    private let fd: Int32
    let local: NWEndpoint

    init(address: IPv4Address) throws {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw DirectError.network }
        var bound = sockaddr_in(address, port: 0)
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

    func send(_ data: Data, to destination: DirectEndpoint) throws {
        var target = sockaddr_in(destination.address, port: destination.port)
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
        // STUN answers and punches are smaller. The extra byte prevents
        // oversized datagrams from parsing as a valid prefix.
        var data = Data(count: 549)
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

extension sockaddr_in {
    init(_ address: IPv4Address, port: UInt16) {
        self.init()
        sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin_family = sa_family_t(AF_INET)
        sin_addr.s_addr = address.rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        sin_port = port.bigEndian
    }
}
