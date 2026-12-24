import Foundation
import os

/// An opaque wake request for one listed host. The directory neither reads nor
/// vouches for the payload: the host verifies it against its own pairing
/// records before acting, and a request alone grants nothing.
package struct ConnectionRequest: Equatable, Sendable {
    package let id: UUID
    package let payload: Data

    package init(id: UUID, payload: Data) {
        self.id = id
        self.payload = payload
    }
}

/// The directory queued a request. It is dropped if the host does not collect
/// it within `expiresIn`.
package struct ConnectionRequestReceipt: Equatable, Sendable {
    package let id: UUID
    package let expiresIn: Duration
}

/// Returned with each batch. Passing it to the next poll acknowledges that
/// batch, so the directory stops redelivering it.
package struct ConnectionRequestCursor: Hashable, Sendable {
    package let value: String

    package init?(_ value: String) {
        guard value.utf8.count == 32,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        self.value = value
    }
}

package struct ConnectionRequestBatch: Equatable, Sendable {
    package let requests: [ConnectionRequest]
    package let cursor: ConnectionRequestCursor
}

extension AccountDiscovery {
    package static let connectionPayloadSizes = 1...512
    /// The longest time the directory holds a poll open.
    package static let longestWait: Duration = .seconds(25)
    static let largestBatch = 16

    /// Queues `payload` for the host listed as `host` in this device's account.
    /// Retries are idempotent: until a request expires, the directory answers
    /// the same payload from the same device with the same id.
    ///
    /// A cancelled caller returns at once. A receipt that arrives as it is
    /// cancelled is either returned, for the caller to withdraw, or withdrawn
    /// here, so no request stays queued for a caller that has gone.
    package func requestConnection(to host: UUID, payload: Data) async throws -> ConnectionRequestReceipt {
        guard AccountHost.valid(id: host) else { throw Failure.invalidHost }
        guard Self.connectionPayloadSizes.contains(payload.count) else { throw Failure.invalidPayload }
        var request = URLRequest(url: requestsURL(for: host))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        request.httpBody = try encoder.encode(["request": payload.base64EncodedString()])
        return try await retrying { try await self.queue(request, for: host) }
    }

    /// One attempt to queue a request. Cancelling the exchange would not
    /// unsend a POST the directory may already have queued, and would lose
    /// the id that withdraws it, so the exchange runs apart from its caller.
    /// The caller stops waiting when it is cancelled. Its exchange finishes
    /// within the session's timeouts and withdraws a receipt nobody took.
    private func queue(_ request: URLRequest, for host: UUID) async throws -> ConnectionRequestReceipt {
        try Task.checkCancellation()
        let handoff = ReceiptHandoff()
        Task { [self] in
            let result: Result<ConnectionRequestReceipt, Error>
            do {
                result = .success(try Self.decodeReceipt(try await exchange(request, expecting: 202)))
            } catch {
                result = .failure(error)
            }
            if handoff.deliver(result), case .success(let receipt) = result {
                try? await cancelConnectionRequest(receipt.id, to: host)
            }
        }
        return try await withTaskCancellationHandler {
            try await handoff.receipt()
        } onCancel: {
            handoff.abandon()
        }
    }

    /// Withdraws a request this device sent. A host that already collected it
    /// keeps its copy; withdrawing only stops further delivery. Unknown and
    /// expired ids, and other devices' requests, succeed without effect.
    package func cancelConnectionRequest(_ id: UUID, to host: UUID) async throws {
        guard AccountHost.valid(id: host) else { throw Failure.invalidHost }
        guard AccountHost.valid(id: id) else { throw Failure.invalidRequest }
        var request = URLRequest(url: requestsURL(for: host).appending(path: id.uuidString.lowercased()))
        request.httpMethod = "DELETE"
        _ = try await retrying { try await self.exchange(request, expecting: 204) }
    }

    /// Answers a request that this device collected for `host`, which it
    /// publishes. Only the device that sent the request can read the answer.
    /// The first answer stands: a retry of it succeeds, and another is refused.
    package func answerConnectionRequest(_ id: UUID, for host: UUID, payload: Data) async throws {
        guard AccountHost.valid(id: host) else { throw Failure.invalidHost }
        guard AccountHost.valid(id: id) else { throw Failure.invalidRequest }
        guard Self.connectionPayloadSizes.contains(payload.count) else { throw Failure.invalidPayload }
        var request = URLRequest(url: answerURL(to: id, from: host))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        request.httpBody = try encoder.encode(["answer": payload.base64EncodedString()])
        _ = try await retrying { try await self.exchange(request, expecting: 204) }
    }

