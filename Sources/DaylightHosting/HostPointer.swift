import CoreGraphics
import Foundation

/// Where the Mac's pointer is in the picture a device sees, as a fraction of
/// the whole picture with any black beside the display in it. Zero is the
/// left or top edge and 65,535 the right or bottom one.
enum HostPointerPlace: Equatable, Sendable {
    case shown(x: UInt16, y: UInt16)
    /// On a display that isn't in the picture. Says nothing of where.
    case elsewhere

    /// - Parameter pointer: counted from the display's top left, in its points.
    init(_ pointer: CGPoint, on display: CGSize, in picture: CGSize) {
        let content = Self.content(of: display, in: picture)
        func fraction(_ value: CGFloat, _ side: CGFloat, _ start: CGFloat, _ length: CGFloat, _ whole: CGFloat) -> UInt16? {
            let place = (start + value / side * length) / whole * CGFloat(UInt16.max)
            return place.isFinite ? UInt16(min(max(place.rounded(), 0), CGFloat(UInt16.max))) : nil
        }
        guard let x = fraction(pointer.x, display.width, content.minX, content.width, picture.width),
              let y = fraction(pointer.y, display.height, content.minY, content.height, picture.height)
        else { self = .elsewhere; return }
        self = .shown(x: x, y: y)
    }

    /// The part of the picture that shows the display: as large as fits, in
    /// the middle.
    static func content(of display: CGSize, in picture: CGSize) -> CGRect {
        let scale = min(picture.width / display.width, picture.height / display.height)
        let size = CGSize(width: display.width * scale, height: display.height * scale)
        return CGRect(x: (picture.width - size.width) / 2, y: (picture.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    /// Where the pointer is now, for a picture of `display`.
    static func current(on display: CGDirectDisplayID, width: Int, height: Int) -> HostPointerPlace {
        guard CGDisplayIsActive(display) != 0, let pointer = CGEvent(source: nil)?.location else { return .elsewhere }
        return place(of: pointer, on: CGDisplayBounds(display), width: width, height: height)
    }

    /// Both are in global display coordinates. A display's right and bottom
    /// edges belong to the display beside it.
    static func place(of pointer: CGPoint, on bounds: CGRect, width: Int, height: Int) -> HostPointerPlace {
        guard !bounds.isInfinite, bounds.contains(pointer) else { return .elsewhere }
        return HostPointerPlace(CGPoint(x: pointer.x - bounds.minX, y: pointer.y - bounds.minY),
                                on: bounds.size, in: CGSize(width: width, height: height))
    }
}

/// Tells a device where the Mac's pointer is for as long as it asks, so that
/// a view zoomed in on part of the desktop can follow it. It sends a place
/// only when it differs from the last one, at most sixty a second, and never
/// has more than one on its way, so a slow connection gets fewer places
/// rather than old ones. Everything runs on the owner's serial queue.
final class HostPointerReporter: @unchecked Sendable {
    typealias Send = (_ message: Data, _ sent: @escaping @Sendable () -> Void) -> Void

    static let interval = DispatchTimeInterval.nanoseconds(1_000_000_000 / 60)

    private let queue: DispatchQueue
    private let record: () -> Data
    private let send: Send
    private var wanted = false
    private var open = false
    private var sending = false
    /// The last place sent since the device last asked to begin.
    private var last: Data?
    private var timer: DispatchSourceTimer?

    /// - Parameter send: calls `sent` on `queue` once the message has left.
    convenience init(queue: DispatchQueue, place: @escaping () -> HostPointerPlace, send: @escaping Send) {
        self.init(queue: queue, record: { DirectMediaControl.pointerPlace(place()).wire }, send: send)
    }

    init(queue: DispatchQueue, record: @escaping () -> Data, send: @escaping Send) {
        self.queue = queue
        self.record = record
        self.send = send
    }

    deinit { timer?.cancel() }

    /// Each request to begin is answered, even with an unchanged place.
    func request(_ wanted: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        self.wanted = wanted
        last = nil
        update()
    }

    /// The first picture has gone. A request before then waits for it.
    func begin() {
        dispatchPrecondition(condition: .onQueue(queue))
        open = true
        update()
    }

    /// Nothing is sent afterwards, whatever the device asks.
    func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        open = false
        update()
    }

    private func update() {
        guard open, wanted else {
            timer?.cancel()
            timer = nil
            return
        }
        if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.report() }
            timer.schedule(deadline: .now() + Self.interval, repeating: Self.interval, leeway: .milliseconds(1))
            self.timer = timer
            timer.resume()
        }
        report()
    }

    private func report() {
        // Whatever the pointer does meanwhile, the next turn sends where it is then.
        guard timer != nil, !sending else { return }
        let current = record()
        guard current != last else { return }
        last = current
        sending = true
        send(current) { [weak self] in self?.sending = false }
    }
}
