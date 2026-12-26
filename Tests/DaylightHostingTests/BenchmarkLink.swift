import Foundation

/// A deterministic link model for the two loopback routers. No clocks, sockets
/// or packet contents here. Time is in monotonic nanoseconds from the caller.
/// Each direction has its own serializer, jitter and loss sequence.
struct BenchmarkLink {
    private struct Profile: Decodable {
        struct Event: Decodable {
            let startMs, endMs: Int
            let capacityKbps, lossPpm: Int?
            let outage, holdUntilEnd: Bool?
        }

        let scenario: String
        let seed: UInt64
        let rttMs, jitterMs, capacityKbps, lossPpm: Int
        let events: [Event]
        let traceRate: Bool?
        let clientTrace: Bool?

        var valid: Bool {
            let rates = 1...10_000_000
            let loss = 0...1_000_000
            return !scenario.isEmpty && (0...5_000).contains(rttMs) && (0...rttMs / 2).contains(jitterMs)
                && rates.contains(capacityKbps) && loss.contains(lossPpm)
                && events.allSatisfy {
                    $0.startMs >= 0 && $0.startMs < $0.endMs
                        && ($0.holdUntilEnd != true || ($0.outage != true && $0.endMs - $0.startMs <= 5_000))
                        && rates.contains($0.capacityKbps ?? capacityKbps) && loss.contains($0.lossPpm ?? lossPpm)
                }
        }
    }

    private struct Direction {
        var ready: UInt64 = 0
        var previous: UInt64 = 0
        var ordinal: UInt64 = 0
    }

    /// A datagram already in flight when measurement starts belongs to setup.
    struct Flight {
        let arrival, deadline: UInt64
        let bytes, direction: Int
        let measured: Bool
    }

    /// Outer UDP traffic only. Router order is the order of STUN requests:
    /// the client (0) observes its address before inviting the host (1).
    /// No endpoint addresses, packet contents or port numbers are stored.
    struct Traffic: Codable {
        struct Bucket: Codable {
            let startMs: Int
            var packets = 0, bytes = 0, forwarded = 0, forwardedBytes = 0, queueDrops = 0
            var maxUDPPayloadBytes = 0
        }

        let direction: Int
        private(set) var lastArrivalMs, lastForwardMs: Int?
        private(set) var buckets: [Bucket] = []
        // The router sees UDP payloads without the 20-byte IPv4 and 8-byte
        // UDP headers. Count arrivals even when the model later drops them.
        private(set) var maxUDPPayloadBytes = 0, above1472 = 0

        // The router serialises arrivals and sends on one queue. A held
        // packet counts in its arrival bucket and again when actually sent.
        // Omit empty intervals so memory depends only on active intervals.
        private mutating func index(at ms: Int) -> Int {
            let startMs = ms / 250 * 250
            if buckets.last?.startMs != startMs { buckets.append(Bucket(startMs: startMs)) }
            return buckets.count - 1
        }

        mutating func arrived(bytes: Int, at ms: Int) {
            let i = index(at: ms)
            lastArrivalMs = ms
            buckets[i].packets += 1
            buckets[i].bytes += bytes
            buckets[i].maxUDPPayloadBytes = max(buckets[i].maxUDPPayloadBytes, bytes)
            maxUDPPayloadBytes = max(maxUDPPayloadBytes, bytes)
            if bytes > 1_472 { above1472 += 1 }
        }

        mutating func droppedFromQueue(at ms: Int) {
            let i = index(at: ms)
            buckets[i].queueDrops += 1
        }

        mutating func forwarded(bytes: Int, at ms: Int) {
            let i = index(at: ms)
            lastForwardMs = ms
            buckets[i].forwarded += 1
            buckets[i].forwardedBytes += bytes
        }
    }

    struct Report: Codable {
        let scenario: String
        let seed: UInt64
        var elapsedMs = 0.0
        var packets = 0, bytes = 0, delivered = 0, deliveredBytes = 0, heldPackets = 0
        var randomDrops = 0, outageDrops = 0, queueDrops = 0, sendErrors = 0, pending = 0
        var peakQueueMs = 0.0, meanDelayMs = 0.0, maxDelayMs = 0.0, maxSchedulerLagMs = 0.0
        var directions: [Traffic]?
        var startUptimeMs: UInt64?
    }

    private let profile: Profile
    private var start: UInt64?
    private var lanes = [Int: Direction]()
    private var traffic = [Int: Traffic]()
    private var counters: Report

