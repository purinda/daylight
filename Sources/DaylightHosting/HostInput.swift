import CDaylightHost
import Foundation

/// Owned by a single authenticated stream on its serial media queue.
/// A new stream (including resume) always gets a fresh device state.
protocol HostInputSink: AnyObject {
    /// A lost permission or a changed target retires this device permanently.
    var isAuthorized: Bool { get }
    func handle(_ event: DLInput)
    func releaseAll()
}

typealias HostInputFactory = @Sendable (_ width: Int, _ height: Int) -> HostInputSink?

extension HostInputSink {
    /// Only authenticated GameStream input payloads reach this boundary.
    /// Unsupported messages, including controller capability announcements,
    /// do not create native input.
    func receive(_ payload: Data) {
        var event = DLInput()
        let valid = payload.withUnsafeBytes {
            dl_input_parse($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &event)
        }
        if valid { handle(event) }
    }
}
