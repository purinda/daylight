import DaylightDiscovery
import Foundation

/// Answers relayed invitations for one host run. Each must come from a paired
/// device with connection access. The service then meets that device and
/// serves the resulting link, which still needs a launch that passes saved
/// access before anything starts.
///
/// It never outlives its run. Stopping hosting for any reason, including
/// sleep, a lost network or quitting, stops it at once, as `stop` does.
final class DirectWakeService: Sendable {
    /// Attempts to meet in flight across all peers. Further requests wait
    /// for the client to retry rather than queue up here.
    static let maximumAttempts = 4

    /// A paired device with connection access, and what it sent.
    struct Caller: Sendable {
        let peer: Data
        let invitation: DirectInvitation
        /// Names the request to answer.
        let request: UUID
    }

    typealias Connect = @Sendable (HostRun, Caller) async throws -> DirectSession
    /// Hands this host's signed acceptance to the device that sent `request`.
    typealias Answer = @Sendable (_ request: UUID, _ acceptance: Data) async throws -> Void

    private let task: Task<Void, Never>

    /// - Parameter connect: opens the authenticated link for a verified caller.
    init<Requests: AsyncSequence & Sendable>(run: HostRun, requests: Requests, connect: @escaping Connect)
    where Requests.Element == ConnectionRequest {
        let task = Task {
            let attempts = Attempts()
            do {
                for try await request in requests {
                    // Unauthenticated, expired, replayed or foreign requests are
                    // dropped without a reply. The directory only relays them.
                    guard let (peer, invitation) = try? run.acceptInvitation(request.payload) else { continue }
                    let caller = Caller(peer: peer, invitation: invitation, request: request.id)
                    await attempts.start(for: peer) {
                        let link = try await connect(run, caller)
                        try run.serveDirect(link, peer)
                    }
                }
            } catch {
                // A permanent directory refusal ends the service. LAN hosting continues.
            }
            await attempts.cancelAll()
        }
        self.task = task
        run.whenStopped { task.cancel() }
    }

    /// Meet each caller with the run's own lease, at the addresses `stun` reports.
    convenience init<Requests: AsyncSequence & Sendable>(run: HostRun, requests: Requests, stun: StunServer,
                                                         timeout: Duration = .seconds(20), answer: @escaping Answer)
    where Requests.Element == ConnectionRequest {
        self.init(run: run, requests: requests) { run, caller in
            try await DirectSession.accept(caller.invitation, on: run, peer: caller.peer, stun: stun,
                                           timeout: timeout) { try await answer(caller.request, $0) }
        }
    }

    /// Stops answering and cancels attempts to meet. Served links stay
    /// with the host run, which ends them when hosting stops.
    func stop() { task.cancel() }

    deinit { task.cancel() }

    /// Attempts to open links, one per peer. Requests from the host's own
    /// network keep their own.
    actor Attempts {
        private var running = [Data: (id: UUID, task: Task<Void, Never>)]()

        /// A newer request from the same peer replaces its older attempt.
        func start(for peer: Data, _ attempt: @escaping @Sendable () async throws -> Void) {
            if let previous = running.removeValue(forKey: peer) { previous.task.cancel() }
            guard running.count < DirectWakeService.maximumAttempts else { return }
            let id = UUID()
            running[peer] = (id, Task { [weak self] in
                try? await attempt()
                await self?.finished(peer, id)
            })
        }

        private func finished(_ peer: Data, _ id: UUID) {
            if running[peer]?.id == id { running[peer] = nil }
        }

        func cancelAll() {
            running.values.forEach { $0.task.cancel() }
            running.removeAll()
        }
    }
}
