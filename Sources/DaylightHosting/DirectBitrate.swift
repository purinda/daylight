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
/// datagrams cannot hide lost video. It is judged over the samples of the
/// last second, or for signs of overload also over the newest sample, and
/// a rule acts on it only when the datagrams counted make it clear: random
/// loss among few datagrams would otherwise trip the rules by chance and
/// drive the rate down for no gain. A standing queue is how far the least
/// delay of a report interval sits above the least of the last ten seconds.
///
/// A standing queue above 30 ms means the path is overloaded, and so does
/// clear loss with a short standing queue, as an active queue manager or a
/// shallow buffer keeps, or loss that rises clearly soon after the rate
/// grew, as a policer causes: the rate drops just below what the path
/// delivered, which drains any queue at once. Other clear loss above 10%
/// cuts the rate in proportion to the loss, as a poor radio link needs. A
/// cut relative to the rate comes at most every half second. Clear loss, a
/// standing queue or a report without new datagrams holds the rate.
///
/// Loss that persists at a steady rate without a queue may still be a
/// policer's, which nothing else tells from a poor radio link's. The rate
/// then drops below what the path delivered for a few seconds, and stays
/// there only if the loss clears. Each probe that finds the loss is not
/// the rate's own doubles the wait before the next, up to a minute.
///
/// Once the path has stayed clean for two seconds the rate grows by 8% a
/// second, though never beyond half as much again as the encoder used, so
/// a quiet desktop does not raise the rate without evidence that the path
/// carries it. Reports that stop for a second cut the rate by 30% for each
/// silent second.
///
/// The packetizer gives parity only to pictures up to a size, which
/// VideoToolbox cannot hold pictures to, so at a high rate a busy desktop's
/// largest pictures go out as data alone, and any loss among their packets
/// loses them. When the client loses one, the rate drops until pictures like
/// the largest recent ones would fit with a margin, and grows no higher
/// until no such loss has come for ten seconds. Each such loss within a
/// minute of that hold ending doubles the next hold, up to a minute. Owned
/// by the sender's queue. Times are uptime nanoseconds.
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
        /// The wire bytes the sample expected.
        var sentBytes: Double
    }

    /// Bytes sent and lost over several samples.
    struct LossTally: Equatable {
        var sent = 0.0
        var lost = 0.0

        var loss: Double? { sent > 0 ? lost / sent : nil }

        /// The least loss the datagrams counted allow: the lower end of
        /// Wilson's score interval at the controller's confidence. Bytes
        /// count as full video datagrams.
        var lowerBound: Double {
            guard let loss else { return 0 }
            let datagrams = sent / Double(DirectMediaDatagram.headerSize + DirectMediaDatagram.videoStride)
            let z = DirectBitrateController.confidence, z2 = z * z
            let spread = z * (loss * (1 - loss) / datagrams + z2 / (4 * datagrams * datagrams)).squareRoot()
            return max(0, (loss + z2 / (2 * datagrams) - spread) / (1 + z2 / datagrams))
        }

        mutating func add(_ sample: Sample) {
            sent += sample.sentBytes
            lost += sample.sentBytes * sample.loss
        }
    }

    /// A lower rate held for a while to learn whether loss is the rate's own.
    private struct Probe {
        var restore: Double
        var restoreCapacity: Double?
        var lossBefore: Double
        /// Samples count once the lower rate has reached the reports.
        var measureFrom: UInt64
        var tally = LossTally()
    }

    /// Judge loss over at least this many expected datagrams, or this long,
    /// so that a single loss among few datagrams does not swing the estimate.
    static let lossSample = 100
    static let lossSampleTime: UInt64 = 1_000_000_000
    /// The rules judge loss over the samples of about this long.
    static let lossWindow: UInt64 = 1_000_000_000
    /// Standard errors by which loss must clear a threshold before a rule
    /// acts on it.
    static let confidence = 2.0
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
    /// How far below the delivered rate an overload or a probe sets the target.
    static let drain = 0.85
    static let decreaseInterval: UInt64 = 500_000_000
    /// How long after a cut a shrinking queue counts as draining.
    static let drainingInterval: UInt64 = 1_000_000_000
    /// How long a new rate takes to show in the reports.
    static let settle: UInt64 = 1_000_000_000
    /// How long after the rate grew new loss counts as the path's own.
    static let growthEvidence: UInt64 = 2_000_000_000
    /// Probe a steady rate whose loss has been clear for this long, and
    /// measure the loss before growth over this long.
    static let holdEvidence: UInt64 = 2_000_000_000
    static let probeMeasure: UInt64 = 2_000_000_000
    /// A probe keeps its lower rate only when the loss falls below the
    /// threshold that holds growth, and to at most this share of the loss
    /// before it.
    static let probeCleared = 0.5
    /// Each probe that finds the loss is not the rate's own doubles the
    /// wait before the next, from the first interval up to the longest.
    static let firstProbeInterval: UInt64 = 10_000_000_000
    static let longestProbeInterval: UInt64 = 60_000_000_000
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
    /// After a lost picture without parity, a picture like the largest
    /// recent one may fill this share of the packetizer's limit.
    static let parityMargin = 0.9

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
    #if DAYLIGHT_HOST_METRICS
    // Opted into by the synthetic benchmark only. Releasing bytes to QUIC
    // cannot by itself demonstrate that the path has gained capacity.
    var paceFromDelivery = false
    var probeDeliveryCapacity = false
    private(set) var probeCount = 0
    private static let deliveryStep = 1.125
    private var saturatedSince: UInt64?
    private var deliveryProbeStart: UInt64?
    #endif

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
    /// Samples of the hold evidence's length, and their loss over the
    /// whole of it and over the loss window.
    private var samples = [(time: UInt64, sample: Sample)]()
    private var steady = LossTally()
    private var recent = LossTally()
    /// When the current rate reached the reports.
    private var steadySince: UInt64
    /// Whether the newest growth step raised the rate, and the loss before
    /// the steps began.
    private var growing = false
    private var baselineLoss = 0.0
    private var probe: Probe?
    private var probeInterval = DirectBitrateController.firstProbeInterval
    private var nextProbe: UInt64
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
    /// The highest rate while pictures need it to keep parity, until the
    /// hold ends. Holds back off as probes do.
    private var parityCeiling: Double?
    private var parityHeldUntil: UInt64 = 0
    private var parityHold = DirectBitrateController.firstProbeInterval
    private var parityReleased: UInt64?

    /// The floor is 5% of the ceiling, at least 1 Mbps, and never above the start.
    init(startKbps: Int, maximumKbps: Int, at now: UInt64) {
        self.maximumKbps = max(1, maximumKbps)
        floorKbps = min(max(1, startKbps), max(1_000, maximumKbps / 20))
        rate = Double(min(max(startKbps, floorKbps), self.maximumKbps))
        lastReport = now
        steadySince = now &+ Self.settle
        nextProbe = now
    }

    /// The target the encoder and pacer follow.
    var kbps: Int { Int(rate.rounded()) }

    /// The highest target allowed while pictures need it to keep parity.
    var parityCeilingKbps: Int? { parityCeiling.map { Int($0.rounded()) } }

    /// The share of bytes lost over the loss window.
    var recentLoss: Double? { recent.loss }

    /// The wire rate to pace at once the path has shown its capacity, so a
    /// keyframe waits in the sender rather than overflowing the path's
    /// buffer. Nil paces at the default multiple of the target.
    var pacingKbps: Double? {
        #if DAYLIGHT_HOST_METRICS
        if paceFromDelivery {
            if probeDeliveryCapacity, deliveryProbeStart != nil {
                return capacityKbps.map { $0 * Self.deliveryStep }
            }
            return capacityKbps
        }
        #endif
        return capacityKbps.map { max($0, Self.pacingHeadroom * (releasedKbps ?? 0)) }
    }

    /// Recent delivery can justify a short, separately bounded keyframe
    /// probe. Never infer spare capacity from an empty queue alone, stale
    /// reports, or a receiver claiming more traffic than we sent.
    func keyframeKbps(at now: UInt64) -> Double? {
        guard capacityKbps == nil, parityCeiling == nil, probe == nil,
              let calmSince, now &- calmSince >= 300_000_000,
              now &- lastReport <= 2 * DirectMediaFeedback.reportInterval,
              let newest = samples.last, now &- newest.time <= 500_000_000,
              queueDelayMilliseconds < Self.congestionQueue,
              let loss = recent.loss, max(loss, newest.sample.loss) < 0.005,
              let releasedKbps else { return nil }
        return min(80_000, 4 * min(newest.sample.wireKbps, releasedKbps))
    }

    /// Take one report and the sender's totals when it arrived. Returns the
    /// new target when it changed.
    mutating func receive(_ report: DirectReceiverReport, sent: DirectSentTotals, at now: UInt64) -> Int? {
        let previous = kbps
        lastReport = now
        lastSilenceCut = nil
        if parityCeiling != nil, now >= parityHeldUntil {
            parityCeiling = nil
            parityReleased = now
        }
        let arrived = report.highestSequence != lastHighest
        lastHighest = report.highestSequence
        measureUsage(sent, at: now)
        let fresh = sample(report, sent, at: now)
        if let fresh { record(fresh, at: now) }
        var transmission = 0.0
        if let wire = latest?.wireKbps, wire > 0 {
            let datagram = Double(DirectMediaDatagram.headerSize + DirectMediaDatagram.videoStride)
            transmission = min(Self.largestTransmission, datagram * 8 / wire)
        }
        let queue = Int(max(0, Double(report.queueDelayMilliseconds) - transmission).rounded())
        queueDelayMilliseconds = queue

        // Loss rules act on new evidence only. A cut relative to the rate
        // compounds if it repeats before its effect reaches the reports, so
        // it waits. One to just below the delivered rate does not compound.
        let windowed = fresh == nil ? 0 : recent.lowerBound
        var relative = Double.infinity, absolute = Double.infinity
        if windowed > Self.heavyLoss, let loss = recent.loss {
            relative = rate * (1 - 0.5 * loss)
        }
        // Loss is the path's own when it comes with a standing queue, or
        // when it rises soon after growth, which a poor radio link's loss
        // does not follow. Loss that starts suddenly is clear in the newest
        // sample before the window shows it.
        var newest = LossTally()
        if let fresh { newest.add(fresh) }
        let clearLoss = max(windowed, newest.lowerBound)
        let grew = lastGrowth.map { now &- $0 < Self.growthEvidence } ?? false
        let overloaded = queue > Self.overloadedQueue
            || (clearLoss >= Self.someLoss && queue >= Self.congestionQueue)
            || (grew && clearLoss >= baselineLoss + Self.someLoss)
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
            set(cut, at: now)
            lastDecrease = now
            abandonProbe(at: now)
        }
        #if DAYLIGHT_HOST_METRICS
        if paceFromDelivery, let capacityKbps, let fresh, !overloaded,
           queue < Self.congestionQueue, fresh.loss < Self.someLoss,
           fresh.wireKbps > Self.capacityExceeded * capacityKbps {
            self.capacityKbps = nil
        }
        #endif
        if absolute.isFinite, let wire = latest?.wireKbps, wire > 0 {
            // The path just saturated, so it delivered what it can carry.
            capacityKbps = wire
        }
        if probe != nil {
            concludeProbe(at: now)
        } else if fresh != nil {
            startProbe(queue: queue, at: now)
        }
        #if DAYLIGHT_HOST_METRICS
        if paceFromDelivery, probeDeliveryCapacity {
            probeDelivery(fresh, healthy: arrived && !overloaded && queue < Self.congestionQueue, at: now)
        }
        #endif

        // Calm needs a sample, and datagrams still arriving.
        if min(absolute, relative) < rate || queue >= Self.fullQueue || !arrived || samples.isEmpty
            || recent.lowerBound >= Self.someLoss {
            calmSince = nil
            growing = false
        } else {
            let calm = calmSince ?? now
            calmSince = calm
            let increasing = calm &+ Self.calmBeforeIncrease
            if probe == nil, now >= increasing, lastIncrease.map({ now &- $0 >= Self.increaseInterval }) ?? true,
               let usage = encodedKbps {
                let from = max(lastIncrease ?? increasing, increasing)
                let grown = rate * pow(Self.increasePerSecond, Double(now &- from) / 1e9)
                let before = rate, baseline = steady.loss ?? 0
                set(min(grown, max(rate, Self.usageHeadroom * usage)), at: now)
                lastIncrease = now
                if rate > before {
                    // The loss before the steps began, at a steady rate.
                    if !growing { baselineLoss = baseline }
                    growing = true
                    lastGrowth = now
                } else {
                    growing = false
                }
            }
        }
        return kbps == previous ? nil : kbps
    }

    #if DAYLIGHT_HOST_METRICS
    /// Strict pacing can prevent delivery from ever exceeding the last
    /// bottleneck. Test a small step without raising the encoder target.
    /// Only the receiver can confirm it. A quiet desktop needs no probe.
    private mutating func probeDelivery(_ fresh: Sample?, healthy: Bool, at now: UInt64) {
        guard healthy, probe == nil, let capacityKbps,
              capacityKbps < Double(kbps) * DirectPacer.headroom else {
            saturatedSince = nil
            deliveryProbeStart = nil
            return
        }
        guard let fresh else { return }
        guard fresh.loss < Self.someLoss, fresh.wireKbps >= 0.9 * capacityKbps else {
            saturatedSince = nil
            deliveryProbeStart = nil
            return
        }
        if let started = deliveryProbeStart {
            guard now &- started >= Self.increaseInterval else { return }
            deliveryProbeStart = nil
            saturatedSince = nil
            // Leave margin for packet granularity, but require a real gain.
            guard fresh.wireKbps >= 1.075 * capacityKbps else { return }
            self.capacityKbps = min(fresh.wireKbps, capacityKbps * Self.deliveryStep)
        } else {
            let since = saturatedSince ?? now
            saturatedSince = since
            guard now &- since >= Self.increaseInterval else { return }
        }
        guard let confirmed = self.capacityKbps, confirmed < Double(kbps) * DirectPacer.headroom else { return }
        deliveryProbeStart = now
        probeCount += 1
    }
    #endif

    /// Call regularly. Cuts the target while reports have stopped, which
    /// means the control path, and likely the whole path, is congested.
    mutating func tick(at now: UInt64) -> Int? {
        guard now &- lastReport >= Self.silenceLimit,
              lastSilenceCut.map({ now &- $0 >= Self.silenceLimit }) ?? true else { return nil }
        let previous = kbps
        lastSilenceCut = now
        #if DAYLIGHT_HOST_METRICS
        saturatedSince = nil
        deliveryProbeStart = nil
        #endif
        calmSince = nil
        growing = false
        set(rate * Self.silenceCut, at: now)
        abandonProbe(at: now)
        return kbps == previous ? nil : kbps
    }

    /// The client lost a picture that went out without parity, which the
    /// packetizer gives only pictures of up to `limitBytes`. Drop the target
    /// until a picture of `bytesPerKbps`, the largest recent pictures' bytes
    /// per kilobit a second of their target, would fit with a margin, and
    /// hold the rate at most there. Returns the new target when it changed.
    mutating func lostWithoutParity(bytesPerKbps: Double, limitBytes: Int, at now: UInt64) -> Int? {
        guard bytesPerKbps > 0, limitBytes > 0 else { return nil }
        let previous = kbps
        let fit = min(Double(maximumKbps),
                      max(Double(floorKbps), Self.parityMargin * Double(limitBytes) / bytesPerKbps))
        if let ceiling = parityCeiling {
            // Lost during the hold: pictures were larger than it allowed for.
            parityCeiling = min(ceiling, fit)
        } else {
            // Lost soon after the previous hold ended: it ended too soon.
            if let released = parityReleased, now &- released < Self.longestProbeInterval {
                parityHold = min(2 * parityHold, Self.longestProbeInterval)
            } else {
                parityHold = Self.firstProbeInterval
            }
            parityCeiling = fit
        }
        parityHeldUntil = now &+ parityHold
        guard fit < rate else { return nil }
        set(fit, at: now)
        lastDecrease = now
        calmSince = nil
        growing = false
        abandonProbe(at: now)
        // The sample in progress holds the loss that cost the picture. Forget
        // it with the window, so the loss rules cannot cut for it as well.
        opening = nil
        return kbps == previous ? nil : kbps
    }

    private mutating func record(_ fresh: Sample, at now: UInt64) {
        latest = fresh
        samples.append((now, fresh))
        samples.removeAll { now &- $0.time >= Self.holdEvidence }
        steady = LossTally()
        recent = LossTally()
        for (time, sample) in samples {
            steady.add(sample)
            if now &- time < Self.lossWindow { recent.add(sample) }
        }
        if var probe, now >= probe.measureFrom {
            probe.tally.add(fresh)
            self.probe = probe
        }
    }

    /// Lower the rate below what the path delivered when clear loss has
    /// persisted at a steady rate without a queue.
    private mutating func startProbe(queue: Int, at now: UInt64) {
        guard now >= nextProbe, now >= steadySince &+ Self.holdEvidence, queue < Self.congestionQueue,
              steady.lowerBound >= Self.someLoss, let latest, let delivered = latest.deliveredKbps,
              max(Double(floorKbps), Self.drain * delivered) < rate else { return }
        probe = Probe(restore: rate, restoreCapacity: capacityKbps, lossBefore: steady.loss ?? 0,
                      measureFrom: now &+ Self.settle)
        set(Self.drain * delivered, at: now)
        lastDecrease = now
        // Pace at what the path delivered, as after an overload.
        if latest.wireKbps > 0 { capacityKbps = latest.wireKbps }
    }

    /// Keep the lower rate if the loss cleared there. Otherwise the loss
    /// was not the rate's own: restore the rate and wait longer next time.
    private mutating func concludeProbe(at now: UInt64) {
        guard let probe, now >= probe.measureFrom &+ Self.probeMeasure else { return }
        self.probe = nil
        if let after = probe.tally.loss, after < Self.someLoss, after <= Self.probeCleared * probe.lossBefore {
            probeInterval = Self.firstProbeInterval
            nextProbe = now &+ probeInterval
        } else {
            set(probe.restore, at: now)
            capacityKbps = probe.restoreCapacity
            nextProbe = now &+ probeInterval
            probeInterval = min(2 * probeInterval, Self.longestProbeInterval)
        }
    }

    /// Another signal lowered the rate, which ends the probe's question.
    private mutating func abandonProbe(at now: UInt64) {
        guard probe != nil else { return }
        probe = nil
        nextProbe = now &+ probeInterval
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
            guard releasedBefore > opening.sent.released else { return nil }
            return Sample(loss: 1, wireKbps: 0, deliveredKbps: 0,
                          sentBytes: Double(releasedBefore - opening.sent.released))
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
                      deliveredKbps: videoShare.map { wire * $0 }, sentBytes: sentBytes)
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
        #if DAYLIGHT_HOST_METRICS
        if paceFromDelivery { return }
        #endif
        if let capacityKbps, let releasedKbps, releasedKbps > Self.capacityExceeded * capacityKbps {
            self.capacityKbps = nil
        }
    }

    /// A new rate takes a while to reach the reports, so steady loss is
    /// measured from then. A lower rate also forgets the loss that caused
    /// it, which would otherwise cut again on the same evidence. The rate
    /// stays within any ceiling pictures need to keep parity.
    private mutating func set(_ value: Double, at now: UInt64) {
        let before = rate
        rate = min(parityCeiling ?? Double(maximumKbps), max(Double(floorKbps), value))
        if rate != before { steadySince = now &+ Self.settle }
        if rate < before {
            samples.removeAll()
            steady = LossTally()
            recent = LossTally()
        }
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
