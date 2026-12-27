#if DAYLIGHT_HOST_METRICS
/// Benchmark only. One writer on the media queue. Sequence progress is an
/// observation of later traffic, never an acknowledgement of a whole frame.
struct DirectRecoveryTrace: Encodable {
    enum Kind: String, Encodable {
        case request, ignored, deferred, force, queued, first, last, feedback, end
        case smallRecovery, capacityProbe
        case guardPause, guardResume, emergencyEnter, emergencyExit, budgetedKeyframe
    }

    struct Event: Encodable {
        let elapsedMs: Int
        let kind: Kind
        let picture, sequence: UInt32?
        let bytes: Int?
        let rates: Rates?
    }

    struct Rates: Encodable {
        let targetKbps, pacingKbps, queuedBytes: Int
        let capacityKbps, releasedKbps, receivedKbps: Int?
    }

    private struct Pending {
        let picture: UInt32
        let first, last: Int
        let deliveryIndex: Int?
    }

    /// Observe the packetizer's actual output, including multi-block pictures.
    /// Never retain payloads or add metadata to the wire.
    struct Packets: Encodable {
        private(set) var data = 0, parity = 0

        mutating func observe(_ packet: UnsafeRawBufferPointer) {
            guard packet.count >= 32 else { return }
            let info = UInt32(littleEndian: packet.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
            let index = (info >> 12) & 0x3ff
            if index < (info >> 22) { data += 1 } else { parity += 1 }
        }
    }

    struct Delivery: Encodable {
        let picture: UInt32
        let packets: Packets
        var released = 0
    }

    private enum CodingKeys: CodingKey {
        case events, truncated, audioBytes, videoBytes, paceFromDelivery, waitForProgress
        case compactAudio, smallKeyframes, probeDeliveryCapacity, compactBytes, compactPackets, delivery
        case bufferGuard, emergencyBudget, guardPauses, guardResumes, discardedVideoPackets
        case emergencyEntries, emergencyExits, budgetedFrames, budgetedKeyframes, oversizeKeyframes
        case minimumVideoKbps, minimumFrameBudgetBytes
    }
    private let start: UInt64
    private var pending: [Pending] = []
    private(set) var events: [Event] = []
    private(set) var delivery: [Delivery]?
    private(set) var truncated = false
    private(set) var audioBytes = 0
    private(set) var videoBytes = 0

    private(set) var compactPackets = 0
    private(set) var compactBytes = 0
    let paceFromDelivery, waitForProgress: Bool
    let compactAudio, smallKeyframes, probeDeliveryCapacity: Bool
    let bufferGuard, emergencyBudget: Bool
    private(set) var guardPauses = 0, guardResumes = 0, discardedVideoPackets = 0
    private(set) var emergencyEntries = 0, emergencyExits = 0
    private(set) var budgetedFrames = 0, budgetedKeyframes = 0, oversizeKeyframes = 0
    private(set) var minimumVideoKbps = 0, minimumFrameBudgetBytes = 0

    init(start: UInt64, paceFromDelivery: Bool = false, waitForProgress: Bool = false,
         compactAudio: Bool = false, smallKeyframes: Bool = false, probeDeliveryCapacity: Bool = false,
         traceDelivery: Bool = false, bufferGuard: Bool = false, emergencyBudget: Bool = false) {
        self.start = start
        self.paceFromDelivery = paceFromDelivery
        self.waitForProgress = waitForProgress
        self.compactAudio = compactAudio
        self.smallKeyframes = smallKeyframes
        self.probeDeliveryCapacity = probeDeliveryCapacity
        self.bufferGuard = bufferGuard
        self.emergencyBudget = emergencyBudget
        delivery = traceDelivery ? [] : nil
    }

    mutating func record(_ kind: Kind, at time: UInt64, picture: UInt32? = nil,
                         sequence: UInt32? = nil, bytes: Int? = nil, rates: Rates? = nil) {
        guard events.count < 8_192 else { truncated = true; return }
        events.append(Event(elapsedMs: Int((time - start) / 1_000_000), kind: kind,
                            picture: picture, sequence: sequence, bytes: bytes, rates: rates))
    }

