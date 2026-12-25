import CDaylightHost
import Foundation

/// Owned by a single authenticated stream on its serial media queue.
/// A new stream (including resume) always gets a fresh device state.
protocol HostInputSink: AnyObject {
    /// A lost permission or a changed target retires this device permanently.
    var isAuthorized: Bool { get }
    /// Synchronise relative motion with the sampled system pointer. A device
    /// that posts motion asynchronously can return its pending position.
    func reconcileCursor(_ observed: CGPoint?, at now: ContinuousClock.Instant) -> CGPoint?
    func handle(_ event: DLInput)
    /// Types the characters, or presses their keys while a modifier is held.
    func type(_ text: String)
    func releaseAll()
}

typealias HostInputFactory = @Sendable (_ width: Int, _ height: Int) -> HostInputSink?

extension HostInputSink {
    func reconcileCursor(_ observed: CGPoint?, at now: ContinuousClock.Instant) -> CGPoint? { observed }

    /// Only authenticated GameStream input payloads reach this boundary.
    /// Unsupported messages, including controller capability announcements,
    /// do not create native input.
    func receive(_ payload: Data) {
        var event = DLInput()
        let valid = payload.withUnsafeBytes {
            dl_input_parse($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &event)
        }
        guard valid else { return }
        if event.kind == DL_INPUT_TEXT {
            type(String(decoding: payload.dropFirst(Int(DL_INPUT_TEXT_OFFSET)), as: UTF8.self))
        } else {
            handle(event)
        }
    }
}
