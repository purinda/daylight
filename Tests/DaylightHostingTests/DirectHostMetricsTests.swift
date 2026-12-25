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

    func testOnlyTheStreamingWindowIsReportedAndTheLastSampleIsEmittedOnce() throws {
        let events = OSAllocatedUnfairLock(initialState: [DirectHostMetrics.Event]())
        let done = expectation(description: "Finished")
        let metrics = DirectHostMetrics { event in
            events.withLock { $0.append(event) }
            if event.event == "finished" { done.fulfill() }
        }
        metrics.frame(nanoseconds: 99)
        let config = DirectMediaConfiguration.test(width: 1920, height: 1080, codec: .hevc, start: 5000)
        metrics.record(local: false, configuration: config, elapsed: .zero, final: false)
        metrics.ping(.milliseconds(8))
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
        XCTAssertEqual(log.last?.summary.seconds, 300)
    }
}
#endif
