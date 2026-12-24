#if arch(arm64)
import XCTest
@testable import Daylight

final class AccountOriginTests: XCTestCase {
    private let web = "https://connect.example.com"

    func testOnlyTheSignedConfigurationNamesTheOrigin() throws {
        XCTAssertEqual(try XCTUnwrap(AccountOrigin(info: ["DaylightAccountOrigin": web])).url.absoluteString, web)
        XCTAssertNil(AccountOrigin(info: [:]))
        XCTAssertNil(AccountOrigin(info: ["DAYLIGHT_DISCOVERY_URL": web, "DAYLIGHT_STUN": "127.0.0.1:3478"]))
    }

    func testRejectsPlaintextAndEmbeddedCredentials() {
        for url in ["http://127.0.0.1:47992", "http://example.com", "https://user@example.com",
                    "https://example.com:8443", web + "/v1", web + "?token=secret", web + "#section"] {
            XCTAssertNil(AccountOrigin(info: ["DaylightAccountOrigin": url]), url)
        }
    }

    /// Internet connections need no address of a server to be built in.
    @MainActor
    func testABuildWithAnOriginUsesThePublicStunServer() {
        XCTAssertEqual(DaylightDelegate(info: ["DaylightAccountOrigin": web]).stun, .cloudflare)
        XCTAssertNil(DaylightDelegate(info: [:]).stun)
    }
}
#endif
