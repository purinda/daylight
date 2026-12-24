import Network
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class DirectSessionTests: LoopbackTestCase {
    private let request = DirectLaunchRequest(resume: false, width: 1280, height: 720, fps: 60, hevc: false,
                                              audio: false, startBitrateKbps: 10_000, maximumBitrateKbps: 10_000,
                                              sharing: [])

    func testHostRequiresLiveAllowedPairAndRevokesOutstandingLease() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.hosting }
        let run = try XCTUnwrap(model.run)
        XCTAssertThrowsError(try run.directPeer(Data()))
        let (client, _) = try await fixture.pair(model)
        let peer = try XCTUnwrap(model.selectedDevice?.id)
        let (host, _) = try run.directPeer(peer)
        let device = try await client.beginDirectConnection(to: run.id)
        XCTAssertEqual(host.identity.pairID, device.identity.pairID)
        let retired = expectation(description: "Both sides revoke")
        retired.expectedFulfillmentCount = 2
        try host.onRevoke { retired.fulfill() }
        try device.onRevoke { retired.fulfill() }
        await model.showDevices()
        await model.saveDevices([peer: .review])
        try await client.forget(id: run.id)
        await fulfillment(of: [retired], timeout: 1)
        XCTAssertThrowsError(try run.directPeer(peer))
        XCTAssertThrowsError(try host.onRevoke {})
        model.stop()
        XCTAssertThrowsError(try run.directPeer(peer))
    }

    func testStopHostingCancelsAPendingMeeting() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.hosting }
        let run = try XCTUnwrap(model.run)
        let (client, _) = try await fixture.pair(model)
        let peer = try XCTUnwrap(model.selectedDevice?.id)
        let internet = try LoopbackInternet()
        let lease = try await client.beginDirectConnection(to: run.id)
        let absent = try SilentPeer()
        let invitation = try DirectInvitation(by: lease.identity, to: run.id, at: absent.endpoint,
                                              fingerprint: Data(1...32))
        let pending = Task { [stun = internet.stun] in
            try await DirectSession.accept(invitation, on: run, peer: peer, stun: stun, timeout: .seconds(5)) { _ in }
        }
        try await until(.seconds(3), "The host never looked for the device") { absent.contacted }
        model.stop()
        do { _ = try await pending.value; XCTFail("Stopped host connected") }
        catch is CancellationError {}
    }

    // MARK: Ending an attempt while its exchange ignores cancellation

    func testTheDeadlineEndsTheAttemptAtOnceWhileItsExchangeIgnoresCancellation() async throws {
        // Long enough for the attempt to reach its exchange first.
        let attempt = try await startStalledAttempt(timeout: .seconds(2))
        defer { attempt.stop() }
        try await assertEndsAtOnce(attempt, within: .seconds(3)) { ($0 as? DirectError) == .timedOut }
        try await assertTheLateAnswerGoesNoFurther(attempt)
    }

    func testForgettingTheHostEndsTheAttemptAtOnceWhileItsExchangeIgnoresCancellation() async throws {
        let attempt = try await startStalledAttempt()
        defer { attempt.stop() }
        try await attempt.client.forget(id: attempt.host)
        try await assertEndsAtOnce(attempt) { $0 is CancellationError }
        try await assertTheLateAnswerGoesNoFurther(attempt)
    }

    func testANewerAttemptEndsTheOneItReplacesAtOnceWhileItsExchangeIgnoresCancellation() async throws {
        let attempt = try await startStalledAttempt()
        defer { attempt.stop() }
        let newer = try await attempt.client.beginDirectConnection(to: attempt.host)
        defer { newer.revoke() }
        try await assertEndsAtOnce(attempt) { $0 is CancellationError }
        XCTAssertFalse(newer.isRevoked, "Ending the replaced attempt revoked the newer one")
        try await assertTheLateAnswerGoesNoFurther(attempt)
        XCTAssertFalse(newer.isRevoked, "The replaced attempt's late reply revoked the newer one")
    }

    func testCancellingTheCallerEndsTheAttemptAtOnceWhileItsExchangeIgnoresCancellation() async throws {
        let attempt = try await startStalledAttempt()
        defer { attempt.stop() }
        attempt.connecting.cancel()
        try await assertEndsAtOnce(attempt) { $0 is CancellationError }
        try await assertTheLateAnswerGoesNoFurther(attempt)
    }

    /// The relay answers only after the open has ended, so the request it
    /// took must still be withdrawn, once.
    func testTheConnectorWithdrawsOnceTheInvitationItsRelayTakesAfterTheOpenEnded() async throws {
        let (client, host, _) = try pairedClient()
        let relay = LateRelay()
        let internet = try LoopbackInternet()
        let holds = ExchangeHolds()
        let connector = linkedConnector(client: client, relay: relay, stun: internet.stun, holds: holds)
        let opening = Running { [request] in try await connector.open(host, request: request) }
        defer {
            relay.release()
            opening.cancel()
        }
        try await until(.seconds(3), "The open waited for a relay that ignores cancellation") { opening.ending != nil }
        assertFailed(opening, with: .unreachable)
        XCTAssertTrue(relay.delivered.isEmpty, "The relay answered before the open ended")
        relay.release()
        try await until(.seconds(2), "The late receipt was never withdrawn") { !relay.withdrawn.isEmpty }
        try await until(.seconds(2), "The attempt never finished after its relay answered") { !holds.held }
        XCTAssertEqual(relay.delivered.count, 1)
        XCTAssertEqual(relay.withdrawn, relay.delivered, "The late receipt was not withdrawn exactly once")
        XCTAssertEqual(relay.asked, [], "The ended attempt went on to wait for the host's answer")
    }

    /// The relay takes the invitation at once but the host never answers, so
    /// the attempt fails after the receipt arrived and the connector withdraws
    /// it then, once.
    func testTheConnectorWithdrawsOnceAnInvitationTheHostNeverAnswered() async throws {
        let (client, host, _) = try pairedClient()
        let relay = LateRelay()
        relay.release()
        let internet = try LoopbackInternet()
        let holds = ExchangeHolds()
        let connector = linkedConnector(client: client, relay: relay, stun: internet.stun, holds: holds)
        let opening = Running { [request] in try await connector.open(host, request: request) }
        defer { opening.cancel() }
        try await until(.seconds(3), "The open outlived its deadline") { opening.ending != nil }
        assertFailed(opening, with: .unreachable)
        try await until(.seconds(2), "The receipt was never withdrawn") { !relay.withdrawn.isEmpty }
        try await until(.seconds(2), "The attempt never finished") { !holds.held }
        XCTAssertEqual(relay.delivered.count, 1)
        XCTAssertEqual(relay.withdrawn, relay.delivered, "The receipt was not withdrawn exactly once")
        XCTAssertEqual(relay.asked, relay.delivered)
    }

    /// What the relay reports decides what the person is told.
    func testAnInvitationTheRelayRefusesIsUndeliveredAndALostAnswerUnreachable() async throws {
        let (client, host, _) = try pairedClient()
        let internet = try LoopbackInternet()
        for (refusal, failure) in [(LateRelay.Refusal.delivery, DirectConnectionFailure.undelivered),
                                   (.answer, .unreachable)] {
            let relay = LateRelay(refusing: refusal)
            relay.release()
            let connector = DirectConnector(client: client, relay: relay, stun: internet.stun)
            let started = ContinuousClock.now
            let opening = Running { [request] in try await connector.open(host, request: request) }
            defer { opening.cancel() }
            try await until(.seconds(5)) { opening.ending != nil }
            assertFailed(opening, with: failure)
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "The refusal did not end the attempt")
            try await until { relay.withdrawn == relay.delivered }
        }
    }

    // MARK: Reporting the deadline when the attempt ends at once

    func testTheDeadlineIsReportedAsATimeoutWhenACooperativeAttemptEndsAtOnce() async throws {
        let (client, host, _) = try pairedClient()
        let rounds = Running { () -> [Result<DirectSession, Error>] in
            var endings: [Result<DirectSession, Error>] = []
            for _ in 0..<300 {
                do {
                    endings.append(.success(try await DirectSession.settle(
                        client.beginDirectConnection(to: host), within: .milliseconds(10), Self.cooperative)))
                } catch {
                    endings.append(.failure(error))
                }
            }
            return endings
        }
        defer { rounds.cancel() }
        try await until(.seconds(30), "The attempts outlived their deadlines") { rounds.ending != nil }
        let endings = try XCTUnwrap(rounds.ending).get()
        let misreported = endings.indices.filter {
            guard case .failure(let error) = endings[$0] else { return true }
            return (error as? DirectError) != .timedOut
        }
        XCTAssertEqual(misreported, [], "Of \(endings.count) deadlines, \(misreported.count) were not reported as " +
                       "timeouts, first \(misreported.first.map { String(describing: endings[$0]) } ?? "none")")
    }

    func testTheDeadlineIsReportedAsATimeoutEvenWhenTheCancelledAttemptEndsFirst() async throws {
        let (client, host, _) = try pairedClient()
        // Once the deadline has cancelled the attempt, its ending holds on
        // until the attempt's own cancellation has reached the caller, or for
        // 500 ms. Only the first ending holds on: a later one, such as the
        // caller revoking its lease, goes on at once.
        let callerEnded = DispatchSemaphore(value: 0)
        let holding = OSAllocatedUnfairLock(initialState: true)
        let connecting = Running(ended: { callerEnded.signal() }) {
            try await DirectSession.$attemptCancelled.withValue({
                let first = holding.withLock { holding in
                    defer { holding = false }
                    return holding
                }
                guard first else { return }
                _ = callerEnded.wait(timeout: .now() + .milliseconds(500))
            }) {
                try await DirectSession.settle(client.beginDirectConnection(to: host), within: .milliseconds(10),
                                               Self.cooperative)
            }
        }
        try await until(.seconds(3), "The attempt outlived its deadline") { connecting.ending != nil }
        guard case .failure(let error) = connecting.ending, (error as? DirectError) == .timedOut else {
            return XCTFail("The deadline was reported as \(String(describing: connecting.ending))")
        }
    }

    /// Ends with CancellationError as soon as its attempt is cancelled.
    private static let cooperative: @Sendable (ContinuousClock.Instant) async throws -> DirectTransport = { _ in
        try await Task.sleep(for: .seconds(30))
        throw DirectError.unavailable
    }

    /// An attempt whose exchange ignores cancellation and returns the host's
    /// acceptance only once released, for an address that answers no one.
    private struct StalledAttempt {
        let client: SunshineSessionClient
        let host: UUID
        let exchange: StalledExchange
        let internet: LoopbackInternet
        let peer: SilentPeer
        let connecting: Running<DirectSession>

        func stop() {
            exchange.release()
            connecting.cancel()
            if case .success(let session) = connecting.ending { session.stop() }
        }
    }

    private func startStalledAttempt(timeout: Duration = .seconds(30)) async throws -> StalledAttempt {
        let (client, host, identity) = try pairedClient()
        let internet = try LoopbackInternet()
        let peer = try SilentPeer()
        let exchange = StalledExchange { [endpoint = peer.endpoint] in
            try DirectAcceptance(of: DirectInvitation(wire: $0), by: identity, at: endpoint,
                                 fingerprint: Data(1...32)).wire
        }
        let connecting = Running { [stun = internet.stun] in
            try await DirectSession.connect(to: host, using: client, stun: stun, timeout: timeout,
                                            exchange: exchange.exchange)
        }
        let attempt = StalledAttempt(client: client, host: host, exchange: exchange, internet: internet, peer: peer,
                                     connecting: connecting)
        do {
            try await until { exchange.arrivals == 1 }
        } catch {
            attempt.stop()
            throw error
        }
        return attempt
    }

    /// The attempt ends within a bound far shorter than its exchange's stall,
    /// while the exchange still holds it.
    private func assertEndsAtOnce(_ attempt: StalledAttempt, within limit: Duration = .seconds(1),
                                  file: StaticString = #filePath, line: UInt = #line,
                                  _ expected: (Error) -> Bool) async throws {
        try await until(limit, "The attempt waited for an exchange that ignores cancellation",
                        file: file, line: line) { attempt.connecting.ending != nil }
        switch attempt.connecting.ending {
        case .failure(let error):
            XCTAssertTrue(expected(error), "The attempt ended with \(error)", file: file, line: line)
        default:
            XCTFail("The attempt connected", file: file, line: line)
        }
        XCTAssertFalse(attempt.exchange.answered, "The exchange ended before the attempt", file: file, line: line)
    }

    /// Once released, the exchange returns a genuine acceptance, its attempt
    /// finishes, and nothing reaches the address in it.
    private func assertTheLateAnswerGoesNoFurther(_ attempt: StalledAttempt, file: StaticString = #filePath,
                                                  line: UInt = #line) async throws {
        attempt.exchange.release()
        try await until(.seconds(2), "The exchange never ended", file: file, line: line) { attempt.exchange.answered }
        try await until(.seconds(2), "The attempt never finished after its exchange",
                        file: file, line: line) { !attempt.exchange.held }
        let contacts = try await attempt.peer.contacts()
        XCTAssertEqual(contacts, 0, "A reply that arrived after its attempt ended was still followed",
                       file: file, line: line)
    }

    /// Opens over the real link, with each exchange counted by `holds` while
    /// an attempt holds it.
    private func linkedConnector(client: SunshineSessionClient, relay: LateRelay, stun: StunServer,
                                 holds: ExchangeHolds) -> DirectConnector {
        DirectConnector(relay: relay) { host, exchange in
            try await DirectSession.connect(to: host, using: client, stun: stun,
                                            timeout: .seconds(2), exchange: holds.wrap(exchange))
        }
    }

    private func assertFailed(_ opening: Running<DirectClientSession>, with failure: DirectConnectionFailure,
                              file: StaticString = #filePath, line: UInt = #line) {
        switch opening.ending {
        case .failure(let error):
            XCTAssertEqual(error as? DirectConnectionFailure, failure, "\(error)", file: file, line: line)
        case .success(let session):
            session.stop()
            XCTFail("An expired attempt opened a desktop", file: file, line: line)
        case nil:
            XCTFail("The open has not ended", file: file, line: line)
        }
    }

    /// A client whose saved Daylight pairing is with a host that exists only
    /// as that pairing, and the host's side of it.
    private func pairedClient() throws -> (SunshineSessionClient, UUID, DirectPeerIdentity) {
        let store = IsolatedPairings()
        let host = UUID()
        let server = try ClientCredentials.generate()
        let device = try ClientCredentials.generate()
        store.save(Pairing(client: device, serverDER: try ClientCredentials.certificateDER(server.certificate),
                           daylight: true), for: host)
        let identity = try DirectPeerIdentity(local: server, peerDER: ClientCredentials.certificateDER(device.certificate),
                                              role: .host)
        return (SunshineSessionClient(store: store), host, identity)
    }

    func testPairedMacsExchangeDirectDataAndStopOnRevocation() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.hosting }
        let run = try XCTUnwrap(model.run)
        let (client, _) = try await fixture.pair(model)
        let peer = try XCTUnwrap(model.selectedDevice?.id)
        let internet = try LoopbackInternet()
        let (hostSide, clientSide) = try await meetOverInternet(run, client, stun: internet.stun)
        defer { clientSide.stop(); hostSide.stop() }
        XCTAssertNil(fixture.granted, "Transport authentication alone must never launch a desktop")
        let exchanged = expectation(description: "Direct QUIC payloads received")
        exchanged.expectedFulfillmentCount = 4
        for (from, to, byte) in [(hostSide, clientSide, UInt8(41)), (clientSide, hostSide, UInt8(19))] {
            let packet = Data(repeating: byte, count: DirectTransport.maximumDatagramSize)
            to.transport.receiveDatagram { data, error in
                XCTAssertNil(error)
                XCTAssertEqual(data, packet)
                exchanged.fulfill()
            }
            from.transport.sendDatagram(packet) { error in XCTAssertNil(error) }
            let payload = Data(repeating: byte, count: 32768)
            from.connection.send(content: payload, completion: .contentProcessed { error in XCTAssertNil(error) })
            to.connection.receive(minimumIncompleteLength: payload.count, maximumLength: payload.count) {
                data, _, _, error in
                XCTAssertNil(error)
                XCTAssertEqual(data, payload)
                exchanged.fulfill()
            }
        }
        await fulfillment(of: [exchanged], timeout: 3)
        await model.showDevices()
        await model.saveDevices([peer: .review])
        try await fixture.wait { hostSide.connection.state == .cancelled }
        XCTAssertThrowsError(try run.directPeer(peer))
        XCTAssertTrue(model.hosting)
    }
}

