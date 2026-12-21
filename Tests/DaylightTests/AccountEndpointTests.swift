#if arch(arm64)
import XCTest
@testable import Daylight

final class AccountEndpointTests: XCTestCase {
    private let web = "https://connect.example.com"
    private let udp = "1.2.3.4:47990"

    func testSignedConfigurationNeedsBothPublicEndpoints() throws {
        let info = ["DaylightAccountOrigin": web, "DaylightRendezvous": udp]
        let endpoints = try XCTUnwrap(AccountEndpoints(info: info))
        XCTAssertEqual(endpoints.origin.absoluteString, web)
        XCTAssertNil(AccountEndpoints(info: [:]))
        XCTAssertNil(AccountEndpoints(info: ["DaylightAccountOrigin": web]))
        XCTAssertNil(AccountEndpoints(info: ["DaylightRendezvous": udp]))
        XCTAssertNil(AccountEndpoints(info: ["DAYLIGHT_DISCOVERY_URL": web, "DAYLIGHT_RENDEZVOUS": udp]))
    }

    func testAccountConfigurationRejectsPlaintextLocalUDPAndEmbeddedCredentials() {
        for url in ["http://127.0.0.1:47992", "http://example.com", "https://user@example.com",
                    "https://example.com:8443", web + "/v1", web + "?token=secret", web + "#section"] {
            XCTAssertNil(AccountEndpoints(info: ["DaylightAccountOrigin": url, "DaylightRendezvous": udp]), url)
        }
        for address in ["127.0.0.1:47990", "192.168.0.1:47990", "host.local:47990", "1.2.3.4:0"] {
            XCTAssertNil(AccountEndpoints(info: ["DaylightAccountOrigin": web, "DaylightRendezvous": address]), address)
        }
    }
}
#endif
