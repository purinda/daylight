import Darwin
import DaylightHosts
import Network
import XCTest
@testable import DaylightHosting

final class HostConfigurationTests: XCTestCase {
    func testPickerOffersPrivateWiFiAndEthernetWithAnAddress() throws {
        let link = try XCTUnwrap(makeLink())
        let wifi = try XCTUnwrap(HostNetworkChoice(link: link, index: 4, type: .wifi) { _ in .loopback })
        let ethernet = try XCTUnwrap(HostNetworkChoice(link: link, index: 5, type: .wiredEthernet) { _ in .loopback })
        XCTAssertEqual(wifi.address, "192.168.50.17")
        XCTAssertEqual(wifi.title, "Wi-Fi · 192.168.50.17")
        XCTAssertEqual(ethernet.title, "Ethernet · 192.168.50.17")
        XCTAssertNotEqual(wifi.id, ethernet.id)
        let changed = try XCTUnwrap(makeLink(mask: 0xffff_ff80))
        XCTAssertNotEqual(wifi.id, HostNetworkChoice(link: changed, index: 4, type: .wifi) { _ in .loopback }?.id)
        XCTAssertNil(HostNetworkChoice(link: link, index: 0, type: .wifi) { _ in .loopback })
        for type: NWInterface.InterfaceType in [.cellular, .loopback, .other] {
            XCTAssertNil(HostNetworkChoice(link: link, index: 4, type: type) { _ in .loopback })
        }
    }

    func testOnlyBlankOrCanonicalNumericPeersReachTheLiveRouteCheck() throws {
        let link = try XCTUnwrap(makeLink(mask: 0xffff_ff80))
        let unrestricted = try XCTUnwrap(HostNetworkChoice(link: link, index: 4, type: .wifi) { peer in
            XCTAssertNil(peer)
            return .loopback
        })
        XCTAssertNotNil(unrestricted.route(peer: ""))
        XCTAssertNotNil(unrestricted.route(peer: "  \t\n"))
        for address in ["192.168.50.42", "192.168.50.128", "192.168.50.200", "192.168.51.42", "8.8.8.8"] {
            let wifi = try XCTUnwrap(HostNetworkChoice(link: link, index: 4, type: .wifi) { peer in
                XCTAssertEqual(peer?.literal, address)
                return .loopback
            })
            XCTAssertNotNil(wifi.route(peer: " \(address)\n"))
        }
        for input in ["other-mac.local", "192.168.50.042", "192.168.50.42:47989",
                      "192.168.50.17", "192.168.50.0", "192.168.50.127", "0.0.0.0",
                      "127.0.0.1", "224.1.1.1", "255.255.255.255", "::1"] {
            XCTAssertNil(unrestricted.route(peer: input), input)
        }
        let stale = try XCTUnwrap(HostNetworkChoice(link: link, index: 4, type: .wifi) { _ in nil })
        XCTAssertNil(stale.route(peer: "192.168.50.42"))
        XCTAssertNil(stale.route(peer: ""))
    }

    func testPickerOmitsPublicLoopbackAndUnusableLocalAddressesAndMasks() {
        for local: UInt32 in [0x0808_0808, 0x7f00_0001, 0xa9fe_0001, 0xc0a8_3200, 0xc0a8_32ff] {
            XCTAssertNil(makeLink(local: local))
        }
        for mask: UInt32 in [0, 0xffff_00ff, 0xffff_fffe, 0xffff_ffff] {
            XCTAssertNil(makeLink(mask: mask))
        }
        XCTAssertNotNil(makeLink(mask: 0xffff_fffc))
    }

    func testSameModelDisplaysKeepTheirIDsAndDifferentLabels() {
        let choices = HostDisplayChoice.distinctLabels([
            .init(id: 29, title: "Studio Display"), .init(id: 4, title: "Built-in Display"),
            .init(id: 33, title: "Studio Display")
        ])
        XCTAssertEqual(choices.map(\.id), [29, 4, 33])
        XCTAssertEqual(choices.map(\.title), ["Studio Display (1)", "Built-in Display", "Studio Display (2)"])
    }

    func testPermissionLinksPointAtTheRelevantPrivacySettings() {
        let screen = HostPermission.screenRecording.settingsURL
        let input = HostPermission.accessibility.settingsURL
        for url in [screen, input] {
            XCTAssertEqual(url?.scheme, "x-apple.systempreferences")
            XCTAssertEqual(url?.path, "com.apple.preference.security")
        }
        XCTAssertEqual(screen?.query, "Privacy_ScreenCapture")
        if #available(macOS 27, *) {
            XCTAssertNil(input?.query)
        } else {
            XCTAssertEqual(input?.query, "Privacy_Accessibility")
        }
    }

    private func makeLink(local: UInt32 = 0xc0a8_3211, mask: UInt32 = 0xffff_ff00) -> HostRoute.Link? {
        var ip = sockaddr_in()
        ip.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        ip.sin_family = sa_family_t(AF_INET)
        ip.sin_addr.s_addr = local.bigEndian
        var subnet = ip
        subnet.sin_addr.s_addr = mask.bigEndian
        return "test0".withCString { name in
            withUnsafeMutablePointer(to: &ip) { address in
                withUnsafeMutablePointer(to: &subnet) { netmask in
                    var entry = ifaddrs()
                    entry.ifa_name = UnsafeMutablePointer(mutating: name)
                    entry.ifa_addr = UnsafeMutableRawPointer(address).assumingMemoryBound(to: sockaddr.self)
                    entry.ifa_netmask = UnsafeMutableRawPointer(netmask).assumingMemoryBound(to: sockaddr.self)
                    entry.ifa_flags = UInt32(IFF_UP | IFF_RUNNING | IFF_BROADCAST)
                    return HostRoute.Link(entry)
                }
            }
        }
    }
}
