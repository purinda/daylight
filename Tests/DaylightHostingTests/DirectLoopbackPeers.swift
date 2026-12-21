import CryptoKit
import Darwin
import Foundation
import DaylightPairing
import Network
@testable import DaylightHosting

/// Two authenticated direct endpoints on loopback without a coordinator.
/// Both UDP ports are reserved together, as a successful rendezvous does.
struct DirectLoopbackPeers: Sendable {
    let host: ClientCredentials
    let client: ClientCredentials
    let left: NWEndpoint
    let right: NWEndpoint

    init() throws {
        host = try ClientCredentials.generate()
        client = try ClientCredentials.generate()
        // Reserve both ports before releasing either, just as the successful
        // UDP rendezvous hands off the two local endpoints to QUIC.
        let first = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard first >= 0 else { throw DirectError.network }
        defer { close(first) }
        let second = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard second >= 0 else { throw DirectError.network }
        defer { close(second) }
        left = try Self.reserve(first)
        right = try Self.reserve(second)
    }

    private static func reserve(_ descriptor: Int32) throws -> NWEndpoint {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(address.sin_len)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound, let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)),
              port != .any else { throw DirectError.network }
        return .hostPort(host: .ipv4(.loopback), port: port)
    }

    /// - Parameters:
    ///   - endpoint: where this end listens or sends from. By default, its
    ///     own reserved port.
    ///   - peer: where this end sends and expects to hear from, such as a
    ///     test path between the two ends. By default, the other end.
    func open(hosting: Bool, mismatch: Bool = false, at endpoint: NWEndpoint? = nil, peer: NWEndpoint? = nil,
              timeout: Duration = .seconds(3),
              listening: (@Sendable (NWEndpoint.Port) -> Void)? = nil) async throws -> DirectTransport {
        let local = hosting ? host : client
        let remote = hosting ? client : host
        let der = try ClientCredentials.certificateDER((mismatch ? local : remote).certificate)
        return try await DirectTransport.open(
            host: hosting, local: endpoint ?? (hosting ? left : right), peer: peer ?? (hosting ? right : left),
            identity: local.identity(), expectedPeerSHA256: Data(SHA256.hash(data: der)), timeout: timeout,
            listening: listening
        )
    }
}

extension DirectLoopbackPeers {
    /// Open both ends. The host listens briefly before the client dials.
    func connect(timeout: Duration = .seconds(3)) async throws -> (host: DirectTransport, client: DirectTransport) {
        async let incoming = open(hosting: true, timeout: timeout)
        try await Task.sleep(for: .milliseconds(100))
        async let outgoing = open(hosting: false, timeout: timeout)
        return try await (incoming, outgoing)
    }
}
