import XCTest
@testable import DaylightDiscovery

final class ConnectionRequestTests: XCTestCase {
    private let token = String(repeating: "0123456789abcdef", count: 4)
    private let host = UUID(uuidString: "cf6dd78d-5022-4a67-87c6-1ec5a0614c5c")!
    private let requestID = "5f0c8c33-55ab-4d6e-9a4f-3f1c9c7e2b10"
    private let reserved = ["00000000-0000-0000-0000-000000000000", "ffffffff-ffff-ffff-ffff-ffffffffffff"]
    private let payload = Data((0..<300).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    private var accepted: StubDirectory.Reply { .json(202, ["id": requestID, "expires_in": 30]) }

    func testRequestPostsTheOpaquePayloadToTheHostAndReturnsTheReceipt() async throws {
        let route = StubDirectory.route([accepted], in: self)
        let pauses = Recorder<Duration>()
        let directory = try AccountDiscovery.stubbed(route, token: token, pauses: pauses)

        let receipt = try await directory.requestConnection(to: host, payload: payload)
        XCTAssertEqual(receipt, ConnectionRequestReceipt(id: try XCTUnwrap(UUID(uuidString: requestID)),
                                                         expiresIn: .seconds(30)))
        let sent = try XCTUnwrap(route.requests.first)
        XCTAssertEqual(route.requests.count, 1)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.url.path, "/v1/hosts/cf6dd78d-5022-4a67-87c6-1ec5a0614c5c/requests")
        XCTAssertNil(sent.url.query)
        XCTAssertEqual(sent.headers["Authorization"], "Bearer \(token)")
        XCTAssertEqual(sent.headers["Content-Type"], "application/json")
        let body = try JSONSerialization.jsonObject(with: sent.body) as? [String: String]
        XCTAssertEqual(body, ["request": payload.base64EncodedString()])
        XCTAssertTrue(pauses.values.isEmpty)
    }

    func testRejectsPayloadsAndIdentifiersBeforeSendingAnything() async throws {
        let route = StubDirectory.route([], in: self)
        let directory = try AccountDiscovery.stubbed(route)
        let largest = Data(repeating: 1, count: 512)
        for size in [0, 513] {
            try await expect(.invalidPayload) {
                _ = try await directory.requestConnection(to: self.host, payload: Data(repeating: 1, count: size))
            }
        }
        for value in reserved {
            let id = try XCTUnwrap(UUID(uuidString: value))
            try await expect(.invalidHost) { _ = try await directory.requestConnection(to: id, payload: largest) }
            try await expect(.invalidHost) { try await directory.cancelConnectionRequest(self.host, to: id) }
            try await expect(.invalidRequest) { try await directory.cancelConnectionRequest(id, to: self.host) }
            try await expect(.invalidHost) {
                _ = try await directory.connectionRequests(for: id, after: nil, wait: .zero)
            }
        }
        XCTAssertTrue(route.requests.isEmpty)
    }

