import Foundation

/// The wire bytes released through each recent sequence number, so the
/// sender can tell how many bytes a report's sequence range carried.
/// Owned by the sender's queue.
struct DirectSendLog {
    /// Four seconds of datagrams at the highest bitrate a launch allows.
    static let capacity = 1 << 16
    /// Every wire byte released so far.
    private(set) var released: UInt64 = 0
    private var totals = [UInt32](repeating: 0, count: capacity)
    private var newest: UInt32?
    private var count = 0

    /// Record the next released datagram. Sequences are consecutive.
    mutating func release(_ sequence: UInt32, bytes: Int) {
        released += UInt64(bytes)
        totals[Int(sequence & UInt32(Self.capacity - 1))] = UInt32(truncatingIfNeeded: released)
        newest = sequence
        count = min(count + 1, Self.capacity)
    }

    /// The wrapping total released through this sequence, while it is recent.
    func released(through sequence: UInt32) -> UInt32? {
        guard let newest, Int(newest &- sequence) < count else { return nil }
        return totals[Int(sequence & UInt32(Self.capacity - 1))]
    }
}

/// The sender's own totals when a report arrives.
struct DirectSentTotals: Equatable {
    /// The send log's wrapping total through the report's highest sequence,
    /// or nil once that sequence has left the log.
    var throughHighest: UInt32?
    /// Video bytes encoded so far.
    var encoded: UInt64
    /// Wire bytes released so far, audio, parity and headers included.
    var released: UInt64
}

/// Adapts one direct desktop's video bitrate to its path from the client's
/// reports, between a floor and the user's ceiling, by the rules of
/// WebRTC's congestion control.
///
/// Loss is the share of bytes sent that never arrived, so small audio
/// datagrams cannot hide lost video. A standing queue is how far the least
/// delay of a report interval sits above the least of the last ten seconds.
/// A standing queue above 30 ms means the path is overloaded, and so does
/// loss with a short standing queue, as an active queue manager or a
/// shallow buffer keeps, or loss soon after the rate grew, as a policer
/// causes: the rate drops just below what the path delivered, which drains
/// any queue at once. Other loss above 10% cuts the rate in proportion to
/// the loss, as a poor radio link needs. A cut
/// relative to the rate comes at most every half second. Any loss or
/// standing queue, or a report without new datagrams, holds the rate. Once
/// the path has stayed clean for two seconds the rate grows by 8% a second,
/// though never beyond half as much again as the encoder used, so a quiet
/// desktop does not raise the rate without evidence that the path carries
/// it. Reports that stop for a second cut the rate by 30% for each silent
/// second. Owned by the sender's queue. Times are uptime nanoseconds.
struct DirectBitrateController {
    /// What the reports since the previous sample showed.
    struct Sample: Equatable {
        /// The share of the bytes sent that did not arrive. Reordering
        /// across samples evens out.
        var loss: Double
        /// What the path delivered, in wire bits.
        var wireKbps: Double
        /// What the path delivered, as the encoder bitrate it carries.
        var deliveredKbps: Double?
    }

