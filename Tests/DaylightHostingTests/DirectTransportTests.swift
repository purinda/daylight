import CryptoKit
import Darwin
import DaylightPairing
import Network
import XCTest
import os
@testable import DaylightHosting

final class DirectTransportTests: XCTestCase {
    private func write(_ data: Data, to stream: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            stream.send(content: data, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    private func read(_ count: Int, from stream: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { done in
            stream.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { done.resume(throwing: error) } else { done.resume(returning: data) }
            }
        }
    }

    func testOneMoreClientStreamSharesTheConnectionAndNoOtherIsAccepted() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { host.stop(); client.stop() }
        let queue = DispatchQueue(label: "test.daylight.direct.stream")
        // Neither role can use the other's side of the stream.
        for attempt in [{ try await host.openStream(on: queue) }, { try await client.acceptStream(on: queue) }] {
            do {
                _ = try await attempt()
                XCTFail("The wrong role used the additional stream")
            } catch { XCTAssertEqual(error as? DirectTransport.Failure, .closed) }
        }
        // The peer sees a stream at its first write. The host holds one that
        // arrives before it asks, and it carries data in both directions.
        let opened = try await client.openStream(on: queue)
        try await write(Data("hello".utf8), to: opened)
        try await Task.sleep(for: .milliseconds(100))
        let accepted = try await host.acceptStream(on: queue)
        let greeting = try await read(5, from: accepted)
        XCTAssertEqual(greeting, Data("hello".utf8))
        try await write(Data("reply".utf8), to: accepted)
        let answer = try await read(5, from: opened)
        XCTAssertEqual(answer, Data("reply".utf8))
        // Both are spent for the connection's lifetime.
        do {
            _ = try await client.openStream(on: queue)
            XCTFail("A second stream opened")
        } catch { XCTAssertEqual(error as? DirectTransport.Failure, .closed) }
        do {
            _ = try await host.acceptStream(on: queue, within: .milliseconds(200))
            XCTFail("A second stream was accepted")
        } catch { XCTAssertEqual(error as? DirectTransport.Failure, .closed) }
        // The control stream is unaffected.
        let control = Data(repeating: 7, count: 64)
        try await write(control, to: client.connection)
        let delivered = try await read(control.count, from: host.connection)
        XCTAssertEqual(delivered, control)
    }

    func testStoppingEitherEndCancelsItsAdditionalStreamWithoutHearingFromThePeer() async throws {
        let queue = DispatchQueue(label: "test.daylight.direct.stream")
        for stopping in ["client", "host"] {
            let (host, client) = try await DirectLoopbackPeers().connect()
            defer { host.stop(); client.stop() }
            let opened = try await client.openStream(on: queue)
            try await write(Data("hello".utf8), to: opened)
            let accepted = try await host.acceptStream(on: queue)
            _ = try await read(5, from: accepted)
            // The stopping end's own stream ends, whatever the network does.
            let (transport, stream) = stopping == "client" ? (client, opened) : (host, accepted)
            transport.stop()
            try await until(.seconds(1), "The \(stopping)'s stream outlived its transport") {
                if case .cancelled = stream.state { return true }
                return false
            }
        }
    }

    func testWaitingForTheStreamEndsOnTimeoutOrStop() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { client.stop() }
        let queue = DispatchQueue(label: "test.daylight.direct.stream")
        do {
            _ = try await host.acceptStream(on: queue, within: .milliseconds(200))
            XCTFail("Accepted a stream that was never opened")
        } catch { XCTAssertEqual(error as? DirectTransport.Failure, .timeout) }

