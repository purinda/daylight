#if DAYLIGHT_HOST_METRICS
/// Synthetic streams only. No clock, scenario or link capacity from the router.
/// Compare the two responses to the same receiver evidence independently.
struct CongestionExperiment {
    let bufferGuard, emergencyBudget: Bool
    private let audio: Bool
    private var lastProgress: UInt64
    private var highest: UInt32?
    private var received: UInt32?
    private var through: UInt32
    private var pauseBoundary: UInt32?
    private(set) var interruptedAt: UInt64?
    private var clearSince: UInt64?
    private var lastLift: UInt64 = 0
    private var lastFrame: UInt64?
    private var previousRate: Int?
    private(set) var limitKbps: Int?

    init(bufferGuard: Bool, emergencyBudget: Bool, audio: Bool, at time: UInt64, released: UInt64) {
        self.bufferGuard = bufferGuard
        self.emergencyBudget = emergencyBudget
        self.audio = audio
        lastProgress = time
        through = UInt32(truncatingIfNeeded: released)
    }

    var paused: Bool { pauseBoundary != nil }
    var emergency: Bool { emergencyBudget && limitKbps != nil }

    /// Reserve room for compact audio, headers and feedback. Leave another
    /// quarter of the video allocation for packetization and parity.
    func videoKbps(normal: Int) -> Int {
        guard emergencyBudget, let limitKbps else { return normal }
        return min(normal, max(100, (limitKbps - (audio ? 125 : 35)) * 3 / 4))
    }

    func canSubmit(at time: UInt64, normal: Int, urgent: Bool) -> Bool {
        guard !paused else { return false }
        guard emergency, !urgent, let lastFrame else { return true }
        let rate = videoKbps(normal: normal)
        let fps: UInt64 = rate < 350 ? 5 : (rate < 800 ? 10 : 15)
        return time - lastFrame >= 1_000_000_000 / fps
    }

    mutating func submitted(at time: UInt64) { lastFrame = time }

    func accepts(submittedAt time: UInt64) -> Bool {
        !paused && (interruptedAt.map { time > $0 } ?? true)
    }

    /// Ignore stale snapshots. A high-water mark establishes progress,
    /// never successful receipt of every earlier fragment. The unsigned
    /// differences here have the same wrapping semantics as the send log.
    mutating func observe(_ report: DirectReceiverReport, sent: DirectSentTotals, queueMs: Int,
                          loss: Double, normal: Int, at time: UInt64) {
        guard report.receivedDatagrams > 0, let prefix = sent.throughHighest else { return }
        if let highest, Int32(bitPattern: report.highestSequence &- highest) < 0 { return }
        let previous = received
        received = report.receivedBytes
        guard highest != report.highestSequence else { return }
        highest = report.highestSequence
        through = prefix
        lastProgress = time
        if let pauseBoundary, Int32(bitPattern: prefix &- pauseBoundary) >= 0 {
            self.pauseBoundary = nil
            clearSince = nil
        }
        guard let previous, report.intervalMilliseconds > 0 else { return }
        let rate = Int(report.receivedBytes &- previous) * 8 / report.intervalMilliseconds
        guard rate > 0 else { return }
        // Use receiver time so reports accumulated behind a pause do not
        // imply unlimited throughput. Smooth single-interval packet jitter.
        let delivered = (rate + (previousRate ?? rate)) / 2
        previousRate = rate
        let behind = Int(UInt32(truncatingIfNeeded: sent.released) &- prefix)
        if queueMs >= 40 || loss >= 0.05 {
            clearSince = nil
            // No increase from a late burst. Recover only on clean progress.
            let cap = max(emergencyBudget ? 300 : 420, delivered * 9 / 10)
            limitKbps = min(limitKbps ?? cap, cap)
            // More than 350 ms of submissions beyond the last received
            // position. Keep a small, progressing keyframe intact.
            if queueMs >= 40 && behind > max(20_000, delivered * 350 / 8) {
                pause(at: time, released: sent.released)
            }
        } else if !paused && queueMs < 20 && loss < DirectBitrateController.someLoss, let limitKbps {
            if clearSince == nil { clearSince = time }
            guard let clearSince, time - clearSince >= 800_000_000, time - lastLift >= 500_000_000 else { return }
            lastLift = time
            let raised = limitKbps * 5 / 4
            self.limitKbps = raised >= Int(Double(normal) * DirectPacer.headroom) ? nil : raised
        } else {
            clearSince = nil
        }
    }

    /// Run even without feedback. Audio continues while video is held,
    /// so it can establish when the pre-pause traffic has passed. With
    /// video alone a lost tail needs a bounded probe to avoid deadlock.
    mutating func tick(at time: UInt64, released: UInt64) {
        if paused {
            if !audio, let interruptedAt, time - interruptedAt >= 800_000_000 {
                pauseBoundary = nil
                lastProgress = time
            }
            return
        }
        guard time - lastProgress >= 300_000_000,
              UInt32(truncatingIfNeeded: released) != through else { return }
        clearSince = nil
        limitKbps = min(limitKbps ?? 600, 600)
        pause(at: time, released: released)
    }

    private mutating func pause(at time: UInt64, released: UInt64) {
        guard bufferGuard, !paused else { return }
        pauseBoundary = UInt32(truncatingIfNeeded: released)
        interruptedAt = time
    }
}
#endif