    func testRetriesTransportFailuresServerErrorsAndShortThrottlingOnly() async throws {
        // Equal jitter at its upper bound: 250 ms, then 500 ms.
        var route = StubDirectory.route([.failure(.networkConnectionLost), .status(503), accepted], in: self)
        var pauses = Recorder<Duration>()
        var directory = try AccountDiscovery.stubbed(route, pauses: pauses)
        _ = try await directory.requestConnection(to: host, payload: payload)
        XCTAssertEqual(route.requests.count, 3)
        XCTAssertEqual(pauses.values, [.milliseconds(250), .milliseconds(500)])

        route = StubDirectory.route([.status(429, headers: ["Retry-After": "1"]), accepted], in: self)
        pauses = Recorder()
        directory = try AccountDiscovery.stubbed(route, pauses: pauses)
        _ = try await directory.requestConnection(to: host, payload: payload)
        XCTAssertEqual(pauses.values, [.seconds(1)])

        // A hint longer than a person should wait ends the attempt.
        route = StubDirectory.route([.status(429, headers: ["Retry-After": "30"]), accepted], in: self)
        directory = try AccountDiscovery.stubbed(route)
        try await expect(.httpStatus(429)) { _ = try await directory.requestConnection(to: self.host, payload: self.payload) }
        XCTAssertEqual(route.requests.count, 1)

        route = StubDirectory.route([.status(500), .status(502), .status(503), accepted], in: self)
        directory = try AccountDiscovery.stubbed(route)
        try await expect(.httpStatus(503)) { _ = try await directory.requestConnection(to: self.host, payload: self.payload) }
        XCTAssertEqual(route.requests.count, 3)

        for status in [400, 401, 403, 404, 409, 413, 415, 422] {
            route = StubDirectory.route([.status(status), accepted], in: self)
            pauses = Recorder()
            directory = try AccountDiscovery.stubbed(route, pauses: pauses)
            try await expect(.httpStatus(status)) {
                _ = try await directory.requestConnection(to: self.host, payload: self.payload)
            }
            XCTAssertEqual(route.requests.count, 1, "\(status)")
            XCTAssertTrue(pauses.values.isEmpty, "\(status)")
        }

        route = StubDirectory.route([.failure(.serverCertificateUntrusted), accepted], in: self)
        directory = try AccountDiscovery.stubbed(route)
        try await expect(.transport(.serverCertificateUntrusted)) {
            _ = try await directory.requestConnection(to: self.host, payload: self.payload)
        }
        XCTAssertEqual(route.requests.count, 1)
    }

    func testCancelDeletesTheRequestResourceAndRetriesLikeASend() async throws {
        let route = StubDirectory.route([.status(502), .status(204)], in: self)
        let directory = try AccountDiscovery.stubbed(route)
        let id = try XCTUnwrap(UUID(uuidString: requestID))
        try await directory.cancelConnectionRequest(id, to: host)
        XCTAssertEqual(route.requests.map(\.method), ["DELETE", "DELETE"])
        XCTAssertEqual(route.requests.last?.url.path,
                       "/v1/hosts/cf6dd78d-5022-4a67-87c6-1ec5a0614c5c/requests/\(requestID)")
    }

    // MARK: Cancelling a request

    func testACancelledRequestEndsAtOnceAndWithdrawsTheReceiptThatArrivesAfterIt() async throws {
        let hold = StubDirectory.Hold()
        let route = StubDirectory.route([.held(accepted, until: hold), .status(204)], in: self)
        var directory: AccountDiscovery? = try AccountDiscovery.stubbed(route)
        weak let released = directory
        let requesting = request(from: try XCTUnwrap(directory))
        directory = nil
        try await waitUntil { route.requests.count == 1 }

        requesting.cancel()
        try await waitUntil(timeout: .seconds(1), "The cancelled request waited for the directory") {
            requesting.ending != nil
        }
        XCTAssertTrue(requesting.ending?.failure is CancellationError, "\(String(describing: requesting.ending))")
        XCTAssertEqual(route.requests.count, 1)

        // The directory queues the request after its caller has gone.
        hold.open()
        try await waitUntil("The receipt that arrived after its caller left was never withdrawn") {
            route.requests.count == 2
        }
        try await waitUntil("The request never finished withdrawing") { released == nil }
        XCTAssertEqual(route.requests.map(\.method), ["POST", "DELETE"])
        XCTAssertEqual(route.requests.last?.url.path, "/v1/hosts/\(host.uuidString.lowercased())/requests/\(requestID)")
    }

