import Foundation

/// When a direct receiver whose pictures stopped decoding asks the host for
/// a keyframe of its own accord, and when it gives up. Only a picture the
/// decoder accepts is progress. Datagrams, audio, and pictures the decoder
/// refused or never saw are not, so the desktop cannot run on behind a
/// frozen picture, taking input the user cannot see, while audio plays.
/// Times are uptime nanoseconds.
struct DirectVideoWatchdog {
    struct Limits: Equatable, Sendable {
        /// After this long without a decoded picture, ask for a keyframe
        /// though no picture arrives to prompt one, and again this long
        /// after any request. Longer than the host's
        /// `DirectKeyframePolicy.answerWindow`, so that a retry after a lost
        /// keyframe brings another.
        var stall: UInt64 = 1_000_000_000
        /// Give up when no picture has decoded this long after start.
        var first: UInt64 = DirectMediaReceiver.firstMediaTimeout
        /// Give up when no picture has decoded for this long since the last.
        var later: UInt64 = DirectMediaReceiver.mediaTimeout
    }

    enum Action: Equatable {
        case wait
        case requestKeyframe
        case fail
    }

    let limits: Limits
    private var progress: UInt64
    private var decodedAny = false
    private var lastRequest: UInt64?

    init(limits: Limits = Limits(), at start: UInt64) {
        self.limits = limits
        progress = start
    }

    /// The decoder accepted a picture.
    mutating func decoded(at time: UInt64) {
        progress = time
        decodedAny = true
    }

    /// A keyframe request went to the host, whatever prompted it.
    mutating func requested(at time: UInt64) {
        lastRequest = time
    }

    func check(at now: UInt64) -> Action {
        let quiet = now &- progress
        if quiet >= (decodedAny ? limits.later : limits.first) { return .fail }
        guard quiet >= limits.stall else { return .wait }
        if let lastRequest, now &- lastRequest < limits.stall { return .wait }
        return .requestKeyframe
    }
}
