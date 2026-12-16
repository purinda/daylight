import AppKit
import SwiftUI

/// Windowed and fullscreen sessions share the same overlay. It reserves no video space.
@MainActor
final class StreamControls: ObservableObject {
    enum Hold: Hashable { case menu, sheet, popover, sharpening, handle }
    static let height: CGFloat = 32
    static let edge: CGFloat = 4
    static let handleWidth: CGFloat = 64
    nonisolated static let minimumWidth: CGFloat = 490
    // Leave the centre grip clear even with the Terminal label and SSH warning.
    static let compactBelow: CGFloat = 800
    @Published private(set) var fullScreen = false
    @Published private(set) var revealed = false
    @Published private(set) var topInset: CGFloat = 0
    @Published private(set) var handleInset: CGFloat = 0
    private var holds: Set<Hold> = []
    private var nearTop = false
    private var hideTask: Task<Void, Never>?
    private let grace: Duration

    init(grace: Duration = .milliseconds(450)) {
        self.grace = grace
    }

    func update(fullScreen: Bool, inset: CGFloat, handleInset: CGFloat = 0) {
        if self.fullScreen != fullScreen {
            hideTask?.cancel()
            hideTask = nil
            nearTop = false
            holds.removeAll()
            revealed = false
            self.fullScreen = fullScreen
        }
        let offset = fullScreen ? inset : 0
        if topInset != offset { topInset = offset }
        let handle = fullScreen ? handleInset : 0
        if self.handleInset != handle { self.handleInset = handle }
    }

    func reveal() {
        if !revealed { revealed = true }
        scheduleHide()
    }

    func pointer(distance: CGFloat?) {
        // Keep the entire route from the handle to the offset bar active.
        // The fullscreen trigger must also reach below the native menu bar.
        let edge = fullScreen ? max(38, topInset + 10) : Self.edge
        let threshold = revealed ? topInset + Self.height + 14 : edge
        let inside = distance.map { $0 >= 0 && $0 <= threshold } ?? false
        guard nearTop != inside else { return }
        nearTop = inside
        if inside { reveal() } else { scheduleHide() }
    }

    func hold(_ reason: Hold, _ active: Bool) {
        if active { holds.insert(reason) } else { holds.remove(reason) }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard revealed && !nearTop && holds.isEmpty else { return }
        hideTask = Task { [weak self, grace] in
            do { try await Task.sleep(for: grace) } catch { return }
            self?.revealed = false
        }
    }
}

/// Observe the existing window without replacing SwiftUI's delegate or taking first responder.
struct StreamWindowObserver: NSViewRepresentable {
    @ObservedObject var controls: StreamControls

    func makeNSView(context: Context) -> Observer { Observer(controls: controls) }
    func updateNSView(_ nsView: Observer, context: Context) { nsView.syncButtons() }

    final class Observer: NSView {
        let controls: StreamControls
        private var hiddenButtons: [NSButton] = []
        private var menuDepth = 0
        private var mouseMonitor: Any?
        private var restoreMouseMoves = false

