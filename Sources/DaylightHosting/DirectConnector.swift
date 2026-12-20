import DaylightDiscovery
import DaylightPairing
import Foundation
import Network
import os

/// Carries a signed wake request to one listed host and can withdraw it. A
/// relay never authenticates either Mac: the host verifies each request
/// against its own pairing records, and the link authenticates both Macs.
protocol DirectWakeRelay: Sendable {
    /// Returns the id that withdraws the request.
    func deliver(_ request: Data, to host: UUID) async throws -> UUID
    /// Best effort. A host that already collected the request keeps it.
    func withdraw(_ id: UUID, from host: UUID) async
}

extension AccountDiscovery: DirectWakeRelay {
    func deliver(_ request: Data, to host: UUID) async throws -> UUID {
        try await requestConnection(to: host, payload: request).id
    }

    func withdraw(_ id: UUID, from host: UUID) async {
        try? await cancelConnectionRequest(id, to: host)
    }
}

/// Why a direct desktop did not open.
enum DirectConnectionFailure: Error, Equatable {
    /// The relay did not take the wake request.
    case undelivered
    /// The Macs did not form an authenticated link in time.
    case unreachable
    /// The host refused the launch.
    case refused(DirectRefusal)
    /// The link ended before the host answered.
    case ended(DirectEndReason)
}

/// Opens a paired host's desktop when the two Macs are on different networks.
/// A signed request wakes the host, the Macs meet, and the desktop runs on
/// their own authenticated link. The host applies this device's saved access
/// to the launch exactly as it does on its local network.
final class DirectConnector: Sendable {
    typealias Wake = @Sendable (DirectPeerIdentity) async throws -> Void
    /// Opens the authenticated link to `host` once `wake` has reached it.
    typealias Link = @Sendable (_ host: UUID, _ wake: @escaping Wake) async throws -> DirectSession

    private let relay: any DirectWakeRelay
    private let link: Link
    private let media: DirectClientMediaFactory

    init(relay: any DirectWakeRelay, media: @escaping DirectClientMediaFactory = DirectMediaReceiver.make,
         link: @escaping Link) {
        self.relay = relay
        self.media = media
        self.link = link
    }

    /// Meet at the rendezvous coordinator with the saved pairing's identity.
    convenience init(client: SunshineSessionClient, relay: any DirectWakeRelay, coordinator: DirectEndpoint,
                     timeout: Duration = .seconds(12),
                     media: @escaping DirectClientMediaFactory = DirectMediaReceiver.make) {
        self.init(relay: relay, media: media) { host, wake in
            try await DirectSession.connect(to: host, using: client, coordinator: coordinator,
                                            timeout: timeout, wake: wake)
        }
    }

    /// Returns once the host has committed to a configuration. Nothing plays
    /// until the caller plays the returned session.
    func open(_ host: UUID, request: DirectLaunchRequest) async throws -> DirectClientSession {
        let delivered = OSAllocatedUnfairLock<UUID?>(initialState: nil)
        let session: DirectSession
        do {
            session = try await link(host) { [relay] identity in
                let wake = try DirectWakeRequest.make(by: identity, for: host)
                do {
                    let id = try await relay.deliver(wake, to: host)
                    delivered.withLock { $0 = id }
                } catch {
                    try Task.checkCancellation()
                    throw Undelivered()
                }
            }
        } catch {
            if let id = delivered.withLock({ $0 }) {
                // Outlives a cancelled caller. A host that collects the request
                // anyway meets no one and gives up when its attempt times out.
                Task { [relay] in await relay.withdraw(id, from: host) }
            }
            throw Self.failure(for: error)
        }
        do {
            return try await DirectClientSession.launch(request, over: session, media: media)
        } catch {
            throw Self.failure(for: error)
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
