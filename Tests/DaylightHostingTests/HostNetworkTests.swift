import CDaylightHost
import DaylightHosts
import Network
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class HostNetworkTests: XCTestCase {
    func testLosingAnyListenerEndsTheLaunchAndAllowsAFreshStart() async throws {
        let store = HostIdentityStore(storage: MemoryHostIdentityStorage())
        let runtime = try XCTUnwrap(HostRuntime(store: store, now: { .now }))
        defer { runtime.stop() }
        let client = SunshineSessionClient(store: IsolatedPairings())
        for channel in HostNetwork.Channel.allCases {
            let captured = OSAllocatedUnfairLock<NWListener?>(initialState: nil)
            let run = try await runtime.listen(name: "Studio", streaming: true, sharing: true) { role, parameters in
                let listener = try NWListener(using: parameters)
                if role == channel { captured.withLock { $0 = listener } }
                return listener
            }
            let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
            if run.pairedCertificates().isEmpty {
                try await client.pair(id: run.id, endpoint: endpoint) { pin in
                    do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
                }
            }
            let peer = try XCTUnwrap(run.pairedCertificates().first)
            try run.authorize(peer, .synthetic, [.sendText, .receiveFiles])
            _ = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                               height: 720, fps: 60, bitrateKbps: 15_000)
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
            // Simulate a listener disappearing independently of a normal stop.
            try XCTUnwrap(captured.withLock { $0 }).cancel()
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while runtime.status != DL_HOST_STOPPED, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_STOPPED), "Lost \(channel)")
            XCTAssertThrowsError(try run.authorize(peer, .synthetic, []))
            XCTAssertTrue(run.pairedCertificates().isEmpty)
        }
    }
}
