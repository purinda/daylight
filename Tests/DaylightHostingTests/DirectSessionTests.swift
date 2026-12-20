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

    // MARK: Waking the host

    func testForgettingTheHostEndsItsWakeAtOnce() async throws {
        let (client, host) = try pairedClient()
        let wake = StalledWake()
        let coordinator = try unusedCoordinator()
        let connecting = Task {
            try await DirectSession.connect(to: host, using: client, coordinator: coordinator,
                                            timeout: .seconds(30), wake: wake.wake)
        }
        defer { connecting.cancel() }
        try await until { wake.arrivals == 1 }
        try await client.forget(id: host)
        try await until(.seconds(1), "The wake outlived Forget") { wake.cancellations == 1 }
        do {
            _ = try await connecting.value
            XCTFail("A forgotten host's attempt connected")
        } catch is CancellationError {}
    }

    func testANewerAttemptEndsTheWakeOfTheAttemptItReplaces() async throws {
        let (client, host) = try pairedClient()
        let wake = StalledWake()
        let coordinator = try unusedCoordinator()
        let connecting = Task {
            try await DirectSession.connect(to: host, using: client, coordinator: coordinator,
                                            timeout: .seconds(30), wake: wake.wake)
        }
        defer { connecting.cancel() }
        try await until { wake.arrivals == 1 }
        let newer = try await client.beginDirectConnection(to: host)
        defer { newer.revoke() }
        try await until(.seconds(1), "The replaced attempt's wake kept waiting") { wake.cancellations == 1 }
        do {
            _ = try await connecting.value
            XCTFail("A replaced attempt connected")
        } catch is CancellationError {}
        XCTAssertFalse(newer.isRevoked, "Ending the replaced attempt revoked the newer one")
    }

    func testTheDeadlineEndsAWakeThatNeverFinishes() async throws {
        let (client, host) = try pairedClient()
        let wake = StalledWake()
        let coordinator = try unusedCoordinator()
        let connecting = Task {
            try await DirectSession.connect(to: host, using: client, coordinator: coordinator,
                                            timeout: .milliseconds(200), wake: wake.wake)
        }
        defer { connecting.cancel() }
        try await until(.seconds(2), "The wake outlived the attempt's deadline") { wake.cancellations == 1 }
        do {
            _ = try await connecting.value
            XCTFail("An expired attempt connected")
        } catch { XCTAssertEqual(error as? DirectError, .timedOut, "\(error)") }
    }

    /// The relay answers only after the deadline has ended the attempt, so
    /// the request it took must still be withdrawn.
    func testTheConnectorWithdrawsAWakeTheRelayAnswersAfterTheDeadline() async throws {
        let (client, host) = try pairedClient()
        let relay = LateRelay()
        let connector = try DirectConnector(client: client, relay: relay, coordinator: unusedCoordinator(),
                                            timeout: .milliseconds(200))
        let opening = Task { [request] in try await connector.open(host, request: request) }
        defer {
            relay.release()
            opening.cancel()
        }
        try await until(.seconds(2), "The deadline never reached the wake") { relay.interrupted }
        relay.release()
        do {
            let session = try await opening.value
            session.stop()
            XCTFail("An expired attempt opened a desktop")
        } catch { XCTAssertEqual(error as? DirectConnectionFailure, .unreachable, "\(error)") }
        XCTAssertEqual(relay.delivered.count, 1)
        try await until { relay.withdrawn == relay.delivered }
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

    /// These attempts end while they wake the host, before they reach a
    /// coordinator, so none runs.
    private func unusedCoordinator() throws -> DirectEndpoint {
        try DirectEndpoint(.loopback, 47995)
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

/// A wake whose relay never answers. It waits, with no timer of its own,
/// until its attempt is cancelled.
private final class StalledWake: Sendable {
    private struct State {
        var arrivals = 0
        var cancellations = 0
        var cancelled = false
        var waiting: CheckedContinuation<Void, Never>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var arrivals: Int { state.withLock { $0.arrivals } }
    /// How many of its waits the attempt's cancellation ended.
    var cancellations: Int { state.withLock { $0.cancellations } }

    var wake: @Sendable (DirectPeerIdentity) async throws -> Void {
        { [state] _ in
            state.withLock { $0.arrivals += 1 }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let cancelled = state.withLock { state in
                        if !state.cancelled { state.waiting = continuation }
                        return state.cancelled
                    }
                    if cancelled { continuation.resume() }
                }
            } onCancel: {
                let waiting = state.withLock { state in
                    state.cancelled = true
                    defer { state.waiting = nil }
                    return state.waiting
                }
                waiting?.resume()
            }
            state.withLock { $0.cancellations += 1 }
            throw CancellationError()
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
        var answering: CheckedContinuation<Void, Never>?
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
            defer { state.answering = nil }
            return state.answering
        }
        answering?.resume()
    }

    func deliver(_ request: Data, to host: UUID) async throws -> UUID {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let released = state.withLock { state in
                    if !state.released { state.answering = continuation }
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
