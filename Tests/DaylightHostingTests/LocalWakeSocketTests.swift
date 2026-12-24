import DaylightHosts
import Network
import XCTest
@testable import DaylightHosting

final class LocalWakeSocketTests: XCTestCase {
    func testAPortInUseFailsAsAPortConflict() throws {
        let first = try LocalWakeSocket(binding: HostRoute.loopback.binding, port: 0)
        defer { first.stop() }
        XCTAssertThrowsError(try LocalWakeSocket(binding: HostRoute.loopback.binding, port: first.port)) {
            guard case NWError.posix(.EADDRINUSE) = $0 else { return XCTFail("Unexpected error \($0)") }
        }
    }

    func testTheAllowedAddressAppliesBeforeARequestIsRead() async throws {
        let loopback = HostRoute.loopback.binding
        let wake = Data("DLW1".utf8) + Data(count: 352)
        for (allowed, arrives) in [(HostSource.loopback, true), (HostSource("192.168.1.42")!, false)] {
            let binding = HostRoute.Binding(index: loopback.index, local: loopback.local, mask: loopback.mask,
                                            allowed: allowed)
            let socket = try LocalWakeSocket(binding: binding, port: 0)
            let device = try LocalDevice()
            device.send(wake, to: socket.port)
            try await Task.sleep(for: .milliseconds(100))
            // Stopping ends the sequence after anything already waiting.
            socket.stop()
            var sources = [HostSource]()
            for await arrival in socket.arrivals { sources.append(arrival.source) }
            XCTAssertEqual(sources, arrives ? [.loopback] : [])
        }
    }
}
