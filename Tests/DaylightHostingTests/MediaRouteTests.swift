import CDaylightHost
import DaylightHosts
import XCTest
@testable import DaylightHosting

final class MediaRouteTests: XCTestCase {
    func testOnlyLoopbackOrTwoDistinctHostsOnOnePrivateSubnet() {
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
        for address: UInt32 in [0, .max, studio, 0x7f00_0001, 0xc0a8_1100, 0xc0a8_11ff, 0xc0a8_1203] {
            XCTAssertFalse(valid(studio, address))
            XCTAssertFalse(valid(address, studio))
        }
        for address: UInt32 in [0x7f00_0002, 0xac20_0002, 0xc000_0202, 0xe000_0002] {
            XCTAssertFalse(valid(address, address + 1))
        }
    }

    func testLoopbackMediaNeedsBothTheChosenPeerAndALiveInterface() throws {
        let route = HostRoute.loopback.media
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