    /// The host's answer to a request this device sent, collected by long
    /// polling. Losing the directory, throttling and server errors only delay
    /// the next poll, so cancel the task to stop waiting. A request that has
    /// ended, or that the directory does not know, throws.
    package func connectionAnswer(to id: UUID, from host: UUID) async throws -> Data {
        guard AccountHost.valid(id: host) else { throw Failure.invalidHost }
        guard AccountHost.valid(id: id) else { throw Failure.invalidRequest }
        let url = answerURL(to: id, from: host)
            .appending(queryItems: [URLQueryItem(name: "wait", value: String(Self.longestWait.components.seconds))])
        var failures = 0
        while true {
            do {
                return try Self.decodeAnswer(try await exchange(URLRequest(url: url), expecting: 200, over: poller))
            } catch let refusal as Refusal where refusal.status == 204 {
                // Nothing yet. The directory holds each poll open, and the
                // pause spares one that does not.
                failures = 0
                try await pause(RetryPolicy.answer.backoff.base)
            } catch {
                failures += 1
                guard let delay = RetryPolicy.answer.delay(after: error, attempt: failures, random: random())
                else { throw Self.surfaced(error) }
                try await pause(delay)
            }
        }
    }

    /// One poll by the device that publishes `host`. Waits up to `wait` for a
    /// request. Pending requests repeat until a later poll passes this batch's
    /// cursor. Most hosts should iterate `connectionRequests(for:)` instead.
    package func connectionRequests(for host: UUID, after cursor: ConnectionRequestCursor?,
                                    wait: Duration) async throws -> ConnectionRequestBatch {
        do {
            return try await poll(host, after: cursor, wait: wait)
        } catch {
            throw Self.surfaced(error)
        }
    }

    /// Requests for `host`, collected by long polling until the iterating
    /// task is cancelled. See `ConnectionRequestInbox`.
    package func connectionRequests(for host: UUID) -> ConnectionRequestInbox {
        ConnectionRequestInbox(host: host, poll: { [self] in try await poll($0, after: $1, wait: $2) },
                               pause: pause, random: random)
    }

    func poll(_ host: UUID, after cursor: ConnectionRequestCursor?, wait: Duration) async throws -> ConnectionRequestBatch {
        guard AccountHost.valid(id: host) else { throw Failure.invalidHost }
        let seconds = min(max(wait, .zero), Self.longestWait).components.seconds
        guard var components = URLComponents(url: requestsURL(for: host), resolvingAgainstBaseURL: false)
        else { throw Failure.invalidHost }
        components.queryItems = [URLQueryItem(name: "wait", value: String(seconds))] +
            (cursor.map { [URLQueryItem(name: "cursor", value: $0.value)] } ?? [])
        guard let url = components.url else { throw Failure.invalidHost }
        return try Self.decodeBatch(try await exchange(URLRequest(url: url), expecting: 200, over: poller))
    }

    private func requestsURL(for host: UUID) -> URL {
        endpoint.appending(path: host.uuidString.lowercased()).appending(path: "requests")
    }

    private func answerURL(to id: UUID, from host: UUID) -> URL {
        requestsURL(for: host).appending(path: id.uuidString.lowercased()).appending(path: "answer")
    }

    private func retrying<T>(_ operation: () async throws -> T) async throws -> T {
        let policy = RetryPolicy.interactive
        var attempt = 1
        while true {
            do {
                return try await operation()
            } catch {
                guard attempt < policy.attempts,
                      let delay = policy.delay(after: error, attempt: attempt, random: random())
                else { throw Self.surfaced(error) }
                try await pause(delay)
                attempt += 1
            }
        }
    }

    private struct Receipt: Decodable {
        let id: String
        let expiresIn: Int
        private enum CodingKeys: String, CodingKey { case id, expiresIn = "expires_in" }
    }

    private struct Delivery: Decodable {
        let id: String
        let request: String
    }

    private struct Batch: Decodable {
        let requests: [Delivery]
        let cursor: String
    }

    static func decodeReceipt(_ data: Data) throws -> ConnectionRequestReceipt {
        guard data.count <= maximumBytes,
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              let id = AccountHost.parse(id: receipt.id),
              (1...300).contains(receipt.expiresIn)
        else { throw Failure.invalidResponse }
        return ConnectionRequestReceipt(id: id, expiresIn: .seconds(receipt.expiresIn))
    }

    /// Rejects the whole batch if any entry is malformed or repeated.
    static func decodeBatch(_ data: Data) throws -> ConnectionRequestBatch {
        guard data.count <= maximumBytes else { throw Failure.responseTooLarge }
        guard let batch = try? JSONDecoder().decode(Batch.self, from: data),
              batch.requests.count <= largestBatch,
              let cursor = ConnectionRequestCursor(batch.cursor)
        else { throw Failure.invalidResponse }
        var requests: [ConnectionRequest] = []
        for delivery in batch.requests {
            guard let id = AccountHost.parse(id: delivery.id),
                  let payload = Data(base64Encoded: delivery.request),
                  connectionPayloadSizes.contains(payload.count),
                  !requests.contains(where: { $0.id == id })
            else { throw Failure.invalidResponse }
            requests.append(ConnectionRequest(id: id, payload: payload))
        }
        return ConnectionRequestBatch(requests: requests, cursor: cursor)
    }