    mutating func transition(_ kind: Kind, at time: UInt64, rates: Rates) {
        switch kind {
        case .guardPause: guardPauses += 1
        case .guardResume: guardResumes += 1
        case .emergencyEnter: emergencyEntries += 1
        case .emergencyExit: emergencyExits += 1
        default:
            assertionFailure("Expected a congestion transition")
            return
        }
        record(kind, at: time, rates: rates)
    }

    /// Count encoder output, including delta frames. For keyframes the queued
    /// event carries the actual size and this event carries the requested limit.
    mutating func budgeted(picture: UInt32, keyframe: Bool, bytes: Int, budget: Int, kbps: Int, at time: UInt64) {
        minimumVideoKbps = budgetedFrames == 0 ? kbps : min(minimumVideoKbps, kbps)
        minimumFrameBudgetBytes = budgetedFrames == 0 ? budget : min(minimumFrameBudgetBytes, budget)
        budgetedFrames += 1
        guard keyframe else { return }
        budgetedKeyframes += 1
        if bytes > budget { oversizeKeyframes += 1 }
        record(.budgetedKeyframe, at: time, picture: picture, bytes: budget)
    }

    /// Reclaimed ordinals may be reused. Preserve partial delivery evidence
    /// while retiring all pending matches against the discarded queue.
    mutating func discardPending(_ count: Int) {
        discardedVideoPackets += count
        pending.removeAll(keepingCapacity: true)
    }

    // Track video ordinals separately from packet sequences. Audio can
    // interleave and a new keyframe can be queued before the last one leaves.
    mutating func queued(_ picture: UInt32, bytes: Int, first: Int, last: Int,
                         rates: Rates, at time: UInt64, packets: Packets? = nil) {
        guard pending.count < 64 else { truncated = true; return }
        let index = delivery?.count
        if let index {
            guard index < 256, let packets, packets.data + packets.parity == last - first + 1
            else { truncated = true; return }
            delivery?.append(Delivery(picture: picture, packets: packets))
        }
        pending.append(Pending(picture: picture, first: first, last: last, deliveryIndex: index))
        record(.queued, at: time, picture: picture, bytes: bytes, rates: rates)
    }

    mutating func releasedAudio(bytes: Int, compact: Bool = false) {
        audioBytes += bytes
        if compact {
            compactPackets += 1
            compactBytes += bytes
        }
    }

    mutating func released(video: Int, bytes: Int, sequence: UInt32, at time: UInt64) {
        videoBytes += bytes
        guard let next = pending.first else { return }
        if let index = next.deliveryIndex, video >= next.first { delivery?[index].released += 1 }
        if video == next.first { record(.first, at: time, picture: next.picture, sequence: sequence) }
        if video == next.last {
            record(.last, at: time, picture: next.picture, sequence: sequence)
            pending.removeFirst()
        }
    }
}

/// Use observed congestion, never a benchmark's schedule, to enter recovery.
/// A quiet feedback channel is itself evidence. Require two clean seconds
/// before switching sound back to the normal packet format.
struct RecoveryWindow {
    private var lastReport: UInt64?
    private var congestedAt: UInt64?

    mutating func observe(at now: UInt64, queueMs: Int, loss: Double, cut: Bool) {
        if cut || queueMs >= DirectBitrateController.overloadedQueue || loss >= DirectBitrateController.someLoss
            || silent(at: now) {
            congestedAt = now
        }
        lastReport = now
    }

    private func silent(at now: UInt64) -> Bool {
        lastReport.map { now &- $0 >= DirectBitrateController.silenceLimit } ?? false
    }

    func active(at now: UInt64) -> Bool {
        silent(at: now) || (congestedAt.map { now &- $0 < 2_000_000_000 } ?? false)
    }
}
#endif