/// Work running in its own task. It keeps how the work ended, so a test can
/// wait for that within a bound instead of awaiting a task that may not end.
private final class Running<Value: Sendable>: Sendable {
    private let state: OSAllocatedUnfairLock<Result<Value, Error>?>
    private let task: Task<Void, Never>

    /// - Parameter ended: runs once the ending is kept.
    init(ended: @escaping @Sendable () -> Void = {}, _ work: @escaping @Sendable () async throws -> Value) {
        let state = OSAllocatedUnfairLock<Result<Value, Error>?>(initialState: nil)
        self.state = state
        task = Task {
            let ending: Result<Value, Error>
            do { ending = .success(try await work()) } catch { ending = .failure(error) }
            state.withLock { $0 = ending }
            ended()
        }
    }

    var ending: Result<Value, Error>? { state.withLock { $0 } }

    func cancel() { task.cancel() }
}

/// Counts the exchanges it wrapped that something still holds. An attempt
/// holds its exchange until it finishes, so none held means every attempt
/// finished.
private final class ExchangeHolds: Sendable {
    private final class Hold: Sendable {
        private let count: OSAllocatedUnfairLock<Int>

        init(_ count: OSAllocatedUnfairLock<Int>) {
            self.count = count
            count.withLock { $0 += 1 }
        }

