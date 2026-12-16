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

private extension CGSize {
    var validDimensions: Bool { width > 0 && height > 0 && width.isFinite && height.isFinite }
    var validAspect: Bool {
        validDimensions && (width / height).isFinite && (height / width).isFinite
    }
}

private extension CGRect {
    var validWindowFrame: Bool {
        size.validDimensions && origin.x.isFinite && origin.y.isFinite && maxX.isFinite && maxY.isFinite
    }
}

/// Frame dimensions are pixels. All window and screen sizes are points.
struct VideoWindowFit {
    let size: CGSize
    let minimum: CGSize
    let maximum: CGSize

    init?(video: CGSize, width: CGFloat, available: CGSize, scale: CGFloat) {
        guard video.validAspect, available.validDimensions, width.isFinite, width > 0,
              scale.isFinite, scale > 0 else { return nil }
        let ratio = video.width / video.height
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
        guard size.validDimensions, minimum.validDimensions, maximum.validDimensions else { return nil }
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
        let contentIncrements: CGSize
        let minimum: CGSize
        let maximum: CGSize

        init?(_ window: NSWindow) {
            guard window.frame.validWindowFrame, window.contentMaxSize.validDimensions,
                  window.contentMinSize.width.isFinite, window.contentMinSize.height.isFinite else { return nil }
            frame = window.frame
            aspect = window.aspectRatio
            contentAspect = window.contentAspectRatio
            increments = window.resizeIncrements
            contentIncrements = window.contentResizeIncrements
            minimum = window.contentMinSize
            maximum = window.contentMaxSize
        }

        func restoreConstraints(_ window: NSWindow) {
            StreamSizing.unlock(window)
            window.contentMaxSize = maximum
            window.contentMinSize = minimum
            if aspect.validAspect { window.aspectRatio = aspect }
            else if contentAspect.validAspect { window.contentAspectRatio = contentAspect }
            else if contentIncrements.validDimensions && contentIncrements != StreamSizing.unit {
                window.contentResizeIncrements = contentIncrements
            } else if increments.validDimensions {
                window.resizeIncrements = increments
            }
        }
    }

    @Published private(set) var minimum = CGSize(width: StreamControls.minimumWidth, height: 310)
    private weak var window: NSWindow?
    private weak var pickerWindow: NSWindow?
    private var picker: Original?
    private var original: Original?
    private var video = CGSize.zero
    private enum Phase { case windowed, entering, fullScreen, exiting, settling }
    private var phase = Phase.windowed
    private var settle: Task<Void, Never>?
    private var toggle: Task<Void, Never>?
    private var locked = false
    private var active = false
    private var applying = false

    private static let unit = CGSize(width: 1, height: 1)

    private static func unlock(_ window: NSWindow) {
        // A zero aspect setter leaves AppKit in ratio mode with a zero
        // denominator. A normal resize increment cancels that mode.
        window.contentResizeIncrements = unit
        if window.aspectRatio.validAspect || window.contentAspectRatio.validAspect {
            window.resizeIncrements = unit
        }
    }

    func savePicker(_ window: NSWindow) {
        pickerWindow = window
        picker = window.styleMask.contains(.fullScreen) ? nil : Original(window)
    }

    private func observe(_ window: NSWindow) {
        if self.window !== window {
            detach()
            self.window = window
            phase = window.styleMask.contains(.fullScreen) ? .fullScreen : .windowed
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
    }

    func receive(_ size: CGSize, in window: NSWindow) {
        guard size.validAspect else { return }
        observe(window)
        guard video != size || !locked else { return }
        video = size
        fit()
    }

    func toggleFullScreen(in target: NSWindow?) {
        guard let target, toggle == nil, !applying, phase == .windowed || phase == .fullScreen else { return }
        observe(target)
        // Leave the SwiftUI button action before AppKit snapshots the window.
        toggle = Task { @MainActor [weak self, weak target] in
            guard let self, !Task.isCancelled else { return }
            defer { self.toggle = nil }
            guard let target, target === self.window, self.active, !self.applying, target.isVisible,
                  self.phase == .windowed || self.phase == .fullScreen,
                  !target.inLiveResize, target.frame.validWindowFrame else { return }
            target.toggleFullScreen(nil)
        }
    }

    private func finishExit() {
        // didExit can arrive inside AppKit's final frame update. Let the
        // transition unwind before issuing our own resize or picker restore.
        phase = .settling
        settle?.cancel()
        settle = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.phase == .settling else { return }
            self.settle = nil
            self.phase = .windowed
            if self.active { self.fit() } else { self.end() }
        }
    }

