import AppKit
import os

/// Only the media queue creates input. Pause it while the operator is
/// answering a sheet, including a file panel that may be hosted by macOS.
final class HostInputGate: Sendable {
    private let blocked = OSAllocatedUnfairLock(initialState: true)

    var paused: Bool {
        get { blocked.withLock { $0 } }
        set { blocked.withLock { $0 = newValue } }
    }

    // Tag the private source so a remote click or shortcut delivered to
    // Daylight itself cannot act as a local approval.
    static let marker: Int64 = 0x4441_594C_4947_4854

    static func isRemote(_ event: CGEvent?) -> Bool {
        event?.getIntegerValueField(.eventSourceUserData) == marker
    }
}

@MainActor
final class HostLocalControls: NSObject {
    private var monitor: Any?
    private var gate: HostInputGate?

    func begin() -> HostInputGate? {
        end()
        let events: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged, .scrollWheel, .mouseMoved,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        guard let monitor = NSEvent.addLocalMonitorForEvents(matching: events, handler: { event in
            HostInputGate.isRemote(event.cgEvent) ? nil : event
        }) else { return nil }
        self.monitor = monitor
        let gate = HostInputGate()
        self.gate = gate
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willBegin), name: NSWindow.willBeginSheetNotification, object: nil)
        center.addObserver(self, selector: #selector(didEnd), name: NSWindow.didEndSheetNotification, object: nil)
        update()
        return gate
    }

    @objc private func willBegin(_ notification: Notification) { gate?.paused = true }

    @objc private func didEnd(_ notification: Notification) {
        // AppKit clears attachedSheet after delivering the notification.
        DispatchQueue.main.async { [weak self] in self?.update() }
    }

    private func update() {
        gate?.paused = NSApp.windows.contains { $0.attachedSheet != nil }
    }

    func end() {
        gate?.paused = true
        gate = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NotificationCenter.default.removeObserver(self)
    }
}
