import AppKit
import DaylightHosting
import XCTest

@MainActor
final class EmbeddedHostTests: XCTestCase {
    func testCreationIsDormantAndStoppingIsIdempotent() throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter()))
        XCTAssertEqual(host.status, .stopped)
        host.stop()
        XCTAssertTrue(host.start())
        XCTAssertEqual(host.status, .available)
        XCTAssertFalse(host.start())
        XCTAssertEqual(host.status, .available)
        host.stop()
        host.stop()
        XCTAssertEqual(host.status, .stopped)
        XCTAssertTrue(host.start())
        XCTAssertEqual(host.status, .available)
    }

    func testSleepAndSessionSwitchRequireExplicitRestart() throws {
        let workspace = NotificationCenter()
        let host = try XCTUnwrap(EmbeddedHost(workspace: workspace))
        for (stop, resume) in [
            (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)
        ] {
            XCTAssertTrue(host.start())
            workspace.post(name: NSApplication.didResignActiveNotification, object: nil)
            XCTAssertEqual(host.status, .available)
            workspace.post(name: stop, object: nil)
            XCTAssertEqual(host.status, .stopped)
            workspace.post(name: resume, object: nil)
            XCTAssertEqual(host.status, .stopped)
        }
    }

    func testWorkspaceDoesNotRetainRunningHost() throws {
        let workspace = NotificationCenter()
        weak var released: EmbeddedHost?
        do {
            let host = try XCTUnwrap(EmbeddedHost(workspace: workspace))
            released = host
            XCTAssertTrue(host.start())
        }
        XCTAssertNil(released)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
    }
}
