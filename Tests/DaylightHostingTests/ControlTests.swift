import CDaylightHost
import Foundation
import XCTest
@testable import DaylightHosting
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

    func testHardwareHEVCOfferIsBoundToOneHostRun() async throws {
        let detected = await HEVCOffer.probe()
        let offer = try XCTUnwrap(detected)
        XCTAssertTrue(offer.parameter.hasPrefix("AAAAAU"))
        let vps = try XCTUnwrap(Data(base64Encoded: offer.parameter))
        XCTAssertTrue(vps.starts(with: [0, 0, 0, 1, 64, 1]))
        XCTAssertGreaterThan(vps.count, 6)

        let handle = try XCTUnwrap(daylight_host_create())
        defer { daylight_host_destroy(handle) }
        let bytes = [UInt8](repeating: 1, count: 16)
        func codecs() throws -> String? {
            var launch = DLStreamLaunch()
            let result = try XCTUnwrap(DLHostRespond(handle, nil, "/serverinfo", "", "", "", "", &launch))
            defer { daylight_host_free_response(result) }
            return try SunshineResponse(Data(String(cString: result).utf8)).fields["ServerCodecModeSupport"]
        }
        XCTAssertTrue(daylight_host_start(handle))
        XCTAssertFalse(daylight_host_configure_video(handle, bytes, "Studio", 0x7f000001, 48001, 0, true))
        XCTAssertTrue(daylight_host_configure_video(handle, bytes, "Studio", 0x7f000001, 48001, 48002, true))
        XCTAssertEqual(try codecs(), "257")
        XCTAssertFalse(daylight_host_configure_video(handle, bytes, "Studio", 0x7f000001, 48001, 48002, false))
        daylight_host_stop(handle)
        XCTAssertTrue(daylight_host_start(handle))
        XCTAssertTrue(daylight_host_configure(handle, bytes, "Studio", 0x7f000001, 48001, 48002))
        XCTAssertEqual(try codecs(), "1")
    }

    func testProbeRejectsIncompleteAndUnexpectedParameterSets() throws {
        let vps = Data([0, 0, 0, 1, 64, 1, 0x80])
        let sps = Data([0, 0, 0, 1, 66, 1, 0x80])
        XCTAssertEqual(HEVCOffer(keyframe: vps + sps)?.parameter, vps.base64EncodedString())
        for bad in [vps, sps + vps, vps + vps, vps + Data(repeating: 1, count: 480) + sps] {
            XCTAssertNil(HEVCOffer(keyframe: bad))
        }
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
        // It names the product before pairing, and proves nothing.
        XCTAssertEqual(response.fields["DaylightHostVersion"], "1")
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
