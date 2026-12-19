import Foundation
@testable import DaylightHosting

@MainActor
final class SharingInbox {
    private enum Failure: Error { case timedOut }
    private var pending: [SharingEvent] = []
    private var waiting: (event: SharingEvent, completion: CheckedContinuation<Void, Error>)?
    private var reader: Task<Void, Never>?

    init(_ session: SharingSession) {
        let events = session.events
        reader = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                if let waiting = self.waiting, waiting.event == event {
                    self.waiting = nil
                    waiting.completion.resume()
                } else {
                    self.pending.append(event)
                }
            }
        }
    }

    deinit { reader?.cancel() }

    func take(_ event: SharingEvent) async throws {
        if let index = pending.firstIndex(of: event) {
            pending.remove(at: index)
            return
        }
        // One consumer per endpoint. Resume it on delivery so measured
        // clipboard latency never includes a polling interval.
        precondition(waiting == nil)
        let timer = Task {
            try await Task.sleep(for: .seconds(5))
            try Task.checkCancellation()
            let completion = waiting?.completion
            waiting = nil
            completion?.resume(throwing: Failure.timedOut)
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation {
            waiting = (event, $0)
        }
    }
}
