import DaylightHosts
import DaylightStream
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class LoopbackStreamTests: XCTestCase {
    func testDaylightDecodesEncryptedSyntheticDesktop() async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter()))
        let run = try await host.startLoopback(name: "Test Mac", streaming: true)
        defer { host.stop() }
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        let store = IsolatedPairings()
        let client = SunshineSessionClient(store: store)
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
        let der = try ClientCredentials.certificateDER(XCTUnwrap(store.load(run.id)).client.certificate)
        for (width, height, bitrate) in [(1280, 720, 15_000), (2560, 1440, 35_000), (3840, 2160, 60_000)] {
            try run.authorize(der, .synthetic, [])
            let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: width,
                                                       height: height, fps: 60, bitrateKbps: bitrate)
            try await receivePictures(launch, from: host)
            // The client disconnect must relinquish the lease without a
            // manual cancel or a restart of the host.
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while host.status == .inSession, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(host.status, .available)
        }
    }

    private func receivePictures(_ launch: StreamLaunch, from host: EmbeddedHost) async throws {
        let stream = StreamSession()
        let decoder = VideoDecoder()
        defer { decoder.shutdown() }
        try await Task.detached {
            try stream.start(host: launch.host, appVersion: launch.appVersion, gfeVersion: launch.gfeVersion,
                             codecSupport: launch.codecSupport, sessionURL: launch.sessionURL,
                             inputKey: launch.inputKey, inputIV: launch.inputIV,
                             width: launch.width, height: launch.height,
                             fps: launch.fps, bitrateKbps: launch.bitrateKbps,
                             video: { decoder.submit($0, codec: $1) }, terminated: { _ in })
        }.value
        defer { stream.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (decoder.latest?.number ?? 0) < 10, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let frame = try XCTUnwrap(decoder.latest)
        XCTAssertGreaterThanOrEqual(frame.number, 10)
        XCTAssertEqual(frame.size, CGSize(width: launch.width, height: launch.height))
        XCTAssertEqual(host.status, .inSession)
    }
}
