import Foundation
import XCTest
@testable import DaylightHosts
@testable import DaylightPairing

/// The Rust control tests compare each response to these same bytes.
final class ControlTests: XCTestCase {
    private let id = "02468ace-1357-4bdf-bdef-0123456789ab"

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "xml",
                                                   subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    func testDiscoveryAndAnonymousPairingProbe() throws {
        let data = try fixture("anonymous")
        let host = try ServerInfo.parse(data)
        XCTAssertEqual(host, ServerInfo(id: id, name: "Büro & <Lab>"))
        let uuid = try XCTUnwrap(UUID(uuidString: host.id))
        let response = try SunshineResponse(data)
        XCTAssertEqual(try response.checkHost(uuid, authenticated: false), 47984)
        XCTAssertThrowsError(try response.checkHost(uuid, authenticated: true)) { error in
            XCTAssertEqual(error as? SessionError, .unauthorized)
        }
        XCTAssertEqual(try response.appVersion(), "7.1.431.-1")
        XCTAssertEqual(response.fields["currentgame"], "0")
        XCTAssertEqual(response.fields["state"], "SUNSHINE_SERVER_FREE")
    }

    func testPairedDesktopIsTheRunningApplication() throws {
        let uuid = try XCTUnwrap(UUID(uuidString: id))
        let response = try SunshineResponse(fixture("paired-busy"))
        XCTAssertEqual(try response.checkHost(uuid, authenticated: true), 47984)
        XCTAssertEqual(try response.appVersion(), "7.1.431.-1")
        XCTAssertEqual(response.fields["ServerCodecModeSupport"], "1")
        XCTAssertEqual(response.fields["state"], "SUNSHINE_SERVER_BUSY")
        let apps = try SunshineResponse(fixture("applist"))
        XCTAssertEqual(apps.apps.count, 1)
        XCTAssertEqual(response.fields["currentgame"], String(try apps.desktopID()))
    }
}