    @objc private func changed(_ notification: Notification) {
        switch notification.name {
        case NSWindow.willEnterFullScreenNotification:
            settle?.cancel()
            phase = .entering
            if let window, let original {
                locked = false
                Self.unlock(window)
                window.contentMaxSize = original.maximum
            }
        case NSWindow.didEnterFullScreenNotification:
            phase = .fullScreen
        case NSWindow.willExitFullScreenNotification:
            // AppKit owns the exit frame. Never change the resizing mode here.
            locked = false
            phase = .exiting
        case NSWindow.didExitFullScreenNotification:
            finishExit()
        case NSWindow.willCloseNotification:
            let target = window
            let restore = phase == .windowed ? original : nil
            detach()
            if let target { restore?.restoreConstraints(target) }
        default:
            fit()
        }
    }

    private func fit() {
        guard active, phase == .windowed, let window, !applying, !window.inLiveResize,
              !window.styleMask.contains(.fullScreen), window.frame.validWindowFrame,
              let screen = window.screen ?? NSScreen.main, screen.visibleFrame.validWindowFrame else { return }
        applying = true
        defer { applying = false }
        let bounds = screen.visibleFrame
        let available = window.contentRect(forFrameRect: bounds).size
        var content = window.contentRect(forFrameRect: window.frame)
        guard let fit = VideoWindowFit(video: video, width: content.width, available: available,
                                       scale: window.backingScaleFactor) else { return }
        if original == nil { original = Original(window) }
        guard original != nil else { return }
        // In fullSizeContentView the title area belongs to video. AppKit's
        // content rect also covers titled windows with a separate title bar.
        let center = CGPoint(x: content.midX, y: content.midY)
        content.size = fit.size
        content.origin = CGPoint(x: center.x - content.width / 2, y: center.y - content.height / 2)
        guard content.validWindowFrame else { return }
        let proposed = window.frameRect(forContentRect: content)
        guard proposed.validWindowFrame else { return }
        let frame = VideoWindowFit.place(proposed, in: bounds)
        guard frame.validWindowFrame else { return }
        if minimum != fit.minimum { minimum = fit.minimum }
        window.contentMinSize = fit.minimum
        window.contentMaxSize = fit.maximum
        window.contentAspectRatio = video
        locked = true
        guard phase == .windowed, active, window.frame.validWindowFrame else { return }
        if !window.frame.equalTo(frame) { window.setFrame(frame, display: true) }
    }

    func end() {
        active = false
        toggle?.cancel()
        toggle = nil
        video = .zero
        picker = nil
        guard let window, let original else { detach(); return }
        guard phase == .windowed, !window.styleMask.contains(.fullScreen) else { return }
        detach()
        minimum = CGSize(width: StreamControls.minimumWidth, height: 310)
        original.restoreConstraints(window)
        let bounds = (window.screen ?? NSScreen.main)?.visibleFrame ?? original.frame
        guard bounds.validWindowFrame, window.frame.validWindowFrame else { return }
        let frame = VideoWindowFit.place(original.frame, in: bounds)
        if frame.validWindowFrame && frame != window.frame { window.setFrame(frame, display: true) }
    }

    private func detach() {
        NotificationCenter.default.removeObserver(self)
        original = nil
        window = nil
        active = false
        settle?.cancel()
        settle = nil
        toggle?.cancel()
        toggle = nil
        phase = .windowed
        locked = false
        video = .zero
    }
}
