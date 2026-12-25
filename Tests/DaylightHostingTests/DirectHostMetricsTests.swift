#if DEBUG || DAYLIGHT_HOST_METRICS
import Foundation
import os
import XCTest
@testable import DaylightHosting

final class DirectHostMetricsTests: XCTestCase {
    func testMedianAndNearestRankP95() throws {
        let values = try XCTUnwrap(DirectHostMetrics.Distribution((1...20).reversed().map(Double.init)))
        XCTAssertEqual(values.count, 20)
        XCTAssertEqual(values.median, 10.5)
        XCTAssertEqual(values.p95, 19)
        XCTAssertNil(DirectHostMetrics.Distribution([]))
    }

    func testMissedPingsBreakTheVariationSeriesAndDoNotRepeatTheLastValue() {
        var samples = DirectHostMetrics.Measurements()
        samples.ping(.microseconds(1250))
        samples.ping(.milliseconds(2))
        samples.ping(nil)
        samples.ping(.milliseconds(85))
        let stats = samples.summary(duration: 8)
        XCTAssertEqual(stats.roundTripMS?.count, 3)
        XCTAssertEqual(stats.roundTripMS?.median, 2)
        XCTAssertEqual(stats.roundTripMS?.p95, 85)
        XCTAssertEqual(stats.missedPings, 1)
        XCTAssertEqual(stats.rttChangeMS?.count, 1)
        XCTAssertEqual(stats.rttChangeMS?.median, 0.75)
    }

    func testLatePacketsFillGapsWithoutCountingInFlightDatagrams() {
        var samples = DirectHostMetrics.Measurements()
        XCTAssertNil(samples.summary(duration: 0).missing)
        var report = DirectReceiverReport(highestSequence: 99, receivedDatagrams: 97, receivedBytes: 9900,
                                          queueDelayMilliseconds: 3, intervalMilliseconds: 100,
                                          skippedPictures: 0, recoveredPackets: 2, concealedAudio: 0)
        samples.feedback(report)
        XCTAssertEqual(samples.summary(duration: 1).missing, 3)
        report.receivedDatagrams = 99
        report.queueDelayMilliseconds = 0
        samples.feedback(report)
        let stats = samples.summary(duration: 2)
        XCTAssertEqual(stats.missing, 1)
        XCTAssertEqual(stats.datagrams, 100)
        XCTAssertEqual(stats.queueMS?.median, 1.5)
        XCTAssertEqual(stats.recoveredPackets, 2)
        report.receivedDatagrams = 101
        samples.feedback(report)
        XCTAssertNil(samples.summary(duration: 3).missing)
    }

    func testIdleAndBackloggedTicksAreSeparateFromClientLossAndCompletedKeyframes() {
        var samples = DirectHostMetrics.Measurements()
        samples.deferred(.idle)
        samples.deferred(.idle)
        samples.deferred(.backlog)
        samples.releasedKeyframe(at: 100)
        samples.queuedKeyframe(at: 100_000, accelerated: false)
        XCTAssertNil(samples.summary(duration: 1).keyframeSendMS)
        samples.releasedKeyframe(at: 50_100_000)
        samples.queuedKeyframe(at: 60_000_000, accelerated: true)
        samples.releasedKeyframe(at: 80_000_000)
        samples.releasedKeyframe(at: 90_000_000)
        let stats = samples.summary(duration: 2)
        XCTAssertEqual(stats.idleTicks, 2)
        XCTAssertEqual(stats.pacerSkippedTicks, 1)
        XCTAssertNil(stats.skippedFrames)
        XCTAssertEqual(stats.keyframeSendMS?.count, 2)
        XCTAssertEqual(stats.keyframeSendMS?.median, 35)
        XCTAssertEqual(stats.keyframeSendMS?.p95, 50)
        XCTAssertEqual(stats.acceleratedKeyframes, 1)
    }

    func testOnlyTheStreamingWindowIsReportedAndTheLastSampleIsEmittedOnce() throws {
        let events = OSAllocatedUnfairLock(initialState: [DirectHostMetrics.Event]())
        let done = expectation(description: "Finished")
        let metrics = DirectHostMetrics { event in
            events.withLock { $0.append(event) }
            if event.event == "finished" { done.fulfill() }
        }
        metrics.frame(nanoseconds: 99)
        metrics.deferred(.idle)
        metrics.queuedKeyframe(at: 0, accelerated: true)
        let config = DirectMediaConfiguration.test(width: 1920, height: 1080, codec: .hevc, start: 5000)
        metrics.record(local: false, configuration: config, elapsed: .zero, final: false)
        metrics.ping(.milliseconds(8))
        metrics.releasedKeyframe(at: 100)
        metrics.deferred(.backlog)
        metrics.frame(nanoseconds: 1_250_000)
        metrics.record(local: false, configuration: config, elapsed: .seconds(30), final: false)
        metrics.frame(nanoseconds: 2_750_000)
        metrics.record(local: false, configuration: config, elapsed: .seconds(300), final: true)
        metrics.record(local: false, configuration: config, elapsed: .seconds(310), final: true)
        wait(for: [done], timeout: 2)
        let log = events.withLock { $0 }
        XCTAssertEqual(log.map(\.event), ["started", "progress", "finished"])
        XCTAssertEqual(log.first?.path, "internet")
        XCTAssertEqual(log.last?.maximumKbps, 5000)
        XCTAssertEqual(log.last?.codec, "HEVC")
        XCTAssertEqual(log.last?.summary.hostFrameMS?.count, 2)
        XCTAssertEqual(log.last?.summary.hostFrameMS?.median, 2)
        XCTAssertEqual(log.last?.summary.idleTicks, 0)
        XCTAssertEqual(log.last?.summary.pacerSkippedTicks, 1)
        XCTAssertEqual(log.last?.summary.acceleratedKeyframes, 0)
        XCTAssertNil(log.last?.summary.keyframeSendMS)
        XCTAssertEqual(log.last?.summary.seconds, 300)
    }
}
#endif
