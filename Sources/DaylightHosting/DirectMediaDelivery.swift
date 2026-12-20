import CoreMedia
import Foundation
import os

/// Runs one direct receiver's callbacks to its owner on a single serial
/// queue, apart from the datagram receive loop: decoded pictures, feedback
/// for the host and at most one failure, in order. Once the decoder refuses
/// a picture, dependent pictures are discarded until a keyframe decodes.
final class DirectMediaDelivery: @unchecked Sendable {
    typealias Decode = @Sendable (Data, CMVideoCodecType) -> Bool

    struct Counters: Equatable, Sendable {
        var decoded = 0
        var refused = 0
        /// Pictures discarded while waiting for a keyframe.
        var discarded = 0
        var awaitingKeyframe = false
    }

    private let codec: CMVideoCodecType
    private let queue = DispatchQueue(label: "app.daylight.direct.media.deliver", qos: .userInteractive)
    private let key = DispatchSpecificKey<Bool>()
    private let counters = OSAllocatedUnfairLock(initialState: Counters())
    private let refusal: @Sendable (UInt32) -> Void
    // Owned by the queue.
    private var decode: Decode?
    private var control: (@Sendable (Data) -> Void)?
    private var failure: (@Sendable (Error) -> Void)?

    /// `refusal` tells the receiver, from this queue, which picture stopped decoding.
    init(codec: HostVideoCodec, decode: @escaping Decode, control: @escaping @Sendable (Data) -> Void,
         failure: @escaping @Sendable (Error) -> Void, refusal: @escaping @Sendable (UInt32) -> Void) {
        self.codec = codec.type
        self.decode = decode
        self.control = control
        self.failure = failure
        self.refusal = refusal
        queue.setSpecific(key: key, value: true)
    }

    var statistics: Counters { counters.withLock { $0 } }

    func picture(_ picture: DirectVideoReceiver.Picture) {
        queue.async { [self] in
            guard let decode else { return }
            if counters.withLock({ $0.awaitingKeyframe }) && !picture.keyframe {
                counters.withLock { $0.discarded += 1 }
                return
            }
            let accepted = decode(picture.bytes, codec)
            counters.withLock {
                $0.awaitingKeyframe = !accepted
                if accepted { $0.decoded += 1 } else { $0.refused += 1 }
            }
            if !accepted, self.decode != nil { refusal(picture.frame) }
        }
    }

    func send(_ message: Data) {
        queue.async { [self] in control?(message) }
    }

    /// Deliver a failure once. No callback follows it.
    func fail(_ error: Error) {
        queue.async { [self] in
            let failure = self.failure
            clear()
            failure?(error)
        }
    }

    /// Wait for a callback in progress unless called from inside one.
    /// No callback starts after this returns.
    func stop() {
        if DispatchQueue.getSpecific(key: key) == nil { queue.sync(execute: clear) } else { clear() }
    }

    private func clear() {
        decode = nil
        control = nil
        failure = nil
    }
}
