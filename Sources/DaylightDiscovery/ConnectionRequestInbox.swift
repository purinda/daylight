import Foundation

/// Wake requests for one listing this device publishes, collected by long
/// polling the account directory.
///
/// Iterate from a single task and cancel the task to stop:
///
///     for try await request in directory.connectionRequests(for: hostID) { ... }
///
/// A batch is acknowledged when the loop asks for the request after its last
/// one, so verify and schedule each request in the loop body. Requests left
/// unacknowledged by a cancelled task return to the next poll. The same
/// request id is never yielded twice by one iteration.
///
/// Losing the directory, a lagging or expired listing, throttling and server
/// errors only delay the next poll, using jittered backoff. Cancellation ends
/// the sequence normally. A rejected credential or another permanent refusal
/// ends it by throwing `AccountDiscovery.Failure`. Neither affects LAN hosting.
package struct ConnectionRequestInbox: AsyncSequence, Sendable {
    package typealias Element = ConnectionRequest
    typealias Poll = @Sendable (UUID, ConnectionRequestCursor?, Duration) async throws -> ConnectionRequestBatch

    let host: UUID
    let poll: Poll
    let pause: @Sendable (Duration) async throws -> Void
    let random: @Sendable () -> Double

    package func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(inbox: self)
    }

    package struct AsyncIterator: AsyncIteratorProtocol {
        static let backoff = Backoff(base: .milliseconds(500), cap: .seconds(15))
        static let longestHint: Duration = .seconds(60)
        private static let remembered = 64

        private let inbox: ConnectionRequestInbox
        private var cursor: ConnectionRequestCursor?
        private var ready: [ConnectionRequest] = []
        private var recent: [UUID] = []
        private var failures = 0

        fileprivate init(inbox: ConnectionRequestInbox) {
            self.inbox = inbox
        }

        package mutating func next() async throws -> ConnectionRequest? {
            while !Task.isCancelled {
                if !ready.isEmpty {
                    let request = ready.removeFirst()
                    recent.append(request.id)
                    if recent.count > Self.remembered { recent.removeFirst() }
                    return request
                }
                do {
                    let batch = try await inbox.poll(inbox.host, cursor, AccountDiscovery.longestWait)
                    failures = 0
                    cursor = batch.cursor
                    ready = batch.requests.filter { !recent.contains($0.id) }
                } catch {
                    if error is CancellationError || Task.isCancelled { return nil }
                    failures += 1
                    guard let delay = Self.delay(after: error, attempt: failures, random: inbox.random())
                    else { throw AccountDiscovery.surfaced(error) }
                    do {
                        try await inbox.pause(delay)
                    } catch {
                        return nil
                    }
                }
            }
            return nil
        }

        /// Nil for refusals that repeating cannot fix.
        static func delay(after error: Error, attempt: Int, random: Double) -> Duration? {
            var hint: Duration?
            switch error {
            case let refusal as AccountDiscovery.Refusal:
                switch refusal.status {
                // 404: the listing lags a start, expired or the directory restarted.
                // 409: a newer poll replaced this one.
                case 404, 409, 429, 500...599: hint = refusal.retryAfter
                default: return nil
                }
            case AccountDiscovery.Failure.transport, AccountDiscovery.Failure.invalidResponse,
                 AccountDiscovery.Failure.responseTooLarge:
                break
            default:
                return nil
            }
            // Qualified: inside an AsyncSequence these names resolve to its elements.
            return Swift.max(backoff.delay(attempt: attempt, random: random), Swift.min(hint ?? .zero, longestHint))
        }
    }
}
