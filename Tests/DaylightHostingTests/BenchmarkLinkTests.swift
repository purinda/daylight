import Foundation
import XCTest

final class BenchmarkLinkTests: XCTestCase {
    private func model(rate: Int = 8_000, loss: Int = 0, jitter: Int = 0,
                       events: String = "[]", traceRate: Bool = false, clientTrace: Bool = false) throws -> BenchmarkLink {
        let json = """
        {"scenario":"test","seed":42,"rttMs":150,"jitterMs":\(jitter),
        "capacityKbps":\(rate),"lossPpm":\(loss),"events":\(events),"traceRate":\(traceRate),"clientTrace":\(clientTrace)}
        """
        return try BenchmarkLink(profile: Data(json.utf8))
    }

    func testRouterClockOriginIsOptInAndExcludesWarmup() throws {
        for enabled in [false, true] {
            var link = try model(traceRate: true, clientTrace: enabled)
            XCTAssertNil(link.report(at: 123).startUptimeMs)
            link.begin(at: 1_234_567_890)
            link.begin(at: 1_999_000_000)
            XCTAssertEqual(link.report(at: 2_000_000_000).startUptimeMs, enabled ? 1234 : nil)
        }
    }

    func testNoModelOnOrdinaryLoopback() throws {
        let internet = try LoopbackInternet()
        internet.startBenchmark()
        XCTAssertNil(internet.benchmarkReport())
    }

    func testSetupTrafficOnlyExperiencesPropagationAndDoesNotPolluteMeasurements() throws {
        var link = try model(loss: 1_000_000, jitter: 20)
        let packet = try XCTUnwrap(link.schedule(bytes: 1000, direction: 0, at: 0))
        XCTAssertEqual(packet.deadline, 75_000_000)
        link.begin(at: 1_000_000)
        link.complete(packet, at: packet.deadline, sent: true)
        XCTAssertNil(link.schedule(bytes: 1000, direction: 0, at: packet.deadline))
        link.begin(at: 80_000_000)
        let report = link.report(at: 81_000_000)
        XCTAssertEqual(report.elapsedMs, 80)
        XCTAssertEqual(report.packets, 1)
        XCTAssertEqual(report.randomDrops, 1)
        XCTAssertEqual(report.delivered, 0)
        XCTAssertEqual(report.pending, 0)
    }

    func testIndependentBandwidthQueuesAndDeliveryAccounting() throws {
        var link = try model()
        link.begin(at: 0)
        let first = try XCTUnwrap(link.schedule(bytes: 1000, direction: 0, at: 0))
        let second = try XCTUnwrap(link.schedule(bytes: 1000, direction: 0, at: 0))
        let reverse = try XCTUnwrap(link.schedule(bytes: 1000, direction: 1, at: 0))
        XCTAssertEqual(first.deadline, 76_000_000)
        XCTAssertEqual(second.deadline, 77_000_000)
        XCTAssertEqual(reverse.deadline, first.deadline)
        link.complete(first, at: 76_500_000, sent: true)
        link.complete(reverse, at: 76_600_000, sent: false)
        let report = link.report(at: 76_900_000)
        XCTAssertEqual(report.meanDelayMs, 76.5)
        XCTAssertEqual(report.maxSchedulerLagMs, 0.5)
        XCTAssertEqual(report.sendErrors, 1)
        XCTAssertEqual(report.pending, 1)
        XCTAssertEqual(report.peakQueueMs, 2)
        XCTAssertEqual(report.deliveredBytes, 1000)
        XCTAssertNil(report.directions)
    }

