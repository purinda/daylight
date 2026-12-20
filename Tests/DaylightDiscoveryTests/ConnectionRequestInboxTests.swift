import XCTest
@testable import DaylightDiscovery

/// Scripted poll results. A poll beyond the script stays open until cancelled.
private final class Polls: @unchecked Sendable {
    struct Call: Equatable {
        let host: UUID
        let cursor: ConnectionRequestCursor?
        let wait: Duration
    }

    private let lock = NSLock()
    private var script: [Result<ConnectionRequestBatch, Error>]
    private var log: [Call] = []
    let pauses = Recorder<Duration>()

    init(_ script: [Result<ConnectionRequestBatch, Error>]) {
        self.script = script
    }

    var calls: [Call] { lock.withLock { log } }

    func poll(_ host: UUID, _ cursor: ConnectionRequestCursor?, _ wait: Duration) async throws -> ConnectionRequestBatch {
        let next: Result<ConnectionRequestBatch, Error>? = lock.withLock {
            log.append(Call(host: host, cursor: cursor, wait: wait))
            return script.isEmpty ? nil : script.removeFirst()
        }
        guard let next else {
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        return try next.get()
    }
}

/// Holds a consumer after each element until the test lets it continue.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var permits = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func pass() async {
        await withCheckedContinuation { continuation in
            let ready: Bool = lock.withLock {
                guard permits == 0 else {
                    permits -= 1
                    return true
                }
                waiter = continuation
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func open() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            guard let waiter else {
                permits += 1
                return nil
            }
            self.waiter = nil
            return waiter
        }
        waiting?.resume()
    }
}

final class ConnectionRequestInboxTests: XCTestCase {
    private let host = UUID()

    private func inbox(_ polls: Polls, random: Double = 1,
                       pause: (@Sendable (Duration) async throws -> Void)? = nil) -> ConnectionRequestInbox {
        ConnectionRequestInbox(host: host, poll: { try await polls.poll($0, $1, $2) },
                               pause: pause ?? { polls.pauses.append($0); try Task.checkCancellation() },
                               random: { random })
    }

    private func request(_ byte: UInt8) -> ConnectionRequest {
        ConnectionRequest(id: UUID(), payload: Data(repeating: byte, count: 64))
    }

    private func cursor(_ number: Int) -> ConnectionRequestCursor {
        ConnectionRequestCursor(String(repeating: "0", count: 24) + String(format: "%08x", number))!
    }

    private func batch(_ requests: [ConnectionRequest], _ number: Int) -> Result<ConnectionRequestBatch, Error> {
        .success(ConnectionRequestBatch(requests: requests, cursor: cursor(number)))
    }

    func testAcknowledgesABatchOnlyAfterTheConsumerAsksForMoreAndYieldsEachIDOnce() async throws {
        let (a, b, c) = (request(1), request(2), request(3))
        let polls = Polls([batch([a, b], 1), batch([b, c], 2), batch([], 3)])
        let received = Recorder<ConnectionRequest>()
        let gate = Gate()
        let consumer = Task { [inbox = inbox(polls)] in
            for try await request in inbox {
                received.append(request)
                await gate.pass()
            }
        }
        defer { consumer.cancel() }

        try await waitUntil { received.values.count == 1 }
        XCTAssertEqual(polls.calls, [.init(host: host, cursor: nil, wait: .seconds(25))])
        gate.open()
        try await waitUntil { received.values.count == 2 }
        // The consumer holds the last request of the batch, so it stays unacknowledged.
        XCTAssertEqual(polls.calls.count, 1)
        gate.open()
        try await waitUntil { received.values.count == 3 }
        XCTAssertEqual(received.values, [a, b, c])
        XCTAssertEqual(polls.calls.map(\.cursor), [nil, cursor(1)])
        gate.open()
        // An empty batch repolls at once with its own cursor, then the poll waits.
        try await waitUntil { polls.calls.count == 4 }
        XCTAssertEqual(polls.calls.map(\.cursor), [nil, cursor(1), cursor(2), cursor(3)])
        XCTAssertTrue(polls.calls.allSatisfy { $0.host == host && $0.wait == .seconds(25) })
        XCTAssertTrue(polls.pauses.values.isEmpty)

        consumer.cancel()
        try await consumer.value
        XCTAssertEqual(received.values.count, 3)
    }

