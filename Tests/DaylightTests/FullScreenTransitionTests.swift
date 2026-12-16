import AppKit
import XCTest
@testable import Daylight

/// AppKit owns real aspect, increment and frame setters. Simulate only
/// the Space lifecycle so no window is shown and no real Space changes.
@MainActor
private final class TransitionWindow: NSWindow {
    var insideSpace = false
    var recording = false
    var changes = 0
    var simulateVisible = false
    var toggleRequests = 0

    override var isVisible: Bool { simulateVisible || super.isVisible }

    override func toggleFullScreen(_ sender: Any?) {
        // Never enter a real Space, even if the test accidentally issues
        // a duplicate request.
        toggleRequests += 1
    }

    override var styleMask: NSWindow.StyleMask {
        get { insideSpace ? super.styleMask.union(.fullScreen) : super.styleMask }
        set { super.styleMask = newValue }
    }

    override var contentAspectRatio: CGSize {
        get { super.contentAspectRatio }
        set {
            if recording {
                XCTAssertGreaterThan(newValue.width, 0)
                XCTAssertGreaterThan(newValue.height, 0)
                changes += 1
            }
            super.contentAspectRatio = newValue
        }
    }

    override func setFrame(_ frame: NSRect, display flag: Bool) {
        if recording {
            XCTAssertTrue(frame.origin.x.isFinite && frame.origin.y.isFinite)
            XCTAssertTrue(frame.width.isFinite && frame.height.isFinite)
            XCTAssertGreaterThan(frame.width, 0)
            XCTAssertGreaterThan(frame.height, 0)
            changes += 1
        }
        super.setFrame(frame, display: flag)
    }

    func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: self)
    }
}

@MainActor
final class FullScreenTransitionTests: XCTestCase {
    private let wide = CGSize(width: 1920, height: 1080)
    private let standard = CGSize(width: 1024, height: 768)

