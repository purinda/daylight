#if DEBUG || DAYLIGHT_HOST_METRICS
import Foundation
import os

/// A local, opt-in measurement of one direct desktop. No payload, peer identity
/// or address enters the recorder. The control and media queues share the lock.
/// The worker sorts samples and writes JSON away from both streaming queues.
final class DirectHostMetrics: Sendable {
    static let seconds = 300
    #if DAYLIGHT_REFERENCE_STREAM
    // A Finder launch does not inherit the environment of the build shell.
    static let enabled = true
    var referenceMeasurements: Measurements? { state.withLock { $0 } }
    #else
    static let enabled = ProcessInfo.processInfo.environment["DAYLIGHT_HOST_METRICS"] == "1"
    #endif
    private static let output = DispatchQueue(label: "app.daylight.host.metrics", qos: .utility)

    /// A short-lived test process waits for the final report after stopping its host.
    static func flush() { output.sync {} }

    // Optional direct media extension. Older clients ignore it. New clients
    // answer once per recovery with an elapsed time on their own clock.
    static func requestRecoveryTiming(_ enabled: Bool) -> Data {
        Data([DirectMediaProtocol.version, 8, enabled ? 1 : 0])
    }

    static func recoveryMilliseconds(_ bytes: Data) -> Int? {
        guard bytes.count == 4, bytes.starts(with: [DirectMediaProtocol.version, 9]) else { return nil }
        return bytes.suffix(2).reduce(0) { ($0 << 8) | Int($1) }
    }

    enum DeferredVideo { case idle, backlog }

    struct Distribution: Encodable, Equatable {
        let count: Int
        let median: Double
        let p95: Double
        let p99: Double

        init?(_ samples: [Double]) {
            guard !samples.isEmpty else { return nil }
            let ordered = samples.sorted()
            count = ordered.count
            median = (ordered[(count - 1) / 2] + ordered[count / 2]) / 2
            p95 = ordered[(95 * count - 1) / 100]
            p99 = ordered[(99 * count - 1) / 100]
        }
    }

    #if DAYLIGHT_HOST_METRICS
    // Observe the ordered stream before session routing or media-queue dispatch.
    // Times use the first picture as origin, including benchmark warmup.
    struct ControlReads: Encodable, Sendable {
        private let start: ContinuousClock.Instant
        private(set) var headers = 0, messages = 0, requests = 0, feedback = 0
        private(set) var lastHeaderMs: Int?, lastMessageMs: Int?, lastRequestMs: Int?, lastFeedbackMs: Int?

        private enum CodingKeys: CodingKey {
            case headers, messages, requests, feedback, lastHeaderMs, lastMessageMs, lastRequestMs, lastFeedbackMs
        }

        init(start: ContinuousClock.Instant) { self.start = start }

        mutating func header(at now: ContinuousClock.Instant) {
            headers += 1
            lastHeaderMs = Int((now - start) / .milliseconds(1))
        }

        mutating func received(_ message: DirectControlMessage, at now: ContinuousClock.Instant) {
            messages += 1
            lastMessageMs = Int((now - start) / .milliseconds(1))
            guard case .media(let bytes) = message else { return }
            switch DirectMediaControl(wire: bytes) {
            case .keyframeRequest:
                requests += 1
                lastRequestMs = lastMessageMs
            case .report:
                feedback += 1
                lastFeedbackMs = lastMessageMs
            default: break
            }
        }
    }

    private static let traceControl = ProcessInfo.processInfo.environment["DAYLIGHT_BENCHMARK"] == "1"

    func controlHeader() {
        guard Self.traceControl else { return }
        state.withLock { $0?.controlReads?.header(at: .now) }
    }

    func controlMessage(_ message: DirectControlMessage) {
        guard Self.traceControl else { return }
        state.withLock { $0?.controlReads?.received(message, at: .now) }
    }
    #endif

