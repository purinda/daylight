#if DEBUG || DAYLIGHT_HOST_METRICS
import Foundation
import os
import XCTest
@testable import DaylightHosting

final class DirectHostMetricsTests: XCTestCase {
    #if DAYLIGHT_HOST_METRICS
    func testKeyframePacketTraceIncludesParityAndPartialHandoffs() throws {
        let sender = try DirectVideoSender(codec: .h264)
        let prefix = Data([0, 0, 0, 1, 0x67, 0, 0, 0, 1, 0x68, 0, 0, 0, 1, 0x65])
        let picture = prefix + Data(repeating: 7, count: 16_384)
        var packets = DirectRecoveryTrace.Packets()
        try sender.packetize(picture, keyframe: true, ticks: 0) { packets.observe($0); return true }
        XCTAssertEqual(packets.data, 15)
        XCTAssertEqual(packets.parity, 3)
        let rates = DirectRecoveryTrace.Rates(targetKbps: 1000, pacingKbps: 2500, queuedBytes: 0,
                                              capacityKbps: nil, releasedKbps: nil, receivedKbps: nil)
        XCTAssertNil(DirectRecoveryTrace(start: 0).delivery)
        var trace = DirectRecoveryTrace(start: 0, traceDelivery: true)
        trace.queued(1, bytes: picture.count, first: 3, last: 20, rates: rates, at: 0, packets: packets)
        trace.queued(2, bytes: picture.count, first: 21, last: 38, rates: rates, at: 0, packets: packets)
        for i in 1...25 {
            trace.releasedAudio(bytes: 100)
            trace.released(video: i, bytes: 900, sequence: UInt32(i * 2), at: UInt64(i))
        }
        XCTAssertEqual(trace.delivery?.map(\.released), [18, 5])
        XCTAssertFalse(trace.truncated)
        trace.queued(3, bytes: picture.count, first: 39, last: 40, rates: rates, at: 30, packets: packets)
        XCTAssertTrue(trace.truncated)
    }

    func testControlReadsDistinguishPartialFramesAndUnrelatedMessages() throws {
        let start = ContinuousClock.now
        var reads = DirectHostMetrics.ControlReads(start: start)
        let report = DirectReceiverReport(highestSequence: 21, receivedDatagrams: 20, receivedBytes: 42,
                                          queueDelayMilliseconds: 7, intervalMilliseconds: 100,
                                          skippedPictures: 0, recoveredPackets: 0, concealedAudio: 0)
        let messages: [DirectControlMessage] = [.media(DirectMediaControl.report(report).wire), .ping(1),
            .media(DirectMediaControl.keyframeRequest(newestFrame: 17).wire), .media(Data([1, 2]))]
        for (i, message) in messages.enumerated() {
            reads.header(at: start + .milliseconds(i * 10))
            reads.received(message, at: start + .milliseconds(i * 10 + 1))
        }
        reads.header(at: start + .milliseconds(40))
        XCTAssertEqual(reads.headers, 5)
        XCTAssertEqual(reads.messages, 4)
        XCTAssertEqual(reads.feedback, 1)
        XCTAssertEqual(reads.requests, 1)
        XCTAssertEqual(reads.lastFeedbackMs, 1)
        XCTAssertEqual(reads.lastRequestMs, 21)
        XCTAssertEqual(reads.lastMessageMs, 31)
        XCTAssertEqual(reads.lastHeaderMs, 40)
        let keys = try JSONDecoder().decode([String: Int].self, from: JSONEncoder().encode(reads))
        XCTAssertEqual(keys.count, 8)
    }

    func testRecoveryWindowEntersOnQueueLossCutOrSilenceAndExitsAfterCleanFeedback() {
        var window = RecoveryWindow()
        XCTAssertFalse(window.active(at: 0))
        window.observe(at: 0, queueMs: 0, loss: 0, cut: false)
        XCTAssertFalse(window.active(at: 999_999_999))
        XCTAssertTrue(window.active(at: 1_000_000_000))
        for i in 1...5 { window.observe(at: UInt64(i) * 500_000_000 + 500_000_000, queueMs: 0, loss: 0, cut: false) }
        XCTAssertFalse(window.active(at: 3_000_000_000))
        for (ms, loss, cut) in [(45, 0.0, false), (0, 0.03, false), (0, 0.0, true)] {
            var test = window
            test.observe(at: 3_100_000_000, queueMs: ms, loss: loss, cut: cut)
            XCTAssertTrue(test.active(at: 3_100_000_000))
            for i in 1...4 { test.observe(at: 3_100_000_000 + UInt64(i) * 500_000_000, queueMs: 0, loss: 0, cut: false) }
            XCTAssertFalse(test.active(at: 5_100_000_000))
        }
    }

