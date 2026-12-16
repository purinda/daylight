import AppKit
import XCTest
@testable import Daylight

@MainActor
final class StreamControlsTests: XCTestCase {
    func testRemoteEdgeDoesNotRevealControls() async throws {
        let fixture = await PointerFixture.make()
        for full in [false, true] {
            fixture.controls.update(fullScreen: full, inset: 34)
            try fixture.send(x: 80, y: full ? 40 : 2)
            XCTAssertEqual(fixture.controls.phase, .hidden)
            for point in [CGPoint(x: 0, y: 1), CGPoint(x: 367, y: 3), CGPoint(x: 433, y: 6),
                          CGPoint(x: 400, y: 21), CGPoint(x: 400, y: 40)] {
                try fixture.send(x: point.x, y: point.y)
                XCTAssertEqual(fixture.controls.phase, .hidden)
            }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(fixture.controls.revealed)
        }
    }

    func testContinuousHalfSecondDwellAndGraceInBothModes() async throws {
        let controls = StreamControls()
        for full in [false, true] {
            controls.update(fullScreen: full, inset: 36)
            XCTAssertEqual(controls.topInset, full ? 36 : 0)
            controls.pointer(.handle)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(controls.phase, .hovering)
            controls.pointer(.outside)
            XCTAssertEqual(controls.phase, .hidden)
            controls.pointer(.handle)
            try await Task.sleep(for: .milliseconds(320))
            XCTAssertEqual(controls.phase, .hovering, "A second visit needs a fresh dwell")
            controls.pointer(.handle)
            try await Task.sleep(for: .milliseconds(260))
            XCTAssertTrue(controls.revealed, "Motion within the grip must not restart dwell")
            controls.pointer(.outside)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(controls.revealed)
            try await Task.sleep(for: .milliseconds(230))
            XCTAssertFalse(controls.revealed)
        }
    }

