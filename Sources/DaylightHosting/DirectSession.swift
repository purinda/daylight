import CryptoKit
import DaylightPairing
import Foundation
import Network
import os

/// The authenticated link is independent of desktop launch, which owns
/// media, user input and sharing. Establishing a link grants none of those.
final class DirectSession: Sendable {
    /// The runtime checks that a served link carries the lease it issued.
    let lease: DirectPeerLease
    let transport: DirectTransport
    /// The device's address on the host's own network, or nil when they met
    /// over the internet.
    let source: HostSource?
    var connection: NWConnection { transport.connection }

    private init(lease: DirectPeerLease, transport: DirectTransport, source: HostSource?) {
        self.lease = lease
        self.transport = transport
        self.source = source
    }

    /// Hands this host's signed acceptance to the client it answers.
    typealias Reply = @Sendable (_ acceptance: Data) async throws -> Void

    /// Meets the paired device with connection access whose verified
    /// `invitation` this is, whatever public address it has. The Allowed Local
    /// IP limits only the local network: over the internet, the pairing lease
    /// identifies the device.
    static func accept(_ invitation: DirectInvitation, on run: HostRun, peer: Data, stun: StunServer,
                       timeout: Duration = .seconds(30), reply: @escaping Reply) async throws -> DirectSession {
        try Task.checkCancellation()
        let (lease, binding) = try run.directPeer(peer)
        return try await open(lease, local: binding.local.address, stun: stun, timeout: timeout) {
            try await $0.accept(invitation, reply)
        }
    }

    /// Listens on a port of its own for the one paired device whose verified
    /// request came from `source`, and connects to nobody else. Both ends
    /// present and pin their pairing certificates, so this needs no
    /// coordinator or account. The device may use another port than it asked
    /// from: the certificate identifies it, and its system may not let it
    /// choose. Anyone else at that address is turned away without ending the
    /// attempt.
    /// - Parameter listening: called once with the port to tell the device.
    static func accept(on run: HostRun, peer: Data, from source: HostSource,
                       route: HostRoute, timeout: Duration = .seconds(6),
                       listening: @escaping @Sendable (DirectPeerIdentity, NWEndpoint.Port) -> Void)
    async throws -> DirectSession {
        try Task.checkCancellation()
        let (lease, _) = try run.directPeer(peer)
        return try await settle(lease, source: source, within: timeout) { [identity = lease.identity] deadline in
            try await DirectTransport.open(host: true, local: .hostPort(host: .ipv4(route.local.address), port: .any),
                                           peer: .hostPort(host: .init(source.literal), port: .any),
                                           identity: identity.credentials,
                                           expectedPeerSHA256: identity.peerFingerprint,
                                           timeout: ContinuousClock.now.duration(to: deadline),
                                           interface: route.interface) { listening(identity, $0) }
        }
    }

    /// Hands this client's signed invitation to the host and returns the
    /// host's acceptance, for example through the account directory.
    typealias Exchange = @Sendable (_ invitation: Data) async throws -> Data

    /// Tests only: runs in the ending that decides an attempt, once it has
    /// cancelled the attempt and before it reports. Bound around one connect,
    /// it reaches that connect's deadline, which runs in a task it starts.
    @TaskLocal static var attemptCancelled: (@Sendable () -> Void)?

    /// The exchange is part of the attempt. The attempt's one deadline,
    /// revoking its lease, as forgetting the host or starting a newer attempt
    /// does, and cancelling the caller each end it at once, even while an
    /// exchange ignores cancellation. A reply that arrives after that goes no
    /// further.
    static func connect(to id: UUID, using client: SunshineSessionClient, stun: StunServer,
                        timeout: Duration = .seconds(12),
                        exchange: @escaping Exchange) async throws -> DirectSession {
        let lease = try await client.beginDirectConnection(to: id)
        return try await open(lease, local: stun.isLoopback ? .loopback : .any, stun: stun, timeout: timeout) {
            try await $0.invite(id, exchange)
        }
    }

