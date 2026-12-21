import DaylightPairing
import Foundation
import Network
import os

/// Answers requests that paired devices send straight to this Mac on its own
/// network, without an account or a coordinator. A request passes the same
/// checks as one relayed by the account directory. The host then listens for
/// that one device, tells it where, and serves the resulting link, which
/// still needs a launch that passes saved access before anything starts.
///
/// It never outlives its run.
final class LocalWakeService: Sendable {
    private let socket: LocalWakeSocket
    private let task: Task<Void, Never>

    init(run: HostRun, route: HostRoute, socket: LocalWakeSocket, timeout: Duration = .seconds(6)) {
        self.socket = socket
        let task = Task {
            let attempts = DirectWakeService.Attempts()
            let answers = Answers()
            for await arrival in socket.arrivals {
                // A device repeats its request until it hears back. The
                // repeats belong to the attempt that is already running.
                if let running = answers[arrival] {
                    if let answer = running.answer { socket.send(answer, to: arrival.endpoint) }
                    continue
                }
                // Anything unauthenticated, expired or replayed is dropped
                // without a reply.
                guard let peer = try? run.acceptWake(arrival.wire) else { continue }
                await attempts.start(for: peer) {
                    answers.begin(arrival)
                    defer { answers.end(arrival) }
                    let link = try await DirectSession.accept(on: run, peer: peer, from: arrival.endpoint,
                                                              source: arrival.source, route: route,
                                                              timeout: timeout) { identity, port in
                        guard let answer = try? LocalWakeAnswer.make(to: arrival.request, port: port, by: identity)
                        else { return }
                        answers.record(answer, for: arrival)
                        socket.send(answer, to: arrival.endpoint)
                    }
                    try run.serveDirect(link, peer)
                }
            }
            await attempts.cancelAll()
        }
        self.task = task
        run.whenStopped {
            task.cancel()
            socket.stop()
        }
    }

    deinit {
        task.cancel()
        socket.stop()
    }

    /// The answer to each attempt in progress, once it has one.
    private final class Answers: Sendable {
        struct Running { var answer: Data? }
        private struct Key: Hashable {
            let wire: Data
            let endpoint: NWEndpoint
        }
        private let running = OSAllocatedUnfairLock(initialState: [Key: Running]())

        private func key(_ arrival: LocalWakeSocket.Arrival) -> Key {
            Key(wire: arrival.wire, endpoint: arrival.endpoint)
        }

        subscript(arrival: LocalWakeSocket.Arrival) -> Running? { running.withLock { $0[key(arrival)] } }
        func begin(_ arrival: LocalWakeSocket.Arrival) { running.withLock { $0[key(arrival)] = Running() } }
        func record(_ answer: Data, for arrival: LocalWakeSocket.Arrival) {
            running.withLock { $0[key(arrival)]?.answer = answer }
        }
        func end(_ arrival: LocalWakeSocket.Arrival) { running.withLock { $0[key(arrival)] = nil } }
    }
}