    /// Judge loss over at least this many expected datagrams, or this long,
    /// so that a single loss among few datagrams does not swing the estimate.
    static let lossSample = 100
    static let lossSampleTime: UInt64 = 1_000_000_000
    /// Measure the encoder's output, and the share of wire bytes it makes
    /// up, over about this long, so that a keyframe still waiting in the
    /// pacer skews neither.
    static let usageWindow: UInt64 = 1_000_000_000
    static let heavyLoss = 0.10
    static let someLoss = 0.02
    /// Milliseconds of standing queue that make loss a sign of a full
    /// buffer rather than a poor link, that hold growth, and that alone
    /// mean the path is overloaded.
    static let congestionQueue = 3
    static let fullQueue = 5
    static let overloadedQueue = 30
    /// A slow link delays every datagram by its own transmission time,
    /// which is no queue. Discount one video datagram's time at the
    /// delivered rate, but never more than this many milliseconds, which a
    /// quiet desktop's low rate would otherwise suggest.
    static let largestTransmission = 10.0
    /// How far below the delivered rate an overload sets the target.
    static let drain = 0.85
    static let decreaseInterval: UInt64 = 500_000_000
    /// How long after a cut a shrinking queue counts as draining.
    static let drainingInterval: UInt64 = 1_000_000_000
    /// How long after the rate grew new loss counts as the path's own.
    static let growthEvidence: UInt64 = 2_000_000_000
    static let calmBeforeIncrease: UInt64 = 2_000_000_000
    /// Grow in steps no closer than this, which bounds encoder changes and notices.
    static let increaseInterval: UInt64 = 250_000_000
    static let increasePerSecond = 1.08
    /// Growth stops at this multiple of the encoder's output.
    static let usageHeadroom = 1.5
    /// Pacing at the path's capacity never falls below this multiple of the
    /// sender's average, which would hold back more than bursts.
    static let pacingHeadroom = 1.25
    /// A sender averaging this multiple of the capacity without overload
    /// shows the bottleneck has gone. Growth overshoots it a little first.
    static let capacityExceeded = 1.2
    static let silenceLimit: UInt64 = 1_000_000_000
    static let silenceCut = 0.7

    let floorKbps: Int
    let maximumKbps: Int
    /// The newest sample, and the standing queue in the newest report
    /// less a datagram's transmission time.
    private(set) var latest: Sample?
    private(set) var queueDelayMilliseconds = 0
    /// What the encoder produced over the usage window, and what the
    /// sender released, in wire bits.
    private(set) var encodedKbps: Double?
    private(set) var releasedKbps: Double?
    /// What the path delivered when it last saturated, in wire bits, until
    /// the sender's average exceeds it by a margin.
    private(set) var capacityKbps: Double?

    private struct Opening {
        var report: DirectReceiverReport
        var through: UInt32
        var sent: DirectSentTotals
        var time: UInt64
        /// The receiver's time covered since the opening report.
        var milliseconds = 0
    }

    private var rate: Double
    private var opening: Opening?
    private var lastHighest: UInt32?
    private var previousQueue = 0
    private var lastGrowth: UInt64?
    /// The sender's totals at the reports of the last usage window.
    private var history = [(time: UInt64, encoded: UInt64, released: UInt64)]()
    /// The share of wire bytes that is encoded video, over the usage window.
    private var videoShare: Double?
    /// Wire bytes released when the previous report arrived.
    private var releasedBefore: UInt64 = 0
    private var lastReport: UInt64
    private var lastDecrease: UInt64?
    private var lastSilenceCut: UInt64?
    private var calmSince: UInt64?
    private var lastIncrease: UInt64?

    /// The floor is 5% of the ceiling, at least 1 Mbps, and never above the start.
    init(startKbps: Int, maximumKbps: Int, at now: UInt64) {
        self.maximumKbps = max(1, maximumKbps)
        floorKbps = min(max(1, startKbps), max(1_000, maximumKbps / 20))
        rate = Double(min(max(startKbps, floorKbps), self.maximumKbps))
        lastReport = now
    }

    /// The target the encoder and pacer follow.
    var kbps: Int { Int(rate.rounded()) }

    /// The wire rate to pace at once the path has shown its capacity, so a
    /// keyframe waits in the sender rather than overflowing the path's
    /// buffer. Nil paces at the default multiple of the target.
    var pacingKbps: Double? {
        capacityKbps.map { max($0, Self.pacingHeadroom * (releasedKbps ?? 0)) }
    }

