import CryptoKit
import Darwin
import DaylightPairing
import Network
import XCTest
import os
@testable import DaylightHosting

final class DirectTransportTests: XCTestCase {
    #if DAYLIGHT_HOST_METRICS
    func testBenchmarkMTUAppliesOnlyToExplicitLoopbackTrials() {
        let loopback = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 50000)
        let other = NWEndpoint.hostPort(host: .ipv4(.any), port: 50000)
        let enabled = ["DAYLIGHT_BENCHMARK": "1", "DAYLIGHT_BENCHMARK_MTU": "1500"]
        let options = NWProtocolQUIC.Options(alpn: ["daylight-direct/1"])
        options.maxDatagramFrameSize = 1200
        let original = options.maxUDPPayloadSize
        for (local, peer, flags) in [(other, loopback, enabled), (loopback, other, enabled),
                                     (loopback, loopback, ["DAYLIGHT_BENCHMARK_MTU": "1500"]),
                                     (loopback, loopback, ["DAYLIGHT_BENCHMARK": "1"])] {
            DirectTransport.applyBenchmarkMTU(options, local: local, peer: peer, environment: flags)
            XCTAssertEqual(options.maxUDPPayloadSize, original)
        }
        DirectTransport.applyBenchmarkMTU(options, local: loopback, peer: loopback, environment: enabled)
        XCTAssertEqual(options.maxUDPPayloadSize, 1472)
        XCTAssertEqual(options.maxDatagramFrameSize, 1200)
        XCTAssertEqual(DirectTransport.maximumDatagramSize, 1152)
    }
    #endif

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
        let cancelled = StreamCall(cancelledFirst: true) { try await host.acceptStream(on: queue) }
        try await until(.seconds(1), "The cancelled accept kept waiting") { cancelled.ending != nil }
        assertCancelled(cancelled)
        try await assertTheNextAcceptTakesTheClientsStream(host, client, on: queue)
    }

    func testCancellingAWaitingAcceptEndsItAndLeavesTheStreamToTheNext() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { host.stop(); client.stop() }
        let queue = DispatchQueue(label: "test.daylight.direct.stream")
        let waiting = StreamCall { try await host.acceptStream(on: queue) }
        try await until(.seconds(1), "The accept never waited for the stream") { host.isAwaitingStream }
        waiting.cancel()
        try await until(.seconds(1), "The cancelled accept kept waiting") { waiting.ending != nil }
        assertCancelled(waiting)
        XCTAssertFalse(host.isAwaitingStream)
        try await assertTheNextAcceptTakesTheClientsStream(host, client, on: queue)
    }

    func testAnOpenCancelledBeforeItStartsLeavesTheClientsStreamForTheNext() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { host.stop(); client.stop() }
        let queue = DispatchQueue(label: "test.daylight.direct.stream")
        let cancelled = StreamCall(cancelledFirst: true) { try await client.openStream(on: queue) }
        try await until(.seconds(1), "The cancelled open kept going") { cancelled.ending != nil }
        assertCancelled(cancelled)
        try await assertTheNextAcceptTakesTheClientsStream(host, client, on: queue)
    }

    func testAStreamReadyForACallerCancelledSinceIsCancelledRatherThanLeftOpen() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { host.stop(); client.stop() }
        let queue = DispatchQueue(label: "test.daylight.direct.stream")
        let stream = try await client.openStream(on: queue)
        // The step after a start, for a caller cancelled once its stream was
        // ready and too late for the start's cancellation handler.
        let claiming = StreamCall(cancelledFirst: true) { try DirectTransport.claim(.success(stream), of: stream) }
        try await until(.seconds(1), "The claim kept going") { claiming.ending != nil }
        assertCancelled(claiming)
        try await until(.seconds(1), "The ready stream was left open for a cancelled caller") {
            if case .cancelled = stream.state { return true }
            return false
        }
    }

    func testCancellingOneAcceptNeverEndsAnotherOrTakesItsStream() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { host.stop(); client.stop() }
        let queue = DispatchQueue(label: "test.daylight.direct.stream")
        // A cancelled accept ends alone, whether the other already waits or not.
        let waiting = StreamCall { try await host.acceptStream(on: queue) }
        let cancelled = StreamCall(cancelledFirst: true) { try await host.acceptStream(on: queue) }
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

    private func assertCancelled(_ call: StreamCall, file: StaticString = #filePath, line: UInt = #line) {
        guard case .failure(let error) = call.ending, error is CancellationError else {
            return XCTFail("The cancelled call ended with \(String(describing: call.ending))", file: file, line: line)
        }
    }

    /// The client opens its one additional stream, and the host's next accept
    /// takes it with its data.
    private func assertTheNextAcceptTakesTheClientsStream(_ host: DirectTransport, _ client: DirectTransport,
                                                          on queue: DispatchQueue, file: StaticString = #filePath,
                                                          line: UInt = #line) async throws {
        let opened: NWConnection
        do {
            opened = try await client.openStream(on: queue)
        } catch {
            return XCTFail("The client could not open its stream: \(error)", file: file, line: line)
        }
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

    func testAHostOnAnyPortSaysOnceWhereToConnectAndOpensWithItsPeer() async throws {
        let peers = try DirectLoopbackPeers()
        let (ports, announce) = AsyncStream.makeStream(of: NWEndpoint.Port.self)
        let incoming = Task {
            defer { announce.finish() }
            return try await peers.open(hosting: true, at: .hostPort(host: .ipv4(.loopback), port: .any)) {
                announce.yield($0)
            }
        }
        var announced = ports.makeAsyncIterator()
        let first = await announced.next()
        let port = try XCTUnwrap(first, "The host never said where it listens")
        XCTAssertNotEqual(port, .any)
        let client = try await peers.open(hosting: false, peer: .hostPort(host: .ipv4(.loopback), port: port))
        let host = try await incoming.value
        defer { host.stop(); client.stop() }
        guard case .hostPort(_, let used) = host.connection.currentPath?.localEndpoint else {
            return XCTFail("The host's connection has no local port")
        }
        XCTAssertEqual(used, port)
        let extra = await announced.next()
        XCTAssertNil(extra, "The host announced its port more than once")
    }

    func testAHostOnAnyPortRefusesThePairedClientFromAnotherAddress() async throws {
        let peers = try DirectLoopbackPeers()
        let elsewhere = try DirectLoopbackPeers()
        let (ports, announce) = AsyncStream.makeStream(of: NWEndpoint.Port.self)
        let incoming = Task {
            defer { announce.finish() }
            return try await peers.open(hosting: true, at: .hostPort(host: .ipv4(.loopback), port: .any),
                                        timeout: .seconds(5)) { announce.yield($0) }
        }
        var announced = ports.makeAsyncIterator()
        let first = await announced.next()
        let port = try XCTUnwrap(first, "The host never said where it listens")
        let listening = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        // The right certificate from the wrong port gets nowhere.
        let hostDER = try ClientCredentials.certificateDER(peers.host.certificate)
        do {
            let stray = try await DirectTransport.open(
                host: false, local: elsewhere.right, peer: listening, identity: peers.client.identity(),
                expectedPeerSHA256: Data(SHA256.hash(data: hostDER)), timeout: .seconds(1))
            stray.stop()
            XCTFail("A client on another port opened the host's link")
        } catch DirectTransport.Failure.timeout {
        } catch is NWError {}
        // The host is still waiting for its peer, which then gets in.
        let client = try await peers.open(hosting: false, peer: listening)
        let host = try await incoming.value
        host.stop()
        client.stop()
    }

    func testAHostForAnyPortWaitsPastStrangersForThePeerWithTheRightCertificate() async throws {
        let peers = try DirectLoopbackPeers()
        let (ports, announce) = AsyncStream.makeStream(of: NWEndpoint.Port.self)
        let any = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let incoming = Task {
            defer { announce.finish() }
            return try await peers.open(hosting: true, at: any, peer: any, timeout: .seconds(10)) { announce.yield($0) }
        }
        var announced = ports.makeAsyncIterator()
        let first = await announced.next()
        let port = try XCTUnwrap(first, "The host never said where it listens")
        let listening = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        // At the peer's address, one with another certificate comes first.
        do {
            try await peers.open(hosting: false, mismatch: true, peer: listening, timeout: .seconds(1)).stop()
            XCTFail("The client accepted another host")
        } catch DirectTransport.Failure.timeout {
        } catch is NWError {
        } catch DirectTransport.Failure.authentication {}
        let stranger = try DirectLoopbackPeers()
        let hostDER = try ClientCredentials.certificateDER(peers.host.certificate)
        do {
            try await DirectTransport.open(
                host: false, local: stranger.right, peer: listening, identity: stranger.client.identity(),
                expectedPeerSHA256: Data(SHA256.hash(data: hostDER)), timeout: .seconds(1)).stop()
            XCTFail("A stranger opened the host's link")
        } catch is DirectTransport.Failure {
        } catch is NWError {}
        // Then more than the host tries at once each start and never finish.
        var stalled = [StalledClient]()
        defer { stalled.forEach { $0.stop() } }
        for _ in 0..<12 {
            let next = StalledClient(to: listening)
            stalled.append(next)
            try await until(.seconds(2), "A stranger never reached the host") { next.isStalled }
        }

        // From a port the host was never told about.
        let client = try await peers.open(hosting: false, peer: listening)
        let host = try await incoming.value
        defer { host.stop(); client.stop() }
        try await write(Data("hello".utf8), to: client.connection)
        let heard = try await read(5, from: host.connection)
        XCTAssertEqual(heard, Data("hello".utf8))
    }

    func testAPairOpensALinkWithItsPairingCertificatesAndNoOtherDeviceDoes() async throws {
        let peers = try DirectLoopbackPeers()
        let stranger = try ClientCredentials.generate()
        func identity(_ local: ClientCredentials, of peer: ClientCredentials,
                      _ role: DirectPeerIdentity.Role) throws -> DirectPeerIdentity {
            try DirectPeerIdentity(local: local, peerDER: ClientCredentials.certificateDER(peer.certificate), role: role)
        }
        @Sendable func open(_ end: DirectPeerIdentity, timeout: Duration = .seconds(3)) async throws -> DirectTransport {
            let host = end.role == .host
            return try await DirectTransport.open(host: host, local: host ? peers.left : peers.right,
                                                  peer: host ? peers.right : peers.left, identity: end.credentials,
                                                  expectedPeerSHA256: end.peerFingerprint, timeout: timeout)
        }
        let host = try identity(peers.host, of: peers.client, .host)
        let client = try identity(peers.client, of: peers.host, .client)
        // Another device that trusts this host, and a host this device doesn't know.
        let otherClient = try identity(stranger, of: peers.host, .client)
        let otherHost = try identity(stranger, of: peers.client, .host)
        for (left, right) in [(host, otherClient), (otherHost, client)] {
            let incoming = Task { try await open(left, timeout: .seconds(1)) }
            try await Task.sleep(for: .milliseconds(100))
            let outgoing = Task { try await open(right, timeout: .seconds(1)) }
            for attempt in [incoming, outgoing] {
                do {
                    try await attempt.value.stop()
                    XCTFail("A link opened outside its pair")
                } catch is DirectTransport.Failure {
                } catch is NWError {}
            }
        }
        async let incoming = open(host)
        try await Task.sleep(for: .milliseconds(100))
        async let outgoing = open(client)
        let (left, right) = try await (incoming, outgoing)
        left.stop()
        right.stop()
    }

    func testOnlyAHostThatSaysWhereItListensMayLetTheSystemChooseItsPort() async throws {
        let peers = try DirectLoopbackPeers()
        let any = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        // Without the hook nobody could learn the port, and a client never listens.
        do {
            _ = try await peers.open(hosting: true, at: any)
            XCTFail("A host on any port opened without saying where")
        } catch DirectTransport.Failure.endpoint {}
        do {
            _ = try await peers.open(hosting: false) { _ in }
            XCTFail("A client accepted a listening hook")
        } catch DirectTransport.Failure.endpoint {}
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

/// A client that starts a handshake and never decides whether to trust the
/// host, so the host waits for the rest of it.
private final class StalledClient: Sendable {
    private let connection: NWConnection
    private let deciding = OSAllocatedUnfairLock<sec_protocol_verify_complete_t?>(uncheckedState: nil)

    init(to host: NWEndpoint) {
        let quic = NWProtocolQUIC.Options(alpn: ["daylight-direct/1"])
        let queue = DispatchQueue(label: "test.daylight.direct.stalled")
        sec_protocol_options_set_verify_block(quic.securityProtocolOptions, { [deciding] _, _, complete in
            deciding.withLockUnchecked { $0 = complete }
        }, queue)
        connection = NWConnection(to: host, using: NWParameters(quic: quic))
        connection.start(queue: queue)
    }

    /// The host has answered and is waiting.
    var isStalled: Bool { deciding.withLockUnchecked { $0 != nil } }

    func stop() { connection.forceCancel() }
}

/// An open or accept running in its own task. It keeps how the call ended,
/// so a test can wait for that without awaiting a task that may never end.
private struct StreamCall {
    private let state: OSAllocatedUnfairLock<Result<NWConnection, Error>?>
    private let task: Task<Void, Never>

    /// - Parameter cancelledFirst: cancel the task before the call starts.
    init(cancelledFirst: Bool = false, _ call: @escaping @Sendable () async throws -> NWConnection) {
        let state = OSAllocatedUnfairLock<Result<NWConnection, Error>?>(initialState: nil)
        self.state = state
        task = Task {
            if cancelledFirst { withUnsafeCurrentTask { $0?.cancel() } }
            let ending: Result<NWConnection, Error>
            do { ending = .success(try await call()) } catch { ending = .failure(error) }
            state.withLock { $0 = ending }
        }
    }

    var ending: Result<NWConnection, Error>? { state.withLock { $0 } }

    func cancel() { task.cancel() }
}