    private func makeWindow() throws -> TransitionWindow {
        _ = NSApplication.shared
        let bounds = try XCTUnwrap(NSScreen.main).visibleFrame
        let window = TransitionWindow(contentRect: CGRect(x: bounds.minX + 10, y: bounds.minY + 10,
                                                          width: min(800, bounds.width - 20),
                                                          height: min(520, bounds.height - 20)),
                                      styleMask: [.titled, .resizable, .closable, .fullSizeContentView],
                                      backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.recording = true
        XCTAssertFalse(window.isVisible)
        return window
    }

    private func drain() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func checkUnlocked(_ window: TransitionWindow) {
        XCTAssertEqual(window.contentAspectRatio, .zero)
        XCTAssertEqual(window.aspectRatio, .zero)
        // Checking only the aspect getters misses the 0.9.4 regression.
        XCTAssertEqual(window.resizeIncrements, CGSize(width: 1, height: 1))
        XCTAssertEqual(window.contentResizeIncrements, CGSize(width: 1, height: 1))
    }

    func testToolbarDefersAndCoalescesClicksAndCancelsOnDisconnect() async throws {
        let window = try makeWindow()
        let sizing = StreamSizing()
        sizing.receive(wide, in: window)
        window.simulateVisible = true
        sizing.toggleFullScreen(in: window)
        sizing.toggleFullScreen(in: window)
        XCTAssertEqual(window.toggleRequests, 0)
        await drain()
        XCTAssertEqual(window.toggleRequests, 1)
        window.post(NSWindow.willEnterFullScreenNotification)
        sizing.toggleFullScreen(in: window)
        await drain()
        XCTAssertEqual(window.toggleRequests, 1)
        window.post(NSWindow.didEnterFullScreenNotification)
        sizing.toggleFullScreen(in: window)
        sizing.end()
        await drain()
        XCTAssertEqual(window.toggleRequests, 1)
        window.simulateVisible = false
        window.post(NSWindow.willExitFullScreenNotification)
        window.post(NSWindow.didExitFullScreenNotification)
        await drain()
        checkUnlocked(window)
        XCTAssertFalse(window.isVisible)
    }

    func testExitWaitsForAppKitAndRestoresTheLatestPictureAcrossRepeatedCycles() async throws {
        let window = try makeWindow()
        let initial = window.frame
        let sizing = StreamSizing()
        sizing.receive(wide, in: window)
        for next in [standard, wide, standard] {
            let prior = window.frame
            window.post(NSWindow.willEnterFullScreenNotification)
            checkUnlocked(window)
            window.insideSpace = true
            window.post(NSWindow.didEnterFullScreenNotification)
            sizing.receive(next, in: window)
            window.post(NSWindow.willExitFullScreenNotification)
            checkUnlocked(window)
            for delta in [45.0, 20.0, 0.0] {
                let step = prior.insetBy(dx: delta, dy: delta)
                window.setFrame(step, display: false)
                let before = window.changes
                window.post(NSWindow.didChangeScreenNotification)
                window.post(NSWindow.didChangeBackingPropertiesNotification)
                XCTAssertEqual(window.changes, before)
            }
            let before = window.changes
            window.post(NSWindow.didExitFullScreenNotification)
            window.insideSpace = false
            window.post(NSWindow.didEndLiveResizeNotification)
            XCTAssertEqual(window.changes, before)
            await drain()
            XCTAssertEqual(window.contentAspectRatio, next)
            let content = window.contentRect(forFrameRect: window.frame)
            XCTAssertEqual(content.height, content.width * next.height / next.width, accuracy: 1)
        }
        sizing.end()
        checkUnlocked(window)
        XCTAssertEqual(window.frame, initial)
        XCTAssertFalse(window.isVisible)
    }

    func testDisconnectDefersPickerRestoreThroughoutAnimation() async throws {
        for point in 0...3 {
            let window = try makeWindow()
            let sizing = StreamSizing()
            window.contentResizeIncrements = CGSize(width: 4, height: 7)
            let picker = window.frame
            sizing.savePicker(window)
            sizing.receive(wide, in: window)
            let fitted = window.frame
            window.post(NSWindow.willEnterFullScreenNotification)
            if point == 0 { sizing.end() }
            window.insideSpace = true
            window.post(NSWindow.didEnterFullScreenNotification)
            if point == 1 { sizing.end() }
            window.post(NSWindow.willExitFullScreenNotification)
            if point == 2 { sizing.end() }
            window.insideSpace = false
            window.post(NSWindow.didExitFullScreenNotification)
            if point == 3 { sizing.end() }
            XCTAssertEqual(window.frame, fitted)
            await drain()
            XCTAssertEqual(window.contentResizeIncrements, CGSize(width: 4, height: 7))
            XCTAssertEqual(window.frame, picker)
            XCTAssertFalse(window.isVisible)
        }
    }

    func testReentryAndCloseCancelStaleExitWork() async throws {
        let window = try makeWindow()
        let sizing = StreamSizing()
        window.aspectRatio = CGSize(width: 5, height: 4)
        sizing.savePicker(window)
        sizing.receive(wide, in: window)
        window.post(NSWindow.willEnterFullScreenNotification)
        checkUnlocked(window)
        window.post(NSWindow.didEnterFullScreenNotification)
        window.post(NSWindow.willExitFullScreenNotification)
        window.post(NSWindow.didExitFullScreenNotification)
        window.post(NSWindow.willEnterFullScreenNotification)
        await drain()
        checkUnlocked(window)
        window.post(NSWindow.didEnterFullScreenNotification)
        window.post(NSWindow.willExitFullScreenNotification)
        window.post(NSWindow.didExitFullScreenNotification)
        await drain()
        XCTAssertEqual(window.contentAspectRatio, wide)
        sizing.end()
        XCTAssertEqual(window.aspectRatio, CGSize(width: 5, height: 4))

        sizing.receive(standard, in: window)
        window.post(NSWindow.willEnterFullScreenNotification)
        window.post(NSWindow.didEnterFullScreenNotification)
        window.post(NSWindow.willExitFullScreenNotification)
        window.post(NSWindow.didExitFullScreenNotification)
        window.post(NSWindow.willCloseNotification)
        let changes = window.changes
        await drain()
        XCTAssertEqual(window.changes, changes)
        XCTAssertFalse(window.isVisible)
    }

    func testInvalidDimensionsNeverReachAppKit() throws {
        let window = try makeWindow()
        let sizing = StreamSizing()
        let start = window.changes
        for bad: CGFloat in [0, -.infinity, .infinity, .nan, -.ulpOfOne] {
            sizing.receive(CGSize(width: 1920, height: bad), in: window)
            XCTAssertNil(VideoWindowFit(video: wide, width: bad, available: standard, scale: 2))
            XCTAssertNil(VideoWindowFit(video: wide, width: 720, available: standard, scale: bad))
        }
        XCTAssertEqual(window.changes, start)
    }
}
