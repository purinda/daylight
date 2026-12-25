import AppKit
import os

/// A source may offer independent cursor rendering only if it supplies both
/// cursor-free pictures and a way to read the cursor for that same display.
struct HostCursorSource: Sendable {
    typealias Sample = @Sendable (_ width: Int, _ height: Int, _ input: HostInputSink?) -> HostCursor
    let open: HostDesktop.Open
    let begin: @Sendable () -> Sample?

    static func display(_ id: CGDirectDisplayID, open: @escaping HostDesktop.Open) -> Self {
        Self(open: open) {
            let initial = CGDisplayBounds(id)
            guard CGDisplayIsActive(id) != 0, HostCursor.canDescribe(initial) else { return nil }
            let appearance = MacCursorAppearance()
            return { width, height, input in
                let bounds = CGDisplayBounds(id)
                guard CGDisplayIsActive(id) != 0, HostCursor.canDescribe(bounds) else {
                    return HostCursor(place: .elsewhere, display: initial.size)
                }
                let observed = CGEvent(source: nil)?.location
                let point = input?.reconcileCursor(observed, at: .now) ?? observed
                let place = point.map { HostPointerPlace.place(of: $0, on: bounds, width: width, height: height) }
                    ?? .elsewhere
                return HostCursor(place: place, display: bounds.size, appearance: appearance.latest)
            }
        }
    }
}

struct HostCursor: Sendable {
    enum Shape: UInt8, Sendable {
        case arrow = 0, iBeam, pointingHand, crosshair, openHand, closedHand
        case resizeHorizontal, resizeVertical, notAllowed
    }

    struct Appearance: Equatable, Sendable {
        var shape: Shape = .arrow
        var visible = true
    }

    let place: HostPointerPlace
    let display: CGSize
    var appearance = Appearance()

    static func canDescribe(_ bounds: CGRect) -> Bool {
        !bounds.isInfinite && [bounds.width, bounds.height].allSatisfy { (1...CGFloat(UInt16.max)).contains($0) }
    }
}

/// Shape changes are infrequent. Query AppKit on the main queue separately
/// from position and input, so a slow application never holds either up.
private final class MacCursorAppearance: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: HostCursor.Appearance())
    private let timer: DispatchSourceTimer
    var latest: HostCursor.Appearance { state.withLock { $0 } }

    init() {
        timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(5))
        timer.setEventHandler { [state] in
            let current = MainActor.assumeIsolated { HostCursor.Appearance.read(NSCursor.currentSystem) }
            state.withLock { $0 = current }
        }
        timer.resume()
    }

    deinit { timer.cancel() }
}

extension HostCursor.Appearance {
    /// AppKit returns a copy of the system cursor. Compare the small image
    /// with matching built-ins locally. Never send pixels or expose a
    /// custom cursor from another application to the device.
    @MainActor static func read(_ cursor: NSCursor?) -> Self {
        guard let cursor else { return Self() }
        func pixels(_ cursor: NSCursor) -> Data? {
            guard let image = cursor.image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  image.width <= 256, image.height <= 256 else { return nil }
            return image.dataProvider?.data as Data?
        }
        guard let image = pixels(cursor) else { return Self() }
        if image.allSatisfy({ $0 == 0 }) { return Self(visible: false) }
        let builtins: [(NSCursor, HostCursor.Shape)] = [
            (.arrow, .arrow), (.iBeam, .iBeam), (.pointingHand, .pointingHand),
            (.crosshair, .crosshair), (.openHand, .openHand), (.closedHand, .closedHand),
            (.resizeLeftRight, .resizeHorizontal), (.resizeUpDown, .resizeVertical),
            (.operationNotAllowed, .notAllowed)
        ]
        for (known, shape) in builtins where known.hotSpot == cursor.hotSpot && known.image.size == cursor.image.size {
            if pixels(known) == image { return Self(shape: shape) }
        }
        return Self()
    }
}
