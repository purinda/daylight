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

        init(start: Int, maximum: Int) {
            controller = DirectBitrateController(startKbps: start, maximumKbps: maximum, at: 0)
        }

        /// How long a datagram arriving now would wait, in milliseconds.
        var queueMilliseconds: Double { Double(free > now ? free - now : 0) / 1e6 }

        /// Run for this long. Returns the target after each report.
        mutating func run(seconds: Double) -> [Int] {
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
                    let report = feedback.report(skippedPictures: 0, recoveredPackets: 0, concealedAudio: 0, at: now)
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
            if lost {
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

    func testAPolicerBelowTheStartingRateLeavesLessThanTenPercentLoss() {
        // Cut into the policer's range from above, the rate holds where loss
        // is below 10%, as WebRTC's loss rules do. Nothing tells the policer
        // from a poor radio link here without probing the path.
        var path = Simulation(start: 10_000, maximum: 10_000)
        path.capacityKbps = 6_000
        path.policerBucket = 3 * Double(Simulation.videoSize)
        _ = path.run(seconds: 5)
        let lostBefore = path.dropped, releasedBefore = path.released
        let held = path.run(seconds: 30)
        let lost = Double(path.dropped - lostBefore) / Double(path.released - releasedBefore)
        print("Simulated policer from the start: held \(held.min()!)...\(held.max()!) kbps, " +
              "loss \(String(format: "%.2f", lost * 100))%")
        XCTAssertLessThan(lost, DirectBitrateController.heavyLoss)
        XCTAssertGreaterThanOrEqual(Double(held.min()!) * Simulation.overhead, 6_000 * 0.8, Self.describe(held))
    }

    func testSomeRandomLossHoldsTheRate() {
        var path = Simulation(start: 10_000, maximum: 20_000)
        path.videoLossEvery = 20
        XCTAssertEqual(Set(path.run(seconds: 10)), [10_000])
    }

    func testHeavyRandomLossCutsInProportionAtMostEveryHalfSecond() {
        var path = Simulation(start: 10_000, maximum: 20_000)
        path.videoLossEvery = 5
        let targets = path.run(seconds: 2)
        // 20% loss cuts by 10% once the first sample closes, then every half second.
        let cuts = zip(targets.dropFirst(), targets).enumerated().filter { $1.0 < $1.1 }
        XCTAssertEqual(cuts.map(\.offset), [0, 5, 10, 15], Self.describe(targets))
        for (_, (after, before)) in cuts {
            XCTAssertEqual(Double(after) / Double(before), 0.9, accuracy: 0.002)
        }
        XCTAssertEqual(path.controller.latest?.loss ?? 0, 0.2, accuracy: 0.005)
        _ = path.run(seconds: 30)
        XCTAssertEqual(path.controller.kbps, path.controller.floorKbps)
    }

    func testLostVideoIsNotHiddenBySmallAudioDatagrams() {
        var path = Simulation(start: 2_000, maximum: 2_000)
        path.audio = true
        // One video datagram in seven is 14% of video, but under 10% of datagrams.
        path.videoLossEvery = 7
        let targets = path.run(seconds: 0.5)
        let loss = path.controller.latest?.loss ?? 0
        XCTAssertGreaterThan(loss, DirectBitrateController.heavyLoss)
        XCTAssertLessThan(loss, 1.0 / 7)
        XCTAssertLessThan(targets.last!, 2_000)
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
            let (report, sent, time) = ledger.next(datagrams: 4, lost: 1)
            _ = controller.receive(report, sent: sent, at: time)
            targets.append(controller.kbps)
        }
        // One loss in four proves little. A second of them is enough: 4 of 16 lost since the first report.
        XCTAssertEqual(targets, [10_000, 10_000, 10_000, 10_000, 8_750])
        XCTAssertEqual(controller.latest?.loss ?? 0, 0.25, accuracy: 1e-9)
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
