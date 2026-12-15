#if DAYLIGHT_LOCAL_DNSSD_TESTS
import XCTest
import dnssd
@testable import DaylightDiscovery

// Opt in with swift test -Xswiftc -DDAYLIGHT_LOCAL_DNSSD_TESTS.
// Registration, browse and lookup all stay on this Mac.
final class LocalBonjourTests: XCTestCase {
    @MainActor
    func testLocalServiceLifecycle() async throws {
        let local = kDNSServiceInterfaceIndexLocalOnly
        let name = "Daylight-\(UUID().uuidString)"
        let port: UInt16 = 51987
        let discovery = ComputerDiscovery(client: SunshineBonjour(interface: local))
        discovery.start()
        defer { discovery.stop() }

        var registration: DNSServiceRef?
        let error = DNSServiceRegister(
            &registration, 0, local, name, "_nvstream._tcp", "local.",
            "daylight-test.local.", port.bigEndian, 0, nil, nil, nil
        )
        XCTAssertEqual(error, 0)
        let ref = try XCTUnwrap(registration)
        defer { if let registration { DNSServiceRefDeallocate(registration) } }
        XCTAssertEqual(DNSServiceSetDispatchQueue(ref, .main), 0)

        func match() -> DiscoveredComputer? {
            discovery.computers.first { $0.name == name }
        }

        for _ in 0..<100 where match() == nil && discovery.message == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(discovery.message)
        let computer = try XCTUnwrap(match())
        XCTAssertEqual(computer.host, "daylight-test.local")
        XCTAssertEqual(computer.port, Int(port))

        DNSServiceRefDeallocate(ref)
        registration = nil
        for _ in 0..<100 where match() != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(match())
        XCTAssertNil(discovery.message)
    }
}
#endif