        let (waiting, other) = try await DirectLoopbackPeers().connect()
        defer { other.stop() }
        let pending = Task { try await waiting.acceptStream(on: queue) }
        try await Task.sleep(for: .milliseconds(100))
        waiting.stop()
        do {
            _ = try await pending.value
            XCTFail("A stopped transport delivered a stream")
        } catch { XCTAssertEqual(error as? DirectTransport.Failure, .closed) }
        host.stop()
    }

    func testAnAcceptCancelledBeforeItWaitsEndsAtOnceAndTakesNoStream() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { host.stop(); client.stop() }
        let queue = DispatchQueue(label: "test.daylight.direct.stream")
        // Without a timeout, only its cancellation can end this accept.
        let cancelled = Accepting(cancelledFirst: true) { try await host.acceptStream(on: queue) }
        try await until(.seconds(1), "The cancelled accept kept waiting") { cancelled.ending != nil }
        assertCancelled(cancelled)
        try await assertTheNextAcceptTakesTheClientsStream(host, client, on: queue)
    }

    func testCancellingAWaitingAcceptEndsItAndLeavesTheStreamToTheNext() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { host.stop(); client.stop() }
        let queue = DispatchQueue(label: "test.daylight.direct.stream")
        let waiting = Accepting { try await host.acceptStream(on: queue) }
        // The accept asks for the stream as soon as it starts. Whether or not
        // it already waits when the cancellation lands, it ends at once.
        try await until { waiting.started }
        waiting.cancel()
        try await until(.seconds(1), "The cancelled accept kept waiting") { waiting.ending != nil }
        assertCancelled(waiting)
        try await assertTheNextAcceptTakesTheClientsStream(host, client, on: queue)
    }

    func testCancellingOneAcceptNeverEndsAnotherOrTakesItsStream() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { host.stop(); client.stop() }
        let queue = DispatchQueue(label: "test.daylight.direct.stream")
        // A cancelled accept ends alone, whether the other already waits or not.
        let waiting = Accepting { try await host.acceptStream(on: queue) }
        let cancelled = Accepting(cancelledFirst: true) { try await host.acceptStream(on: queue) }
        try await until(.seconds(1), "The cancelled accept kept waiting") { cancelled.ending != nil }
        assertCancelled(cancelled)
        // The other accept takes the client's stream, with its data.
        let opened = try await client.openStream(on: queue)
        try await write(Data("hello".utf8), to: opened)
        try await until(.seconds(2), "The other accept never took the client's stream") { waiting.ending != nil }
        guard case .success(let accepted) = waiting.ending else {
            return XCTFail("The other accept ended with \(String(describing: waiting.ending))")
        }
        let greeting = try await read(5, from: accepted)
        XCTAssertEqual(greeting, Data("hello".utf8))
    }

    private func assertCancelled(_ accepting: Accepting, file: StaticString = #filePath, line: UInt = #line) {
        guard case .failure(let error) = accepting.ending, error is CancellationError else {
            return XCTFail("The cancelled accept ended with \(String(describing: accepting.ending))",
                           file: file, line: line)
        }
    }

    /// The client opens its one additional stream, and the host's next accept
    /// takes it with its data.
    private func assertTheNextAcceptTakesTheClientsStream(_ host: DirectTransport, _ client: DirectTransport,
                                                          on queue: DispatchQueue, file: StaticString = #filePath,
                                                          line: UInt = #line) async throws {
        let opened = try await client.openStream(on: queue)
        try await write(Data("hello".utf8), to: opened)
        let accepted = try await host.acceptStream(on: queue, within: .seconds(2))
        let greeting = try await read(5, from: accepted)
        XCTAssertEqual(greeting, Data("hello".utf8), file: file, line: line)
    }

    func testControlAndDatagramsShareOneAuthenticatedPathInBothDirections() async throws {
        let peers = try DirectLoopbackPeers()
        async let incoming = peers.open(hosting: true)
        try await Task.sleep(for: .milliseconds(100))
        async let outgoing = peers.open(hosting: false)
        let (host, client) = try await (incoming, outgoing)
        defer { host.stop(); client.stop() }

        for (from, to) in [(host, client), (client, host)] {
            let packet = Data(repeating: 19, count: DirectTransport.maximumDatagramSize)
            let control = Data(repeating: 41, count: 32768)
            let exchange = expectation(description: "Separate reliable and unreliable payloads")
            exchange.expectedFulfillmentCount = 4
            to.receiveDatagram { data, error in
                XCTAssertNil(error)
                XCTAssertEqual(data, packet)
                exchange.fulfill()
            }
            to.connection.receive(minimumIncompleteLength: control.count, maximumLength: control.count) {
                data, _, end, error in
                XCTAssertNil(error)
                XCTAssertFalse(end)
                XCTAssertEqual(data, control)
                exchange.fulfill()
            }
            from.sendDatagram(packet) { error in
                XCTAssertNil(error)
                exchange.fulfill()
            }
            from.connection.send(content: control, completion: .contentProcessed { error in
                XCTAssertNil(error)
                exchange.fulfill()
            })
            await fulfillment(of: [exchange], timeout: 3)
        }

        let rejected = expectation(description: "Size and cancellation enforced")
        rejected.expectedFulfillmentCount = 4
        for count in [0, DirectTransport.maximumDatagramSize + 1] {
            host.sendDatagram(Data(count: count)) { error in
                XCTAssertEqual(error, .posix(.EMSGSIZE))
                rejected.fulfill()
            }
        }
        host.receiveDatagram { data, error in
            XCTAssertNil(data)
            XCTAssertNotNil(error)
            rejected.fulfill()
        }
        host.stop()
        host.stop()
        host.sendDatagram(Data([1])) { error in
            XCTAssertEqual(error, .posix(.ECANCELED))
            rejected.fulfill()
        }
        await fulfillment(of: [rejected], timeout: 2)
    }

    func testWrongPinAtEitherEndCannotOpenEitherChannel() async throws {
        for wrongHost in [true, false] {
            let peers = try DirectLoopbackPeers()
            let incoming = Task { try await peers.open(hosting: true, mismatch: wrongHost, timeout: .seconds(2)) }
            try await Task.sleep(for: .milliseconds(100))
            let outgoing = Task { try await peers.open(hosting: false, mismatch: !wrongHost, timeout: .seconds(2)) }
            var timedOut = 0
            for attempt in [incoming, outgoing] {
                do {
                    let unexpected = try await attempt.value
                    unexpected.stop()
                    XCTFail("Transport opened despite a certificate mismatch")
                } catch DirectTransport.Failure.timeout {
                    timedOut += 1
                } catch is NWError {
                    // Network.framework tears down the group on TLS rejection.
                } catch DirectTransport.Failure.authentication {}
            }
            XCTAssertLessThan(timedOut, 2)
        }
    }

    func testOpeningIsCancellableAndTimesOutWithoutAPeer() async throws {
        let peers = try DirectLoopbackPeers()
        let pending = Task { try await peers.open(hosting: true) }
        try await Task.sleep(for: .milliseconds(50))
        pending.cancel()
        do {
            _ = try await pending.value
            XCTFail("Cancelled host opened")
        } catch is CancellationError {}
        do {
            _ = try await peers.open(hosting: false, timeout: .zero)
            XCTFail("Expired attempt opened")
        } catch DirectTransport.Failure.timeout {}
    }
}

/// An accept running in its own task. It keeps how the accept ended, so a
/// test can wait for that without awaiting a task that may never end.
private struct Accepting {
    private struct State {
        var started = false
        var ending: Result<NWConnection, Error>?
    }
    private let state: OSAllocatedUnfairLock<State>
    private let task: Task<Void, Never>

    /// - Parameter cancelledFirst: cancel the task before the accept starts.
    init(cancelledFirst: Bool = false, _ accept: @escaping @Sendable () async throws -> NWConnection) {
        let state = OSAllocatedUnfairLock(initialState: State())
        self.state = state
        task = Task {
            if cancelledFirst { withUnsafeCurrentTask { $0?.cancel() } }
            state.withLock { $0.started = true }
            let ending: Result<NWConnection, Error>
            do { ending = .success(try await accept()) } catch { ending = .failure(error) }
            state.withLock { $0.ending = ending }
        }
    }

    var started: Bool { state.withLock { $0.started } }
    var ending: Result<NWConnection, Error>? { state.withLock { $0.ending } }

    func cancel() { task.cancel() }
}
