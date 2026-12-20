import DaylightPairing
import Network
import XCTest
@testable import DaylightHosting

@MainActor
final class DirectSessionTests: LoopbackTestCase {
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
