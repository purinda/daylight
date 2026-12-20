#if DAYLIGHT_COORDINATOR_TESTS
import CoreVideo
import DaylightDiscovery
import Network
@testable import DaylightPairing
import os
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting

@MainActor
final class DirectVideoDeliveryTests: LoopbackTestCase {
    /// Real pairing, rendezvous, hardware codec and QUIC. Only the desktop
    /// source is synthetic. No screen capture or input permissions are used.
    func testPaired4KHEVCFramesThroughCoordinatorMatchAndDirectQUIC() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.configureDirectory(try testDirectory("HOST"))
        model.start()
        try await fixture.wait { model.hosting }
        let run = try XCTUnwrap(model.run)
        // Obtain the UUID through the same account directory the picker uses.
        let directory = try testDirectory("CLIENT")
        let deadline = ContinuousClock.now + .seconds(3)
        var rows = try await directory.hosts()
        while rows.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
            rows = try await directory.hosts()
        }
        let listing = try XCTUnwrap(rows.first)
        XCTAssertEqual(listing.id, run.id)
        XCTAssertEqual(listing.name, model.name)
        let coordinator = try testCoordinator()
        let unknown = SunshineSessionClient(store: IsolatedPairings())
        do {
            _ = try await DirectSession.connect(to: listing.id, using: unknown, coordinator: coordinator)
            XCTFail("Directory membership granted access without a local pairing")
        } catch SessionError.missingPairing {}
        XCTAssertTrue(model.devices.isEmpty)
        let (client, _) = try await fixture.pair(model)
        let peer = try XCTUnwrap(model.selectedDevice?.id)
        async let incoming = DirectSession.accept(on: run, peer: peer, coordinator: coordinator, timeout: .seconds(9))
        async let outgoing = DirectSession.connect(to: listing.id, using: client, coordinator: coordinator, timeout: .seconds(9))
        let (source, sink) = try await (incoming, outgoing)
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            sink.stop()
            source.stop()
        }
        defer { timeout.cancel(); sink.stop(); source.stop() }

        let width = 3840, height = 2160
        let codec = HostVideoCodec.hevc
        let pattern = try HostVideoEncoder.testPattern(width: width, height: height)
        typealias Encoded = (data: Data, keyframe: Bool, ticks: UInt32)
        let output = OSAllocatedUnfairLock(initialState: Encoded?.none)
        let encoder = try HostVideoEncoder(width: width, height: height, fps: 60, bitrateKbps: 60_000,
                                           codec: codec) { data, key, ticks in
            output.withLock { $0 = (data, key, ticks) }
        }
        let sender = try DirectVideoSender(codec: codec)
        let receiver = DirectVideoReceiver(codec: codec)
        let decoder = VideoDecoder()
        defer { encoder.stop(); decoder.shutdown() }
        for frame: UInt64 in 0...2 {
            try encoder.encode(pattern, frame: frame, forceKeyframe: frame == 2)
            try await fixture.wait { output.withLock { $0?.ticks == UInt32(frame * 1500) } }
            let encoded = try XCTUnwrap(output.withLock { $0 })
            async let next = receiver.nextPicture(over: sink.transport)
            try await sender.send(encoded.data, keyframe: encoded.keyframe, ticks: encoded.ticks, over: source.transport)
            let picture = try await next
            XCTAssertEqual(picture.frame, UInt32(frame + 1))
            XCTAssertEqual(picture.ticks, encoded.ticks)
            XCTAssertEqual(picture.keyframe, frame != 1)
            XCTAssertEqual(picture.bytes, encoded.data)
            XCTAssertTrue(decoder.submit(picture.bytes, codec: codec.type))
            try await fixture.wait { decoder.latest?.number == frame + 1 }
            XCTAssertEqual(decoder.latest?.size, CGSize(width: width, height: height))
        }
        XCTAssertNil(fixture.granted, "No remote capture or input can be granted by a transport test")
        model.stop()
        try await fixture.wait { source.connection.state == .cancelled }
        let expiry = ContinuousClock.now + .seconds(3)
        while try await directory.hosts().contains(where: { $0.id == listing.id }) {
            guard ContinuousClock.now < expiry else { return XCTFail("Host remained listed after shutdown") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}
#endif
