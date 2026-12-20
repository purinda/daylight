import XCTest
@testable import DaylightDiscovery

// Manually complete requests and timers, even after cancellation, to exercise late replies.
@MainActor
private final class DirectoryProbe {
    var sessions: [AccountDiscovery] = []
    var replies = 0
    var ticks = 0
    var requests: [CheckedContinuation<[AccountHost], Error>] = []
    var timers: [CheckedContinuation<Void, Error>] = []

    func fetch(_ session: AccountDiscovery) async throws -> [AccountHost] {
        sessions.append(session)
        defer { replies += 1 }
        return try await withCheckedThrowingContinuation { requests.append($0) }
    }

    func sleep(_ delay: Duration) async throws {
        XCTAssertEqual(delay, .seconds(10))
        defer { ticks += 1 }
        try await withCheckedThrowingContinuation { timers.append($0) }
    }

    func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func finish() {
        for request in requests { request.resume(throwing: CancellationError()) }
        for timer in timers { timer.resume(throwing: CancellationError()) }
    }
}

final class AccountHostListTests: XCTestCase {
    private func session() throws -> AccountDiscovery {
        let url = try XCTUnwrap(URL(string: "https://example.org"))
        return try AccountDiscovery(baseURL: url, token: String(repeating: "a", count: 64))
    }

    private func host() throws -> AccountHost {
        let data = try JSONEncoder().encode(["id": UUID().uuidString, "name": "Office Mac"])
        return try JSONDecoder().decode(AccountHost.self, from: data)
    }

    @MainActor
    func testRequiresAnActiveSessionAndMatchesOnlyByUUID() async throws {
        let probe = DirectoryProbe()
        let list = AccountHostList(fetch: probe.fetch, sleep: probe.sleep)
        defer { list.stop(); probe.finish() }
        let account = try session()
        let (own, saved, other) = try (host(), host(), host())

        list.start()
        XCTAssertEqual(list.state, .disabled)
        list.configure(discovery: account, ownID: own.id)
        list.configure(discovery: account, ownID: own.id)
        list.start()
        XCTAssertEqual(list.state, .loading)
        try await probe.wait { !probe.requests.isEmpty }
        probe.requests.removeFirst().resume(returning: [own, saved, other])
        try await probe.wait { !probe.timers.isEmpty }
        XCTAssertEqual(list.state, .ready([saved, other]))
        XCTAssertNil(list.host(id: own.id))
        XCTAssertEqual(list.host(id: saved.id), saved)
        XCTAssertEqual(list.unsavedHosts(excluding: [saved.id]), [other])

        list.stop()
        list.retry()
        probe.timers.removeFirst().resume()
        try await probe.wait { probe.ticks == 1 }
        XCTAssertEqual(probe.sessions.count, 1)
        XCTAssertEqual(list.state, .disabled)
        XCTAssertNil(list.host(id: saved.id))
    }

    @MainActor
    func testFailureClearsStaleRowsAndSupportsManualAndAutomaticRetry() async throws {
        let probe = DirectoryProbe()
        let list = AccountHostList(fetch: probe.fetch, sleep: probe.sleep)
        defer { list.stop(); probe.finish() }
        let row = try host()
        list.configure(discovery: try session())
        XCTAssertEqual(list.state, .disabled)
        list.start()
        try await probe.wait { !probe.requests.isEmpty }
        probe.requests.removeFirst().resume(returning: [row])
        try await probe.wait { !probe.timers.isEmpty }
        XCTAssertEqual(list.state, .ready([row]))
        probe.timers.removeFirst().resume()
        try await probe.wait { !probe.requests.isEmpty }
        probe.requests.removeFirst().resume(throwing: URLError(.notConnectedToInternet))
        try await probe.wait { !probe.timers.isEmpty }
        XCTAssertEqual(list.state, .unavailable)
        XCTAssertNil(list.host(id: row.id))
        XCTAssertEqual(list.unsavedHosts(excluding: []), [])

        list.retry()
        list.retry()
        XCTAssertEqual(list.state, .loading)
        probe.timers.removeFirst().resume()
        try await probe.wait { !probe.requests.isEmpty && probe.ticks == 2 }
        probe.requests.removeFirst().resume(throwing: URLError(.timedOut))
        try await probe.wait { !probe.timers.isEmpty }
        XCTAssertEqual(list.state, .unavailable)
        probe.timers.removeFirst().resume()
        try await probe.wait { !probe.requests.isEmpty }
        probe.requests.removeFirst().resume(returning: [])
        try await probe.wait { !probe.timers.isEmpty }
        XCTAssertEqual(list.state, .ready([]))
        XCTAssertEqual(probe.sessions.count, 4)
    }

    @MainActor
    func testSwitchingAccountsSigningOutAndStoppingDiscardLateResults() async throws {
        let probe = DirectoryProbe()
        let list = AccountHostList(fetch: probe.fetch, sleep: probe.sleep)
        defer { list.stop(); probe.finish() }
        let (first, second) = try (session(), session())
        let (old, new) = try (host(), host())
        list.configure(discovery: first)
        list.start()
        try await probe.wait { probe.requests.count == 1 }
        list.configure(discovery: second)
        try await probe.wait { probe.requests.count == 2 }
        XCTAssertTrue(probe.sessions.first === first)
        XCTAssertTrue(probe.sessions.last === second)
        probe.requests.removeLast().resume(returning: [new])
        try await probe.wait { !probe.timers.isEmpty }
        probe.requests.removeFirst().resume(returning: [old])
        try await probe.wait { probe.replies == 2 }
        XCTAssertEqual(list.state, .ready([new]))
        XCTAssertEqual(probe.timers.count, 1)

        list.configure(discovery: nil)
        XCTAssertEqual(list.state, .disabled)
        probe.timers.removeFirst().resume()
        try await probe.wait { probe.ticks == 1 }
        list.configure(discovery: first)
        try await probe.wait { !probe.requests.isEmpty }
        list.stop()
        probe.requests.removeFirst().resume(returning: [old])
        try await probe.wait { probe.replies == 3 }
        XCTAssertEqual(list.state, .disabled)
        XCTAssertTrue(probe.timers.isEmpty)
        XCTAssertEqual(probe.sessions.count, 3)
    }
}