    func testTransientFailuresBackOffWithJitterRetryAfterAndResetOnSuccess() async throws {
        let (a, b) = (request(1), request(2))
        let refusal = { (status: Int, hint: Duration?) -> Result<ConnectionRequestBatch, Error> in
            .failure(AccountDiscovery.Refusal(status: status, retryAfter: hint))
        }
        let polls = Polls([
            .failure(AccountDiscovery.Failure.transport(.notConnectedToInternet)),
            refusal(404, nil), refusal(409, nil), refusal(503, nil), refusal(429, .seconds(7)),
            refusal(500, nil), .failure(AccountDiscovery.Failure.invalidResponse), batch([a], 1),
            refusal(502, .seconds(600)), .failure(AccountDiscovery.Failure.responseTooLarge), batch([b], 2)
        ])
        let received = Recorder<ConnectionRequest>()
        let consumer = Task { [inbox = inbox(polls)] in
            for try await request in inbox { received.append(request) }
        }
        defer { consumer.cancel() }

        try await waitUntil { received.values.count == 2 && polls.calls.count == 12 }
        XCTAssertEqual(received.values, [a, b])
        XCTAssertEqual(polls.pauses.values, [
            .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(15),
            // After a success the steps restart. A hint above a minute is capped.
            .seconds(60), .seconds(1)
        ])
        XCTAssertEqual(polls.calls[8].cursor, cursor(1))
        consumer.cancel()
        try await consumer.value
    }

    func testJitterKeepsDelaysBetweenHalfAndAllOfEachStep() {
        let backoff = ConnectionRequestInbox.AsyncIterator.backoff
        XCTAssertEqual(backoff.delay(attempt: 1, random: 0), .milliseconds(250))
        XCTAssertEqual(backoff.delay(attempt: 1, random: 0.5), .milliseconds(375))
        XCTAssertEqual(backoff.delay(attempt: 3, random: 1), .seconds(2))
        XCTAssertEqual(backoff.delay(attempt: 40, random: 0), .milliseconds(7500))
        XCTAssertEqual(backoff.delay(attempt: 40, random: 7), .seconds(15))
    }

    func testPermanentRefusalsEndTheSequenceWithTheirStatus() async throws {
        for status in [400, 401, 403, 405, 413, 415, 422] {
            let polls = Polls([.failure(AccountDiscovery.Refusal(status: status, retryAfter: .seconds(1)))])
            do {
                for try await _ in inbox(polls) { XCTFail("Unexpected request") }
                XCTFail("Expected \(status) to end the sequence")
            } catch let failure as AccountDiscovery.Failure {
                XCTAssertEqual(failure, .httpStatus(status))
            }
            XCTAssertEqual(polls.calls.count, 1)
            XCTAssertTrue(polls.pauses.values.isEmpty)
        }
        let polls = Polls([.failure(AccountDiscovery.Failure.invalidHost)])
        do {
            for try await _ in inbox(polls) { XCTFail("Unexpected request") }
            XCTFail("Expected an invalid host to end the sequence")
        } catch let failure as AccountDiscovery.Failure {
            XCTAssertEqual(failure, .invalidHost)
        }
    }

    func testCancellationEndsQuietlyDuringABackoff() async throws {
        let polls = Polls([.failure(AccountDiscovery.Failure.transport(.timedOut))])
        let started = Recorder<Duration>()
        let sequence = inbox(polls, pause: { delay in
            started.append(delay)
            try await Task.sleep(for: .seconds(60))
        })
        let consumer = Task {
            for try await _ in sequence { XCTFail("Unexpected request") }
        }
        try await waitUntil { started.values.count == 1 }
        consumer.cancel()
        try await consumer.value
        XCTAssertEqual(polls.calls.count, 1)
    }

    func testDirectoryInboxPollsTheHostsListingThroughTheLongPollSession() async throws {
        let payload = Data(repeating: 9, count: 40)
        let id = UUID()
        let first = "000000000000000c0000000000000001"
        let second = "000000000000000c0000000000000002"
        let route = StubDirectory.route([
            .json(200, ["requests": [["id": id.uuidString.lowercased(), "request": payload.base64EncodedString()]],
                        "cursor": first]),
            .json(200, ["requests": [], "cursor": second])
        ], in: self)
        let directory = try AccountDiscovery.stubbed(route)
        let received = Recorder<ConnectionRequest>()
        let consumer = Task {
            for try await request in directory.connectionRequests(for: host) { received.append(request) }
        }
        defer { consumer.cancel() }

        try await waitUntil { route.requests.count == 3 }
        XCTAssertEqual(received.values, [ConnectionRequest(id: id, payload: payload)])
        XCTAssertEqual(route.requests.map(\.query), [
            ["wait": "25"], ["wait": "25", "cursor": first], ["wait": "25", "cursor": second]
        ])
        XCTAssertEqual(Set(route.requests.map(\.url.path)), ["/v1/hosts/\(host.uuidString.lowercased())/requests"])
        consumer.cancel()
        try await consumer.value
    }
}
