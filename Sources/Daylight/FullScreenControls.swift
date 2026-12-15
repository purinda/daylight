import AppKit
import SwiftUI

/// The video keeps the entire fullscreen viewport even when controls are visible.
@MainActor
final class FullScreenControls: ObservableObject {
    enum Hold: Hashable { case menu, sheet, popover }
    static let height: CGFloat = 52
    static let edge: CGFloat = 10
    @Published private(set) var fullScreen = false
    @Published private(set) var revealed = false
    @Published private(set) var topInset: CGFloat = 36
    private var holds: Set<Hold> = []
    private var nearTop = false
    private var hideTask: Task<Void, Never>?
    private let grace: Duration

    var reservedHeight: CGFloat { fullScreen ? 0 : Self.height + 1 }

    init(grace: Duration = .milliseconds(400)) {
        self.grace = grace
    }

    func update(fullScreen: Bool, inset: CGFloat) {
        if self.fullScreen != fullScreen {
            hideTask?.cancel()
            hideTask = nil
            nearTop = false
            holds.removeAll()
            revealed = false
            self.fullScreen = fullScreen
        }
        if topInset != inset { topInset = inset }
    }

    func pointer(distance: CGFloat?) {
        guard fullScreen else { return }
        // Track the edge, gap and controls as one region. Hover exit events
        // on individual controls can be lost when a popover takes focus.
        let threshold = revealed ? topInset + Self.height + 6 : Self.edge
        let inside = distance.map { $0 >= 0 && $0 <= threshold } ?? false
        guard nearTop != inside else { return }
        nearTop = inside
        if inside && !revealed { revealed = true }
        scheduleHide()
    }

    func hold(_ reason: Hold, _ active: Bool) {
        guard fullScreen else { return }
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
    let controls: FullScreenControls

    func makeNSView(context: Context) -> Observer {
        Observer(controls: controls)
    }
    func updateNSView(_ nsView: Observer, context: Context) {}

    final class Observer: NSView {
        let controls: FullScreenControls
        private var hiddenButtons: [NSButton] = []
        private var menuDepth = 0

        init(controls: FullScreenControls) {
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
                restoreButtons()
                menuDepth = 0
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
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
            // A session can also start in an already-fullscreen picker.
            DispatchQueue.main.async { [weak self] in self?.synchronize() }
        }

        private func synchronize() {
            guard let window else { return }
            let full = window.styleMask.contains(.fullScreen)
            let inset = max(36, (window.screen?.safeAreaInsets.top ?? 0) + 6)
            controls.update(fullScreen: full, inset: inset)
            if full {
                for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    if let button = window.standardWindowButton(kind), !button.isHidden {
                        button.isHidden = true
                        hiddenButtons.append(button)
                    }
                }
            } else {
                restoreButtons()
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
            guard controls.fullScreen else { return }
            controls.pointer(distance: convert(event.locationInWindow, from: nil).y)
        }
        override func mouseExited(with event: NSEvent) { controls.pointer(distance: nil) }
    }
}

/// Cover only the visible control strip. Its empty space must never click or scroll Linux.
struct ControlBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> Backdrop { Backdrop() }
    func updateNSView(_ nsView: Backdrop, context: Context) {}

    final class Backdrop: NSView {
        override init(frame: NSRect) {
            super.init(frame: frame)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [
                .activeInKeyWindow, .inVisibleRect, .cursorUpdate, .mouseEnteredAndExited
            ], owner: self, userInfo: nil))
        }
        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
        override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
        override func mouseEntered(with event: NSEvent) { NSCursor.arrow.set() }
        override func mouseDown(with event: NSEvent) {}
        override func rightMouseDown(with event: NSEvent) {}
        override func otherMouseDown(with event: NSEvent) {}
        override func scrollWheel(with event: NSEvent) {}
    }
}