        deinit { count.withLock { $0 -= 1 } }
    }

    private let count = OSAllocatedUnfairLock(initialState: 0)

    var held: Bool { count.withLock { $0 > 0 } }

    func wrap(_ exchange: @escaping DirectSession.Exchange) -> DirectSession.Exchange {
        let hold = Hold(count)
        return { [hold] invitation in
            withExtendedLifetime(hold) {}
            return try await exchange(invitation)
        }
    }
}

/// An exchange that ignores cancellation and returns the host's reply only
/// once released, as a slow directory can.
private final class StalledExchange: Sendable {
    private struct State {
        var arrivals = 0
        var answered = false
        var released = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let holds = ExchangeHolds()
    private let reply: @Sendable (Data) throws -> Data

    /// - Parameter reply: what the host answers an invitation with.
    init(_ reply: @escaping @Sendable (Data) throws -> Data) {
        self.reply = reply
    }

    var arrivals: Int { state.withLock { $0.arrivals } }
    /// It returned to its attempt.
    var answered: Bool { state.withLock { $0.answered } }
    /// An attempt still holds it.
    var held: Bool { holds.held }

    func release() {
        let waiting = state.withLock { state in
            state.released = true
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    var exchange: DirectSession.Exchange {
        holds.wrap { [state, reply] invitation in
            state.withLock { $0.arrivals += 1 }
            await withCheckedContinuation { continuation in
                let released = state.withLock { state in
                    if !state.released { state.waiting.append(continuation) }
                    return state.released
                }
                if released { continuation.resume() }
            }
            defer { state.withLock { $0.answered = true } }
            return try reply(invitation)
        }
    }
}

/// Takes each invitation but says so only once released, whatever happens to
/// the attempt meanwhile, as a slow directory can. No host answers it. It
/// records the invitations it took, those whose answer was awaited and those
/// withdrawn.
private final class LateRelay: DirectWakeRelay {
    enum Refusal { case delivery, answer }

    private struct State {
        var released = false
        var answering: [CheckedContinuation<Void, Never>] = []
        var delivered = [UUID]()
        var asked = [UUID]()
        var withdrawn = [UUID]()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let refusal: Refusal?

    init(refusing refusal: Refusal? = nil) {
        self.refusal = refusal
    }

    var delivered: [UUID] { state.withLock { $0.delivered } }
    var asked: [UUID] { state.withLock { $0.asked } }
    var withdrawn: [UUID] { state.withLock { $0.withdrawn } }

    func release() {
        let answering = state.withLock { state in
            state.released = true
            defer { state.answering = [] }
            return state.answering
        }
        answering.forEach { $0.resume() }
    }

    func deliver(_ request: Data, to host: UUID) async throws -> UUID {
        await withCheckedContinuation { continuation in
            let released = state.withLock { state in
                if !state.released { state.answering.append(continuation) }
                return state.released
            }
            if released { continuation.resume() }
        }
        if refusal == .delivery { throw URLError(.notConnectedToInternet) }
        let id = UUID()
        state.withLock { $0.delivered.append(id) }
        return id
    }

    func answer(to id: UUID, from host: UUID) async throws -> Data {
        state.withLock { $0.asked.append(id) }
        if refusal == .answer { throw URLError(.badServerResponse) }
        try await Task.sleep(for: .seconds(30))
        throw CancellationError()
    }

    func withdraw(_ id: UUID, from host: UUID) async {
        state.withLock { $0.withdrawn.append(id) }
    }
}

/// An address that answers no one and counts every datagram that reaches it,
/// so a test can tell whether an attempt sent anything there.
private final class SilentPeer: Sendable {
    let endpoint: DirectEndpoint
    private let queue = DispatchQueue(label: "app.daylight.test.silent")
    private let socket: LoopbackSocket
    private let received = OSAllocatedUnfairLock(initialState: [Data]())

    init() throws {
        socket = try LoopbackSocket()
        endpoint = try DirectEndpoint(.loopback, socket.port)
        socket.read(on: queue) { [received] data, _ in received.withLock { $0.append(data) } }
    }

    deinit { socket.stop() }

    var contacted: Bool { received.withLock { !$0.isEmpty } }

    /// The datagrams that reached it, counting every one sent before this
    /// call: loopback delivers in order, so each arrives before a marker sent now.
    func contacts() async throws -> Int {
        let marker = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        socket.send(marker, to: socket.port)
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let count = received.withLock { received -> Int? in
                guard let index = received.firstIndex(of: marker) else { return nil }
                received.remove(at: index)
                return index
            }
            if let count { return count }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw DirectError.timedOut
    }
}
