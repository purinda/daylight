import Foundation

/// The host's answer to client keyframe requests: one random access picture
/// for each loss, without letting repeated requests flood the link. A
/// request the newest keyframe should already have answered brings another,
/// so a lost keyframe is replaced. Times are uptime nanoseconds supplied by
/// the owner's serial queue.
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
    /// How long the newest keyframe goes on answering requests from behind
    /// it once its last datagram has left: time for it to reach the client,
    /// and for requests sent before it arrived to come back. A request still
    /// behind it after that was sent when it should have arrived, so it was
    /// lost or arrived incomplete. Shorter than the client's own retry
    /// interval, `DirectVideoWatchdog.Limits.stall`, so that each retry after
    /// a lost keyframe brings another.
    static let answerWindow: UInt64 = 500_000_000

    #if DAYLIGHT_HOST_METRICS
    // The benchmark lets progress (including interleaved audio) end the
    // duplicate suppression window. It does not imply successful decoding.
    var waitForProgress = false
    static let progressLimit: UInt64 = 1_500_000_000
    private var outstanding: UInt32?

    mutating func reported(through highest: UInt32) {
        if let outstanding, Int32(bitPattern: highest &- outstanding) >= 0 {
            self.outstanding = nil
        }
    }
    #endif

    /// The newest keyframe, and when its last datagram left.
    private var newestKeyframe: (frame: UInt32, sent: UInt64?)?
    private var forced: UInt64?
    private var awaiting = false
    private var deferred: (until: UInt64, newest: UInt32?)?

    /// `newestFrame` is the newest frame number the client has seen.
    mutating func request(newestFrame: UInt32?, now: UInt64) -> Decision {
        if awaiting, let forced, now - forced < Self.expiry { return .ignore }
        if answered(newestFrame, at: now) { return .ignore }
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
        guard !answered(request.newest, at: now) else { return false }
        force(at: now)
        return true
    }

    /// The packetizer released a keyframe with this frame number.
    mutating func emitted(keyframe frame: UInt32) {
        #if DAYLIGHT_HOST_METRICS
        outstanding = nil
        #endif
        newestKeyframe = (frame, nil)
        awaiting = false
    }

    /// The last datagram of that keyframe left for the client.
    mutating func sent(keyframe frame: UInt32, at now: UInt64, finalSequence: UInt32? = nil) {
        guard newestKeyframe?.frame == frame else { return }
        newestKeyframe?.sent = now
        #if DAYLIGHT_HOST_METRICS
        if waitForProgress { outstanding = finalSequence }
        #endif
    }

    private mutating func force(at now: UInt64) {
        forced = now
        awaiting = true
        deferred = nil
    }

    /// A keyframe at or after the client's newest frame is already on its
    /// way, until it has had time to arrive.
    private func answered(_ newestFrame: UInt32?, at now: UInt64) -> Bool {
        guard let newestKeyframe, let newestFrame,
              Int32(bitPattern: newestKeyframe.frame &- newestFrame) >= 0 else { return false }
        guard let sent = newestKeyframe.sent else { return true }
        #if DAYLIGHT_HOST_METRICS
        if waitForProgress {
            return outstanding != nil && now &- sent < Self.progressLimit
        }
        #endif
        return now < sent + Self.answerWindow
    }

    /// The later of two frame numbers, allowing for wrapping counters.
    static func newer(_ a: UInt32?, _ b: UInt32?) -> UInt32? {
        guard let a else { return b }
        guard let b else { return a }
        return Int32(bitPattern: a &- b) >= 0 ? a : b
    }
}
