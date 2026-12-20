import Darwin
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

    func testStopHostingCancelsPendingRendezvous() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.hosting }
        let run = try XCTUnwrap(model.run)
        _ = try await fixture.pair(model)
        let peer = try XCTUnwrap(model.selectedDevice?.id)
        let pending = Task {
            try await DirectSession.accept(on: run, peer: peer,
                                           coordinator: DirectEndpoint(.loopback, 47995), timeout: .seconds(5))
        }
        try await Task.sleep(for: .milliseconds(200))
        model.stop()
        do { _ = try await pending.value; XCTFail("Stopped host connected") }
        catch is CancellationError {}
    }

    // MARK: Ending an attempt while its wake ignores cancellation

    func testTheDeadlineEndsTheAttemptAtOnceWhileItsWakeIgnoresCancellation() async throws {
        let attempt = try await startStalledAttempt(timeout: .milliseconds(200))
        defer { attempt.stop() }
        try await assertEndsAtOnce(attempt) { ($0 as? DirectError) == .timedOut }
        try await assertTheLateAnswerGoesNoFurther(attempt)
    }

    func testForgettingTheHostEndsTheAttemptAtOnceWhileItsWakeIgnoresCancellation() async throws {
        let attempt = try await startStalledAttempt()
        defer { attempt.stop() }
        try await attempt.client.forget(id: attempt.host)
        try await assertEndsAtOnce(attempt) { $0 is CancellationError }
        try await assertTheLateAnswerGoesNoFurther(attempt)
    }

    func testANewerAttemptEndsTheOneItReplacesAtOnceWhileItsWakeIgnoresCancellation() async throws {
        let attempt = try await startStalledAttempt()
        defer { attempt.stop() }
        let newer = try await attempt.client.beginDirectConnection(to: attempt.host)
        defer { newer.revoke() }
        try await assertEndsAtOnce(attempt) { $0 is CancellationError }
        XCTAssertFalse(newer.isRevoked, "Ending the replaced attempt revoked the newer one")
        try await assertTheLateAnswerGoesNoFurther(attempt)
        XCTAssertFalse(newer.isRevoked, "The replaced attempt's late wake revoked the newer one")
    }

    func testCancellingTheCallerEndsTheAttemptAtOnceWhileItsWakeIgnoresCancellation() async throws {
        let attempt = try await startStalledAttempt()
        defer { attempt.stop() }
        attempt.connecting.cancel()
        try await assertEndsAtOnce(attempt) { $0 is CancellationError }
        try await assertTheLateAnswerGoesNoFurther(attempt)
    }

    /// The relay answers only after the open has ended, so the request it
    /// took must still be withdrawn, once.
    func testTheConnectorWithdrawsOnceTheWakeItsRelayAnswersAfterTheOpenEnded() async throws {
        let (client, host) = try pairedClient()
        let relay = LateRelay()
        let coordinator = try SilentCoordinator()
        let holds = WakeHolds()
        let connector = linkedConnector(client: client, relay: relay, coordinator: coordinator, holds: holds)
        let opening = Running { [request] in try await connector.open(host, request: request) }
        defer {
            relay.release()
            opening.cancel()
        }
        try await until(.seconds(1), "The open waited for a relay that ignores cancellation") { opening.ending != nil }
        assertFailed(opening, with: .unreachable)
        XCTAssertTrue(relay.delivered.isEmpty, "The relay answered before the open ended")
        relay.release()
        try await until(.seconds(2), "The late receipt was never withdrawn") { !relay.withdrawn.isEmpty }
        try await until(.seconds(2), "The attempt never finished after its relay answered") { !holds.held }
        XCTAssertEqual(relay.delivered.count, 1)
        XCTAssertEqual(relay.withdrawn, relay.delivered, "The late receipt was not withdrawn exactly once")
        let contacts = try await coordinator.contacts()
        XCTAssertEqual(contacts, 0, "A wake answered after the open ended went on to the rendezvous")
    }

    /// The relay answers at once, so the attempt fails after the receipt
    /// arrived and the connector withdraws it then, once.
    func testTheConnectorWithdrawsOnceAWakeTheRelayAnsweredBeforeTheAttemptFailed() async throws {
        let (client, host) = try pairedClient()
        let relay = LateRelay()
        relay.release()
        let coordinator = try SilentCoordinator()
        let holds = WakeHolds()
        let connector = linkedConnector(client: client, relay: relay, coordinator: coordinator, holds: holds)
        let opening = Running { [request] in try await connector.open(host, request: request) }
        defer { opening.cancel() }
        try await until(.seconds(1), "The open outlived its deadline") { opening.ending != nil }
        assertFailed(opening, with: .unreachable)
        try await until(.seconds(2), "The receipt was never withdrawn") { !relay.withdrawn.isEmpty }
        try await until(.seconds(2), "The attempt never finished") { !holds.held }
        XCTAssertEqual(relay.delivered.count, 1)
        XCTAssertEqual(relay.withdrawn, relay.delivered, "The receipt was not withdrawn exactly once")
    }

    // MARK: Reporting the deadline when the wake ends at once

    func testTheDeadlineIsReportedAsATimeoutWhenACooperativeWakeEndsAtOnce() async throws {
        let (client, host) = try pairedClient()
        let coordinator = try SilentCoordinator()
        let endpoint = coordinator.endpoint
        let rounds = Running { () -> [Result<DirectSession, Error>] in
            var endings: [Result<DirectSession, Error>] = []
            for _ in 0..<300 {
                do {
                    endings.append(.success(try await DirectSession.connect(
                        to: host, using: client, coordinator: endpoint, timeout: .milliseconds(10),
                        wake: Self.cooperativeWake)))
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
        let (client, host) = try pairedClient()
        let coordinator = try SilentCoordinator()
        let endpoint = coordinator.endpoint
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
                try await DirectSession.connect(to: host, using: client, coordinator: endpoint,
                                                timeout: .milliseconds(10), wake: Self.cooperativeWake)
            }
        }
        try await until(.seconds(3), "The attempt outlived its deadline") { connecting.ending != nil }
        guard case .failure(let error) = connecting.ending, (error as? DirectError) == .timedOut else {
            return XCTFail("The deadline was reported as \(String(describing: connecting.ending))")
        }
    }

    /// Ends with CancellationError as soon as its attempt is cancelled.
    private static let cooperativeWake: DirectSession.Wake = { _ in try await Task.sleep(for: .seconds(30)) }

    /// An attempt whose wake ignores cancellation and answers only once
    /// released, meeting at a coordinator that answers no one.
    private struct StalledAttempt {
        let client: SunshineSessionClient
        let host: UUID
        let wake: StalledWake
        let coordinator: SilentCoordinator
        let connecting: Running<DirectSession>

        func stop() {
            wake.release()
            connecting.cancel()
            if case .success(let session) = connecting.ending { session.stop() }
        }
    }

    private func startStalledAttempt(timeout: Duration = .seconds(30)) async throws -> StalledAttempt {
        let (client, host) = try pairedClient()
        let wake = StalledWake()
        let coordinator = try SilentCoordinator()
        let endpoint = coordinator.endpoint
        let connecting = Running {
            try await DirectSession.connect(to: host, using: client, coordinator: endpoint, timeout: timeout,
                                            wake: wake.wake)
        }
        let attempt = StalledAttempt(client: client, host: host, wake: wake, coordinator: coordinator,
                                     connecting: connecting)
        do {
            try await until { wake.arrivals == 1 }
        } catch {
            attempt.stop()
            throw error
        }
        return attempt
    }

    /// The attempt ends within a bound far shorter than its wake's stall,
    /// while the wake still holds it.
    private func assertEndsAtOnce(_ attempt: StalledAttempt, file: StaticString = #filePath, line: UInt = #line,
                                  _ expected: (Error) -> Bool) async throws {
        try await until(.seconds(1), "The attempt waited for a wake that ignores cancellation",
                        file: file, line: line) { attempt.connecting.ending != nil }
        switch attempt.connecting.ending {
        case .failure(let error):
            XCTAssertTrue(expected(error), "The attempt ended with \(error)", file: file, line: line)
        default:
            XCTFail("The attempt connected", file: file, line: line)
        }
        XCTAssertFalse(attempt.wake.answered, "The wake answered before the attempt ended", file: file, line: line)
    }

    /// Once released, the wake answers, its attempt finishes, and nothing
    /// reaches the coordinator.
    private func assertTheLateAnswerGoesNoFurther(_ attempt: StalledAttempt, file: StaticString = #filePath,
                                                  line: UInt = #line) async throws {
        attempt.wake.release()
        try await until(.seconds(2), "The wake never answered", file: file, line: line) { attempt.wake.answered }
        try await until(.seconds(2), "The attempt never finished after its wake answered",
                        file: file, line: line) { !attempt.wake.held }
        let contacts = try await attempt.coordinator.contacts()
        XCTAssertEqual(contacts, 0, "A wake that answered after its attempt ended went on to the rendezvous",
                       file: file, line: line)
    }

    /// Opens over the real link, with each wake counted by `holds` while an
    /// attempt holds it.
    private func linkedConnector(client: SunshineSessionClient, relay: LateRelay, coordinator: SilentCoordinator,
                                 holds: WakeHolds) -> DirectConnector {
        let endpoint = coordinator.endpoint
        return DirectConnector(relay: relay) { host, wake in
            try await DirectSession.connect(to: host, using: client, coordinator: endpoint,
                                            timeout: .milliseconds(200), wake: holds.wrap(wake))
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

    /// A client whose saved Daylight pairing is with `host`, a host that
    /// exists only as that pairing.
    private func pairedClient() throws -> (SunshineSessionClient, UUID) {
        let store = IsolatedPairings()
        let host = UUID()
        let server = try ClientCredentials.generate()
        store.save(Pairing(client: try ClientCredentials.generate(),
                           serverDER: try ClientCredentials.certificateDER(server.certificate), daylight: true),
                   for: host)
        return (SunshineSessionClient(store: store), host)
    }

    #if DAYLIGHT_COORDINATOR_TESTS
    func testPairedMacsExchangeDirectDataAndStopOnRevocation() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.hosting }
        let run = try XCTUnwrap(model.run)
        let (client, _) = try await fixture.pair(model)
        let peer = try XCTUnwrap(model.selectedDevice?.id)
        let coordinator = try testCoordinator()
        async let incoming = DirectSession.accept(on: run, peer: peer, coordinator: coordinator, timeout: .seconds(9))
        async let outgoing = DirectSession.connect(to: run.id, using: client, coordinator: coordinator, timeout: .seconds(9))
        let (hostSide, clientSide) = try await (incoming, outgoing)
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
    #endif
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

/// Counts the wakes it wrapped that something still holds. An attempt holds
/// its wake until it finishes, so none held means every attempt finished.
private final class WakeHolds: Sendable {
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

    func wrap(_ wake: @escaping DirectSession.Wake) -> DirectSession.Wake {
        let hold = Hold(count)
        return { [hold] identity in
            withExtendedLifetime(hold) {}
            try await wake(identity)
        }
    }
}

/// A wake whose relay ignores cancellation and answers only once released,
/// as a slow directory can. It notes a cancelled attempt.
private final class StalledWake: Sendable {
    private struct State {
        var arrivals = 0
        var interrupted = false
        var answered = false
        var released = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let holds = WakeHolds()

    var arrivals: Int { state.withLock { $0.arrivals } }
    /// Its attempt was cancelled while it waited.
    var interrupted: Bool { state.withLock { $0.interrupted } }
    /// It answered its attempt.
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

    var wake: DirectSession.Wake {
        holds.wrap { [state] _ in
            state.withLock { $0.arrivals += 1 }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let released = state.withLock { state in
                        if !state.released { state.waiting.append(continuation) }
                        return state.released
                    }
                    if released { continuation.resume() }
                }
            } onCancel: {
                state.withLock { $0.interrupted = true }
            }
            state.withLock { $0.answered = true }
        }
    }
}

/// Takes each wake request but answers only once released, whatever happens
/// to the attempt meanwhile, as a slow directory can. It notes a cancelled
/// attempt, and records the requests it answered and those withdrawn.
private final class LateRelay: DirectWakeRelay {
    private struct State {
        var interrupted = false
        var released = false
        var answering: [CheckedContinuation<Void, Never>] = []
        var delivered = [UUID]()
        var withdrawn = [UUID]()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var interrupted: Bool { state.withLock { $0.interrupted } }
    var delivered: [UUID] { state.withLock { $0.delivered } }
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
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let released = state.withLock { state in
                    if !state.released { state.answering.append(continuation) }
                    return state.released
                }
                if released { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.interrupted = true }
        }
        let id = UUID()
        state.withLock { $0.delivered.append(id) }
        return id
    }

    func withdraw(_ id: UUID, from host: UUID) async {
        state.withLock { $0.withdrawn.append(id) }
    }
}