    init(profile data: Data) throws {
        profile = try JSONDecoder().decode(Profile.self, from: data)
        guard profile.valid else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid link parameters"))
        }
        counters = Report(scenario: profile.scenario, seed: profile.seed)
    }

    mutating func begin(at now: UInt64) {
        if start == nil { start = now }
    }

    func report(at now: UInt64) -> Report {
        var result = counters
        if let start { result.elapsedMs = Double(now - start) / 1_000_000 }
        if profile.traceRate == true {
            if profile.clientTrace == true { result.startUptimeMs = start.map { $0 / 1_000_000 } }
            result.directions = traffic.values.sorted { $0.direction < $1.direction }
        }
        return result
    }

    /// Queue up to 250 ms of transmission per direction. FIFO delivery
    /// keeps the propagation model from introducing accidental reordering.
    mutating func schedule(bytes: Int, direction: Int, at now: UInt64, full: Bool = false) -> Flight? {
        var lane = lanes[direction, default: Direction()]
        defer { lanes[direction] = lane }
        let base = UInt64(profile.rttMs) * 500_000
        guard let start else {
            guard !full else { return nil }
            lane.previous = now + base
            return Flight(arrival: now, deadline: lane.previous, bytes: bytes, direction: direction, measured: false)
        }
        let elapsed = now - start
        let ms = Int(elapsed / 1_000_000)
        var rate = profile.capacityKbps, loss = profile.lossPpm
        var release: UInt64 = 0
        counters.packets += 1
        counters.bytes += bytes
        if profile.traceRate == true {
            traffic[direction, default: Traffic(direction: direction)].arrived(bytes: bytes, at: ms)
        }
        lane.ordinal += 1
        for event in profile.events where event.startMs <= ms && ms < event.endMs {
            if event.outage == true {
                counters.outageDrops += 1
                return nil
            }
            rate = event.capacityKbps ?? rate
            loss = event.lossPpm ?? loss
            if event.holdUntilEnd == true {
                // Buffer after serialisation. A hold delays delivery without
                // filling the bandwidth queue or deliberately losing packets.
                let remaining = UInt64(event.endMs - ms) * 1_000_000 - elapsed % 1_000_000
                release = max(release, now + remaining)
            }
        }

        let serialization = (UInt64(bytes) * 8_000_000 + UInt64(rate - 1)) / UInt64(rate)
        let finish = max(now, lane.ready) + serialization
        guard !full, finish - now <= 250_000_000 else {
            counters.queueDrops += 1
            if profile.traceRate == true { traffic[direction]?.droppedFromQueue(at: ms) }
            return nil
        }
        counters.peakQueueMs = max(counters.peakQueueMs, Double(finish - now) / 1_000_000)
        lane.ready = finish
        // Use stable router order, never the OS-assigned port, as the salt.
        let seed = profile.seed &+ UInt64(direction) &* 0xd1b54a32d192ed03
        if loss > 0, Self.mix(seed &+ lane.ordinal) % 1_000_000 < UInt64(loss) {
            counters.randomDrops += 1
            return nil
        }
        // Interpolate adjacent 100 ms samples so a packet train sees
        // correlated delay rather than independent per-packet noise.
        var propagation = base
        if profile.jitterMs > 0 {
            let range = UInt64(profile.jitterMs) * 1_000_000
            let slot = elapsed / 100_000_000
            let fraction = elapsed % 100_000_000
            let a = Self.mix(~seed &+ slot) % (2 * range + 1)
            let b = Self.mix(~seed &+ slot &+ 1) % (2 * range + 1)
            propagation = base - range + (a * (100_000_000 - fraction) + b * fraction) / 100_000_000
        }
        if release > finish { counters.heldPackets += 1 }
        lane.previous = max(lane.previous, max(release, finish) + propagation)
        counters.pending += 1
        return Flight(arrival: now, deadline: lane.previous, bytes: bytes, direction: direction, measured: true)
    }

    mutating func complete(_ packet: Flight, at now: UInt64, sent: Bool) {
        guard packet.measured else { return }
        counters.pending -= 1
        guard sent else { counters.sendErrors += 1; return }
        counters.delivered += 1
        counters.deliveredBytes += packet.bytes
        if profile.traceRate == true, let start {
            traffic[packet.direction]?.forwarded(bytes: packet.bytes, at: Int((now - start) / 1_000_000))
        }
        let delay = Double(now - packet.arrival) / 1_000_000
        counters.meanDelayMs += (delay - counters.meanDelayMs) / Double(counters.delivered)
        counters.maxDelayMs = max(counters.maxDelayMs, delay)
        counters.maxSchedulerLagMs = max(counters.maxSchedulerLagMs, Double(now - packet.deadline) / 1_000_000)
    }

    /// SplitMix64 finalizer for repeatable, independently indexed samples.
    private static func mix(_ input: UInt64) -> UInt64 {
        var x = input &+ 0x9e3779b97f4a7c15
        x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
        x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
        return x ^ (x >> 31)
    }
}
