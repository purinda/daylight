import CDaylightHost
import DaylightHosts
import Network
import XCTest
@testable import DaylightHosting

final class MediaRouteTests: XCTestCase {
    func testPrivateBindingAcceptsAnExactLocalOrRoutedUnicastPeer() {
        // Validate fixtures only. Never create a socket for a LAN address.
        func valid(_ local: UInt32, _ peer: UInt32, mask: UInt32 = 0xffff_ff00, index: UInt32 = 7) -> Bool {
            dl_media_route_valid(DLMediaRoute(interface_index: index, local_ipv4: local,
                                              peer_ipv4: peer, netmask: mask))
        }
        let studio: UInt32 = 0xc0a8_1102, client: UInt32 = 0xc0a8_1103
        XCTAssertTrue(valid(studio, client))
        XCTAssertTrue(valid(0x0a00_0101, 0x0a00_0701, mask: 0xffff_f800))
        XCTAssertTrue(valid(0xac1f_3701, 0xac1f_3702, mask: 0xffff_fffc))
        XCTAssertFalse(valid(studio, client, index: 0))
        for mask: UInt32 in [0, 0xff00_ff00, 0xffff_fffe, 0xffff_ffff] {
            XCTAssertFalse(valid(studio, client, mask: mask))
        }
        for address: UInt32 in [0, .max, studio, 0x7f00_0001, 0xc0a8_1100, 0xc0a8_11ff,
                                0x0000_0001, 0x7f00_0002, 0xe000_0002, 0xf000_0001] {
            XCTAssertFalse(valid(studio, address))
            XCTAssertFalse(valid(address, studio))
        }
        XCTAssertTrue(valid(studio, 0xc0a8_1203))
        XCTAssertTrue(valid(0xc0a8_1203, studio))
        XCTAssertTrue(valid(studio, 0xc000_0202))
        XCTAssertFalse(valid(0xc000_0202, studio))
        for address: UInt32 in [0x7f00_0002, 0xac20_0002, 0xc000_0202, 0xe000_0002] {
            XCTAssertFalse(valid(address, address + 1))
        }
    }

    func testOnlyTheLaunchSourceCanBecomeTheMediaDestination() throws {
        let local = try XCTUnwrap(DaylightIPv4("192.168.1.12"))
        let first = try XCTUnwrap(IPv4Address("192.168.1.99"))
        let routed = try XCTUnwrap(IPv4Address("203.0.113.42"))
        let open = HostRoute.Binding(index: 7, local: local, mask: 0xffff_ff00, allowed: nil)
        XCTAssertTrue(open.valid)
        func endpoint(_ address: IPv4Address) -> NWEndpoint { .hostPort(host: .ipv4(address), port: 56001) }
        XCTAssertEqual(open.source(of: endpoint(first)), HostSource(first))
        let launch = try XCTUnwrap(open.source(of: endpoint(routed)))
        let media = try XCTUnwrap(open.media(for: launch))
        XCTAssertEqual(media.peer_ipv4, 0xcb00_712a)
        XCTAssertEqual(media.local_ipv4, local.number)
        XCTAssertEqual(media.interface_index, 7)
        XCTAssertTrue(dl_media_route_valid(media))
        XCTAssertNil(open.source(of: endpoint(.loopback)))
        XCTAssertNil(open.source(of: endpoint(local.address)))
        XCTAssertNil(open.source(of: .hostPort(host: .ipv4(routed), port: .any)))
        XCTAssertNil(open.source(of: .hostPort(host: .name("203.0.113.42", nil), port: 56001)))
        let only = HostRoute.Binding(index: 7, local: local, mask: 0xffff_ff00, allowed: launch)
        XCTAssertTrue(only.valid)
        XCTAssertNil(only.source(of: endpoint(first)))
        XCTAssertNil(only.media(for: HostSource(first)))
        XCTAssertEqual(only.source(of: endpoint(routed)), launch)
        XCTAssertEqual(only.media(for: launch)?.peer_ipv4, media.peer_ipv4)
    }

    func testLoopbackMediaNeedsBothTheChosenPeerAndALiveInterface() throws {
        let route = try XCTUnwrap(HostRoute.loopback.binding.media(for: .loopback))
        XCTAssertEqual(route.local_ipv4, DaylightIPv4.loopback.number)
        XCTAssertTrue(dl_media_route_valid(route))
        var wrong = route
        wrong.peer_ipv4 = 0x0a00_0101
        XCTAssertFalse(dl_media_route_valid(wrong))
        var ports = DLMediaPorts()
        func create(_ route: DLMediaRoute) -> OpaquePointer? {
            dl_media_create(route, "0123456789abcdef", "fedcba9876543210", 9, &ports)
        }
        var missing = route
        missing.interface_index = .max
        XCTAssertNil(create(missing))
        let media = try XCTUnwrap(create(route))
        defer { dl_media_destroy(media) }
        XCTAssertGreaterThan(ports.control, 0)
        XCTAssertGreaterThan(ports.audio, 0)
        XCTAssertGreaterThan(ports.video, 0)
        XCTAssertFalse(dl_media_ready(media, true))
        XCTAssertFalse(dl_media_ready(media, false))
        let record = [UInt8](repeating: 0, count: 32)
        XCTAssertFalse(dl_media_terminate(media, record, record.count))
    }
}
