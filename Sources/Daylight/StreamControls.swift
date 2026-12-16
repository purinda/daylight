import AppKit
import SwiftUI

/// Windowed and fullscreen sessions share the same overlay. It reserves no video space.
@MainActor
final class StreamControls: ObservableObject {
    enum Hold: Hashable { case menu, sheet, popover, sharpening, handle }
    enum Phase { case hidden, hovering, revealed }
    enum Target { case outside, handle, controls }
    static let height: CGFloat = 32
    static let handleHeight: CGFloat = 20
    static let handleWidth: CGFloat = 64
    nonisolated static let minimumWidth: CGFloat = 490
    // Leave the centre grip clear even with the Terminal label and SSH warning.
    static let compactBelow: CGFloat = 800
    @Published private(set) var fullScreen = false
    @Published private(set) var phase = Phase.hidden
    var revealed: Bool { phase == .revealed }
    @Published private(set) var topInset: CGFloat = 0
    @Published private(set) var handleInset: CGFloat = 0
    private var holds: Set<Hold> = []
    fileprivate let targets = StreamControlTargets()
    private var active = true
    private var target = Target.outside
    private var pending: Task<Void, Never>?
    private let dwell: Duration
    private let grace: Duration

    init(dwell: Duration = .milliseconds(500), grace: Duration = .milliseconds(450)) {
        self.dwell = dwell
        self.grace = grace
    }

    func setActive(_ active: Bool) {
        self.active = active
        if !active { reset() }
    }

    func update(fullScreen: Bool, inset: CGFloat, handleInset: CGFloat = 0) {
        let offset = fullScreen ? inset : 0
        let handle = fullScreen ? handleInset : 0
        guard self.fullScreen != fullScreen || topInset != offset || self.handleInset != handle else { return }
        reset()
        self.fullScreen = fullScreen
        topInset = offset
        self.handleInset = handle
    }

    func reset() {
        pending?.cancel()
        target = .outside
        holds.removeAll()
        if phase != .hidden { phase = .hidden }
    }

    /// Explicit activation (click or accessibility press) bypasses dwell.
    func reveal() {
        guard active else { return }
        if !revealed { phase = .revealed }
        scheduleHide()
    }

    func pointer(_ next: Target) {
        guard active, target != next else { return }
        target = next
        if revealed {
            scheduleHide()
        } else if next == .handle && holds.isEmpty {
            phase = .hovering
            pending = Task { [weak self, dwell] in
                do { try await Task.sleep(for: dwell) } catch { return }
                guard !Task.isCancelled else { return }
                self?.reveal()
            }
        } else if phase == .hovering {
            pending?.cancel()
            phase = .hidden
        }
    }

    func hold(_ reason: Hold, _ active: Bool) {
        if active { holds.insert(reason) } else { holds.remove(reason) }
        if revealed { scheduleHide() }
        else if active { pointer(.outside) }
    }

    fileprivate var handlePressed: Bool { holds.contains(.handle) }

    private func scheduleHide() {
        pending?.cancel()
        guard target == .outside && holds.isEmpty else { return }
        pending = Task { [weak self, grace] in
            do { try await Task.sleep(for: grace) } catch { return }
            guard !Task.isCancelled else { return }
            self?.phase = .hidden
        }
    }
}

/// AppKit owns the final positions, including safe-area offsets and pixel rounding.
/// Register the real backdrops weakly so a detached view cannot activate the overlay.
@MainActor
private final class StreamControlTargets {
    weak var handle: NSView?
    weak var toolbar: NSView?

