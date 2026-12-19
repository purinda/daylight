import Foundation
import XCTest
@testable import DaylightHosts

final class HostEndpointTests: XCTestCase {
    func testEmbeddedHostAcceptsOnlyCanonicalLoopbackAndPrivateIPv4Literals() throws {
        for text in ["127.0.0.1", "10.1.2.3", "172.16.5.6", "172.31.8.9", "192.168.0.2"] {
            XCTAssertEqual(try XCTUnwrap(DaylightIPv4(text)).literal, text)
        }
        for text in ["0.0.0.0", "127.1", "127.0.0.2", "10.03.0.1", "10.1.1.1%en0", "172.15.0.1",
                     "172.32.0.1", "169.254.1.1", "192.169.0.1", "224.0.0.1", "255.255.255.255",
                     "desktop.local", "::1", "::ffff:10.1.1.1", "10.1.0.1:47989"] {
            XCTAssertNil(DaylightIPv4(text), text)
        }
    }

    func testManualAndBonjourAddressesNormalizeAndRoundTrip() throws {
        let cases = [
            (" Desktop.LOCAL.\n", "desktop.local", 47989, "desktop.local"),
            ("desktop.local.:51000", "desktop.local", 51000, "desktop.local:51000"),
            ("computer-1", "computer-1", 47989, "computer-1"),
            ("PC.Office.example.:47989", "pc.office.example", 47989, "pc.office.example"),
            ("192.168.0.1", "192.168.0.1", 47989, "192.168.0.1"),
            ("10.0.0.1:1", "10.0.0.1", 1, "10.0.0.1:1"),
            ("::1", "::1", 47989, "::1"),
            ("[::1]", "::1", 47989, "::1"),
            ("[fe80::1%en0]:50000", "fe80::1%en0", 50000, "[fe80::1%en0]:50000"),
            ("fe80::10%4", "fe80::10%4", 47989, "fe80::10%4"),
            ("::ffff:192.0.2.1", "::ffff:192.0.2.1", 47989, "::ffff:192.0.2.1"),
            ("2001:db8::1:1234", "2001:db8::1:1234", 47989, "2001:db8::1:1234"),
            ("[2001:DB8::0001]:65535", "2001:db8::1", 65535, "[2001:db8::1]:65535")
        ]

        for (input, host, port, display) in cases {
            let endpoint = try HostEndpoint(parsing: input)
            XCTAssertEqual(endpoint.host, host, input)
            XCTAssertEqual(endpoint.port, port, input)
            XCTAssertEqual(endpoint.displayAddress, display, input)
            XCTAssertEqual(endpoint, try HostEndpoint(parsing: display))
            XCTAssertEqual(endpoint, try HostEndpoint(host: host, port: port))
        }
        let discovered = try HostEndpoint(host: "LINUX.local.", port: 50001)
        XCTAssertEqual(discovered, try HostEndpoint(parsing: "linux.local:50001"))
        XCTAssertEqual(try HostEndpoint(parsing: "fe80::1%en0").urlHost, "[fe80::1%25en0]")
        let data = try JSONEncoder().encode(discovered)
        XCTAssertEqual(discovered, try JSONDecoder().decode(HostEndpoint.self, from: data))
    }

    func testInvalidHosts() {
        for input in [
            "", " ", ".", ".local", "pc..local", "pc.local..", "-pc", "pc-", "pc-.local",
            "pc_1.local", "pc name", "p\nc", "host\0.local", "http://host", "https://pc:443",
            "user@host", "user:pw@host", "host/", "host\\path", "host:80/path", "pc%2flocal",
            "host?x", "host#test", "[pc]", "[192.168.0.1]:42", "[::1", "[[::1]]", "::1]",
            "[::1]abc:123", "[]:80", "host:80:90", "2001::1::2", "::1\0other", "[::1/path]:123",
            "::1%en0", "fe80::1%", "fe80::1%en0/other", "[fe80::1%2F]:80", "fe80::1%user@pc",
            "fe80::1%en0%en1", "fe80::1%en0:80", "[::ffff:127.010.0.1]:80",
            "127.0.1", "999.1.1.1", "256.0.0.0", "127.0.0.1.", "12.1.2.3.4", "0177.0.0.1",
            "127.1", "0x7f.0.0.1", "0x7f000001", "2130706433", String(repeating: "a", count: 64),
            String(repeating: "host.", count: 51)
        ] {
            XCTAssertThrowsError(try HostEndpoint(parsing: input), input) { error in
                XCTAssertTrue(error is LocalizedError)
            }
        }
    }

    func testInvalidPortsAndPersistedData() {
        for port in ["", "0", "65536", "-1", "+1", " 10", "1.2", "foo", "４", "12345678901234567890"] {
            for prefix in ["pc.local:", "127.0.0.1:", "[::1]:"] {
                XCTAssertThrowsError(try HostEndpoint(parsing: prefix + port), prefix + port)
            }
        }
        for port in [-1, 0, 65536, Int.max] {
            XCTAssertThrowsError(try HostEndpoint(host: "desktop.local.", port: port))
        }
        for json in [#"{"host":"pc.local:80","port":47989}"#, #"{"host":"pc","port":0}"#,
                     #"{"host":"user@pc","port":80}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(HostEndpoint.self, from: Data(json.utf8)))
        }
    }
}
