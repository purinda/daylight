import Foundation

/// The host's answer to client keyframe requests: one random access picture
/// for each loss, without letting repeated requests flood the link. Times
/// are uptime nanoseconds supplied by the owner's serial queue.
struct DirectKeyframePolicy {
    enum Decision: Equatable {
        case force
        case ignore
        /// Too soon after the previous forced keyframe. Ask `fire` again then.
        case wait(until: UInt64)
    }

    static let minimumInterval: UInt64 = 250_000_000
    /// A forced picture the encoder never delivered no longer blocks requests.
    static let expiry: UInt64 = 1_000_000_000

    private var newestKeyframe: UInt32?
    private var forced: UInt64?
    private var awaiting = false
    private var deferred: (until: UInt64, newest: UInt32?)?

    /// `newestFrame` is the newest frame number the client has seen.
    mutating func request(newestFrame: UInt32?, now: UInt64) -> Decision {
        if awaiting, let forced, now - forced < Self.expiry { return .ignore }
        if answered(newestFrame) { return .ignore }
        if let forced, now - forced < Self.minimumInterval {
            let until = forced + Self.minimumInterval
            deferred = (until, Self.newer(deferred?.newest, newestFrame))
            return .wait(until: until)
        }
        force(at: now)
        return .force
    }

    /// Returns true when a deferred request is due and still unanswered.
    mutating func fire(now: UInt64) -> Bool {
        guard let request = deferred, now >= request.until else { return false }
        deferred = nil
        guard !answered(request.newest) else { return false }
        force(at: now)
        return true
    }

    /// The packetizer released a keyframe with this frame number.
    mutating func emitted(keyframe frame: UInt32) {
        newestKeyframe = frame
        awaiting = false
    }

    private mutating func force(at now: UInt64) {
        forced = now
        awaiting = true
        deferred = nil
    }

    /// A keyframe at or after the client's newest frame is already on its way.
    private func answered(_ newestFrame: UInt32?) -> Bool {
        guard let newestKeyframe, let newestFrame else { return false }
        return Int32(bitPattern: newestKeyframe &- newestFrame) >= 0
    }

    /// The later of two frame numbers, allowing for wrapping counters.
    static func newer(_ a: UInt32?, _ b: UInt32?) -> UInt32? {
        guard let a else { return b }
        guard let b else { return a }
        return Int32(bitPattern: a &- b) >= 0 ? a : b
    }
}
