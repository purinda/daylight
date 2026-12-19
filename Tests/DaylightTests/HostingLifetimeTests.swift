#if arch(arm64)
import AppKit
import DaylightHosting
import XCTest
@testable import Daylight

@MainActor
final class HostingLifetimeTests: XCTestCase {
    func testQuitStopsHostEvenWhenNoOutboundSessionIsBusy() throws {
        let delegate = DaylightDelegate()
        let host = try XCTUnwrap(delegate.host)
        XCTAssertEqual(host.status, .stopped)
        XCTAssertFalse(delegate.session.busy)
        XCTAssertTrue(host.start())
        XCTAssertEqual(delegate.applicationShouldTerminate(.shared), .terminateNow)
        XCTAssertEqual(host.status, .stopped)
    }
}
#endif