    func testPointerDownAndRemoteDragCannotArmOrCompleteHover() async throws {
        let fixture = await PointerFixture.make()
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown,
                     .leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
            try fixture.send()
            XCTAssertEqual(fixture.controls.phase, .hovering)
            try fixture.send(type)
            XCTAssertEqual(fixture.controls.phase, .hidden)
        }
        try fixture.send(.leftMouseDragged)
        try fixture.send(buttons: 1)
        try await Task.sleep(for: .milliseconds(110))
        XCTAssertEqual(fixture.controls.phase, .hidden)
    }

    func testFocusGeometryAndTeardownCancelPendingHover() async throws {
        let fixture = await PointerFixture.make()
        let controls = fixture.controls
        for name in [NSWindow.didResignKeyNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didResizeNotification, NSWindow.willEnterFullScreenNotification] {
            try fixture.send()
            XCTAssertEqual(controls.phase, .hovering)
            NotificationCenter.default.post(name: name, object: fixture.window)
            XCTAssertEqual(controls.phase, .hidden)
        }
        try fixture.send()
        XCTAssertEqual(controls.phase, .hidden)
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: fixture.window)
        try fixture.send()
        XCTAssertEqual(controls.phase, .hovering)
        controls.setActive(false)
        try fixture.send()
        try await Task.sleep(for: .milliseconds(110))
        XCTAssertEqual(controls.phase, .hidden)
        controls.setActive(true)
        try fixture.send()
        XCTAssertEqual(controls.phase, .hovering)
        fixture.observer.removeFromSuperview()
        try await Task.sleep(for: .milliseconds(110))
        XCTAssertEqual(controls.phase, .hidden)
    }

    func testHandleClickRevealsOnReleaseButFullscreenDragNeverReveals() async throws {
        let fixture = await PointerFixture.make()
        fixture.controls.update(fullScreen: true, inset: 34)
        try fixture.send()
        fixture.grip.mouseDown(with: try fixture.event(.leftMouseDown))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.controls.phase, .hidden)
        fixture.grip.mouseDragged(with: try fixture.event(.leftMouseDragged, x: 405))
        fixture.grip.mouseUp(with: try fixture.event(.leftMouseUp))
        XCTAssertFalse(fixture.controls.revealed)
        fixture.grip.mouseDown(with: try fixture.event(.leftMouseDown))
        fixture.grip.mouseUp(with: try fixture.event(.leftMouseUp))
        XCTAssertTrue(fixture.controls.revealed)
        XCTAssertFalse(fixture.window.isVisible)
    }

    func testWindowDragUsesOriginalPressAndSuppressesHoverAndClick() async throws {
        let fixture = await PointerFixture.make()
        try fixture.send()
        let press = try fixture.event(.leftMouseDown)
        fixture.grip.mouseDown(with: press)
        fixture.grip.mouseDragged(with: try fixture.event(.leftMouseDragged, x: 401))
        XCTAssertNil(fixture.dragPress)
        fixture.grip.mouseDragged(with: try fixture.event(.leftMouseDragged, x: 405))
        XCTAssertTrue(fixture.dragPress === press)
        fixture.grip.mouseUp(with: try fixture.event(.leftMouseUp))
        try await Task.sleep(for: .milliseconds(110))
        XCTAssertEqual(fixture.controls.phase, .hidden)
        XCTAssertFalse(fixture.window.isVisible)
    }

    func testFocusKeepsKeyboardActionsAvailableUntilFocusLeaves() async throws {
        let controls = StreamControls(grace: .milliseconds(15))
        controls.hold(.focus, true)
        controls.reveal()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(controls.revealed)
        controls.hold(.focus, false)
        try await Task.sleep(for: .milliseconds(60))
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
        controls.reveal()
        controls.hold(.menu, true)
        controls.pointer(.outside)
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
        controls.reveal()
        controls.pointer(.outside)
        controls.pointer(.controls)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(controls.revealed)
        controls.hold(.popover, true)
        controls.update(fullScreen: false, inset: 36)
        controls.update(fullScreen: true, inset: 36)
        XCTAssertFalse(controls.revealed)
        controls.reveal()
        controls.pointer(.outside)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(controls.revealed)
    }

    func testClipboardPopoverKeepsOverlayDuringFocusChangeThenDismisses() async throws {
        let controls = StreamControls(grace: .milliseconds(15))
        controls.update(fullScreen: false, inset: 0)
        controls.reveal()
        controls.pointer(.controls)
        controls.hold(.popover, true)
        controls.pointer(.outside)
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
        controls.reveal()
        controls.hold(.popover, true)
        controls.hold(.sharpening, true)
        controls.pointer(.outside)
        controls.hold(.popover, false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(controls.revealed)
        controls.hold(.sharpening, false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(controls.revealed)
    }

    func testCameraInsetUsesRealGripAndRouteToToolbar() async throws {
        let fixture = await PointerFixture.make()
        let controls = fixture.controls
        controls.update(fullScreen: true, inset: 38)
        XCTAssertEqual(controls.topInset, 38)
        fixture.grip.frame.origin.y -= 38
        for y: CGFloat in [1, 37, 59, 68] {
            try fixture.send(y: y)
            XCTAssertEqual(controls.phase, .hidden)
        }
        try fixture.send(y: 41)
        XCTAssertEqual(controls.phase, .hovering)
        try await Task.sleep(for: .milliseconds(110))
        XCTAssertTrue(controls.revealed)
        let bar = ControlBackdrop.Backdrop(controls: controls, handle: false)
        bar.frame = CGRect(x: 242, y: 430, width: 316, height: 32)
        fixture.window.contentView?.addSubview(bar)
        for point in [CGPoint(x: 400, y: 59), CGPoint(x: 248, y: 54), CGPoint(x: 551, y: 64)] {
            try fixture.send(x: point.x, y: point.y)
            try await Task.sleep(for: .milliseconds(75))
            XCTAssertTrue(controls.revealed)
        }
        try fixture.send(y: 126)
        try await Task.sleep(for: .milliseconds(75))
        XCTAssertFalse(controls.revealed)
        controls.update(fullScreen: true, inset: 0)
        XCTAssertEqual(controls.topInset, 0)
    }
}

/// Only the key-window query is simulated. The window stays offscreen and
/// AppKit converts the actual backing views' bounds into window coordinates.
@MainActor
private final class PointerFixture {
    private final class Window: NSWindow {
        override var isKeyWindow: Bool { true }
        var dragPress: NSEvent?
        override func performDrag(with event: NSEvent) { dragPress = event }
    }

    var dragPress: NSEvent? { (window as? Window)?.dragPress }
    let controls: StreamControls
    let observer: StreamWindowObserver.Observer
    let window: NSWindow
    let grip: ControlBackdrop.Backdrop

    static func make() async -> PointerFixture {
        let fixture = PointerFixture()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        return fixture
    }

    private init() {
        _ = NSApplication.shared
        controls = StreamControls(dwell: .milliseconds(60), grace: .milliseconds(25))
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
        window = Window(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        observer = StreamWindowObserver.Observer(controls: controls)
        observer.frame = bounds
        window.contentView?.addSubview(observer)
        grip = ControlBackdrop.Backdrop(controls: controls, handle: true)
        grip.frame = CGRect(x: 368, y: 480, width: 64, height: 20)
        window.contentView?.addSubview(grip)
    }

    func event(_ type: NSEvent.EventType, x: CGFloat = 400, y: CGFloat = 6) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: CGPoint(x: x, y: 500 - y), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
    }

    func send(_ type: NSEvent.EventType = .mouseMoved, x: CGFloat = 400, y: CGFloat = 6, buttons: Int = 0) throws {
        observer.observe(try event(type, x: x, y: y), buttons: buttons)
    }
}
