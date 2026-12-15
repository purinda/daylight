import AppKit
import XCTest
@testable import Daylight

@MainActor
final class FullScreenTests: XCTestCase {
    func testTopEdgeRevealsWithoutChangingVideoGeometry() {
        let controls = FullScreenControls()
        XCTAssertEqual(controls.reservedHeight, 53)
        controls.pointer(distance: 0)
        XCTAssertFalse(controls.revealed)
        controls.update(fullScreen: true, inset: 36)
        XCTAssertEqual(controls.reservedHeight, 0)
        controls.pointer(distance: 40)
        XCTAssertFalse(controls.revealed)
        controls.pointer(distance: 2)
        XCTAssertTrue(controls.revealed)
        controls.pointer(distance: 68)
        XCTAssertTrue(controls.revealed)
        XCTAssertEqual(controls.reservedHeight, 0)
        controls.update(fullScreen: true, inset: 43)
        XCTAssertEqual(controls.topInset, 43)
        XCTAssertEqual(controls.reservedHeight, 0)
        controls.update(fullScreen: false, inset: 36)
        XCTAssertFalse(controls.revealed)
        XCTAssertEqual(controls.reservedHeight, 53)
    }

    func testLeavingWithMenuOrSheetOpenDefersDismissal() async throws {
        let controls = FullScreenControls(grace: .milliseconds(15))
        controls.update(fullScreen: true, inset: 36)
        controls.pointer(distance: 3)
        controls.hold(.menu, true)
        controls.pointer(distance: nil)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(controls.revealed)
        controls.hold(.sheet, true)
        controls.hold(.menu, false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(controls.revealed)
        controls.hold(.sheet, false)
        XCTAssertTrue(controls.revealed)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(controls.revealed)
    }

    func testReturningWithinGraceCancelsHideAndExitingResetsState() async throws {
        let controls = FullScreenControls(grace: .milliseconds(15))
        controls.update(fullScreen: true, inset: 36)
        controls.pointer(distance: 0)
        controls.pointer(distance: 160)
        controls.pointer(distance: 50)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(controls.revealed)
        controls.hold(.popover, true)
        controls.update(fullScreen: false, inset: 36)
        controls.update(fullScreen: true, inset: 36)
        XCTAssertFalse(controls.revealed)
        controls.pointer(distance: 1)
        controls.pointer(distance: nil)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(controls.revealed)
    }

    func testClipboardPopoverKeepsOverlayDuringFocusChangeThenDismisses() async throws {
        let controls = FullScreenControls(grace: .milliseconds(15))
        controls.update(fullScreen: true, inset: 44)
        for distance: CGFloat in [2, 24, 50, 95] {
            controls.pointer(distance: distance)
        }
        controls.hold(.popover, true)
        controls.pointer(distance: nil)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(controls.revealed)
        controls.hold(.popover, false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(controls.revealed)
    }

    func testObserverNeverInterceptsDesktopEvents() {
        let observer = StreamWindowObserver.Observer(controls: FullScreenControls())
        observer.frame = NSRect(x: 0, y: 0, width: 1280, height: 720)
        XCTAssertNil(observer.hitTest(NSPoint(x: 100, y: 2)))
        XCTAssertNil(observer.hitTest(NSPoint(x: 400, y: 250)))
        XCTAssertFalse(observer.acceptsFirstResponder)
        let strip = ControlBackdrop.Backdrop(frame: NSRect(x: 0, y: 0, width: 1280, height: 52))
        XCTAssertNotNil(strip.hitTest(NSPoint(x: 120, y: 10)))
        XCTAssertNil(strip.hitTest(NSPoint(x: 120, y: 75)))
        XCTAssertFalse(strip.acceptsFirstResponder)
    }
}
