import CoreMedia
import Foundation
import os

/// Runs one direct receiver's callbacks to its owner, apart from the
/// datagram receive loop. Pictures go to the decoder in order, one at a
/// time, on a queue of their own. Feedback for the host and at most one
/// failure go, in order, on another, so a slow or stuck decoder never holds
/// them up. At most `waitingLimit` pictures wait for the decoder. A picture
/// that finds no room makes the waiting chain stale: it is dropped with
/// them, and only a keyframe is decoded next. A keyframe that arrives
/// replaces the pictures still waiting, since it needs none of them. Once
/// the decoder refuses a picture, the pictures that depend on it are
/// discarded and decoding resumes at the next keyframe.
final class DirectMediaDelivery: @unchecked Sendable {
    typealias Decode = @Sendable (Data, CMVideoCodecType) -> Bool

    struct Counters: Equatable, Sendable {
        var decoded = 0
        var refused = 0
        /// Pictures never offered to the decoder: discarded until a
        /// keyframe, replaced by one, dropped with a stale chain, or
        /// waiting when delivery stopped or failed.
        var discarded = 0
        /// Times a picture found no room among those waiting.
        var overflows = 0
        /// Decoding stopped at a refused or dropped picture and resumes
        /// only once a later keyframe decodes.
        var awaitingKeyframe = false
    }

    /// About 133 ms of pictures at 60 frames a second.
    static let waitingLimit = 8

    private struct State {
        var decode: Decode?
        var control: (@Sendable (Data) -> Void)?
        var failure: (@Sendable (Error) -> Void)?
        var waiting = [DirectVideoReceiver.Picture]()
        /// Whether a drain is scheduled or running on the decode queue.
        var draining = false
        /// Discard arriving pictures until a keyframe arrives.
        var needsKeyframe = false
        /// Refused pictures and dropped chains so far. Only a keyframe the
        /// decoder took after the latest one ends `awaitingKeyframe`.
        var breaks = 0
        var counters = Counters()

        mutating func dropWaiting() {
            counters.discarded += waiting.count
            waiting.removeAll()
        }
    }

    private let codec: CMVideoCodecType
    private let decoding = DispatchQueue(label: "app.daylight.direct.media.decode", qos: .userInteractive)
    private let delivering = DispatchQueue(label: "app.daylight.direct.media.deliver", qos: .userInteractive)
    private let decodingKey = DispatchSpecificKey<Bool>()
    private let deliveringKey = DispatchSpecificKey<Bool>()
    private let state: OSAllocatedUnfairLock<State>
    private let refusal: @Sendable (UInt32) -> Void

    /// `refusal` tells the receiver which picture stopped decoding: one the
    /// decoder refused, from the decode queue, or the newest of a stale
    /// chain, from within `picture`.
    init(codec: HostVideoCodec, decode: @escaping Decode, control: @escaping @Sendable (Data) -> Void,
         failure: @escaping @Sendable (Error) -> Void, refusal: @escaping @Sendable (UInt32) -> Void) {
        self.codec = codec.type
        self.refusal = refusal
        state = OSAllocatedUnfairLock(initialState: State(decode: decode, control: control, failure: failure))
        decoding.setSpecific(key: decodingKey, value: true)
        delivering.setSpecific(key: deliveringKey, value: true)
    }

    var statistics: Counters { state.withLock { $0.counters } }

    /// Pictures must come in the order the video receiver delivers them.
    func picture(_ picture: DirectVideoReceiver.Picture) {
        let (drain, dropped) = state.withLock { state -> (Bool, UInt32?) in
            guard state.decode != nil else { return (false, nil) }
            if picture.keyframe {
                state.dropWaiting()
                state.needsKeyframe = false
            } else if state.needsKeyframe {
                state.counters.discarded += 1
                return (false, nil)
            } else if state.waiting.count >= Self.waitingLimit {
                state.dropWaiting()
                state.counters.discarded += 1
                state.counters.overflows += 1
                state.needsKeyframe = true
                state.breaks += 1
                state.counters.awaitingKeyframe = true
                return (false, picture.frame)
            }
            state.waiting.append(picture)
            defer { state.draining = true }
            return (!state.draining, nil)
        }
        if drain { decoding.async { [self] in self.drain() } }
        if let dropped { refusal(dropped) }
    }

    func send(_ message: Data) {
        delivering.async { [self] in state.withLock { $0.control }?(message) }
    }

    /// Deliver a failure once, after any feedback already sent. No picture
    /// is offered after this call, and no callback follows the failure.
    func fail(_ error: Error) {
        let failing = state.withLock { state -> Bool in
            guard state.decode != nil else { return false }
            state.decode = nil
            state.dropWaiting()
            return true
        }
        guard failing else { return }
        delivering.async { [self] in
            let failure = state.withLock { state -> (@Sendable (Error) -> Void)? in
                defer {
                    state.control = nil
                    state.failure = nil
                }
                return state.failure
            }
            failure?(error)
        }
    }

    /// Drop waiting pictures and end delivery at once. No callback starts
    /// after this returns, and one already running is never waited for, so
    /// a stuck decoder cannot hold the caller. Idempotent.
    func cancel() {
        state.withLock { state in
            state.decode = nil
            state.control = nil
            state.failure = nil
            state.dropWaiting()
        }
    }

    /// Cancel, then wait for a callback in progress unless called from
    /// inside one. No callback starts after this returns.
    func stop() {
        cancel()
        guard DispatchQueue.getSpecific(key: decodingKey) == nil,
              DispatchQueue.getSpecific(key: deliveringKey) == nil else { return }
        decoding.sync {}
        delivering.sync {}
    }

    /// Offer waiting pictures in order until none wait or delivery ends.
    private func drain() {
        while case let (picture, decode, breaks)? = next() {
            let accepted = decode(picture.bytes, codec)
            let refused = state.withLock { state -> Bool in
                if accepted {
                    state.counters.decoded += 1
                    if picture.keyframe && breaks == state.breaks { state.counters.awaitingKeyframe = false }
                    return false
                }
                state.counters.refused += 1
                state.breaks += 1
                state.counters.awaitingKeyframe = true
                // Pictures waiting depend on this one, unless a keyframe leads them.
                if state.waiting.first?.keyframe != true {
                    state.dropWaiting()
                    state.needsKeyframe = true
                }
                return state.decode != nil
            }
            if refused { refusal(picture.frame) }
        }
    }

    private func next() -> (DirectVideoReceiver.Picture, Decode, Int)? {
        state.withLock { state in
            guard let decode = state.decode, !state.waiting.isEmpty else {
                state.draining = false
                return nil
            }
            return (state.waiting.removeFirst(), decode, state.breaks)
        }
    }
}