    /// Take one report and the sender's totals when it arrived. Returns the
    /// new target when it changed.
    mutating func receive(_ report: DirectReceiverReport, sent: DirectSentTotals, at now: UInt64) -> Int? {
        let previous = kbps
        lastReport = now
        lastSilenceCut = nil
        let arrived = report.highestSequence != lastHighest
        lastHighest = report.highestSequence
        measureUsage(sent, at: now)
        let fresh = sample(report, sent, at: now)
        if let fresh { latest = fresh }
        var transmission = 0.0
        if let wire = latest?.wireKbps, wire > 0 {
            let datagram = Double(DirectMediaDatagram.headerSize + DirectMediaDatagram.videoStride)
            transmission = min(Self.largestTransmission, datagram * 8 / wire)
        }
        let queue = Int(max(0, Double(report.queueDelayMilliseconds) - transmission).rounded())
        queueDelayMilliseconds = queue

        // A cut relative to the rate compounds if it repeats before its
        // effect reaches the reports, so it waits. One to just below the
        // delivered rate does not compound.
        var relative = Double.infinity, absolute = Double.infinity
        if let fresh, fresh.loss > Self.heavyLoss {
            relative = rate * (1 - 0.5 * fresh.loss)
        }
        // Loss is the path's own when it comes with a standing queue, or
        // soon after growth, which a poor radio link's loss does not follow.
        let grew = lastGrowth.map { now &- $0 < Self.growthEvidence } ?? false
        let overloaded = queue > Self.overloadedQueue
            || ((fresh?.loss ?? 0) >= Self.someLoss && (queue >= Self.congestionQueue || grew))
        // A queue that shrinks after a cut shows the cut working. Cutting
        // again on the delivered rate meanwhile only follows its noise down.
        let draining = queue < previousQueue
            && lastDecrease.map { now &- $0 < Self.drainingInterval } ?? false
        previousQueue = queue
        if overloaded, !draining {
            if let delivered = latest?.deliveredKbps {
                absolute = Self.drain * delivered
            } else {
                relative = min(relative, Self.drain * rate)
            }
        }
        let waited = lastDecrease.map { now &- $0 >= Self.decreaseInterval } ?? true
        let cut = min(absolute, waited ? relative : .infinity)
        if cut < rate {
            set(cut)
            lastDecrease = now
        }
        if absolute.isFinite, let wire = latest?.wireKbps, wire > 0 {
            // The path just saturated, so it delivered what it can carry.
            capacityKbps = wire
        }
        // Calm needs a sample, and datagrams still arriving.
        if min(absolute, relative) < rate || queue >= Self.fullQueue || !arrived
            || (latest?.loss ?? 1) >= Self.someLoss {
            calmSince = nil
        } else {
            let calm = calmSince ?? now
            calmSince = calm
            let increasing = calm &+ Self.calmBeforeIncrease
            if now >= increasing, lastIncrease.map({ now &- $0 >= Self.increaseInterval }) ?? true,
               let usage = encodedKbps {
                let from = max(lastIncrease ?? increasing, increasing)
                let grown = rate * pow(Self.increasePerSecond, Double(now &- from) / 1e9)
                let before = rate
                set(min(grown, max(rate, Self.usageHeadroom * usage)))
                lastIncrease = now
                if rate > before { lastGrowth = now }
            }
        }
        return kbps == previous ? nil : kbps
    }

    /// Call regularly. Cuts the target while reports have stopped, which
    /// means the control path, and likely the whole path, is congested.
    mutating func tick(at now: UInt64) -> Int? {
        guard now &- lastReport >= Self.silenceLimit,
              lastSilenceCut.map({ now &- $0 >= Self.silenceLimit }) ?? true else { return nil }
        let previous = kbps
        lastSilenceCut = now
        calmSince = nil
        set(rate * Self.silenceCut)
        return kbps == previous ? nil : kbps
    }

    /// Close a sample once enough datagrams were expected since it opened.
    private mutating func sample(_ report: DirectReceiverReport, _ sent: DirectSentTotals,
                                 at now: UInt64) -> Sample? {
        let releasedBefore = self.releasedBefore
        self.releasedBefore = sent.released
        guard var opening else {
            if let through = sent.throughHighest, report.receivedDatagrams > 0 {
                opening = Opening(report: report, through: through, sent: sent, time: now)
            }
            return nil
        }
        opening.milliseconds += report.intervalMilliseconds
        let expected = Int(Int32(bitPattern: report.highestSequence &- opening.report.highestSequence))
        guard expected >= Self.lossSample || now &- opening.time >= Self.lossSampleTime else {
            self.opening = opening
            return nil
        }
        guard expected > 0 else {
            // Nothing new arrived for a whole sample, although datagrams
            // left at least a report interval ago: the path lost them all.
            // The highest sequence has not moved, so neither has its total.
            self.opening = Opening(report: report, through: opening.through, sent: sent, time: now)
            return releasedBefore > opening.sent.released ? Sample(loss: 1, wireKbps: 0, deliveredKbps: 0) : nil
        }
        guard let through = sent.throughHighest else {
            // The range left the log before it could be measured. Start again.
            self.opening = nil
            return nil
        }
        self.opening = Opening(report: report, through: through, sent: sent, time: now)
        let sentBytes = Double(through &- opening.through)
        guard sentBytes > 0 else { return nil }
        let received = Double(report.receivedBytes &- opening.report.receivedBytes)
        guard opening.milliseconds > 0 else { return nil }
        let wire = received * 8 / Double(opening.milliseconds)
        // Wire bytes also carry audio, parity and headers.
        return Sample(loss: max(0, sentBytes - received) / sentBytes, wireKbps: wire,
                      deliveredKbps: videoShare.map { wire * $0 })
    }