    func testAReceiptThatArrivesAsItsCallerIsCancelledIsReturnedOrWithdrawnOnce() async throws {
        let id = try XCTUnwrap(UUID(uuidString: requestID))
        var outcomes = (returned: 0, withdrawn: 0)
        for round in 0..<100 {
            // The caller is cancelled while the directory's answer is on its
            // way: at a random moment within about the time a receipt takes
            // to arrive, so either may come first.
            let cancelling = Recorder<Requesting>()
            let hold = StubDirectory.Hold {
                let moment = ContinuousClock.now + .microseconds(Int.random(in: 0...150))
                Thread {
                    while ContinuousClock.now < moment {}
                    cancelling.values.forEach { $0.cancel() }
                }.start()
            }
            let route = StubDirectory.route([.held(accepted, until: hold), .status(204)], in: self)
            var directory: AccountDiscovery? = try AccountDiscovery.stubbed(route)
            weak let released = directory
            let requesting = request(from: try XCTUnwrap(directory))
            cancelling.append(requesting)
            directory = nil
            try await waitUntil { route.requests.count == 1 }

            hold.open()
            try await waitUntil(timeout: .seconds(1), "Round \(round): the request waited after its cancellation") {
                requesting.ending != nil
            }
            try await waitUntil("Round \(round): the request never finished") { released == nil }
            let methods = route.requests.map(\.method)
            switch requesting.ending {
            case .success(let receipt)?:
                outcomes.returned += 1
                XCTAssertEqual(receipt.id, id)
                guard methods == ["POST"] else {
                    return XCTFail("Round \(round): a returned receipt was also withdrawn: \(methods)")
                }
            case .failure(let error)?:
                outcomes.withdrawn += 1
                XCTAssertTrue(error is CancellationError, "Round \(round): \(error)")
                guard methods == ["POST", "DELETE"] else {
                    return XCTFail("Round \(round): a receipt its caller never got was withdrawn \(methods.count - 1) times")
                }
                XCTAssertEqual(route.requests.last?.url.path,
                               "/v1/hosts/\(host.uuidString.lowercased())/requests/\(requestID)")
            case nil:
                return XCTFail("Round \(round) never ended")
            }
        }
        print("Receipts returned: \(outcomes.returned), withdrawn: \(outcomes.withdrawn)")
    }

    func testACancelledRequestRetriesNothingWhenItsAnswerFails() async throws {
        let hold = StubDirectory.Hold()
        let route = StubDirectory.route([.held(.status(503), until: hold), accepted], in: self)
        var directory: AccountDiscovery? = try AccountDiscovery.stubbed(route)
        weak let released = directory
        let requesting = request(from: try XCTUnwrap(directory))
        directory = nil
        try await waitUntil { route.requests.count == 1 }

        requesting.cancel()
        try await waitUntil(timeout: .seconds(1), "The cancelled request waited for the directory") {
            requesting.ending != nil
        }
        hold.open()
        try await waitUntil("The request never finished") { released == nil }
        XCTAssertTrue(requesting.ending?.failure is CancellationError)
        XCTAssertEqual(route.requests.map(\.method), ["POST"])
    }

    func testARequestCancelledBeforeItStartsSendsNothing() async throws {
        let route = StubDirectory.route([accepted], in: self)
        let directory = try AccountDiscovery.stubbed(route)
        let requesting = Requesting { [host, payload] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await directory.requestConnection(to: host, payload: payload)
        }
        try await waitUntil { requesting.ending != nil }
        XCTAssertTrue(requesting.ending?.failure is CancellationError)
        XCTAssertTrue(route.requests.isEmpty)
    }

    func testAHandoffGivesTheOutcomeToTheCallerOrTheWithdrawalByWhicheverComesFirst() async throws {
        let receipt = ConnectionRequestReceipt(id: try XCTUnwrap(UUID(uuidString: requestID)), expiresIn: .seconds(30))
        // The outcome first: the caller takes it, even once cancelled.
        var handoff = AccountDiscovery.ReceiptHandoff()
        XCTAssertFalse(handoff.deliver(.success(receipt)))
        handoff.abandon()
        var taking = Requesting { [handoff] in try await handoff.receipt() }
        try await waitUntil { taking.ending != nil }
        XCTAssertEqual(try taking.ending?.get(), receipt)

        // The caller first: it stops waiting, and the outcome is withdrawn.
        handoff = AccountDiscovery.ReceiptHandoff()
        taking = Requesting { [handoff] in try await handoff.receipt() }
        handoff.abandon()
        try await waitUntil { taking.ending != nil }
        XCTAssertTrue(taking.ending?.failure is CancellationError)
        XCTAssertTrue(handoff.deliver(.success(receipt)))

        for round in 0..<300 {
            let handoff = AccountDiscovery.ReceiptHandoff()
            let withdrawn = Recorder<Bool>()
            race({ withdrawn.append(handoff.deliver(.success(receipt))) }, { handoff.abandon() })
            let taking = Requesting { [handoff] in try await handoff.receipt() }
            try await waitUntil { taking.ending != nil }
            let returned = (try? taking.ending?.get()) != nil
            guard withdrawn.values == [!returned] else {
                return XCTFail("Round \(round): returned \(returned), withdrawn \(withdrawn.values)")
            }
        }
    }