    private static func open(_ lease: DirectPeerLease, local: IPv4Address, stun: StunServer, timeout: Duration,
                             meet: @escaping @Sendable (DirectMeeting) async throws -> DirectMeeting.Match)
    async throws -> DirectSession {
        try await settle(lease, within: timeout) { [identity = lease.identity] deadline in
            // Pairing keys authenticate this attempt but never leave the device.
            // A recorded message cannot authenticate a later QUIC connection.
            let credentials = try ClientCredentials.generate()
            let certificate = try ClientCredentials.certificateDER(credentials.certificate)
            let match = try await meet(DirectMeeting(identity: identity,
                                                     fingerprint: Data(SHA256.hash(data: certificate)),
                                                     stun: stun, localAddress: local, deadline: deadline))
            let host = identity.role == .host
            // Both endpoints hand the exact punched port to Network.framework.
            // Let the listener bind before the first QUIC Initial arrives.
            if !host { try await Task.sleep(for: .milliseconds(100)) }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw DirectError.timedOut }
            return try await DirectTransport.open(host: host, local: match.local, peer: match.peer.endpoint,
                                                  identity: credentials.identity(), expectedPeerSHA256: match.fingerprint,
                                                  timeout: min(.seconds(6), remaining))
        }
    }

    /// Runs one attempt to open the link under its single deadline, and binds
    /// the result to the lease.
    static func settle(_ lease: DirectPeerLease, source: HostSource? = nil, within timeout: Duration,
                               _ open: @escaping @Sendable (ContinuousClock.Instant) async throws -> DirectTransport)
    async throws -> DirectSession {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let attempt = Task {
            try Task.checkCancellation()
            return try await open(deadline)
        }
        // Nothing here waits for the attempt to stop: an exchange may ignore
        // cancellation, and whatever it delivered is for its caller to undo.
        let outcome = Outcome(of: attempt)
        let expiry = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            outcome.end(DirectError.timedOut)
        }
        defer { expiry.cancel() }
        // A lease already revoked ends the attempt at once.
        try? lease.onRevoke { outcome.end(CancellationError()) }
        do {
            let transport = try await withTaskCancellationHandler {
                try await outcome.transport()
            } onCancel: {
                outcome.end(CancellationError())
            }
            let session = try attach(lease, transport, source: source)
            try Task.checkCancellation()
            return session
        } catch {
            lease.revoke()
            throw error
        }
    }

    /// Bind an authenticated transport to its pairing lease. Revoking the
    /// lease stops the transport, including one that is already revoked.
    static func attach(_ lease: DirectPeerLease, _ transport: DirectTransport,
                       source: HostSource? = nil) throws -> DirectSession {
        try lease.onRevoke { [weak transport] in transport?.stop() }
        return DirectSession(lease: lease, transport: transport, source: source)
    }

    var isRevoked: Bool { lease.isRevoked }

    func stop() { lease.revoke() }
    deinit { stop() }
}

/// Decides an attempt by whichever comes first: the attempt's own result or
/// an ending, such as its deadline. An ending claims the outcome first, so an
/// attempt that stops at once when cancelled cannot report its cancellation
/// in the ending's place. It then cancels the attempt, and reports only after
/// that, so an attempt still running, for example on an exchange that ignores
/// cancellation, finds itself cancelled wherever it goes next. A transport
/// the attempt opens after its ending is stopped.
private final class Outcome: Sendable {
    private struct State {
        var result: Result<DirectTransport, Error>?
        /// An ending has claimed the outcome. It reports once the attempt is cancelled.
        var claimed = false
        var waiting: CheckedContinuation<DirectTransport, Error>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let attempt: Task<DirectTransport, Error>

    init(of attempt: Task<DirectTransport, Error>) {
        self.attempt = attempt
        Task { [self] in
            let result = await attempt.result
            if !decide(result), case .success(let transport) = result { transport.stop() }
        }
    }

    /// Call once.
    func transport() async throws -> DirectTransport {
        try await withCheckedThrowingContinuation { continuation in
            let result: Result<DirectTransport, Error>? = state.withLock { state in
                if state.result == nil { state.waiting = continuation }
                return state.result
            }
            if let result { continuation.resume(with: result) }
        }
    }

    func end(_ error: Error) {
        let claimed = state.withLock { state in
            guard state.result == nil, !state.claimed else { return false }
            state.claimed = true
            return true
        }
        attempt.cancel()
        guard claimed else { return }
        DirectSession.attemptCancelled?()
        let waiting: CheckedContinuation<DirectTransport, Error>? = state.withLock { state in
            state.result = .failure(error)
            defer { state.waiting = nil }
            return state.waiting
        }
        waiting?.resume(throwing: error)
    }

    /// The attempt's own result. False if an ending claimed the outcome first.
    private func decide(_ result: Result<DirectTransport, Error>) -> Bool {
        let (first, waiting): (Bool, CheckedContinuation<DirectTransport, Error>?) = state.withLock { state in
            guard state.result == nil, !state.claimed else { return (false, nil) }
            state.result = result
            defer { state.waiting = nil }
            return (true, state.waiting)
        }
        waiting?.resume(with: result)
        return first
    }
}