    struct Measurements: Sendable {
        #if DAYLIGHT_HOST_METRICS
        var controlReads: ControlReads?
        #endif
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
        private var keyframeSizes: [Double] = []
        private var clientRecovery: [Double] = []
        private var pacingRates: [Double] = []
        private var targetRates: [Double] = []
        private var blockedAt: UInt64?
        private var blockedNS: UInt64 = 0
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
        mutating func queuedKeyframe(at time: UInt64, accelerated: Bool, bytes: Int = 0) {
            if bytes > 0, keyframeSizes.count < seconds * DirectMediaConfiguration.frameRates.upperBound {
                keyframeSizes.append(Double(bytes))
            }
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

        mutating func recovered(milliseconds: Int) {
            if clientRecovery.count < seconds * 5 { clientRecovery.append(Double(milliseconds)) }
        }

        mutating func stackBlocked(_ blocked: Bool, at time: UInt64) {
            if blocked {
                blockedAt = blockedAt ?? time
            } else if let start = blockedAt {
                if time > start { blockedNS += time - start }
                blockedAt = nil
            }
        }

        mutating func feedback(_ value: DirectReceiverReport, target: Int? = nil, pacing: Double? = nil) {
            if let target, targetRates.count < seconds * 20 { targetRates.append(Double(target)) }
            if let pacing, pacingRates.count < seconds * 20 { pacingRates.append(pacing) }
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
                           keyframeBytes: Distribution(keyframeSizes), requestToDecodeMS: Distribution(clientRecovery),
                           pacingKbps: Distribution(pacingRates), targetKbps: Distribution(targetRates),
                           stackBlockedMS: Double(blockedNS) / 1_000_000,
                           acceleratedKeyframes: acceleratedKeyframes, datagrams: expected, missing: gaps,
                           skippedFrames: report?.skippedPictures, recoveredPackets: report?.recoveredPackets,
                           concealedAudio: report?.concealedAudio)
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
        let keyframeBytes: Distribution?
        let requestToDecodeMS: Distribution?
        let pacingKbps: Distribution?
        let targetKbps: Distribution?
        let stackBlockedMS: Double
        let acceleratedKeyframes: Int
        let datagrams: Int?
        let missing: Int?
        let skippedFrames: UInt32?
        let recoveredPackets: UInt32?
        let concealedAudio: UInt32?
    }

    struct Event: Encodable, Sendable {
        let event: String
        let path: String
        let width, height, fps, maximumKbps: Int
        let codec: String
        let summary: Summary
        #if DAYLIGHT_HOST_METRICS
        var controlReads: ControlReads?
        #endif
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
    func queuedKeyframe(at time: UInt64, accelerated: Bool, bytes: Int = 0) {
        state.withLock { $0?.queuedKeyframe(at: time, accelerated: accelerated, bytes: bytes) }
    }
    func releasedKeyframe(at time: UInt64) { state.withLock { $0?.releasedKeyframe(at: time) } }
    func feedback(_ value: DirectReceiverReport, target: Int, pacing: Double) {
        state.withLock { $0?.feedback(value, target: target, pacing: pacing) }
    }
    func recovered(milliseconds: Int) { state.withLock { $0?.recovered(milliseconds: milliseconds) } }
    func stackBlocked(_ blocked: Bool, at time: UInt64) { state.withLock { $0?.stackBlocked(blocked, at: time) } }

    /// Begin after the first picture. The session's serial queue calls this
    /// at start, every 30 seconds, and on disconnect or the five-minute limit.
    func record(local: Bool, configuration: DirectMediaConfiguration, elapsed: Duration, final: Bool) {
        let snapshot = state.withLock { current -> Measurements? in
            if elapsed == .zero && !final {
                current = Measurements()
                #if DAYLIGHT_HOST_METRICS
                if Self.traceControl { current?.controlReads = ControlReads(start: .now) }
                #endif
            }
            defer { if final { current = nil } }
            return current
        }
        guard let snapshot else { return }
        Self.output.async { [emit] in
            let event = Event(event: final ? "finished" : (elapsed == .zero ? "started" : "progress"),
                              path: local ? "local" : "internet",
                              width: configuration.width, height: configuration.height, fps: configuration.fps,
                              maximumKbps: configuration.maximumBitrateKbps,
                              codec: configuration.codec == .hevc ? "HEVC" : "H.264",
                              summary: snapshot.summary(duration: elapsed / .seconds(1)))
            #if DAYLIGHT_HOST_METRICS
            var measured = event
            measured.controlReads = snapshot.controlReads
            emit(measured)
            #else
            emit(event)
            #endif
        }
    }
}
#endif
