import DaylightDiscovery
import Foundation

/// Answers relayed wake requests for one host run. Each request must come
/// from a paired device with connection access. The service then meets that
/// device at the rendezvous coordinator and serves the resulting link, which
/// still needs a launch that passes saved access before anything starts.
///
/// It never outlives its run. Stopping hosting for any reason, including
/// sleep, a lost network or quitting, stops it at once, as `stop` does.
final class DirectWakeService: Sendable {
    /// Rendezvous attempts in flight across all peers. Further requests wait
    /// for the client to retry rather than queue up here.
    static let maximumAttempts = 4

    typealias Connect = @Sendable (HostRun, Data) async throws -> DirectSession

    private let task: Task<Void, Never>

    /// - Parameter connect: opens the authenticated link for a verified peer.
    init<Requests: AsyncSequence & Sendable>(run: HostRun, requests: Requests, connect: @escaping Connect)
    where Requests.Element == ConnectionRequest {
        let task = Task {
            let attempts = Attempts()
            do {
                for try await request in requests {
                    // Unauthenticated, expired, replayed or foreign requests are
                    // dropped without a reply. The directory only relays them.
                    guard let peer = try? run.acceptWake(request.payload) else { continue }
                    await attempts.start(for: peer) {
                        let link = try await connect(run, peer)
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

    /// Meet the peer at the coordinator with the run's own lease.
    convenience init<Requests: AsyncSequence & Sendable>(run: HostRun, requests: Requests,
                                                         coordinator: DirectEndpoint,
                                                         timeout: Duration = .seconds(20))
    where Requests.Element == ConnectionRequest {
        self.init(run: run, requests: requests) { run, peer in
            try await DirectSession.accept(on: run, peer: peer, coordinator: coordinator, timeout: timeout)
        }
    }

    /// Stops answering and cancels rendezvous attempts. Served links stay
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
