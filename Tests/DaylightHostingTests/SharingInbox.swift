import Foundation
@testable import DaylightHosting

@MainActor
final class SharingInbox {
    private enum Failure: Error { case timedOut, unexpectedText }
    private var pending: [SharingEvent] = []
    private var waiting: (matches: (SharingEvent) -> Bool, completion: CheckedContinuation<SharingEvent, Error>)?
    private var reader: Task<Void, Never>?

    init(_ session: SharingSession) {
        let events = session.events
        reader = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                if let waiting = self.waiting, waiting.matches(event) {
                    self.waiting = nil
                    waiting.completion.resume(returning: event)
                } else {
                    self.pending.append(event)
                }
            }
        }
    }

    deinit { reader?.cancel() }

    func take(_ event: SharingEvent) async throws {
        _ = try await next { $0 == event }
    }

    func takeText(_ expected: String) async throws -> ClipboardDelivery {
        let event = try await next {
            if case .text = $0 { return true }
            return false
        }
        guard case .text(let delivery) = event, delivery.text.utf8.elementsEqual(expected.utf8)
        else { throw Failure.unexpectedText }
        return delivery
    }

    private func next(matching matches: @escaping (SharingEvent) -> Bool) async throws -> SharingEvent {
        if let index = pending.firstIndex(where: matches) { return pending.remove(at: index) }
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
        return try await withCheckedThrowingContinuation {
            waiting = (matches, $0)
        }
    }
}
