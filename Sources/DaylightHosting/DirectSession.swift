import CryptoKit
import DaylightPairing
import Foundation
import Network

/// The authenticated link is independent of desktop launch, which owns
/// media, user input and sharing. Establishing a link grants none of those.
final class DirectSession: Sendable {
    /// The runtime checks that a served link carries the lease it issued.
    let lease: DirectPeerLease
    let transport: DirectTransport
    var connection: NWConnection { transport.connection }

    private init(lease: DirectPeerLease, transport: DirectTransport) {
        self.lease = lease
        self.transport = transport
    }

    static func accept(on run: HostRun, peer: Data, coordinator: DirectEndpoint,
                       timeout: Duration = .seconds(30)) async throws -> DirectSession {
        try Task.checkCancellation()
        let (lease, binding) = try run.directPeer(peer)
        return try await open(lease, local: binding.local.address, allowed: binding.allowed,
                              coordinator: coordinator, timeout: timeout)
    }

    /// - Parameter wake: asks the host to meet this client, for example by a
    ///   signed request relayed through the account directory.
    static func connect(to id: UUID, using client: SunshineSessionClient, coordinator: DirectEndpoint,
                        timeout: Duration = .seconds(12),
                        wake: @Sendable (DirectPeerIdentity) async throws -> Void = { _ in }) async throws -> DirectSession {
        let lease = try await client.beginDirectConnection(to: id)
        do { try await wake(lease.identity) } catch {
            lease.revoke()
            throw error
        }
        return try await open(lease, local: coordinator.address == .loopback ? .loopback : .any,
                              allowed: nil, coordinator: coordinator, timeout: timeout)
    }

    private static func open(_ lease: DirectPeerLease, local: IPv4Address, allowed: HostSource?,
                             coordinator: DirectEndpoint, timeout: Duration) async throws -> DirectSession {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let attempt = Task { [identity = lease.identity] in
            try Task.checkCancellation()
            // Pairing keys authenticate this attempt but never leave the device.
            // A recorded endpoint claim cannot authenticate a later QUIC connection.
            let credentials = try ClientCredentials.generate()
            let certificate = try ClientCredentials.certificateDER(credentials.certificate)
            let rendezvous = DirectRendezvous(coordinator: coordinator, identity: identity,
                                              fingerprint: Data(SHA256.hash(data: certificate)),
                                              localAddress: local, allowedAddress: allowed)
            let match = try await rendezvous.match(timeout: ContinuousClock.now.duration(to: deadline))
            let host = identity.role == .host
            // Both endpoints hand the exact punched port to Network.framework.
            // Let the listener bind before the first QUIC Initial arrives.
            if !host { try await Task.sleep(for: .milliseconds(100)) }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw DirectError.timedOut }
            return try await DirectTransport.open(host: host, local: match.local, peer: match.peer.endpoint.endpoint,
                                                  identity: credentials.identity(), expectedPeerSHA256: match.peer.fingerprint,
                                                  timeout: min(.seconds(6), remaining))
        }
        do {
            try lease.onRevoke { attempt.cancel() }
            let transport = try await withTaskCancellationHandler {
                try await attempt.value
            } onCancel: {
                attempt.cancel()
            }
            let session = try attach(lease, transport)
            try Task.checkCancellation()
            return session
        } catch {
            lease.revoke()
            throw error
        }
    }

    /// Bind an authenticated transport to its pairing lease. Revoking the
    /// lease stops the transport, including one that is already revoked.
    static func attach(_ lease: DirectPeerLease, _ transport: DirectTransport) throws -> DirectSession {
        try lease.onRevoke { [weak transport] in transport?.stop() }
        return DirectSession(lease: lease, transport: transport)
    }

    var isRevoked: Bool { lease.isRevoked }

    func stop() { lease.revoke() }
    deinit { stop() }
}