        init(controls: StreamControls) {
            self.controls = controls
            super.init(frame: .zero)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [
                .activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited
            ], owner: self, userInfo: nil))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow {
                NotificationCenter.default.removeObserver(self)
                if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
                mouseMonitor = nil
                if restoreMouseMoves { window?.acceptsMouseMovedEvents = false }
                restoreMouseMoves = false
                restoreButtons()
                menuDepth = 0
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            restoreMouseMoves = !window.acceptsMouseMovedEvents
            window.acceptsMouseMovedEvents = true
            // The video and its tracking area can own mouse movement. Observe
            // this window before dispatch and always return the original event.
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                if let self, let window = self.window, event.window === window, window.isKeyWindow {
                    self.mouseMoved(with: event)
                }
                return event
            }
            let center = NotificationCenter.default
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                         NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification,
                         NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
                         NSWindow.didResignKeyNotification] {
                center.addObserver(self, selector: #selector(changed), name: name, object: window)
            }
            for name in [NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
                center.addObserver(self, selector: #selector(changed), name: name, object: nil)
            }
            DispatchQueue.main.async { [weak self] in self?.synchronize() }
        }

        private func synchronize() {
            guard let window else { return }
            let screen = window.screen
            let safe = screen?.safeAreaInsets.top ?? 0
            // Some Spaces already place the window below the camera housing.
            let gap = max(0, (screen?.frame.maxY ?? window.frame.maxY) - window.frame.maxY)
            let handle = max(0, safe - gap)
            controls.update(fullScreen: window.styleMask.contains(.fullScreen),
                            inset: max(34, handle + 22), handleInset: handle)
            syncButtons()
        }

        func syncButtons() {
            guard let window else { return }
            if controls.revealed && !controls.fullScreen {
                restoreButtons()
            } else {
                for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    if let button = window.standardWindowButton(kind), !button.isHidden {
                        button.isHidden = true
                        if !hiddenButtons.contains(button) { hiddenButtons.append(button) }
                    }
                }
            }
        }

        private func restoreButtons() {
            hiddenButtons.forEach { $0.isHidden = false }
            hiddenButtons.removeAll()
        }

        @objc private func changed(_ note: Notification) {
            switch note.name {
            case NSWindow.willBeginSheetNotification:
                controls.hold(.sheet, true)
            case NSWindow.didEndSheetNotification:
                controls.hold(.sheet, false)
            case NSMenu.didBeginTrackingNotification:
                menuDepth += 1
                controls.hold(.menu, true)
            case NSMenu.didEndTrackingNotification:
                menuDepth = max(0, menuDepth - 1)
                if menuDepth == 0 { controls.hold(.menu, false) }
            case NSWindow.didResignKeyNotification:
                controls.pointer(distance: nil)
            default:
                controls.pointer(distance: nil)
                synchronize()
            }
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseMoved(with event: NSEvent) {
            controls.pointer(distance: convert(event.locationInWindow, from: nil).y)
        }
        override func mouseExited(with event: NSEvent) { controls.pointer(distance: nil) }
    }
}

/// Avoid starting a native window drag on small movements during a click.
struct HandleGesture {
    enum Action { case none, move, expand }
    private var origin: CGPoint?
    mutating func begin(at point: CGPoint) { origin = point }

    mutating func drag(to point: CGPoint, fullScreen: Bool) -> Action {
        guard let origin, hypot(point.x - origin.x, point.y - origin.y) >= 3 else { return .none }
        self.origin = nil
        return fullScreen ? .none : .move
    }

    mutating func end() -> Action {
        defer { origin = nil }
        return origin == nil ? .none : .expand
    }
}

/// The only hit target when collapsed is the small grab handle.
struct ControlBackdrop: NSViewRepresentable {
    let controls: StreamControls
    var handle = false

    func makeNSView(context: Context) -> Backdrop { Backdrop(controls: controls, handle: handle) }
    func updateNSView(_ nsView: Backdrop, context: Context) {}

    final class Backdrop: NSView {
        private let controls: StreamControls
        private let handle: Bool
        private var gesture = HandleGesture()
        private var press: NSEvent?

        init(controls: StreamControls, handle: Bool) {
            self.controls = controls
            self.handle = handle
            super.init(frame: .zero)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [
                .activeInKeyWindow, .inVisibleRect, .cursorUpdate, .mouseEnteredAndExited
            ], owner: self, userInfo: nil))
            if handle {
                setAccessibilityElement(true)
                setAccessibilityRole(.button)
                setAccessibilityLabel("Show session controls")
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func accessibilityPerformPress() -> Bool {
            guard handle else { return false }
            controls.reveal()
            return true
        }

        private var cursor: NSCursor { handle && !controls.fullScreen ? .openHand : .arrow }
        override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
        override func cursorUpdate(with event: NSEvent) { cursor.set() }
        override func mouseEntered(with event: NSEvent) {
            cursor.set()
            if handle && controls.fullScreen { controls.pointer(distance: controls.handleInset + 8) }
        }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) {
            press = event
            gesture.begin(at: event.locationInWindow)
            controls.hold(.handle, true)
            if handle && controls.fullScreen { controls.reveal() }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let press, gesture.drag(to: event.locationInWindow, fullScreen: controls.fullScreen) == .move else { return }
            self.press = nil
            // AppKit can consume the mouse-up while performing the native drag.
            controls.hold(.handle, false)
            window?.performDrag(with: press)
            controls.pointer(distance: nil)
        }

        override func mouseUp(with event: NSEvent) {
            press = nil
            controls.hold(.handle, false)
            if gesture.end() == .expand && handle {
                controls.reveal()
                controls.pointer(distance: convert(event.locationInWindow, from: nil).y)
            }
        }

        override func rightMouseDown(with event: NSEvent) {}
        override func otherMouseDown(with event: NSEvent) {}
        override func scrollWheel(with event: NSEvent) {}
    }
}