    /// Runs both on threads of their own, started together.
    private func race(_ first: @escaping () -> Void, _ second: @escaping () -> Void) {
        let ready = DispatchGroup()
        let start = DispatchSemaphore(value: 0)
        let finished = DispatchGroup()
        for side in [first, second] {
            ready.enter()
            finished.enter()
            Thread {
                ready.leave()
                start.wait()
                side()
                finished.leave()
            }.start()
        }
        ready.wait()
        start.signal()
        start.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success, "A side of the race never finished")
    }

    private func request(from directory: AccountDiscovery) -> Requesting {
        Requesting { [host, payload] in try await directory.requestConnection(to: host, payload: payload) }
    }

    // MARK: Answers

    func testAnswerPutsTheOpaquePayloadBesideTheRequestAndRetriesLikeASend() async throws {
        let (host, id, payload) = (UUID(), UUID(), Data([0xFB, 0xFF, 0x00]))
        let route = StubDirectory.route([.status(503), .status(204)], in: self)
        let pauses = Recorder<Duration>()
        let directory = try AccountDiscovery.stubbed(route, pauses: pauses)
        try await directory.answerConnectionRequest(id, for: host, payload: payload)
        XCTAssertEqual(route.requests.map(\.method), ["PUT", "PUT"])
        let sent = try XCTUnwrap(route.requests.last)
        XCTAssertEqual(sent.url.path, "/v1/hosts/\(host.uuidString.lowercased())/requests/" +
                       "\(id.uuidString.lowercased())/answer")
        XCTAssertNil(sent.url.query)
        XCTAssertEqual(sent.headers["Content-Type"], "application/json")
        XCTAssertEqual(String(decoding: sent.body, as: UTF8.self), #"{"answer":"+/8A"}"#)
        XCTAssertEqual(pauses.values.count, 1)

        // The first answer stands, and an ended request takes none.
        for status in [404, 409] {
            let route = StubDirectory.route([.status(status)], in: self)
            try await expect(.httpStatus(status)) {
                try await AccountDiscovery.stubbed(route).answerConnectionRequest(id, for: host, payload: payload)
            }
            XCTAssertEqual(route.requests.count, 1)
        }
    }

    func testWaitingForAnAnswerOutlastsEmptyPollsAndABrokenDirectory() async throws {
        let (host, id) = (UUID(), UUID())
        let route = StubDirectory.route([
            .status(204), .failure(.networkConnectionLost), .status(502), .status(429, headers: ["Retry-After": "2"]),
            .status(204), .json(200, ["answer": "+/8A"])
        ], in: self)
        let pauses = Recorder<Duration>()
        let answer = try await AccountDiscovery.stubbed(route, pauses: pauses).connectionAnswer(to: id, from: host)
        XCTAssertEqual(answer, Data([0xFB, 0xFF, 0x00]))
        XCTAssertEqual(route.requests.count, 6)
        for sent in route.requests {
            XCTAssertEqual(sent.method, "GET")
            XCTAssertEqual(sent.url.path, "/v1/hosts/\(host.uuidString.lowercased())/requests/" +
                           "\(id.uuidString.lowercased())/answer")
            XCTAssertEqual(sent.query, ["wait": "25"])
            XCTAssertTrue(sent.body.isEmpty)
        }
        XCTAssertEqual(pauses.values, [.milliseconds(250), .milliseconds(250), .milliseconds(500), .seconds(2),
                                       .milliseconds(250)])
    }

    func testAnEndedRequestABadAnswerOrARejectedCredentialStopsTheWait() async throws {
        let (host, id) = (UUID(), UUID())
        let long = Data(count: 513).base64EncodedString()
        for (reply, failure) in [
            (StubDirectory.Reply.status(404), AccountDiscovery.Failure.httpStatus(404)), (.status(401), .httpStatus(401)),
            (.status(409), .httpStatus(409)), (.json(200, ["answer": ""]), .invalidResponse),
            (.json(200, ["answer": "not base64"]), .invalidResponse), (.json(200, ["answer": long]), .invalidResponse),
            (.json(200, ["request": "+/8A"]), .invalidResponse)
        ] {
            let route = StubDirectory.route([reply], in: self)
            try await expect(failure) {
                _ = try await AccountDiscovery.stubbed(route).connectionAnswer(to: id, from: host)
            }
            XCTAssertEqual(route.requests.count, 1)
        }
    }

    func testCancellingEndsTheWaitForAnAnswerAtOnce() async throws {
        let route = StubDirectory.route([], in: self)
        let directory = try AccountDiscovery.stubbed(route)
        let waiting = Task { try await directory.connectionAnswer(to: UUID(), from: UUID()) }
        try await waitUntil { route.requests.count == 1 }
        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("A cancelled wait returned an answer")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(route.requests.count, 1)
    }

    func testAnswersRejectPayloadsAndIdentifiersBeforeSendingAnything() async throws {
        let route = StubDirectory.route([], in: self)
        let directory = try AccountDiscovery.stubbed(route)
        let zero = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
        for size in [0, 513] {
            try await expect(.invalidPayload) {
                try await directory.answerConnectionRequest(UUID(), for: UUID(), payload: Data(count: size))
            }
        }
        try await expect(.invalidHost) { try await directory.answerConnectionRequest(UUID(), for: zero, payload: Data([1])) }
        try await expect(.invalidRequest) { try await directory.answerConnectionRequest(zero, for: UUID(), payload: Data([1])) }
        try await expect(.invalidHost) { _ = try await directory.connectionAnswer(to: UUID(), from: zero) }
        try await expect(.invalidRequest) { _ = try await directory.connectionAnswer(to: zero, from: UUID()) }
        XCTAssertTrue(route.requests.isEmpty)
    }

    func testPollSendsWaitAndCursorOverTheLongPollSession() async throws {
        let cursor = try XCTUnwrap(ConnectionRequestCursor("00000000000000a1000000000000002a"))
        let next = "00000000000000a1000000000000002b"
        let batch: [String: Any] = ["requests": [["id": requestID, "request": payload.base64EncodedString()]],
                                    "cursor": next]
        let route = StubDirectory.route([.json(200, batch), .json(200, ["requests": [], "cursor": next]),
                                         .json(200, ["requests": [], "cursor": next]), .status(404)], in: self)
        let directory = try AccountDiscovery.stubbed(route)

        let first = try await directory.connectionRequests(for: host, after: cursor, wait: .seconds(25))
        XCTAssertEqual(first.requests, [ConnectionRequest(id: try XCTUnwrap(UUID(uuidString: requestID)), payload: payload)])
        XCTAssertEqual(first.cursor.value, next)
        _ = try await directory.connectionRequests(for: host, after: nil, wait: .seconds(90))
        _ = try await directory.connectionRequests(for: host, after: nil, wait: .seconds(-1))
        try await expect(.httpStatus(404)) { _ = try await directory.connectionRequests(for: self.host, after: nil, wait: .zero) }

        XCTAssertEqual(route.requests.map(\.method), ["GET", "GET", "GET", "GET"])
        XCTAssertEqual(route.requests.first?.url.path, "/v1/hosts/cf6dd78d-5022-4a67-87c6-1ec5a0614c5c/requests")
        XCTAssertEqual(route.requests.map(\.query), [
            ["wait": "25", "cursor": cursor.value], ["wait": "25"], ["wait": "0"], ["wait": "0"]
        ])
        XCTAssertGreaterThan(directory.poller.configuration.timeoutIntervalForRequest, 30)
        XCTAssertGreaterThan(directory.poller.configuration.timeoutIntervalForResource,
                             directory.poller.configuration.timeoutIntervalForRequest)
    }

    func testRejectsMalformedReceiptsAndBatchesAsAWhole() throws {
        let valid = ["id": requestID, "request": payload.base64EncodedString()]
        let cursor = String(repeating: "0", count: 31) + "1"
        func batch(_ rows: [[String: String]], cursor: String = cursor) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["requests": rows, "cursor": cursor])
        }
        XCTAssertEqual(try AccountDiscovery.decodeBatch(batch([])).requests, [])
        let full = try (0..<16).map { _ in
            ["id": UUID().uuidString.lowercased(), "request": try XCTUnwrap(valid["request"])]
        }
        XCTAssertEqual(try AccountDiscovery.decodeBatch(batch(full)).requests.count, 16)

        let invalidRows: [[[String: String]]] = [
            full + [["id": UUID().uuidString, "request": "AA=="]],
            [valid, ["id": requestID.uppercased(), "request": "AA=="]],
            [["id": "not-a-uuid", "request": "AA=="]],
            [["id": reserved[0], "request": "AA=="]],
            [["id": requestID, "request": ""]],
            [["id": requestID, "request": "%%%%"]],
            [["id": requestID, "request": "AA"]],
            [["id": requestID, "request": Data(repeating: 1, count: 513).base64EncodedString()]],
            [["id": requestID]]
        ]
        for rows in invalidRows {
            XCTAssertThrowsError(try AccountDiscovery.decodeBatch(batch(rows)))
        }
        for value in ["", String(repeating: "0", count: 31), String(repeating: "A", count: 32),
                      String(repeating: "g", count: 32), cursor + "0"] {
            XCTAssertThrowsError(try AccountDiscovery.decodeBatch(batch([valid], cursor: value)), value)
        }
        for value in ["{}", "[]", "{\"requests\":[]}", "{\"cursor\":\"\(cursor)\"}", "{"] {
            XCTAssertThrowsError(try AccountDiscovery.decodeBatch(Data(value.utf8)), value)
        }
        XCTAssertThrowsError(try AccountDiscovery.decodeBatch(Data(repeating: 32, count: 16 * 1024 + 1))) {
            XCTAssertEqual($0 as? AccountDiscovery.Failure, .responseTooLarge)
        }

        XCTAssertEqual(try AccountDiscovery.decodeReceipt(Data("{\"id\":\"\(requestID)\",\"expires_in\":1}".utf8)).expiresIn,
                       .seconds(1))
        for value in [
            "{\"id\":\"\(requestID)\",\"expires_in\":0}", "{\"id\":\"\(requestID)\",\"expires_in\":301}",
            "{\"id\":\"\(requestID)\",\"expires_in\":\"30\"}", "{\"id\":\"\(reserved[1])\",\"expires_in\":30}",
            "{\"id\":\"\(requestID)\"}", "{\"expires_in\":30}", "[]"
        ] {
            XCTAssertThrowsError(try AccountDiscovery.decodeReceipt(Data(value.utf8)), value)
        }
    }

    private func expect(_ failure: AccountDiscovery.Failure, file: StaticString = #filePath,
                        line: UInt = #line, _ operation: () async throws -> Void) async throws {
        do {
            try await operation()
            XCTFail("Unexpected success", file: file, line: line)
        } catch let error as AccountDiscovery.Failure {
            XCTAssertEqual(error, failure, file: file, line: line)
        }
    }
}

/// One request whose ending a test can wait for within a limit.
private final class Requesting: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<ConnectionRequestReceipt, Error>?
    private var task: Task<Void, Never>?

    var ending: Result<ConnectionRequestReceipt, Error>? { lock.withLock { outcome } }

    init(_ request: @escaping @Sendable () async throws -> ConnectionRequestReceipt) {
        let task = Task { [lock] in
            let result: Result<ConnectionRequestReceipt, Error>
            do {
                result = .success(try await request())
            } catch {
                result = .failure(error)
            }
            lock.withLock { self.outcome = result }
        }
        lock.withLock { self.task = task }
    }

    func cancel() {
        lock.withLock { task }?.cancel()
    }
}

private extension Result {
    var failure: Failure? {
        guard case .failure(let error) = self else { return nil }
        return error
    }
}
