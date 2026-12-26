import Foundation

/// Releases queued media datagrams no faster than a token bucket allows, so
/// a keyframe reaches the QUIC stack as a paced train instead of one burst.
/// Audio goes first and never waits for tokens, although it spends them.
/// A bounded number of datagrams can await the stack's completion at once.
/// The owner's serial queue makes every call and supplies the clock.
struct DirectPacer {
    enum Priority: Sendable {
        case audio, video
    }

    enum Decision: Equatable {
        case send(Data, Priority)
        /// The stack holds the maximum number of datagrams. Wait for a completion.
        case blocked
        /// Tokens are exhausted. Try again at this uptime in nanoseconds.
        case wait(until: UInt64)
        case idle
    }

    /// Pace video at this multiple of its target bitrate. A keyframe several
    /// times the average picture size drains over a few frame intervals.
    /// A path that has shown its capacity lowers the rate to that, so the
    /// keyframe waits here rather than overflowing the path's buffer.
    static let headroom = 2.5
    private static let burstSeconds = 0.002
    private static let stackSeconds = 0.008

    private(set) var bytesPerSecond: Double = 0
    private(set) var burstBytes: Double = 0
    private(set) var maximumInFlight = 0
    private(set) var inFlight = 0
    private(set) var queuedVideoBytes = 0
    private let datagramLength: Int
    private var tokens: Double = 0
    private var refilled: UInt64?
    private var audio = DatagramQueue()
    private var video = DatagramQueue()
    private var limited = false
    private var keyframe: (remaining: Int, rate: Double, until: UInt64)?
    private var nextProbe: UInt64 = 0

    init(videoKbps: Int, datagramLength: Int = DirectTransport.maximumDatagramSize) {
        self.datagramLength = datagramLength
        setRate(videoKbps: videoKbps)
        tokens = burstBytes
    }

    var queuedDatagrams: Int { audio.count + video.count }

    /// Admit new pictures against the base rate, even during a probe.
    var videoBacklogSeconds: Double { Double(queuedVideoBytes) / bytesPerSecond }

    mutating func follow(_ controller: DirectBitrateController, at now: UInt64) {
        // Credit the elapsed time at the rate that actually applied.
        if let active = keyframe, now < active.until {
            refill(now: now, rate: active.rate)
        } else {
            refill(now: now, rate: bytesPerSecond)
        }
        setRate(videoKbps: controller.kbps, capacityKbps: controller.pacingKbps,
                keyframeKbps: controller.keyframeKbps(at: now))
    }

    /// The capacity is in wire kilobits per second, every datagram included.
    mutating func setRate(videoKbps: Int, capacityKbps: Double? = nil, keyframeKbps: Double? = nil) {
        let kbps = min(Double(max(1, videoKbps)) * Self.headroom, capacityKbps.map { max(1, $0) } ?? .infinity)
        limited = capacityKbps != nil
        if let active = keyframe, limited || active.rate > min(2 * kbps, keyframeKbps ?? 0) * 125 {
            keyframe = nil
        }
        bytesPerSecond = kbps * 1000 / 8
        burstBytes = max(Double(2 * datagramLength), bytesPerSecond * Self.burstSeconds)
        tokens = min(tokens, burstBytes)
        maximumInFlight = max(8, min(64, Int(bytesPerSecond * Self.stackSeconds) / datagramLength))
    }

    /// Aim to drain a large recovery picture in one interval on a clean
    /// path. Double the refill rate at most, without adding any initial
    /// tokens or stack slots. Limit extra traffic to 64 KiB over normal
    /// pacing once per second. Never accelerate earlier or later pictures.
    mutating func beginKeyframe(datagrams: Int, fps: Int, keyframeKbps: Double?, at now: UInt64) -> Bool {
        guard let keyframeKbps, !limited, now >= nextProbe, inFlight < maximumInFlight,
              datagrams > 0, datagrams == video.count else { return false }
        let demand = Double(queuedVideoBytes) * Double(fps)
        let rate = min(demand, 2 * bytesPerSecond, keyframeKbps * 125)
        guard rate > bytesPerSecond else { return false }
        // Time before the probe earns only the usual credit.
        refill(now: now, rate: bytesPerSecond)
        let duration = min(0.06, 65_536 / (rate - bytesPerSecond))
        keyframe = (datagrams, rate, now + UInt64(duration * 1e9))
        nextProbe = now + 1_000_000_000
        return true
    }

    mutating func enqueue(_ datagram: Data, _ priority: Priority) {
        switch priority {
        case .audio: audio.append(datagram)
        case .video:
            video.append(datagram)
            queuedVideoBytes += datagram.count
        }
    }

    private mutating func refill(now: UInt64, rate: Double) {
        if let refilled, now > refilled {
            tokens = min(burstBytes, tokens + Double(now - refilled) * rate / 1e9)
        }
        refilled = max(refilled ?? now, now)
    }

    mutating func next(now: UInt64) -> Decision {
        if let active = keyframe, now >= active.until || inFlight >= maximumInFlight {
            keyframe = nil
        }
        let rate = keyframe?.rate ?? bytesPerSecond
        refill(now: now, rate: rate)
        guard !audio.isEmpty || !video.isEmpty else { return .idle }
        guard inFlight < maximumInFlight else { return .blocked }
        if let datagram = audio.popFirst() {
            tokens -= Double(datagram.count)
            inFlight += 1
            return .send(datagram, .audio)
        }
        // A positive balance releases one datagram. Debt delays the next one.
        guard tokens > 0, let datagram = video.popFirst() else {
            let nanoseconds = UInt64(((1 - tokens) / rate * 1e9).rounded(.up))
            return .wait(until: now + max(1, nanoseconds))
        }
        tokens -= Double(datagram.count)
        queuedVideoBytes -= datagram.count
        if var active = keyframe {
            active.remaining -= 1
            keyframe = active.remaining > 0 ? active : nil
        }
        inFlight += 1
        return .send(datagram, .video)
    }

    /// The stack consumed one released datagram, successfully or not.
    mutating func completed(failed: Bool = false) {
        precondition(inFlight > 0, "Completion without a released datagram")
        inFlight -= 1
        if failed { keyframe = nil }
    }

    /// Discard everything not yet released. Released datagrams stay counted
    /// until their completions arrive.
    mutating func removeQueued() {
        audio = DatagramQueue()
        video = DatagramQueue()
        queuedVideoBytes = 0
        keyframe = nil
    }
}

/// First in, first out without moving the remaining elements on removal.
private struct DatagramQueue {
    private var items = [Data]()
    private var head = 0

    var count: Int { items.count - head }
    var isEmpty: Bool { head == items.count }

    mutating func append(_ item: Data) { items.append(item) }

    mutating func popFirst() -> Data? {
        guard head < items.count else { return nil }
        let item = items[head]
        items[head] = Data()
        head += 1
        if head == items.count {
            items.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 1024, head * 2 >= items.count {
            items.removeFirst(head)
            head = 0
        }
        return item
    }
}