/// A coordinator that answers no one and counts every datagram that reaches
/// it, so a test can tell whether an attempt contacted it.
private final class SilentCoordinator {
    let endpoint: DirectEndpoint
    private let descriptor: Int32
    private let address: sockaddr_in

    init() throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw DirectError.network }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(address.sin_len)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound, fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0,
              let endpoint = try? DirectEndpoint(.loopback, UInt16(bigEndian: address.sin_port)) else {
            close(descriptor)
            throw DirectError.network
        }
        self.descriptor = descriptor
        self.address = address
        self.endpoint = endpoint
    }

    deinit { close(descriptor) }

    /// The datagrams that reached it, counting every one sent before this
    /// call: loopback delivers in order, so each arrives before a marker sent now.
    func contacts() async throws -> Int {
        let marker = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
        var destination = address
        let sent = marker.withUnsafeBytes { bytes in
            withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == marker.count else { throw DirectError.network }
        var buffer = [UInt8](repeating: 0, count: 2048)
        var count = 0
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let received = recv(descriptor, &buffer, buffer.count, 0)
            guard received >= 0 else {
                guard errno == EAGAIN || errno == EWOULDBLOCK else { throw DirectError.network }
                try await Task.sleep(for: .milliseconds(1))
                continue
            }
            if Array(buffer[..<received]) == marker { return count }
            count += 1
        }
        throw DirectError.timedOut
    }
}