    private mutating func measureUsage(_ sent: DirectSentTotals, at now: UInt64) {
        history.append((now, sent.encoded, sent.released))
        while history.count > 2, now &- history[1].time >= Self.usageWindow { history.removeFirst() }
        guard let first = history.first, now > first.time else { return }
        let encoded = Double(sent.encoded - first.encoded), released = Double(sent.released - first.released)
        let seconds = Double(now - first.time) / 1e9
        encodedKbps = encoded * 8 / seconds / 1000
        releasedKbps = released * 8 / seconds / 1000
        if released > 0 { videoShare = encoded / released }
        if let capacityKbps, let releasedKbps, releasedKbps > Self.capacityExceeded * capacityKbps {
            self.capacityKbps = nil
        }
    }

    private mutating func set(_ value: Double) {
        rate = min(Double(maximumKbps), max(Double(floorKbps), value))
    }
}

/// What one direct desktop showed about its path, for the next automatic
/// session's starting rate, by the rules LAN sessions follow. A cut that
/// keeps the target below 80% of the ceiling for six seconds of flowing
/// media lowers the next start by 20 points. Thirty seconds at the ceiling
/// raise it by 5 points, or only cancel the cut when one was confirmed.
/// Owned by the client's receive queue. Times are uptime nanoseconds.
struct DirectBitrateEvidence {
    static let confirmAfter: UInt64 = 6_000_000_000
    static let healthyAfter: UInt64 = 30_000_000_000
    static let cutBelow = 0.8
    static let cutPoints = -20
    static let healthyPoints = 5

    let maximumKbps: Int
    /// Signed percentage points. Zero means hold.
    private(set) var adjustment = 0
    private var kbps: Int
    private var cutSince: UInt64?
    private var ceilingSince: UInt64?
    private var confirmedLoss = false

    init(startKbps: Int, maximumKbps: Int, at now: UInt64) {
        self.maximumKbps = maximumKbps
        kbps = startKbps
        if startKbps >= maximumKbps { ceilingSince = now }
    }

    /// The host announced a new target.
    mutating func bitrate(_ kbps: Int, at now: UInt64) {
        if kbps < self.kbps {
            ceilingSince = nil
            if adjustment > 0 { adjustment = 0 }
            if Double(kbps) < Self.cutBelow * Double(maximumKbps), cutSince == nil { cutSince = now }
        }
        if Double(kbps) >= Self.cutBelow * Double(maximumKbps) { cutSince = nil }
        if kbps >= maximumKbps, ceilingSince == nil { ceilingSince = now }
        self.kbps = kbps
    }

    /// Call regularly. Only time with media flowing counts as evidence.
    mutating func update(active: Bool, at now: UInt64) {
        guard active else {
            if cutSince != nil { cutSince = now }
            if ceilingSince != nil { ceilingSince = now }
            return
        }
        if let cutSince, now &- cutSince >= Self.confirmAfter {
            confirmedLoss = true
            adjustment = Self.cutPoints
        }
        if let ceilingSince, now &- ceilingSince >= Self.healthyAfter {
            // Only a later clean session raises the start after a confirmed cut.
            adjustment = confirmedLoss ? 0 : Self.healthyPoints
        }
    }
}