    func testRateTraceSeparatesDirectionsAndCountsAtActualForwardTime() throws {
        var link = try model(events: #"[{"startMs":200,"endMs":700,"holdUntilEnd":true}]"#, traceRate: true)
        let setup = try XCTUnwrap(link.schedule(bytes: 20, direction: 1, at: 0))
        let start: UInt64 = 10_000_000
        link.begin(at: start)
        link.complete(setup, at: setup.deadline, sent: true)
        let held = try XCTUnwrap(link.schedule(bytes: 1100, direction: 1, at: start + 249_999_999))
        let reverse = try XCTUnwrap(link.schedule(bytes: 100, direction: 0, at: start + 250_000_000))
        XCTAssertNil(link.schedule(bytes: 900, direction: 1, at: start + 250_000_000, full: true))
        XCTAssertEqual(held.deadline, start + 775_000_000)
        link.complete(held, at: start + 1_002_000_000, sent: true)
        link.complete(reverse, at: start + 1_003_000_000, sent: false)
        let report = link.report(at: start + 1_004_000_000)
        let lanes = try XCTUnwrap(report.directions)
        XCTAssertEqual(lanes.map(\.direction), [0, 1])
        let client = try XCTUnwrap(lanes.first)
        XCTAssertEqual(client.lastArrivalMs, 250)
        XCTAssertNil(client.lastForwardMs)
        XCTAssertEqual(client.buckets.map(\.startMs), [250])
        XCTAssertEqual(client.buckets.map(\.bytes), [100])
        let host = try XCTUnwrap(lanes.last)
        XCTAssertEqual(host.lastArrivalMs, 250)
        XCTAssertEqual(host.lastForwardMs, 1002)
        XCTAssertEqual(host.buckets.map(\.startMs), [0, 250, 1000])
        XCTAssertEqual(host.buckets.map(\.bytes), [1100, 900, 0])
        XCTAssertEqual(host.buckets.map(\.maxUDPPayloadBytes), [1100, 900, 0])
        XCTAssertEqual(host.buckets.map(\.queueDrops), [0, 1, 0])
        XCTAssertEqual(host.buckets.map(\.forwardedBytes), [0, 0, 1100])
        let totals = lanes.flatMap(\.buckets)
        XCTAssertEqual(totals.reduce(0) { $0 + $1.packets }, report.packets)
        XCTAssertEqual(totals.reduce(0) { $0 + $1.bytes }, report.bytes)
        XCTAssertEqual(totals.reduce(0) { $0 + $1.queueDrops }, report.queueDrops)
        XCTAssertEqual(totals.reduce(0) { $0 + $1.forwarded }, report.delivered)
        XCTAssertEqual(totals.reduce(0) { $0 + $1.forwardedBytes }, report.deliveredBytes)
    }

    func testPayloadLimitsAreObservedAtIngressWithoutChangingDelivery() throws {
        var link = try model(traceRate: true)
        let start: UInt64 = 100_000_000
        XCTAssertNotNil(link.schedule(bytes: 10_000, direction: 1, at: 0)) // Setup is excluded.
        link.begin(at: start)
        XCTAssertEqual(link.schedule(bytes: 1_472, direction: 0, at: start)?.deadline, start + 76_472_000)
        XCTAssertEqual(link.schedule(bytes: 1_473, direction: 1, at: start)?.deadline, start + 76_473_000)
        XCTAssertNotNil(link.schedule(bytes: 1_200, direction: 1, at: start))
        XCTAssertNil(link.schedule(bytes: 9_188, direction: 1, at: start + 250_000_000, full: true))
        let lanes = try XCTUnwrap(link.report(at: 400_000_000).directions)
        XCTAssertEqual(lanes.map(\.maxUDPPayloadBytes), [1_472, 9_188])
        XCTAssertEqual(lanes.map(\.above1472), [0, 2])
        XCTAssertEqual(lanes.last?.buckets.map(\.maxUDPPayloadBytes), [1_473, 9_188])
    }

    func testTimedOutageLossAndBottleneckEndOnSchedule() throws {
        var link = try model(events: """
        [{"startMs":10,"endMs":20,"outage":true},
         {"startMs":20,"endMs":30,"lossPpm":1000000},
         {"startMs":30,"endMs":50,"capacityKbps":80}]
        """)
        link.begin(at: 0)
        func packet(_ ms: UInt64) -> UInt64? {
            link.schedule(bytes: 1000, direction: 0, at: ms * 1_000_000)?.deadline
        }
        XCTAssertEqual(packet(9), 85_000_000)
        XCTAssertNil(packet(10))
        XCTAssertNil(packet(20))
        XCTAssertEqual(packet(30), 205_000_000)
        XCTAssertEqual(packet(30), 305_000_000)
        XCTAssertNil(packet(30))
        XCTAssertEqual(packet(50), 306_000_000)
        XCTAssertEqual(packet(300), 376_000_000)
        let report = link.report(at: 300_000_000)
        XCTAssertEqual(report.outageDrops, 1)
        XCTAssertEqual(report.randomDrops, 1)
        XCTAssertEqual(report.queueDrops, 1)
        XCTAssertEqual(report.packets, 8)
    }

    func testHoldReleasesQueuedPacketsTogetherWithoutDroppingOrReordering() throws {
        var link = try model(events: #"[{"startMs":10,"endMs":2510,"holdUntilEnd":true}]"#)
        link.begin(at: 123)
        func packet(_ us: UInt64) -> UInt64? {
            link.schedule(bytes: 1000, direction: 0, at: 123 + us * 1_000)?.deadline
        }
        XCTAssertEqual(packet(9_000), 85_000_123)
        XCTAssertEqual(packet(10_000), 2_585_000_123)
        XCTAssertEqual(packet(200_456), 2_585_000_123)
        XCTAssertEqual(packet(2_509_500), 2_585_500_123)
        XCTAssertEqual(packet(2_510_000), 2_586_500_123)
        let report = link.report(at: 2_590_000_123)
        XCTAssertEqual(report.heldPackets, 2)
        XCTAssertEqual(report.pending, 5)
        XCTAssertEqual(report.queueDrops, 0)
    }

    func testHoldStillHonoursBandwidthQueue() throws {
        var link = try model(events: """
        [{"startMs":0,"endMs":1000,"holdUntilEnd":true},
         {"startMs":0,"endMs":500,"capacityKbps":80}]
        """)
        link.begin(at: 0)
        XCTAssertEqual(link.schedule(bytes: 1000, direction: 0, at: 0)?.deadline, 1_075_000_000)
        XCTAssertEqual(link.schedule(bytes: 1000, direction: 0, at: 0)?.deadline, 1_075_000_000)
        XCTAssertNil(link.schedule(bytes: 1000, direction: 0, at: 0))
        XCTAssertEqual(link.report(at: 0).heldPackets, 2)
        XCTAssertEqual(link.report(at: 0).queueDrops, 1)
    }

    func testSeededLossAndJitterAreRepeatableAndOrdered() throws {
        func replay() throws -> [UInt64?] {
            var link = try model(loss: 50_000, jitter: 32)
            link.begin(at: 0)
            return (0..<500).map { tick in
                link.schedule(bytes: 500, direction: 1, at: UInt64(tick) * 2_000_000)?.deadline
            }
        }
        let sequence = try replay()
        XCTAssertEqual(sequence, try replay())
        let kept = sequence.compactMap { $0 }
        XCTAssertTrue((1..<sequence.count).contains(kept.count))
        XCTAssertEqual(kept, kept.sorted())
    }

    func testInvalidParametersAndUnboundedEventsAreRejected() {
        XCTAssertThrowsError(try model(rate: 0))
        XCTAssertThrowsError(try model(loss: -1))
        XCTAssertThrowsError(try model(jitter: 76))
        XCTAssertThrowsError(try model(events: #"[{"startMs":1,"endMs":1,"outage":true}]"#))
        XCTAssertThrowsError(try model(events: #"[{"startMs":0,"endMs":5001,"holdUntilEnd":true}]"#))
        XCTAssertThrowsError(try model(events: #"[{"startMs":0,"endMs":100,"outage":true,"holdUntilEnd":true}]"#))
    }
}