    func target(at point: NSPoint, in window: NSWindow, revealed: Bool) -> StreamControls.Target {
        guard let handle, handle.window === window, !handle.isHiddenOrHasHiddenAncestor else { return .outside }
        let grip = handle.convert(handle.bounds, to: nil)
        if NSMouseInRect(point, grip, false) { return .handle }
        guard revealed, let toolbar, toolbar.window === window else { return .outside }
        // The existing fullscreen bar can be below the grip. Keep that route
        // and the native window buttons available only after activation.
        let bar = toolbar.convert(toolbar.bounds, to: nil)
        var route = grip.union(bar)
        if route.contains(point) { return .controls }
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = window.standardWindowButton(kind), !button.isHidden {
                route = route.union(button.convert(button.bounds, to: nil))
            }
        }
        return route.contains(point) ? .controls : .outside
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
        private var transitioning = false
        private var restoreMouseMoves = false

        init(controls: StreamControls) {
            self.controls = controls
            super.init(frame: .zero)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [
                .activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited
            ], owner: self, userInfo: nil))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow {
                NotificationCenter.default.removeObserver(self)
                NSWorkspace.shared.notificationCenter.removeObserver(self)
                if window != nil { controls.reset() }
                transitioning = false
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
            let events: NSEvent.EventTypeMask = [
                .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged
            ]
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                self?.observe(event, buttons: NSEvent.pressedMouseButtons)
                return event
            }
            let center = NotificationCenter.default
            for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification,
                         NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                         NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification,
                         NSWindow.willCloseNotification, NSWindow.didResizeNotification,
                         NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
                         NSWindow.didResignKeyNotification] {
                center.addObserver(self, selector: #selector(changed), name: name, object: window)
            }
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(changed), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
            )
            for name in [NSApplication.didResignActiveNotification, NSMenu.didBeginTrackingNotification,
                         NSMenu.didEndTrackingNotification] {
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
            case NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification:
                controls.pointer(.outside)
                controls.hold(.handle, false)
            case NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification,
                 NSWindow.willCloseNotification:
                transitioning = true
                controls.reset()
            case NSWindow.didResizeNotification:
                controls.pointer(.outside)
            case NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification:
                transitioning = false
                synchronize()
            default:
                controls.pointer(.outside)
                synchronize()
            }
        }

        func observe(_ event: NSEvent, buttons: Int) {
            guard let window, event.window === window else { return }
            // A press can keep an existing toolbar open, but only unpressed
            // motion can start a dwell. Drag events still go to the desktop.
            let hovering = event.type == .mouseMoved && buttons == 0
            guard window.isKeyWindow, !transitioning, hovering || controls.revealed else {
                controls.pointer(.outside)
                return
            }
            controls.pointer(controls.targets.target(at: event.locationInWindow, in: window, revealed: controls.revealed))
        }

        override func mouseExited(with event: NSEvent) { controls.pointer(.outside) }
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
                controls.targets.handle = self
                setAccessibilityElement(true)
                setAccessibilityRole(.button)
                setAccessibilityLabel("Show session controls")
            } else {
                controls.targets.toolbar = self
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
        override func mouseEntered(with event: NSEvent) { cursor.set() }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) {
            press = event
            gesture.begin(at: event.locationInWindow)
            controls.hold(.handle, true)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let press, controls.handlePressed,
                  gesture.drag(to: event.locationInWindow, fullScreen: controls.fullScreen) == .move else { return }
            self.press = nil
            // AppKit can consume the mouse-up while performing the native drag.
            controls.hold(.handle, false)
            window?.performDrag(with: press)
            controls.pointer(.outside)
        }

        override func mouseUp(with event: NSEvent) {
            guard press != nil else { return }
            press = nil
            guard controls.handlePressed else { return }
            controls.hold(.handle, false)
            _ = gesture.drag(to: event.locationInWindow, fullScreen: controls.fullScreen)
            if gesture.end() == .expand && handle {
                controls.reveal()
                if bounds.contains(convert(event.locationInWindow, from: nil)) { controls.pointer(.handle) }
            }
        }

        override func rightMouseDown(with event: NSEvent) {}
        override func otherMouseDown(with event: NSEvent) {}
        override func scrollWheel(with event: NSEvent) {}
    }
}
