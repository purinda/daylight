import AppKit
import SwiftUI

/// Capture the picker's actual size constraints before SwiftUI replaces it.
struct PickerWindowSnapshot: NSViewRepresentable {
    let sizing: StreamSizing
    let launching: Bool

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        if launching, let window = view.window { sizing.savePicker(window) }
    }
}

/// Frame dimensions are pixels. All window and screen sizes are points.
struct VideoWindowFit {
    let size: CGSize
    let minimum: CGSize
    let maximum: CGSize

    init?(video: CGSize, width: CGFloat, available: CGSize, scale: CGFloat) {
        guard video.width > 0, video.height > 0, video.width.isFinite, video.height.isFinite,
              available.width > 0, available.height > 0, scale > 0 else { return nil }
        let ratio = video.width / video.height
        guard ratio.isFinite, ratio > 0 else { return nil }
        // Round only at the backing-pixel boundary. Preserve the user's chosen
        // width unless the entire picture would not fit on this display.
        let limit = min(available.width, available.height * ratio)
        // Very tall desktops still need a useful range on a short display.
        let widthFloor = ratio < 1 ? 300 : StreamControls.minimumWidth
        let lower = min(limit * 0.8, max(widthFloor, 180 * ratio))
        func fit(_ value: CGFloat) -> CGSize {
            CGSize(width: floor(value * scale) / scale, height: floor(value / ratio * scale) / scale)
        }
        maximum = fit(limit)
        minimum = fit(lower)
        size = fit(min(limit, max(lower, width)))
    }

    static func place(_ frame: CGRect, in screen: CGRect) -> CGRect {
        var result = frame
        result.origin.x = max(screen.minX, min(frame.minX, screen.maxX - frame.width))
        result.origin.y = max(screen.minY, min(frame.minY, screen.maxY - frame.height))
        return result
    }
}

/// Kept by the picker so a disconnect in a fullscreen Space can restore
/// the original window on the subsequent native fullscreen exit.
@MainActor
final class StreamSizing: NSObject, ObservableObject {
    @MainActor private struct Original {
        let frame: CGRect
        let aspect: CGSize
        let contentAspect: CGSize
        let increments: CGSize
        let minimum: CGSize
        let maximum: CGSize

        init(_ window: NSWindow) {
            frame = window.frame
            aspect = window.aspectRatio
            contentAspect = window.contentAspectRatio
            increments = window.resizeIncrements
            minimum = window.contentMinSize
            maximum = window.contentMaxSize
        }
        func restoreConstraints(_ window: NSWindow) {
            window.contentAspectRatio = .zero
            window.contentMaxSize = maximum
            window.contentMinSize = minimum
            if aspect != .zero { window.aspectRatio = aspect }
            else if contentAspect != .zero { window.contentAspectRatio = contentAspect }
            else { window.resizeIncrements = increments }
        }
    }

    @Published private(set) var minimum = CGSize(width: StreamControls.minimumWidth, height: 310)
    private weak var window: NSWindow?
    private weak var pickerWindow: NSWindow?
    private var picker: Original?
    private var original: Original?
    private var video = CGSize.zero
    private var transitioning = false
    private var active = false
    private var applying = false

    func savePicker(_ window: NSWindow) {
        pickerWindow = window
        picker = window.styleMask.contains(.fullScreen) ? nil : Original(window)
    }

    func receive(_ size: CGSize, in window: NSWindow) {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return }
        if self.window !== window {
            detach()
            self.window = window
            if pickerWindow === window { original = picker }
            picker = nil
            for name in [NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
                         NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification,
                         NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification,
                         NSWindow.didEndLiveResizeNotification, NSWindow.willCloseNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(changed), name: name, object: window)
            }
        }
        active = true
        guard video != size else { return }
        video = size
        fit()
    }

    @objc private func changed(_ notification: Notification) {
        switch notification.name {
        case NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification:
            transitioning = true
            // Allow AppKit to choose the full display size. Do not impose
            // the picker's potentially larger minimum on a small stream.
            if let window, let original {
                window.contentAspectRatio = .zero
                window.contentMaxSize = original.maximum
            }
        case NSWindow.didEnterFullScreenNotification:
            transitioning = false
        case NSWindow.didExitFullScreenNotification:
            transitioning = false
            if active { fit() } else { end() }
        case NSWindow.willCloseNotification:
            if let window { original?.restoreConstraints(window) }
            detach()
        default:
            fit()
        }
    }

    private func fit() {
        guard active, let window, !applying, !transitioning, !window.inLiveResize,
              !window.styleMask.contains(.fullScreen), let screen = window.screen ?? NSScreen.main else { return }
        applying = true
        defer { applying = false }
        let bounds = screen.visibleFrame
        let available = window.contentRect(forFrameRect: bounds).size
        var content = window.contentRect(forFrameRect: window.frame)
        guard let fit = VideoWindowFit(video: video, width: content.width, available: available,
                                       scale: window.backingScaleFactor) else { return }
        if original == nil { original = Original(window) }
        // In fullSizeContentView the title area belongs to video. AppKit's
        // content rect also covers titled windows with a separate title bar.
        let center = CGPoint(x: content.midX, y: content.midY)
        content.size = fit.size
        content.origin = CGPoint(x: center.x - content.width / 2, y: center.y - content.height / 2)
        let frame = VideoWindowFit.place(window.frameRect(forContentRect: content), in: bounds)
        if minimum != fit.minimum { minimum = fit.minimum }
        window.contentMinSize = fit.minimum
        window.contentMaxSize = fit.maximum
        window.contentAspectRatio = video
        if !window.frame.equalTo(frame) { window.setFrame(frame, display: true) }
    }

    func end() {
        active = false
        video = .zero
        picker = nil
        minimum = CGSize(width: StreamControls.minimumWidth, height: 310)
        guard let window, let original else { detach(); return }
        guard !transitioning, !window.styleMask.contains(.fullScreen) else { return }
        original.restoreConstraints(window)
        let bounds = (window.screen ?? NSScreen.main)?.visibleFrame ?? original.frame
        let frame = VideoWindowFit.place(original.frame, in: bounds)
        window.setFrame(frame, display: true)
        detach()
    }

    private func detach() {
        NotificationCenter.default.removeObserver(self)
        original = nil
        window = nil
        active = false
        transitioning = false
        video = .zero
    }
}
