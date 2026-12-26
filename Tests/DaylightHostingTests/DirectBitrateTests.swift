import XCTest
@testable import DaylightHosting

final class DirectBitrateTests: XCTestCase {
    private static let millisecond: UInt64 = 1_000_000
    private static let second: UInt64 = 1_000_000_000

    /// A sender, a bottleneck and a receiver in virtual time. Each
    /// millisecond the encoder produces what its target and the desktop
    /// allow, and the sender releases it as full video datagrams, with a
    /// small audio datagram every 5 ms when audio plays. The bottleneck
    /// transmits one datagram at a time at its rate and drops arrivals
    /// that would wait beyond its queue limit. The receiver measures
    /// arrivals as the client does and reports at the client's interval.
    private struct Simulation {
        static let videoSize = 1146
        static let audioSize = 150
        /// Wire bytes per encoded byte of video: parity and headers.
        static let overhead = 1.25

        var controller: DirectBitrateController
        /// The bottleneck's rate in wire kilobits per second. Nil forwards everything at once.
        var capacityKbps: Double?
        /// Milliseconds of queue beyond which the bottleneck drops arrivals.
        var queueLimit = 60.0
        /// Police the rate instead: pass a datagram at once while this many
        /// bytes of credit remain, and drop it otherwise.
        var policerBucket: Double?
        /// Lose one video datagram in this many before the bottleneck. One loses them all.
        var videoLossEvery: Int?
        /// Lose each datagram with this probability before the bottleneck, as
        /// a poor radio link does. The sequence repeats from run to run.
        var randomLoss: Double?
        var audio = false
        /// What the desktop needs, which the encoder produces when its
        /// target allows. Nil needs everything, as noise does.
        var demandKbps: Double?
        private(set) var now: UInt64 = 0
        private(set) var released = 0
        private(set) var dropped = 0
        private(set) var peakQueue = 0.0
        /// Each report's time in milliseconds, standing queue, newest loss and the target after it.
        private(set) var trace = [(millisecond: Int, queue: Int, loss: Double?, kbps: Int)]()
        private var log = DirectSendLog()
        private var feedback = DirectMediaFeedback(at: 0)
        private var sequence: UInt32 = 0
        private var videoReleased = 0
        private var encoded = 0.0
        private var unsent = 0.0
        /// Datagrams on the bottleneck, by the time their last bit arrives.
        private var queue = [(arrival: UInt64, sequence: UInt32, size: Int, sent: UInt64)]()
        private var head = 0
        /// When the bottleneck finishes transmitting what it holds.
        private var free: UInt64 = 0
        private var tokens = 0.0
        private var refilled: UInt64 = 0
        private var random = SplitMix64(state: 1)

        init(start: Int, maximum: Int) {
            controller = DirectBitrateController(startKbps: start, maximumKbps: maximum, at: 0)
        }

        /// How long a datagram arriving now would wait, in milliseconds.
        var queueMilliseconds: Double { Double(free > now ? free - now : 0) / 1e6 }

        /// Run for this long. Returns the target after each report.
        mutating func run(seconds: Double, additionalDelayMS: Int = 0) -> [Int] {
            var targets = [Int]()
            for _ in 0..<Int(seconds * 1000) {
                now += DirectBitrateTests.millisecond
                let millisecond = now / DirectBitrateTests.millisecond
                let bytes = min(Double(controller.kbps), demandKbps ?? .infinity) / 8
                encoded += bytes
                unsent += bytes * Self.overhead
                while unsent >= Double(Self.videoSize) {
                    unsent -= Double(Self.videoSize)
                    videoReleased += 1
                    release(Self.videoSize, lost: videoLossEvery.map { videoReleased % $0 == 0 } ?? false)
                }
                if audio, millisecond % 5 == 0 { release(Self.audioSize, lost: false) }
                forward()
                if now % DirectMediaFeedback.reportInterval == 0 {
                    var report = feedback.report(skippedPictures: 0, recoveredPackets: 0, concealedAudio: 0, at: now)
                    report.queueDelayMilliseconds += additionalDelayMS
                    let sent = DirectSentTotals(throughHighest: log.released(through: report.highestSequence),
                                                encoded: UInt64(encoded), released: log.released)
                    _ = controller.receive(report, sent: sent, at: now)
                    _ = controller.tick(at: now)
                    targets.append(controller.kbps)
                    trace.append((Int(millisecond), report.queueDelayMilliseconds, controller.latest?.loss,
                                  controller.kbps))
                }
            }
            return targets
        }

        private mutating func release(_ size: Int, lost: Bool) {
            log.release(sequence, bytes: size)
            released += 1
            defer { sequence &+= 1 }
            if lost || randomLoss.map({ Double.random(in: 0..<1, using: &random) < $0 }) ?? false {
                dropped += 1
            } else if let capacityKbps, let policerBucket {
                tokens = min(policerBucket, tokens + Double(now - refilled) / 1e6 * capacityKbps / 8)
                refilled = now
                if tokens >= Double(size) {
                    tokens -= Double(size)
                    arrive(sequence, size, sent: now, at: now)
                } else {
                    dropped += 1
                }
            } else if let capacityKbps {
                guard queueMilliseconds <= queueLimit else {
                    dropped += 1
                    return
                }
                peakQueue = max(peakQueue, queueMilliseconds)
                // Kilobits per second are bits per millisecond.
                free = max(free, now) + UInt64(Double(size * 8) / capacityKbps * 1e6)
                queue.append((free, sequence, size, now))
            } else {
                arrive(sequence, size, sent: now, at: now)
            }
        }

        private mutating func forward() {
            while head < queue.count, queue[head].arrival <= now {
                let datagram = queue[head]
                head += 1
                arrive(datagram.sequence, datagram.size, sent: datagram.sent, at: datagram.arrival)
            }
            if head == queue.count {
                queue.removeAll(keepingCapacity: true)
                head = 0
            }
        }

        private mutating func arrive(_ sequence: UInt32, _ size: Int, sent: UInt64, at time: UInt64) {
            feedback.received(sequence: sequence, sent: UInt32(truncatingIfNeeded: sent / 1000), length: size,
                              at: time)
        }
    }

