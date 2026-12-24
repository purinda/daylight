import DaylightDiscovery
import DaylightPairing
import Foundation
import Network
import os

/// Carries a signed invitation to one listed host, and the host's signed
/// acceptance back. A relay never authenticates either Mac: each verifies the
/// other's message against its own pairing record, and the link authenticates
/// both Macs.
protocol DirectWakeRelay: Sendable {
    /// Returns the id that withdraws the request. A delivery cancelled as the
    /// relay takes the request either returns the id, for the caller to
    /// withdraw, or withdraws the request itself.
    func deliver(_ request: Data, to host: UUID) async throws -> UUID
    /// Waits for the host's answer to a request this relay took.
    func answer(to id: UUID, from host: UUID) async throws -> Data
    /// Best effort. A host that already collected the request keeps it.
    func withdraw(_ id: UUID, from host: UUID) async
}

extension AccountDiscovery: DirectWakeRelay {
    func deliver(_ request: Data, to host: UUID) async throws -> UUID {
        try await requestConnection(to: host, payload: request).id
    }

    func answer(to id: UUID, from host: UUID) async throws -> Data {
        try await connectionAnswer(to: id, from: host)
    }

    func withdraw(_ id: UUID, from host: UUID) async {
        try? await cancelConnectionRequest(id, to: host)
    }
}

/// Why a direct desktop did not open.
enum DirectConnectionFailure: Error, Equatable {
    /// The relay did not take the invitation.
    case undelivered
    /// The Macs did not form an authenticated link in time.
    case unreachable
    /// The host refused the launch.
    case refused(DirectRefusal)
    /// The link ended before the host answered.
    case ended(DirectEndReason)
}

/// Opens a paired host's desktop when the two Macs are on different networks.
/// They swap signed messages through a relay, meet, and the desktop runs on
/// their own authenticated link. The host applies this device's saved access
/// to the launch exactly as it does on its local network.
final class DirectConnector: Sendable {
    /// Opens the authenticated link to `host`, swapping messages with it
    /// through `exchange`.
    typealias Link = @Sendable (_ host: UUID, _ exchange: @escaping DirectSession.Exchange) async throws -> DirectSession

    private let relay: any DirectWakeRelay
    private let link: Link
    private let media: DirectClientMediaFactory

    init(relay: any DirectWakeRelay, media: @escaping DirectClientMediaFactory = DirectMediaReceiver.make,
         link: @escaping Link) {
        self.relay = relay
        self.media = media
        self.link = link
    }

    /// Meet with the saved pairing's identity, at the addresses `stun` reports.
    convenience init(client: SunshineSessionClient, relay: any DirectWakeRelay, stun: StunServer,
                     timeout: Duration = .seconds(12),
                     media: @escaping DirectClientMediaFactory = DirectMediaReceiver.make) {
        self.init(relay: relay, media: media) { host, exchange in
            try await DirectSession.connect(to: host, using: client, stun: stun,
                                            timeout: timeout, exchange: exchange)
        }
    }

    /// Returns once the host has committed to a configuration. Nothing plays
    /// until the caller plays the returned session.
    func open(_ host: UUID, request: DirectLaunchRequest) async throws -> DirectClientSession {
        // The link can end before the relay answers, so the request is
        // withdrawn by whichever of the two comes second.
        let receipt = WakeReceipt()
        let session: DirectSession
        do {
            session = try await link(host) { [relay] invitation in
                let id: UUID
                do {
                    id = try await relay.deliver(invitation, to: host)
                } catch {
                    try Task.checkCancellation()
                    throw Undelivered()
                }
                if receipt.arrive(id) {
                    Self.withdraw(id, from: host, over: relay)
                    throw CancellationError()
                }
                do {
                    return try await relay.answer(to: id, from: host)
                } catch {
                    try Task.checkCancellation()
                    throw DirectError.unavailable
                }
            }
        } catch {
            if let id = receipt.abandon() { Self.withdraw(id, from: host, over: relay) }
            throw Self.failure(for: error)
        }
        do {
            return try await DirectClientSession.launch(request, over: session, media: media)
        } catch {
            throw Self.failure(for: error)
        }
    }

    /// Outlives a cancelled caller. A host that collects the request anyway
    /// meets no one and gives up when its attempt times out.
    private static func withdraw(_ id: UUID, from host: UUID, over relay: any DirectWakeRelay) {
        Task { await relay.withdraw(id, from: host) }
    }

    /// What became of one invitation, so that it is withdrawn exactly once
    /// if its attempt fails, whether the relay answers before or after that.
    final class WakeReceipt: Sendable {
        private enum State {
            case pending, received(UUID), abandoned, withdrawn
        }
        private let state = OSAllocatedUnfairLock(initialState: State.pending)

        /// The relay took the request. True if its attempt already failed, so
        /// the caller must withdraw it now.
        func arrive(_ id: UUID) -> Bool {
            state.withLock { state in
                switch state {
                case .pending:
                    state = .received(id)
                    return false
                case .abandoned:
                    state = .withdrawn
                    return true
                case .received, .withdrawn:
                    return false
                }
            }
        }

        /// The attempt failed. Returns the request to withdraw now, if the
        /// relay already answered.
        func abandon() -> UUID? {
            state.withLock { state in
                switch state {
                case .pending:
                    state = .abandoned
                    return nil
                case .received(let id):
                    state = .withdrawn
                    return id
                case .abandoned, .withdrawn:
                    return nil
                }
            }
        }
    }

    private struct Undelivered: Error {}

    /// Pairing and cancellation errors pass through unchanged.
    private static func failure(for error: Error) -> Error {
        switch error {
        case is Undelivered: DirectConnectionFailure.undelivered
        case DirectClientSession.Failure.refused(let refusal): DirectConnectionFailure.refused(refusal)
        case DirectClientSession.Failure.ended(let reason): DirectConnectionFailure.ended(reason)
        case DirectClientSession.Failure.timedOut: DirectConnectionFailure.ended(.timedOut)
        case is DirectError, is DirectTransport.Failure, is NWError: DirectConnectionFailure.unreachable
        default: error
        }
    }
}
