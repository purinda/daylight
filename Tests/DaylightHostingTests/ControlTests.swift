import CDaylightHost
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

    func testAddressAndPortsCrossTheHostInterfaceInTheCorrectByteOrder() throws {
        let handle = try XCTUnwrap(daylight_host_create())
        defer { daylight_host_destroy(handle) }
        XCTAssertTrue(daylight_host_start(handle))
        let bytes = [UInt8](repeating: 1, count: 16)
        let address = try XCTUnwrap(DaylightIPv4("192.168.31.7"))
        XCTAssertFalse(daylight_host_configure(handle, bytes, "Studio", 0, 48001, 48002))
        XCTAssertTrue(daylight_host_configure(handle, bytes, "Studio", address.number, 48001, 48002))
        XCTAssertFalse(daylight_host_configure(handle, bytes, "Changed", 0x7f00_0001, 48003, 48004))
        let fingerprint = [UInt8](repeating: 2, count: 32)
        func fields(_ path: String) throws -> [String: String] {
            var launch = DLStreamLaunch()
            let result = try XCTUnwrap(DLHostRespond(handle, fingerprint, path, "1", "1280x720x60",
                                                     String(repeating: "42", count: 16), "7", &launch))
            defer { daylight_host_free_response(result) }
            return try SunshineResponse(Data(String(cString: result).utf8)).fields
        }
        let info = try fields("/serverinfo")
        XCTAssertEqual(info["LocalIP"], "192.168.31.7")
        XCTAssertEqual(info["HttpsPort"], "48001")
        XCTAssertEqual(try fields("/launch")["sessionUrl0"], "rtspenc://192.168.31.7:48002")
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
        XCTAssertNil(response.fields["DaylightHostVersion"])
        XCTAssertEqual(response.fields["currentgame"], "0")
        XCTAssertEqual(response.fields["state"], "SUNSHINE_SERVER_FREE")
    }

    func testPairedDesktopIsTheRunningApplication() throws {
        let uuid = try XCTUnwrap(UUID(uuidString: id))
        let response = try SunshineResponse(fixture("paired-busy"))
        XCTAssertEqual(try response.checkHost(uuid, authenticated: true), 47984)
        XCTAssertEqual(try response.appVersion(), "7.1.431.-1")
        XCTAssertEqual(response.fields["DaylightHostVersion"], "1")
        XCTAssertEqual(response.fields["ServerCodecModeSupport"], "1")
        XCTAssertEqual(response.fields["state"], "SUNSHINE_SERVER_BUSY")
        let apps = try SunshineResponse(fixture("applist"))
        XCTAssertEqual(apps.apps.count, 1)
        XCTAssertEqual(response.fields["currentgame"], String(try apps.desktopID()))
    }
}