    func testRecoveryTraceUsesVideoOrdinalsAndActualInterleavedSequences() {
        var trace = DirectRecoveryTrace(start: 100)
        let rates = DirectRecoveryTrace.Rates(targetKbps: 1000, pacingKbps: 2500, queuedBytes: 2000,
                                              capacityKbps: nil, releasedKbps: nil, receivedKbps: nil)
        trace.queued(11, bytes: 1700, first: 3, last: 4, rates: rates, at: 100)
        trace.queued(12, bytes: 700, first: 5, last: 5, rates: rates, at: 100)
        trace.released(video: 2, bytes: 111, sequence: 4, at: 100)
        trace.released(video: 3, bytes: 1000, sequence: 5, at: 1_000_100)
        trace.releasedAudio(bytes: 150)
        trace.released(video: 4, bytes: 1000, sequence: 7, at: 3_000_100)
        trace.released(video: 5, bytes: 800, sequence: 8, at: 4_000_100)
        XCTAssertEqual(trace.events.map(\.kind), [.queued, .queued, .first, .last, .first, .last])
        XCTAssertEqual(trace.events.compactMap(\.sequence), [5, 7, 8, 8])
        XCTAssertEqual(trace.events.compactMap(\.picture), [11, 12, 11, 11, 12, 12])
        XCTAssertEqual(trace.events.map(\.elapsedMs), [0, 0, 1, 3, 4, 4])
        XCTAssertEqual(trace.audioBytes, 150)
        XCTAssertEqual(trace.videoBytes, 2911)
        XCTAssertFalse(trace.truncated)
        for _ in 0..<10_000 { trace.record(.request, at: 5_000_100) }
        XCTAssertTrue(trace.truncated)
        XCTAssertEqual(trace.events.count, 8192)
    }
    #endif

    func testMedianAndNearestRankPercentiles() throws {
        let values = try XCTUnwrap(DirectHostMetrics.Distribution((1...20).reversed().map(Double.init)))
        XCTAssertEqual(values.count, 20)
        XCTAssertEqual(values.median, 10.5)
        XCTAssertEqual(values.p95, 19)
        XCTAssertEqual(values.p99, 20)
        let large = try XCTUnwrap(DirectHostMetrics.Distribution((1...200).reversed().map(Double.init)))
        XCTAssertEqual(large.p99, 198)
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
        XCTAssertNil(samples.summary(duration: 0).concealedAudio)
        var report = DirectReceiverReport(highestSequence: 99, receivedDatagrams: 97, receivedBytes: 9900,
                                          queueDelayMilliseconds: 3, intervalMilliseconds: 100,
                                          skippedPictures: 0, recoveredPackets: 2, concealedAudio: 0)
        samples.feedback(report)
        XCTAssertEqual(samples.summary(duration: 1).missing, 3)
        report.receivedDatagrams = 99
        report.concealedAudio = 3
        report.queueDelayMilliseconds = 0
        samples.feedback(report)
        let stats = samples.summary(duration: 2)
        XCTAssertEqual(stats.missing, 1)
        XCTAssertEqual(stats.datagrams, 100)
        XCTAssertEqual(stats.queueMS?.median, 1.5)
        XCTAssertEqual(stats.recoveredPackets, 2)
        XCTAssertEqual(stats.concealedAudio, 3)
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

    func testRecoveryTimingAndStackPressureAreIndependentOfKeyframeRelease() throws {
        XCTAssertEqual(DirectHostMetrics.requestRecoveryTiming(true), Data([1, 8, 1]))
        XCTAssertEqual(DirectHostMetrics.requestRecoveryTiming(false), Data([1, 8, 0]))
        let sample = Data([1, 9, 1, 44])
        let ms = try XCTUnwrap(DirectHostMetrics.recoveryMilliseconds(sample))
        XCTAssertEqual(ms, 300)
        for invalid in [Data([1, 8, 0, 1]), sample + Data([0]), Data(sample.dropLast()), Data([2, 9, 1, 44])] {
            XCTAssertNil(DirectHostMetrics.recoveryMilliseconds(invalid))
        }
        var m = DirectHostMetrics.Measurements()
        m.queuedKeyframe(at: 0, accelerated: false, bytes: 120_000)
        m.stackBlocked(true, at: 1_000_000)
        m.stackBlocked(true, at: 2_000_000)
        m.stackBlocked(false, at: 5_000_000)
        m.releasedKeyframe(at: 60_000_000)
        m.recovered(milliseconds: ms)
        let s = m.summary(duration: 1)
        XCTAssertEqual(s.stackBlockedMS, 4)
        XCTAssertEqual(s.keyframeBytes?.median, 120_000)
        XCTAssertEqual(s.keyframeSendMS?.median, 60)
        XCTAssertEqual(s.requestToDecodeMS?.median, 300)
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
