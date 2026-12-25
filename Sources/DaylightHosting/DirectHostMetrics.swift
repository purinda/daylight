#if DEBUG || DAYLIGHT_HOST_METRICS
import Foundation
import os

/// A local, opt-in measurement of one direct desktop. No payload, peer identity
/// or address enters the recorder. The control and media queues share the lock.
/// The worker sorts samples and writes JSON away from both streaming queues.
final class DirectHostMetrics: Sendable {
    static let seconds = 300
    static let enabled = ProcessInfo.processInfo.environment["DAYLIGHT_HOST_METRICS"] == "1"
    private static let output = DispatchQueue(label: "app.daylight.host.metrics", qos: .utility)

    enum DeferredVideo { case idle, backlog }

    struct Distribution: Encodable, Equatable {
        let count: Int
        let median: Double
        let p95: Double

        init?(_ samples: [Double]) {
            guard !samples.isEmpty else { return nil }
            let ordered = samples.sorted()
            count = ordered.count
            median = (ordered[(count - 1) / 2] + ordered[count / 2]) / 2
            p95 = ordered[(95 * count - 1) / 100]
        }
    }

    struct Measurements: Sendable {
        private var trips: [Double] = []
        private var differences: [Double] = []
        private var previous: Double?
        private var missed = 0
        private var frames: [Double] = []
        private var idleTicks = 0
        private var pacerSkippedTicks = 0
        private var acceleratedKeyframes = 0
        private var keyframeStart: UInt64?
        private var keyframeTimes: [Double] = []
        private var queues: [Double] = []
        private var report: DirectReceiverReport?

        mutating func ping(_ time: Duration?) {
            guard let time else {
                missed += 1
                previous = nil
                return
            }
            let ms = time / .milliseconds(1)
            if let previous { differences.append(abs(ms - previous)) }
            previous = ms
            trips.append(ms)
        }

        mutating func frame(nanoseconds: UInt64) {
            if frames.count < seconds * DirectMediaConfiguration.frameRates.upperBound {
                frames.append(Double(nanoseconds) / 1_000_000)
            }
        }

        mutating func deferred(_ reason: DeferredVideo) {
            switch reason {
            case .idle: idleTicks += 1
            case .backlog: pacerSkippedTicks += 1
            }
        }

        // The sender tracks the newest queued keyframe until its last
        // datagram is released. An incomplete one never gets a duration.
        mutating func queuedKeyframe(at time: UInt64, accelerated: Bool) {
            keyframeStart = time
            if accelerated { acceleratedKeyframes += 1 }
        }

        mutating func releasedKeyframe(at time: UInt64) {
            defer { keyframeStart = nil }
            if let keyframeStart, time >= keyframeStart,
               keyframeTimes.count < seconds * DirectMediaConfiguration.frameRates.upperBound {
                keyframeTimes.append(Double(time - keyframeStart) / 1_000_000)
            }
        }

        mutating func feedback(_ value: DirectReceiverReport) {
            // Expected once per 100 ms. Bound memory even for a misbehaving client.
            if queues.count < seconds * 20 { queues.append(Double(value.queueDelayMilliseconds)) }
            report = value
        }

        func summary(duration: Double) -> Summary {
            // Sequence numbers start at zero. Count gaps only through the newest
            // received sequence, never packets still in flight beyond that point.
            var expected: Int?
            var gaps: Int?
            if let report, report.receivedDatagrams > 0 {
                let count = Int(report.highestSequence) + 1
                if count >= report.receivedDatagrams {
                    expected = count
                    gaps = count - Int(report.receivedDatagrams)
                }
            }
            return Summary(seconds: duration, roundTripMS: Distribution(trips), missedPings: missed,
                           rttChangeMS: Distribution(differences), queueMS: Distribution(queues),
                           hostFrameMS: Distribution(frames), idleTicks: idleTicks,
                           pacerSkippedTicks: pacerSkippedTicks, keyframeSendMS: Distribution(keyframeTimes),
                           acceleratedKeyframes: acceleratedKeyframes, datagrams: expected, missing: gaps,
                           skippedFrames: report?.skippedPictures, recoveredPackets: report?.recoveredPackets)
        }
    }

    struct Summary: Encodable, Sendable {
        let seconds: Double
        let roundTripMS: Distribution?
        let missedPings: Int
        let rttChangeMS: Distribution?
        let queueMS: Distribution?
        let hostFrameMS: Distribution?
        let idleTicks: Int
        let pacerSkippedTicks: Int
        let keyframeSendMS: Distribution?
        let acceleratedKeyframes: Int
        let datagrams: Int?
        let missing: Int?
        let skippedFrames: UInt32?
        let recoveredPackets: UInt32?
    }

    struct Event: Encodable, Sendable {
        let event: String
        let path: String
        let width, height, fps, maximumKbps: Int
        let codec: String
        let summary: Summary
    }

    private let state = OSAllocatedUnfairLock<Measurements?>(initialState: nil)
    private let emit: @Sendable (Event) -> Void

    init(emit: @escaping @Sendable (Event) -> Void = { event in
        guard var data = try? JSONEncoder().encode(event) else { return }
        data.append(0x0a)
        try? FileHandle.standardOutput.write(contentsOf: data)
    }) {
        self.emit = emit
    }

    func ping(_ time: Duration?) { state.withLock { $0?.ping(time) } }
    func frame(nanoseconds: UInt64) { state.withLock { $0?.frame(nanoseconds: nanoseconds) } }
    func deferred(_ reason: DeferredVideo) { state.withLock { $0?.deferred(reason) } }
    func queuedKeyframe(at time: UInt64, accelerated: Bool) {
        state.withLock { $0?.queuedKeyframe(at: time, accelerated: accelerated) }
    }
    func releasedKeyframe(at time: UInt64) { state.withLock { $0?.releasedKeyframe(at: time) } }
    func feedback(_ value: DirectReceiverReport) { state.withLock { $0?.feedback(value) } }

    /// Begin after the first picture. The session's serial queue calls this
    /// at start, every 30 seconds, and on disconnect or the five-minute limit.
    func record(local: Bool, configuration: DirectMediaConfiguration, elapsed: Duration, final: Bool) {
        let snapshot = state.withLock { current -> Measurements? in
            if elapsed == .zero && !final { current = Measurements() }
            defer { if final { current = nil } }
            return current
        }
        guard let snapshot else { return }
        Self.output.async { [emit] in
            emit(Event(event: final ? "finished" : (elapsed == .zero ? "started" : "progress"),
                       path: local ? "local" : "internet",
                       width: configuration.width, height: configuration.height, fps: configuration.fps,
                       maximumKbps: configuration.maximumBitrateKbps,
                       codec: configuration.codec == .hevc ? "HEVC" : "H.264",
                       summary: snapshot.summary(duration: elapsed / .seconds(1))))
        }
    }
}
#endif
