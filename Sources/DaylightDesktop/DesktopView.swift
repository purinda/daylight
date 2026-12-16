import AppKit
import QuartzCore

/// One view per connection. Only submit(_:) is called by the video worker.
@MainActor
public final class DesktopView: NSView, Sendable {
    private nonisolated let decoder = H264Decoder()
    private let presenter = VideoPresenter()
    private var clock: CADisplayLink?
    private var monitor: Any?
    private var stopped = false
    private var picture = CGSize.zero
    private var viewport: Viewport { Viewport(bounds: bounds, frameSize: picture) }
    private let remote = RemoteInput()
    private let invisibleCursor = NSCursor(
        image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero
    )
    private static let focusNotifications = [
        NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSWindow.willBeginSheetNotification
    ]

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { inputEnabled }
    public var terminalProfile = false
    public var onReleaseInput: (() -> Void)?
    /// Called on plain Command-C (false) or Command-V (true). Return true to
    /// consume the gesture, or false to keep the normal Linux-only shortcut.
    public var onClipboardShortcut: ((Bool) -> Bool)?
    public var frameSize: CGSize { decoder.latest?.size ?? .zero }
    public var presentedFPS: Int { stopped ? 0 : presenter?.fps ?? 0 }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        if let presenter { layer?.addSublayer(presenter.layer) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved],
                                       owner: self, userInfo: nil))
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }

    /// Submit one complete access unit in decode order. Return false to request an IDR.
    public nonisolated func submit(_ annexB: Data) -> Bool {
        decoder.submit(annexB)
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow {
            if window != nil { relinquish() }
            stopObserving()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, !stopped, clock == nil else { return }
        clock = displayLink(target: self, selector: #selector(refresh))
        clock?.add(to: .main, forMode: .common)
        let center = NotificationCenter.default
        for name in Self.focusNotifications {
            center.addObserver(self, selector: #selector(blur), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(blur), name: NSApplication.didResignActiveNotification,
                           object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(blur),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        if inputEnabled { window.makeFirstResponder(self) }
    }

    private func stopObserving() {
        guard clock != nil else { return }
        clock?.invalidate()
        clock = nil
        let center = NotificationCenter.default
        for name in Self.focusNotifications {
            center.removeObserver(self, name: name, object: window)
        }
        center.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
        NSWorkspace.shared.notificationCenter.removeObserver(
            self, name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
    }

    @objc private func refresh(_ sender: CADisplayLink) {
        guard !stopped, let frame = decoder.latest else { return }
        if picture != frame.size {
            picture = frame.size
            resizeVideo()
        }
        presenter?.present(frame)
    }

    public override func layout() {
        super.layout()
        resizeVideo()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resizeVideo()
    }

    private func resizeVideo() {
        guard let video = presenter?.layer else { return }
        let rect = viewport.rect
        let pixels = convertToBacking(rect)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = rect
        video.contentsScale = window?.backingScaleFactor ?? 1
        video.drawableSize = CGSize(width: pixels.width.rounded(), height: pixels.height.rounded())
        CATransaction.commit()
        window?.invalidateCursorRects(for: self)
    }

    public func shutdown() {
        guard !stopped else { return }
        releaseInput()
        stopped = true
        onReleaseInput = nil
        onClipboardShortcut = nil
        stopObserving()
        presenter?.layer.removeFromSuperlayer()
        decoder.shutdown()
        picture = .zero
    }

    public var inputEnabled: Bool {
        get { monitor != nil }
        set {
            guard !stopped, newValue != inputEnabled else { return }
            if newValue {
                remote.beginCapture()
                // Intercept before performKeyEquivalent and menu dispatch. A consumed
                // event must never also trigger a local copy or paste.
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) {
                    [weak self] event in
                    guard let self, self.captures(event) else { return event }
                    switch self.remote.keyboard(event, terminal: self.terminalProfile,
                                                onClipboardShortcut: self.onClipboardShortcut) {
                    case .local: return event
                    case .remote: return nil
                    case .release:
                        self.relinquish()
                        return nil
                    }
                }
                window?.makeFirstResponder(self)
            } else {
                remote.releaseAll()
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            }
            window?.invalidateCursorRects(for: self)
        }
    }

    public func releaseInput() { inputEnabled = false }

    /// Enqueue one complete shortcut in the current profile, bypassing the
    /// gesture callback. A false result must not be retried automatically.
    public func sendClipboardShortcut(paste: Bool) -> Bool {
        guard hasInputFocus else { return false }
        return remote.sendClipboardShortcut(paste: paste, terminal: terminalProfile)
    }

    /// Queue the confirmed text once on the captured stream. Success means
    /// Moonlight accepted the bytes, not that the Linux app inserted them.
    public func sendClipboardText(_ text: String) -> Bool {
        guard hasInputFocus else { return false }
        return remote.sendClipboardText(text)
    }

    private func relinquish() {
        guard inputEnabled else { return }
        releaseInput()
        onReleaseInput?()
    }

    @objc private func blur(_ notification: Notification) { relinquish() }

    public override func resignFirstResponder() -> Bool {
        relinquish()
        return super.resignFirstResponder()
    }

    public override func viewDidHide() {
        relinquish()
        super.viewDidHide()
    }

    private var hasInputFocus: Bool {
        guard inputEnabled, !stopped, let window else { return false }
        return window.isKeyWindow && window.isVisible && window.firstResponder === self &&
            window.attachedSheet == nil && NSApp.isActive && !isHiddenOrHasHiddenAncestor
    }

    private func captures(_ event: NSEvent) -> Bool {
        hasInputFocus && event.window === window
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        if inputEnabled, window?.firstResponder === self, !viewport.rect.isEmpty {
            addCursorRect(viewport.rect, cursor: invisibleCursor)
        }
    }

    private func pointer(_ event: NSEvent) {
        guard captures(event) else { return }
        remote.pointer(event, at: convert(event.locationInWindow, from: nil), in: viewport)
    }

    public override func mouseMoved(with event: NSEvent) { pointer(event) }
    public override func mouseDown(with event: NSEvent) { pointer(event) }
    public override func mouseDragged(with event: NSEvent) { pointer(event) }
    public override func mouseUp(with event: NSEvent) { pointer(event) }
    public override func rightMouseDown(with event: NSEvent) { pointer(event) }
    public override func rightMouseDragged(with event: NSEvent) { pointer(event) }
    public override func rightMouseUp(with event: NSEvent) { pointer(event) }
    public override func otherMouseDown(with event: NSEvent) { pointer(event) }
    public override func otherMouseDragged(with event: NSEvent) { pointer(event) }
    public override func otherMouseUp(with event: NSEvent) { pointer(event) }
    public override func scrollWheel(with event: NSEvent) { pointer(event) }
}
