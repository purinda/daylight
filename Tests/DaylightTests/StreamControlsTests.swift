import AppKit
import XCTest
@testable import Daylight

@MainActor
final class StreamControlsTests: XCTestCase {
    func testOnlyTopEdgeRevealsAndBothLayoutsHide() async throws {
        let controls = StreamControls(grace: .milliseconds(15))
        for full in [false, true] {
            controls.update(fullScreen: full, inset: 36)
            XCTAssertEqual(controls.topInset, full ? 36 : 0)
            controls.pointer(distance: full ? 52 : 22)
            XCTAssertFalse(controls.revealed)
            controls.pointer(distance: 2)
            XCTAssertTrue(controls.revealed)
            controls.pointer(distance: controls.topInset + StreamControls.height)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(controls.revealed)
            controls.pointer(distance: controls.topInset + 60)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(controls.revealed)
        }
        controls.update(fullScreen: true, inset: 43)
        XCTAssertEqual(controls.topInset, 43)
        controls.update(fullScreen: false, inset: 43)
        XCTAssertEqual(controls.topInset, 0)
        XCTAssertFalse(controls.revealed)
    }

    func testClickIsDistinctFromDraggingAcrossDisplaysOrInFullScreen() {
        var gesture = HandleGesture()
        gesture.begin(at: .zero)
        XCTAssertEqual(gesture.drag(to: CGPoint(x: 1, y: -1), fullScreen: false), .none)
        XCTAssertEqual(gesture.end(), .expand)
        for full in [false, true] {
            gesture.begin(at: .zero)
            XCTAssertEqual(gesture.drag(to: CGPoint(x: -4, y: 2), fullScreen: full), full ? .none : .move)
            XCTAssertEqual(gesture.drag(to: CGPoint(x: 10, y: 9), fullScreen: full), .none)
            XCTAssertEqual(gesture.end(), .none)
        }
    }

    func testWindowedHandleDoesNotStealKeyboardFocus() {
        let controls = StreamControls()
        let handle = ControlBackdrop.Backdrop(controls: controls, handle: true)
        XCTAssertFalse(handle.acceptsFirstResponder)
        XCTAssertTrue(handle.accessibilityPerformPress())
        XCTAssertTrue(controls.revealed)
        XCTAssertFalse(controls.fullScreen)
    }

    func testLeavingWithMenuOrSheetOpenDefersDismissal() async throws {
        let controls = StreamControls(grace: .milliseconds(15))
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
        let controls = StreamControls(grace: .milliseconds(15))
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
        let controls = StreamControls(grace: .milliseconds(15))
        controls.update(fullScreen: false, inset: 0)
        for distance: CGFloat in [2, 14, 30] {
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
        let observer = StreamWindowObserver.Observer(controls: StreamControls())
        observer.frame = NSRect(x: 0, y: 0, width: 1280, height: 720)
        XCTAssertNil(observer.hitTest(NSPoint(x: 100, y: 2)))
        XCTAssertNil(observer.hitTest(NSPoint(x: 400, y: 250)))
        XCTAssertFalse(observer.acceptsFirstResponder)
        let strip = ControlBackdrop.Backdrop(controls: observer.controls, handle: false)
        strip.frame = NSRect(x: 0, y: 0, width: 1280, height: StreamControls.height)
        XCTAssertNotNil(strip.hitTest(NSPoint(x: 120, y: 10)))
        XCTAssertNil(strip.hitTest(NSPoint(x: 120, y: 75)))
        XCTAssertFalse(strip.acceptsFirstResponder)
    }

    func testClipboardAndSharpeningHoldToolbarIndependently() async throws {
        let controls = StreamControls(grace: .milliseconds(12))
        controls.pointer(distance: 1)
        controls.hold(.popover, true)
        controls.hold(.sharpening, true)
        controls.pointer(distance: nil)
        controls.hold(.popover, false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(controls.revealed)
        controls.hold(.sharpening, false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(controls.revealed)
    }

    func testFullScreenTriggerCoversCameraInsetAndPathToControls() async throws {
        let controls = StreamControls(grace: .milliseconds(20))
        controls.update(fullScreen: true, inset: 60, handleInset: 38)
        XCTAssertEqual(controls.handleInset, 38)
        for distance: CGFloat in [68, 48, 41, 1, 52, 73, 94] {
            controls.pointer(distance: distance)
            XCTAssertTrue(controls.revealed)
        }
        controls.pointer(distance: nil)
        controls.pointer(distance: 59)
        try await Task.sleep(for: .milliseconds(55))
        XCTAssertTrue(controls.revealed)
        controls.pointer(distance: 126)
        try await Task.sleep(for: .milliseconds(55))
        XCTAssertFalse(controls.revealed)
        controls.update(fullScreen: true, inset: 34)
        XCTAssertEqual(controls.handleInset, 0)
        controls.pointer(distance: 30)
        XCTAssertTrue(controls.revealed)
    }
}