    private struct Answer: Decodable { let answer: String }

    static func decodeAnswer(_ data: Data) throws -> Data {
        guard data.count <= maximumBytes,
              let answer = try? JSONDecoder().decode(Answer.self, from: data),
              let payload = Data(base64Encoded: answer.answer),
              connectionPayloadSizes.contains(payload.count)
        else { throw Failure.invalidResponse }
        return payload
    }
}

extension AccountDiscovery {
    /// Gives one attempt's outcome to its caller or, if the caller is
    /// cancelled first, to the withdrawal. One lock decides which, so a
    /// receipt is either returned or withdrawn, never both and never neither.
    final class ReceiptHandoff: Sendable {
        private enum State {
            /// No outcome yet. Holds the caller once it waits.
            case pending(CheckedContinuation<ConnectionRequestReceipt, Error>?)
            /// The outcome came before the caller waited. It is the caller's.
            case ready(Result<ConnectionRequestReceipt, Error>)
            /// The caller was cancelled first.
            case abandoned
            case settled
        }
        private let state = OSAllocatedUnfairLock(initialState: State.pending(nil))

        /// The caller waits here once.
        func receipt() async throws -> ConnectionRequestReceipt {
            try await withCheckedThrowingContinuation { continuation in
                let outcome: Result<ConnectionRequestReceipt, Error>? = state.withLock { state in
                    switch state {
                    case .pending:
                        state = .pending(continuation)
                        return nil
                    case .ready(let outcome):
                        state = .settled
                        return outcome
                    case .abandoned, .settled:
                        return .failure(CancellationError())
                    }
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        }

        func abandon() {
            let waiting: CheckedContinuation<ConnectionRequestReceipt, Error>? = state.withLock { state in
                guard case .pending(let waiting) = state else { return nil }
                state = .abandoned
                return waiting
            }
            waiting?.resume(throwing: CancellationError())
        }

        /// The exchange's outcome, delivered once. True if the caller had
        /// already gone, so a receipt is for the exchange to withdraw.
        func deliver(_ outcome: Result<ConnectionRequestReceipt, Error>) -> Bool {
            let (abandoned, waiting): (Bool, CheckedContinuation<ConnectionRequestReceipt, Error>?) =
                state.withLock { state in
                    switch state {
                    case .pending(nil):
                        state = .ready(outcome)
                        return (false, nil)
                    case .pending(let waiting?):
                        state = .settled
                        return (false, waiting)
                    case .abandoned:
                        state = .settled
                        return (true, nil)
                    case .ready, .settled:
                        return (false, nil)
                    }
                }
            waiting?.resume(with: outcome)
            return abandoned
        }
    }
}

/// Exponential steps with equal jitter: each delay falls between half and
/// all of its step, so retries spread out without ever becoming immediate.
struct Backoff: Sendable {
    let base: Duration
    let cap: Duration

    func delay(attempt: Int, random: Double) -> Duration {
        let step = min(cap, base * (1 << min(max(attempt - 1, 0), 20)))
        return step / 2 + step / 2 * min(max(random, 0), 1)
    }
}

/// Bounded retries for requests a person is waiting on. Only transport
/// failures, server errors and throttling repeat; other refusals are final.
struct RetryPolicy: Sendable {
    let attempts: Int
    let backoff: Backoff
    /// Give up instead of waiting longer than this for a `Retry-After` hint.
    let longestHint: Duration

    static let interactive = RetryPolicy(attempts: 3, backoff: Backoff(base: .milliseconds(250), cap: .seconds(2)),
                                         longestHint: .seconds(5))
    /// Polls for an answer, which their caller's deadline bounds.
    static let answer = RetryPolicy(attempts: .max, backoff: interactive.backoff, longestHint: interactive.longestHint)

    func delay(after error: Error, attempt: Int, random: Double) -> Duration? {
        let hint: Duration?
        switch error {
        case let refusal as AccountDiscovery.Refusal:
            guard refusal.status == 429 || (500...599).contains(refusal.status) else { return nil }
            hint = refusal.retryAfter
        case AccountDiscovery.Failure.transport(let code):
            guard !Self.permanent.contains(code) else { return nil }
            hint = nil
        default:
            return nil
        }
        let delay = backoff.delay(attempt: attempt, random: random)
        guard let hint else { return delay }
        return hint <= longestHint ? max(delay, hint) : nil
    }

    // Repeating these cannot succeed, and trust failures must stay visible.
    private static let permanent: Set<URLError.Code> = [
        .cancelled, .badURL, .unsupportedURL, .userCancelledAuthentication, .userAuthenticationRequired,
        .appTransportSecurityRequiresSecureConnection, .serverCertificateHasBadDate,
        .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
        .clientCertificateRejected, .clientCertificateRequired, .httpTooManyRedirects,
        .redirectToNonExistentLocation, .dataLengthExceedsMaximum
    ]
}