    /// A seeded generator, so simulated random loss repeats exactly.
    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return mixed ^ (mixed >> 31)
        }
    }

    /// Reports and sender totals built by hand, for exact cases.
    private struct Ledger {
        var highest: UInt32 = 0
        var received: UInt32 = 0
        var receivedBytes: UInt32 = 0
        var sentBytes: UInt32 = 0
        var encoded: UInt64 = 0
        var released: UInt64 = 0
        var time: UInt64 = 0

        mutating func next(datagrams: Int = 100, lost: Int = 0, size: Int = 1146, queue: Int = 0,
                           milliseconds: Int = 250) -> (DirectReceiverReport, DirectSentTotals, UInt64) {
            highest &+= UInt32(datagrams)
            received &+= UInt32(datagrams - lost)
            receivedBytes &+= UInt32((datagrams - lost) * size)
            sentBytes &+= UInt32(datagrams * size)
            released += UInt64(datagrams * size)
            encoded = UInt64(Double(released) / Simulation.overhead)
            time += UInt64(milliseconds) * DirectBitrateTests.millisecond
            let report = DirectReceiverReport(highestSequence: highest, receivedDatagrams: received,
                                              receivedBytes: receivedBytes, queueDelayMilliseconds: queue,
                                              intervalMilliseconds: milliseconds, skippedPictures: 0,
                                              recoveredPackets: 0, concealedAudio: 0)
            return (report, DirectSentTotals(throughHighest: sentBytes, encoded: encoded, released: released), time)
        }
    }

    private static func describe(_ targets: [Int]) -> String {
        targets.map { String($0) }.joined(separator: " ")
    }

    /// Reports in each second of simulated time.
    private static let perSecond = Int(1_000_000_000 / DirectMediaFeedback.reportInterval)

    // MARK: Controller on a simulated path

    func testKeyframeHeadroomNeedsFreshSustainedDeliveryWithoutLossOrQueue() {
        var controller = DirectBitrateController(startKbps: 8_000, maximumKbps: 8_000, at: 0)
        var ledger = Ledger()
        for index in 1...5 {
            let (report, sent, time) = ledger.next(size: 1_000, milliseconds: 100)
            _ = controller.receive(report, sent: sent, at: time)
            if index < 5 { XCTAssertNil(controller.keyframeKbps(at: time)) }
        }
        XCTAssertEqual(controller.keyframeKbps(at: ledger.time), 32_000)
        XCTAssertNil(controller.keyframeKbps(at: ledger.time + 300 * Self.millisecond))
        for (lost, queue) in [(1, 0), (0, 5), (0, 45)] {
            var affected = controller, next = ledger
            let (report, sent, time) = next.next(lost: lost, size: 1_000, queue: queue, milliseconds: 100)
            _ = affected.receive(report, sent: sent, at: time)
            XCTAssertNil(affected.keyframeKbps(at: time))
        }
    }

    func testIncompleteLossSampleImmediatelyWithdrawsKeyframeHeadroom() {
        var controller = DirectBitrateController(startKbps: 5_000, maximumKbps: 5_000, at: 0)
        var ledger = Ledger()
        for _ in 1...6 {
            let (report, sent, time) = ledger.next(milliseconds: 100)
            _ = controller.receive(report, sent: sent, at: time)
        }
        XCTAssertNotNil(controller.keyframeKbps(at: ledger.time))
        // Sequences are still moving, but this report cannot yet close a loss sample.
        for lost in [4, 0, 0] {
            let (report, sent, time) = ledger.next(datagrams: 30, lost: lost, milliseconds: 100)
            _ = controller.receive(report, sent: sent, at: time)
            XCTAssertEqual(controller.latest?.loss, 0)
            XCTAssertNil(controller.keyframeKbps(at: time))
        }
    }

    func testSuddenDelayWhileIdleCannotTeachThePacerAnAudioRate() {
        for demand in [0.0, 240.0] {
            var path = Simulation(start: 5_000, maximum: 5_000)
            path.audio = true
            _ = path.run(seconds: 3)
            path.demandKbps = demand
            // The radio pauses, then delivers the backlog with a large
            // delay offset. The desktop is static or barely changing.
            let targets = path.run(seconds: 1.8, additionalDelayMS: 1_837)
            XCTAssertEqual(Set(targets), [5_000], Self.describe(targets))
            XCTAssertNil(path.controller.pacingKbps)
            XCTAssertNil(path.controller.keyframeKbps(at: path.now))
            _ = path.run(seconds: 1)
            XCTAssertNil(path.controller.keyframeKbps(at: path.now))
            path.demandKbps = nil
            XCTAssertEqual(Set(path.run(seconds: 2)), [5_000])
            XCTAssertNil(path.controller.pacingKbps)
            XCTAssertNotNil(path.controller.keyframeKbps(at: path.now))
        }
    }

    func testDelayOffsetAtUnchangedDeliveryHoldsGrowthWithoutRepeatedCuts() {
        var path = Simulation(start: 5_000, maximum: 8_000)
        _ = path.run(seconds: 2)
        let targets = path.run(seconds: 1.8, additionalDelayMS: 1_837)
        XCTAssertEqual(Set(targets), [5_000], Self.describe(targets))
        XCTAssertNil(path.controller.pacingKbps)
        XCTAssertNil(path.controller.keyframeKbps(at: path.now))
    }

    func testFirstPictureAfterIdleDoesNotLearnThePreviousTrickleAsCapacity() {
        var controller = DirectBitrateController(startKbps: 5_000, maximumKbps: 5_000, at: 0)
        var ledger = Ledger()
        for _ in 1...12 {
            let (report, sent, time) = ledger.next(datagrams: 30, size: 154, milliseconds: 100)
            _ = controller.receive(report, sent: sent, at: time)
        }
        // The first new picture is in flight. This report still describes
        // an old, nearly static screen with audio and a few video packets.
        var (report, sent, time) = ledger.next(datagrams: 30, size: 200, queue: 1_837, milliseconds: 100)
        sent.encoded += 50_000
        sent.released += 60_000
        _ = controller.receive(report, sent: sent, at: time)
        XCTAssertEqual(controller.kbps, 5_000)
        XCTAssertNil(controller.pacingKbps)
    }

    func testSuddenTwoMegabitBottleneckWithAudioAndRecovery() {
        for limit in [60.0, 2_000.0] {
            var path = Simulation(start: 5_000, maximum: 5_000)
            path.audio = true
            path.queueLimit = limit
            _ = path.run(seconds: 3)
            path.capacityKbps = 2_000
            let onset = path.run(seconds: 0.2)
            print("Simulated 2 Mbps bottleneck, \(Int(limit)) ms buffer: \(Self.describe(onset)) kbps")
            XCTAssertLessThanOrEqual(path.controller.kbps, 1_500, Self.describe(onset))
            XCTAssertGreaterThan(path.controller.kbps, 1_100, Self.describe(onset))
            XCTAssertNil(path.controller.keyframeKbps(at: path.now))
            _ = path.run(seconds: 5)
            let lost = path.dropped
            let held = path.run(seconds: 8)
            XCTAssertEqual(path.dropped, lost, Self.describe(held))
            XCTAssertGreaterThan(held.min()!, 1_100, Self.describe(held))
            XCTAssertLessThan(held.max()!, 1_600, Self.describe(held))
            XCTAssertNil(path.controller.keyframeKbps(at: path.now))
            path.capacityKbps = nil
            let restored = path.run(seconds: 24)
            XCTAssertEqual(restored.max(), 5_000)
            XCTAssertEqual(restored.last, 5_000)
            XCTAssertNil(path.controller.pacingKbps)
        }
    }

    func testGenuineOverloadBelowTheEncoderFloorStillCutsToTheFloor() {
        var path = Simulation(start: 5_000, maximum: 5_000)
        path.audio = true
        path.queueLimit = 2_000
        _ = path.run(seconds: 3)
        path.capacityKbps = 750
        let targets = path.run(seconds: 0.3)
        XCTAssertEqual(targets.last, path.controller.floorKbps, Self.describe(targets))
        XCTAssertNil(path.controller.keyframeKbps(at: path.now))
    }

    func testCleanBusyPathGrowsEightPercentASecondAfterTwoCalmSeconds() {
        var path = Simulation(start: 10_000, maximum: 20_000)
        let targets = path.run(seconds: 14)
        // The second report closes the first sample, which starts the calm.
        let calm = 2 * Int(DirectMediaFeedback.reportInterval / Self.millisecond)
        let growth = Int((DirectBitrateController.calmBeforeIncrease + DirectBitrateController.increaseInterval)
            / Self.millisecond) + calm
        let first = path.trace.first { $0.kbps > 10_000 }
        XCTAssertEqual(first?.millisecond ?? 0, growth, accuracy: 100, Self.describe(targets))
        // Four seconds later the rate has grown by 8% a second, give or take a step.
        let later = path.trace.first { $0.millisecond == (first?.millisecond ?? 0) + 4_000 }?.kbps ?? 0
        XCTAssertEqual(Double(later), 10_000 * pow(1.08, 4.25), accuracy: 10_000 * 0.03)
        XCTAssertEqual(targets, targets.sorted())
        XCTAssertTrue(zip(targets.dropFirst(), targets).allSatisfy { Double($0) <= Double($1) * 1.025 },
                      "No step above 2.5%")
        XCTAssertEqual(targets.last, 20_000)
        XCTAssertEqual(path.dropped, 0)
    }

    func testOverloadDropsJustBelowTheBottleneckWithinTwoReportsAndHoldsWithoutLoss() {
        var path = Simulation(start: 10_000, maximum: 10_000)
        XCTAssertEqual(Set(path.run(seconds: 3)), [10_000])
        // The encoder's 12.5 Mbps on the wire meets 6 Mbps.
        path.capacityKbps = 6_000
        let reaction = path.run(seconds: 1)
        // 85% of the 4.8 Mbps of video the path delivered.
        let drained = reaction.firstIndex { Double($0) * Simulation.overhead <= 6_000 * 0.86 }
        XCTAssertLessThanOrEqual(drained ?? .max, 1, Self.describe(reaction))
        let lostBefore = path.dropped, releasedBefore = path.released
        let held = path.run(seconds: 30)
        let lost = Double(path.dropped - lostBefore) / Double(path.released - releasedBefore)
        let wire = held.map { Double($0) * Simulation.overhead / 6_000 }
        print("Simulated 6 Mbps bottleneck: reaction \(Self.describe(reaction)); held " +
              "\(held.min()!)...\(held.max()!) kbps, mean \(Int(wire.reduce(0, +) / Double(wire.count) * 100))% " +
              "of capacity, loss \(String(format: "%.2f", lost * 100))%, peak queue \(Int(path.peakQueue)) ms")
        XCTAssertGreaterThanOrEqual(wire.min()!, 0.8, Self.describe(held))
        XCTAssertLessThanOrEqual(wire.max()!, 1.1, Self.describe(held))
        XCTAssertGreaterThan(wire.reduce(0, +) / Double(wire.count), 0.88)
        XCTAssertEqual(lost, 0)
        // Keyframes now wait in the sender: the pace is the bottleneck's, or a
        // little above the sender's average near it, not 2.5 times the target.
        let pacing = path.controller.pacingKbps ?? .infinity
        XCTAssertGreaterThanOrEqual(pacing, 6_000 * 0.95)
        XCTAssertLessThanOrEqual(pacing, 6_000 * DirectBitrateController.pacingHeadroom * 1.1)

        // Once the sender's average clearly exceeds what the path carried, the bottleneck is gone.
        path.capacityKbps = nil
        _ = path.run(seconds: 16)
        XCTAssertNil(path.controller.pacingKbps)
        XCTAssertEqual(path.controller.kbps, 10_000)
    }

    func testDeepBufferIsDrainedBeforeAnythingIsLost() {
        var path = Simulation(start: 10_000, maximum: 10_000)
        path.queueLimit = 2_000
        _ = path.run(seconds: 3)
        path.capacityKbps = 6_000
        let targets = path.run(seconds: 20)
        print("Simulated deep buffer: \(Self.describe(Array(targets.prefix(24)))) ... peak queue " +
              "\(Int(path.peakQueue)) ms")
        XCTAssertEqual(path.dropped, 0)
        XCTAssertLessThanOrEqual(Double(targets[1]) * Simulation.overhead, 6_000 * 0.86, Self.describe(targets))
        // Two report intervals of overload, and no more.
        XCTAssertLessThan(path.peakQueue, 250)
        XCTAssertLessThan(path.controller.queueDelayMilliseconds, DirectBitrateController.fullQueue)
    }

    func testAShortManagedQueueThatDropsIsTreatedAsOverload() {
        // An active queue manager keeps the queue near 5 ms by dropping beyond it.
        var path = Simulation(start: 10_000, maximum: 10_000)
        path.queueLimit = 6
        _ = path.run(seconds: 3)
        path.capacityKbps = 6_000
        _ = path.run(seconds: 2)
        let lostBefore = path.dropped, releasedBefore = path.released
        let held = path.run(seconds: 30)
        let lost = Double(path.dropped - lostBefore) / Double(path.released - releasedBefore)
        let wire = held.map { Double($0) * Simulation.overhead / 6_000 }
        print("Simulated managed queue: held \(held.min()!)...\(held.max()!) kbps, mean " +
              "\(Int(wire.reduce(0, +) / Double(wire.count) * 100))% of capacity, " +
              "loss \(String(format: "%.2f", lost * 100))%")
        XCTAssertLessThan(lost, 0.01, Self.describe(held))
        XCTAssertGreaterThanOrEqual(wire.min()!, 0.7, Self.describe(held))
        XCTAssertGreaterThan(wire.reduce(0, +) / Double(wire.count), 0.85)
    }

    func testGrowingIntoAPolicerIsCaughtByTheLossThatFollows() {
        // A policer drops without queueing, so only the timing of its loss
        // tells it from a poor radio link's.
        var path = Simulation(start: 3_000, maximum: 10_000)
        path.capacityKbps = 6_000
        path.policerBucket = 3 * Double(Simulation.videoSize)
        _ = path.run(seconds: 15)
        let lostBefore = path.dropped, releasedBefore = path.released
        let held = path.run(seconds: 30)
        let lost = Double(path.dropped - lostBefore) / Double(path.released - releasedBefore)
        let wire = held.map { Double($0) * Simulation.overhead / 6_000 }
        print("Simulated policer met by growth: held \(held.min()!)...\(held.max()!) kbps, mean " +
              "\(Int(wire.reduce(0, +) / Double(wire.count) * 100))% of capacity, " +
              "loss \(String(format: "%.2f", lost * 100))%")
        XCTAssertLessThan(lost, 0.01, Self.describe(held))
        XCTAssertGreaterThanOrEqual(wire.min()!, 0.7, Self.describe(held))
        XCTAssertGreaterThan(wire.reduce(0, +) / Double(wire.count), 0.8)
    }

    func testAPolicerBelowTheStartingRateIsFoundByAProbe() {
        // Cut into the policer's range from above, loss below 10% stays
        // without a queue, as a poor radio link's would. A probe below what
        // the path delivered clears it, which only a limit's loss does.
        var path = Simulation(start: 10_000, maximum: 10_000)
        path.capacityKbps = 6_000
        path.policerBucket = 3 * Double(Simulation.videoSize)
        let found = path.run(seconds: 10)
        let probe = found.firstIndex { Double($0) * Simulation.overhead < 6_000 * DirectBitrateController.drain * 1.01 }
        XCTAssertNotNil(probe, Self.describe(found))
        let lostBefore = path.dropped, releasedBefore = path.released
        let held = path.run(seconds: 30)
        let lost = Double(path.dropped - lostBefore) / Double(path.released - releasedBefore)
        let wire = held.map { Double($0) * Simulation.overhead / 6_000 }
        print("Simulated policer from the start: probed after \(Double(probe ?? 0) / Double(Self.perSecond)) s, " +
              "held \(held.min()!)...\(held.max()!) kbps, mean " +
              "\(Int(wire.reduce(0, +) / Double(wire.count) * 100))% of capacity, " +
              "loss \(String(format: "%.2f", lost * 100))%")
        XCTAssertLessThan(lost, 0.01, Self.describe(held))
        XCTAssertGreaterThanOrEqual(wire.min()!, 0.7, Self.describe(held))
        XCTAssertGreaterThan(wire.reduce(0, +) / Double(wire.count), 0.8)
    }

    func testLossThatStaysThroughAProbeHoldsTheRateAndBacksOffTheProbes() {
        // 5% loss without a queue holds the rate. Three seconds of it at a
        // steady rate start a probe to 85% of the 9.5 Mbps of video
        // delivered. The loss stays there, so the rate returns and each
        // later probe waits twice as long, up to a minute.
        var path = Simulation(start: 10_000, maximum: 20_000)
        path.videoLossEvery = 20
        let targets = path.run(seconds: 120)
        var probes = [(start: Int, end: Int?, kbps: Int)]()
        for (entry, previous) in zip(path.trace.dropFirst(), path.trace) {
            if entry.kbps < 10_000, previous.kbps == 10_000 { probes.append((entry.millisecond, nil, entry.kbps)) }
            if entry.kbps == 10_000, previous.kbps < 10_000, !probes.isEmpty {
                probes[probes.count - 1].end = entry.millisecond
            }
        }
        XCTAssertEqual(probes.map(\.start), [3_000, 16_000, 39_000, 82_000], Self.describe(targets))
        for probe in probes {
            XCTAssertEqual(probe.end.map { $0 - probe.start }, 3_000, "Settling and measuring take three seconds")
            XCTAssertEqual(Double(probe.kbps), DirectBitrateController.drain * 9_500, accuracy: 9_500 * 0.01)
        }
        XCTAssertEqual(targets.max(), 10_000, "Clear loss holds growth")
        XCTAssertEqual(targets.last, 10_000)
    }

    func testRandomLossNeverDrivesTheRateDown() {
        // Light random loss is never clear in a second's datagrams, so the
        // rate grows as on a clean path.
        for loss in [0.005, 0.01, 0.015] {
            var path = Simulation(start: 3_000, maximum: 10_000)
            path.randomLoss = loss
            let targets = path.run(seconds: 30)
            XCTAssertEqual(targets, targets.sorted(), "\(loss * 100)% loss cut the rate: \(Self.describe(targets))")
            XCTAssertEqual(targets.last, 10_000, "\(loss * 100)% loss")
        }
        // Clearer random loss holds the rate, apart from probes that restore
        // it. A probe goes no deeper than 85% of what was delivered, give or
        // take a tenth for a short sample's measure of it.
        for loss in [0.03, 0.05, 0.08] {
            let depth = DirectBitrateController.drain * (1 - loss) * 0.9
            var high = Simulation(start: 10_000, maximum: 10_000)
            high.randomLoss = loss
            let held = high.run(seconds: 120)
            let mean = Double(held.reduce(0, +)) / Double(held.count)
            var low = Simulation(start: 3_000, maximum: 10_000)
            low.randomLoss = loss
            let lowHeld = low.run(seconds: 120)
            print("Simulated \(loss * 100)% random loss: from 10 Mbps held a mean of \(Int(mean)) kbps, " +
                  "lowest \(held.min()!); from 3 Mbps lowest \(lowHeld.min()!), median " +
                  "\(lowHeld.sorted()[lowHeld.count / 2]), last \(lowHeld.last!)")
            XCTAssertGreaterThan(mean, 0.95 * 10_000, "\(loss * 100)% loss")
            XCTAssertGreaterThanOrEqual(Double(held.min()!), depth * 10_000, "\(loss * 100)% loss")
            XCTAssertEqual(held.last, 10_000, "\(loss * 100)% loss")
            XCTAssertGreaterThanOrEqual(Double(lowHeld.min()!), depth * 3_000, "\(loss * 100)% loss")
            XCTAssertGreaterThanOrEqual(lowHeld.sorted()[lowHeld.count / 2], 3_000, "\(loss * 100)% loss")
        }
    }

    func testHeavyRandomLossCutsInProportionAtMostEveryHalfSecond() {
        var path = Simulation(start: 10_000, maximum: 20_000)
        path.videoLossEvery = 5
        let targets = path.run(seconds: 2)
        // 20% loss cuts by 10% once the first sample closes, then every half
        // second, once a sample since the cut has closed.
        let cuts = zip(targets.dropFirst(), targets).enumerated().filter { $1.0 < $1.1 }
        XCTAssertEqual(cuts.count, 4, Self.describe(targets))
        XCTAssertEqual(cuts.first?.offset, 0)
        for (cut, previous) in zip(cuts.dropFirst(), cuts) {
            XCTAssertTrue((5...6).contains(cut.offset - previous.offset), Self.describe(targets))
        }
        for (_, (after, before)) in cuts {
            XCTAssertEqual(Double(after) / Double(before), 0.9, accuracy: 0.002)
        }
        XCTAssertEqual(path.controller.latest?.loss ?? 0, 0.2, accuracy: 0.005)
        _ = path.run(seconds: 30)
        XCTAssertEqual(path.controller.kbps, path.controller.floorKbps)
    }

    func testLostVideoIsNotHiddenBySmallAudioDatagrams() {
        var path = Simulation(start: 2_000, maximum: 4_000)
        path.audio = true
        // One video datagram in seven is 14% of video, but under 10% of datagrams.
        path.videoLossEvery = 7
        let targets = path.run(seconds: 3)
        let datagrams = Double(path.dropped) / Double(path.released)
        let bytes = path.controller.recentLoss ?? 0
        XCTAssertLessThan(datagrams, DirectBitrateController.heavyLoss)
        XCTAssertGreaterThan(bytes, DirectBitrateController.heavyLoss)
        XCTAssertLessThan(bytes, 1.0 / 7)
        XCTAssertEqual(path.controller.latest?.loss ?? 0, bytes, accuracy: 0.03)
        // The loss is clear, so the rate never grows.
        XCTAssertEqual(targets.max(), 2_000)
    }

    func testAQuietDesktopDoesNotRaiseTheRateWithoutEvidence() {
        var path = Simulation(start: 5_000, maximum: 20_000)
        path.demandKbps = 1_500
        XCTAssertEqual(Set(path.run(seconds: 10)), [5_000])
        // Once the desktop is busy, growth resumes within a second and stays gradual.
        path.demandKbps = nil
        let busy = path.run(seconds: 2)
        XCTAssertGreaterThan(busy[Self.perSecond - 1], 5_000, Self.describe(busy))
        XCTAssertTrue(zip(busy, [5_000] + busy).allSatisfy { Double($0) <= Double($1) * 1.025 },
                      Self.describe(busy))
    }

    func testOverloadCutsBelowWhatAQuietEncoderUsed() {
        var path = Simulation(start: 10_000, maximum: 10_000)
        path.demandKbps = 5_000
        _ = path.run(seconds: 3)
        // The desktop's 5 Mbps is 6.25 Mbps on the wire.
        path.capacityKbps = 4_000
        let targets = path.run(seconds: 1)
        // Cutting to half the ceiling would change nothing. The target goes
        // below what the encoder used: 85% of the 3.2 Mbps of video delivered.
        XCTAssertLessThanOrEqual(Double(targets.last!), 4_000 / Simulation.overhead * 0.86, Self.describe(targets))
        let lostBefore = path.dropped
        _ = path.run(seconds: 10)
        XCTAssertEqual(path.dropped, lostBefore)
    }

    func testTotalLossWhileReportsStillArriveCutsEverySecond() {
        var path = Simulation(start: 10_000, maximum: 20_000)
        _ = path.run(seconds: 1)
        path.videoLossEvery = 1
        let targets = path.run(seconds: 3)
        XCTAssertEqual(path.controller.latest?.loss, 1, Self.describe(targets))
        // Nothing grows meanwhile, and a sample without arrivals closes after a second.
        let seconds = Self.perSecond
        XCTAssertEqual(Array(targets.prefix(seconds - 1)), Array(repeating: 10_000, count: seconds - 1))
        XCTAssertEqual(targets[seconds - 1], 5_000, Self.describe(targets))
        XCTAssertEqual(targets[2 * seconds - 1], 2_500, Self.describe(targets))
        XCTAssertEqual(targets.last, 1_250)
    }

    // MARK: Controller rules

    func testSilenceCutsThirtyPercentForEachSecondUntilReportsReturn() {
        var controller = DirectBitrateController(startKbps: 10_000, maximumKbps: 10_000, at: 0)
        XCTAssertNil(controller.tick(at: 500 * Self.millisecond))
        XCTAssertEqual(controller.tick(at: Self.second), 7_000)
        XCTAssertNil(controller.tick(at: 1_500 * Self.millisecond))
        XCTAssertEqual(controller.tick(at: 2 * Self.second), 4_900)
        var ledger = Ledger(time: 2 * Self.second)
        let (report, sent, time) = ledger.next()
        _ = controller.receive(report, sent: sent, at: time)
        XCTAssertNil(controller.tick(at: time + 900 * Self.millisecond))
        XCTAssertEqual(controller.tick(at: time + Self.second), 3_430)
        for second in 2...20 { _ = controller.tick(at: time + UInt64(second) * Self.second) }
        XCTAssertEqual(controller.kbps, controller.floorKbps)
    }

    func testAQuietDesktopsFewDatagramsAreJudgedTogether() {
        var controller = DirectBitrateController(startKbps: 10_000, maximumKbps: 10_000, at: 0)
        var ledger = Ledger()
        var targets = [Int]()
        for _ in 0..<5 {
            let (report, sent, time) = ledger.next(datagrams: 5, lost: 1)
            _ = controller.receive(report, sent: sent, at: time)
            targets.append(controller.kbps)
        }
        // A second of them closes a sample: 4 of 20 lost since the first
        // report. That is 20%, but so few datagrams could show it from 8%.
        XCTAssertEqual(controller.latest?.loss ?? 0, 0.2, accuracy: 1e-9)
        // A busier desktop's 100 more with the same loss make it clear.
        let (report, sent, time) = ledger.next(datagrams: 100, lost: 20)
        _ = controller.receive(report, sent: sent, at: time)
        targets.append(controller.kbps)
        XCTAssertEqual(targets, [10_000, 10_000, 10_000, 10_000, 10_000, 9_000])
    }

    func testLossIsClearOnlyWhenEnoughDatagramsShowIt() {
        func tally(datagrams: Double, loss: Double) -> DirectBitrateController.LossTally {
            let bytes = datagrams * Double(DirectMediaDatagram.headerSize + DirectMediaDatagram.videoStride)
            return DirectBitrateController.LossTally(sent: bytes, lost: bytes * loss)
        }
        // Wilson's score interval two standard errors below what was seen.
        XCTAssertEqual(tally(datagrams: 16, loss: 0.25).lowerBound, 0.1, accuracy: 1e-9)
        XCTAssertEqual(tally(datagrams: 100, loss: 0.2).lowerBound, (0.22 - 2 * 0.0017.squareRoot()) / 1.04,
                       accuracy: 1e-9)
        // The same 3% is unclear among 100 datagrams and clear among 2,000.
        XCTAssertLessThan(tally(datagrams: 100, loss: 0.03).lowerBound, DirectBitrateController.someLoss)
        XCTAssertGreaterThan(tally(datagrams: 2_000, loss: 0.03).lowerBound, DirectBitrateController.someLoss)
        XCTAssertGreaterThan(tally(datagrams: 1_000, loss: 1).lowerBound, 0.99)
        XCTAssertEqual(tally(datagrams: 1_000, loss: 0).lowerBound, 0)
        XCTAssertEqual(DirectBitrateController.LossTally().lowerBound, 0)
        XCTAssertNil(DirectBitrateController.LossTally().loss)
    }

    func testWrappingCountersAndReorderingNeverCountAsGain() {
        var controller = DirectBitrateController(startKbps: 10_000, maximumKbps: 10_000, at: 0)
        var ledger = Ledger(highest: .max - 150, received: .max - 10, receivedBytes: .max - 5_000,
                            sentBytes: .max - 3_000)
        var (report, sent, time) = ledger.next()
        _ = controller.receive(report, sent: sent, at: time)
        // Every counter wraps here. 20 of 100 lost is still 20%.
        (report, sent, time) = ledger.next(lost: 20)
        XCTAssertEqual(controller.receive(report, sent: sent, at: time), 9_000)
        XCTAssertEqual(controller.latest?.loss ?? 0, 0.2, accuracy: 1e-9)
        // Late datagrams counted in a later report make received exceed sent.
        (report, sent, time) = ledger.next(lost: -20)
        _ = controller.receive(report, sent: sent, at: time)
        XCTAssertEqual(controller.latest?.loss, 0)
    }

    func testAReportBeyondTheLogRestartsTheSample() {
        var controller = DirectBitrateController(startKbps: 10_000, maximumKbps: 10_000, at: 0)
        var ledger = Ledger()
        var (report, sent, time) = ledger.next()
        _ = controller.receive(report, sent: sent, at: time)
        (report, sent, time) = ledger.next(lost: 50)
        sent.throughHighest = nil
        XCTAssertNil(controller.receive(report, sent: sent, at: time))
        XCTAssertNil(controller.latest)
        // The next report opens a new sample and the one after closes it.
        for _ in 0..<2 {
            (report, sent, time) = ledger.next(lost: 30)
            _ = controller.receive(report, sent: sent, at: time)
        }
        XCTAssertEqual(controller.latest?.loss ?? 0, 0.3, accuracy: 1e-9)
    }

    func testTheFloorIsFivePercentOfTheCeilingButNeverAboveTheStart() {
        XCTAssertEqual(DirectBitrateController(startKbps: 50_000, maximumKbps: 150_000, at: 0).floorKbps, 7_500)
        XCTAssertEqual(DirectBitrateController(startKbps: 2_000, maximumKbps: 150_000, at: 0).floorKbps, 2_000)
        XCTAssertEqual(DirectBitrateController(startKbps: 1_000, maximumKbps: 1_000, at: 0).floorKbps, 1_000)
    }

    func testTheSendLogResolvesRecentSequencesAcrossWrap() {
        var log = DirectSendLog()
        XCTAssertNil(log.released(through: 0))
        var sequence = UInt32.max - 2
        for _ in 0..<5 {
            log.release(sequence, bytes: 1_000)
            sequence &+= 1
        }
        XCTAssertEqual(log.released(through: .max - 2), 1_000)
        XCTAssertEqual(log.released(through: 1), 5_000)
        XCTAssertEqual(log.released, 5_000)
        XCTAssertNil(log.released(through: 2), "Not yet released")
        XCTAssertNil(log.released(through: .max - 3), "Before the first")
        for _ in 0..<DirectSendLog.capacity {
            log.release(sequence, bytes: 1)
            sequence &+= 1
        }
        XCTAssertNil(log.released(through: 1), "Overwritten")
        XCTAssertEqual(log.released(through: sequence &- 1), UInt32(5_000 + DirectSendLog.capacity))
        XCTAssertEqual(log.released(through: sequence &- UInt32(DirectSendLog.capacity)), 5_001)
    }

    // MARK: Pictures without parity

    /// Run in report steps until the parity ceiling lifts. Returns the seconds it held.
    private static func hold(_ path: inout Simulation) -> Double {
        let start = path.now
        while path.controller.parityCeilingKbps != nil, path.now - start < 120 * second {
            _ = path.run(seconds: 0.1)
        }
        return Double(path.now - start) / 1e9
    }

    func testALostPictureWithoutParityCutsUntilTheLargestFitsAndHoldsThere() {
        var path = Simulation(start: 150_000, maximum: 150_000)
        _ = path.run(seconds: 2)
        XCTAssertEqual(path.controller.kbps, 150_000)
        // VideoToolbox's 4K keyframe at 150 Mbps: 1,928,879 bytes, twice what the packetizer protects.
        let keyframe = 1_928_879.0 / 150_000
        XCTAssertEqual(path.controller.lostWithoutParity(bytesPerKbps: keyframe, limitBytes: 936_184, at: path.now),
                       65_522)
        XCTAssertEqual(path.controller.parityCeilingKbps, 65_522)
        let held = path.run(seconds: 9.9)
        XCTAssertEqual(Set(held), [65_522], "Growth waits for the hold")
        _ = path.run(seconds: 0.1)
        XCTAssertNil(path.controller.parityCeilingKbps, "Ten seconds without another such loss")
        let regrown = path.run(seconds: 3)
        XCTAssertGreaterThan(regrown.last ?? 0, 78_000, "Growth resumes at 8% a second")
        XCTAssertTrue(zip(regrown.dropFirst(), regrown).allSatisfy { $0 >= $1 }, Self.describe(regrown))
    }

    func testEachLossSoonAfterAHoldEndsDoublesTheNextHoldUpToAMinute() {
        var path = Simulation(start: 10_000, maximum: 10_000)
        _ = path.run(seconds: 1)
        var holds = [Double]()
        for _ in 0..<5 {
            XCTAssertEqual(path.controller.lostWithoutParity(bytesPerKbps: 10, limitBytes: 100_000, at: path.now),
                           9_000)
            holds.append(Self.hold(&path))
            // The path regrows into pictures without parity and loses one a second later.
            _ = path.run(seconds: 1)
        }
        XCTAssertEqual(holds, [10, 20, 40, 60, 60])
        // A loss more than a minute after the hold ended starts again from ten seconds.
        _ = path.run(seconds: 60)
        _ = path.controller.lostWithoutParity(bytesPerKbps: 10, limitBytes: 100_000, at: path.now)
        XCTAssertEqual(Self.hold(&path), 10)
    }

    func testALossDuringTheHoldLowersTheCeilingAndRestartsIt() {
        var path = Simulation(start: 10_000, maximum: 10_000)
        _ = path.run(seconds: 1)
        XCTAssertEqual(path.controller.lostWithoutParity(bytesPerKbps: 10, limitBytes: 100_000, at: path.now), 9_000)
        _ = path.run(seconds: 5)
        // Pictures at the ceiling were a fifth larger than allowed for.
        XCTAssertEqual(path.controller.lostWithoutParity(bytesPerKbps: 12, limitBytes: 100_000, at: path.now), 7_500)
        XCTAssertEqual(path.controller.parityCeilingKbps, 7_500)
        _ = path.run(seconds: 5)
        // The same evidence again changes nothing but the hold's end.
        XCTAssertNil(path.controller.lostWithoutParity(bytesPerKbps: 12, limitBytes: 100_000, at: path.now))
        XCTAssertEqual(path.controller.kbps, 7_500)
        XCTAssertEqual(Self.hold(&path), 10, "Held ten seconds from the newest loss, not doubled")
    }

    func testTheCutStopsAtTheFloorAndACeilingAboveTheRateOnlyStopsGrowth() {
        var controller = DirectBitrateController(startKbps: 50_000, maximumKbps: 150_000, at: 0)
        // Larger than the limit even at the floor.
        XCTAssertEqual(controller.lostWithoutParity(bytesPerKbps: 1_000, limitBytes: 936_184, at: Self.second), 7_500)
        XCTAssertEqual(controller.parityCeilingKbps, 7_500)

        var path = Simulation(start: 8_000, maximum: 20_000)
        _ = path.run(seconds: 1)
        XCTAssertNil(path.controller.lostWithoutParity(bytesPerKbps: 10, limitBytes: 100_000, at: path.now))
        XCTAssertEqual(path.controller.parityCeilingKbps, 9_000)
        _ = path.run(seconds: 8.9)
        XCTAssertEqual(path.controller.kbps, 9_000, "Grew to the ceiling and stopped")
        _ = path.run(seconds: 2)
        XCTAssertNil(path.controller.parityCeilingKbps)
        XCTAssertGreaterThan(path.controller.kbps, 9_000)
    }

    func testOneLossNeverCutsTwiceWhicheverRuleHearsOfItFirst() {
        // Two clean reports open the window. The loss in the next one also
        // cost a picture without parity, whose keyframe request can arrive
        // before or after that report.
        func opened() -> (DirectBitrateController, Ledger) {
            var controller = DirectBitrateController(startKbps: 10_000, maximumKbps: 10_000, at: 0)
            var ledger = Ledger()
            for _ in 0..<2 {
                let (report, sent, time) = ledger.next()
                _ = controller.receive(report, sent: sent, at: time)
            }
            return (controller, ledger)
        }
        // Alone, losing half the interval's datagrams cuts to 8,750.
        var (lossOnly, ledger) = opened()
        var (report, sent, time) = ledger.next(lost: 50)
        XCTAssertEqual(lossOnly.receive(report, sent: sent, at: time), 8_750)

        for fit in [7_000, 9_000] {
            let bytesPerKbps = 0.9 * 100_000 / Double(fit)
            // The request first: the parity rule cuts, and forgets the
            // sample in progress with the loss it holds.
            var (parityFirst, early) = opened()
            _ = parityFirst.lostWithoutParity(bytesPerKbps: bytesPerKbps, limitBytes: 100_000,
                                              at: early.time + 50 * Self.millisecond)
            (report, sent, time) = early.next(lost: 50)
            XCTAssertNil(parityFirst.receive(report, sent: sent, at: time), "fit \(fit)")
            XCTAssertEqual(parityFirst.kbps, fit)
            // The report first: the loss rules cut, then the parity rule only
            // where it asks for less.
            var (lossFirst, late) = opened()
            (report, sent, time) = late.next(lost: 50)
            _ = lossFirst.receive(report, sent: sent, at: time)
            _ = lossFirst.lostWithoutParity(bytesPerKbps: bytesPerKbps, limitBytes: 100_000,
                                            at: time + 50 * Self.millisecond)
            XCTAssertEqual(lossFirst.kbps, min(8_750, fit))
            XCTAssertEqual(lossFirst.parityCeilingKbps, fit)
            // Neither order compounds the cuts, and clean reports cut no further.
            for (var controller, var ledger) in [(parityFirst, early), (lossFirst, late)] {
                XCTAssertGreaterThanOrEqual(controller.kbps, min(8_750, fit))
                let rate = controller.kbps
                for _ in 0..<4 {
                    (report, sent, time) = ledger.next()
                    _ = controller.receive(report, sent: sent, at: time)
                }
                XCTAssertEqual(controller.kbps, rate, "fit \(fit)")
            }
        }
    }

    // MARK: Evidence for the next session

    func testACutThatPersistsWithMediaFlowingLowersTheNextStart() {
        var evidence = DirectBitrateEvidence(startKbps: 20_000, maximumKbps: 20_000, at: 0)
        evidence.bitrate(15_000, at: Self.second)
        for second in 2...6 { evidence.update(active: true, at: UInt64(second) * Self.second) }
        XCTAssertEqual(evidence.adjustment, 0, "Six seconds have not passed")
        evidence.update(active: true, at: 7 * Self.second)
        XCTAssertEqual(evidence.adjustment, -20)
        // A recovery to the ceiling held for 30 s only cancels the cut.
        evidence.bitrate(20_000, at: 8 * Self.second)
        evidence.update(active: true, at: 37 * Self.second)
        XCTAssertEqual(evidence.adjustment, -20)
        evidence.update(active: true, at: 38 * Self.second)
        XCTAssertEqual(evidence.adjustment, 0)
    }

    func testOnlyTimeWithMediaFlowingCounts() {
        var evidence = DirectBitrateEvidence(startKbps: 20_000, maximumKbps: 20_000, at: 0)
        evidence.bitrate(10_000, at: 0)
        evidence.update(active: false, at: 5 * Self.second)
        evidence.update(active: true, at: 10 * Self.second)
        XCTAssertEqual(evidence.adjustment, 0, "The clock restarted at 5 s")
        evidence.update(active: true, at: 11 * Self.second)
        XCTAssertEqual(evidence.adjustment, -20)
    }

    func testThirtySecondsAtTheCeilingRaiseTheNextStartUnlessCut() {
        var evidence = DirectBitrateEvidence(startKbps: 10_000, maximumKbps: 20_000, at: 0)
        // Growing to the ceiling is not a cut, however long it takes.
        for kbps in stride(from: 11_000, through: 20_000, by: 1_000) {
            evidence.bitrate(kbps, at: UInt64(kbps / 1_000 - 10) * Self.second)
        }
        evidence.update(active: true, at: 39 * Self.second)
        XCTAssertEqual(evidence.adjustment, 0)
        evidence.update(active: true, at: 40 * Self.second)
        XCTAssertEqual(evidence.adjustment, 5)
        // A later cut withdraws the increase at once, even a small one.
        evidence.bitrate(19_000, at: 41 * Self.second)
        XCTAssertEqual(evidence.adjustment, 0)
    }

    // MARK: Feedback

    func testFeedbackCountsDistinctDatagramsAcrossWrap() {
        var feedback = DirectMediaFeedback(at: 0)
        var time: UInt64 = 0
        func receive(_ sequence: UInt32, length: Int = 100) {
            time += Self.millisecond
            feedback.received(sequence: sequence, sent: UInt32(truncatingIfNeeded: time / 1000), length: length,
                              at: time)
        }
        for sequence in [UInt32.max - 2, .max - 1, .max, 0, 1] { receive(sequence) }
        receive(.max)
        receive(0)
        // Out of order but new.
        receive(5)
        receive(3)
        var report = feedback.report(skippedPictures: 2, recoveredPackets: 3, concealedAudio: 4, at: time)
        XCTAssertEqual(report.highestSequence, 5)
        XCTAssertEqual(report.receivedDatagrams, 7, "Duplicates are not counted")
        XCTAssertEqual(report.receivedBytes, 700)
        XCTAssertEqual([report.skippedPictures, report.recoveredPackets, report.concealedAudio], [2, 3, 4])
        // Far ahead, then one too old to tell from a duplicate.
        receive(5 + UInt32(DirectMediaFeedback.window) + 10)
        receive(4)
        receive(6 + UInt32(DirectMediaFeedback.window))
        report = feedback.report(skippedPictures: 0, recoveredPackets: 0, concealedAudio: 0, at: time)
        XCTAssertEqual(report.highestSequence, 5 + UInt32(DirectMediaFeedback.window) + 10)
        XCTAssertEqual(report.receivedDatagrams, 9)
    }

    func testFeedbackMeasuresTheStandingQueueWhateverTheClockOffset() {
        var feedback = DirectMediaFeedback(at: 0)
        // The host's clock is far from the client's and wraps meanwhile.
        let offset: UInt32 = .max - 3_000_000
        var sequence: UInt32 = 0
        func arrive(at time: UInt64, delay: UInt64) {
            let sent = UInt32(truncatingIfNeeded: (time - delay) / 1000) &+ offset
            feedback.received(sequence: sequence, sent: sent, length: 1000, at: time)
            sequence += 1
        }
        var time = 5 * Self.second
        // A 20 ms path, with jitter of up to 10 ms.
        for index in 0..<50 {
            time += 5 * Self.millisecond
            arrive(at: time, delay: (20 + UInt64(index % 11)) * Self.millisecond)
        }
        XCTAssertTrue(feedback.active)
        var report = feedback.report(skippedPictures: 0, recoveredPackets: 0, concealedAudio: 0, at: time)
        XCTAssertEqual(report.queueDelayMilliseconds, 0, "Jitter above the least delay is not a queue")
        XCTAssertFalse(feedback.active)
        // A standing queue of 70 ms: no datagram arrives faster.
        for index in 0..<50 {
            time += 5 * Self.millisecond
            arrive(at: time, delay: (90 + UInt64(index % 11)) * Self.millisecond)
        }
        report = feedback.report(skippedPictures: 0, recoveredPackets: 0, concealedAudio: 0, at: time)
        XCTAssertEqual(report.queueDelayMilliseconds, 70)
        // Ten seconds later the old minimum has expired, and a longer path is the new normal.
        time += 10 * Self.second
        for index in 0..<50 {
            time += 5 * Self.millisecond
            arrive(at: time, delay: (90 + UInt64(index % 11)) * Self.millisecond)
        }
        report = feedback.report(skippedPictures: 0, recoveredPackets: 0, concealedAudio: 0, at: time)
        XCTAssertEqual(report.queueDelayMilliseconds, 0)
        XCTAssertEqual(report.intervalMilliseconds, 10_250)
    }
}
