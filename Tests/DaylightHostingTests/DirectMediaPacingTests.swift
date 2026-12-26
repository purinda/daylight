import XCTest
@testable import DaylightHosting

final class DirectMediaPacingTests: XCTestCase {
    private let ms: UInt64 = 1_000_000

    private func drain(_ pacer: inout DirectPacer, from start: UInt64 = 0, until end: UInt64,
                       completeImmediately: Bool = true)
        -> [(time: UInt64, size: Int, priority: DirectPacer.Priority)] {
        var released = [(time: UInt64, size: Int, priority: DirectPacer.Priority)]()
        var now = start
        while now <= end {
            switch pacer.next(now: now) {
            case .send(let datagram, let priority):
                released.append((now, datagram.count, priority))
                if completeImmediately { pacer.completed() }
            case .wait(let until):
                XCTAssertGreaterThan(until, now)
                now = until
            case .blocked, .idle:
                return released
            }
        }
        return released
    }

    func testCleanRecoveryDrainsEarlierWithoutIncreasingBurstOrSpeedingTheFollowingFrame() throws {
        var normal = DirectPacer(videoKbps: 5_000)
        for _ in 0..<100 { normal.enqueue(Data(count: 1_000), .video) }
        var fast = normal
        XCTAssertTrue(fast.beginKeyframe(datagrams: 100, fps: 60, keyframeKbps: 25_000, at: 0))
        XCTAssertEqual(fast.maximumInFlight, normal.maximumInFlight)
        for _ in 0..<50 { fast.enqueue(Data(count: 1_000), .video) }
        let baseline = drain(&normal, until: 100 * ms)
        let accelerated = drain(&fast, until: 100 * ms)
        XCTAssertEqual(baseline.count, 100)
        XCTAssertEqual(accelerated.count, 150)
        XCTAssertEqual(baseline.prefix { $0.time == 0 }.count, accelerated.prefix { $0.time == 0 }.count)
        let finish = try XCTUnwrap(accelerated.prefix(100).last?.time)
        XCTAssertEqual(Double(finish) / 1e6, 30.68, accuracy: 0.01)
        XCTAssertEqual(Double(try XCTUnwrap(baseline.last?.time)) / 1e6, 61.36, accuracy: 0.01)
        XCTAssertEqual(Double(try XCTUnwrap(accelerated.last?.time) - finish) / 1e6, 32, accuracy: 0.01)
        for _ in 0..<100 { fast.enqueue(Data(count: 1_000), .video) }
        XCTAssertFalse(fast.beginKeyframe(datagrams: 100, fps: 60, keyframeKbps: 25_000, at: 500 * ms))
        XCTAssertTrue(fast.beginKeyframe(datagrams: 100, fps: 60, keyframeKbps: 25_000, at: 1_000 * ms))
    }

    func testFollowPreservesAnAffordableKeyframeAcrossAHealthyRateChange() throws {
        var controller = DirectBitrateController(startKbps: 5_000, maximumKbps: 8_000, at: 0)
        var pacer = DirectPacer(videoKbps: 5_000)
        // A clean path delivering 8 Mbps has room for the next growth step.
        var previous = 0
        for n in 1...32 {
            let time = UInt64(n) * 100 * ms
            let bytes = UInt32(n * 100_000)
            let report = DirectReceiverReport(highestSequence: UInt32(n * 100 - 1), receivedDatagrams: UInt32(n * 100),
                                              receivedBytes: bytes, queueDelayMilliseconds: 0, intervalMilliseconds: 100,
                                              skippedPictures: 0, recoveredPackets: 0, concealedAudio: 0)
            let sent = DirectSentTotals(throughHighest: bytes, encoded: UInt64(bytes), released: UInt64(bytes))
            let changed = controller.receive(report, sent: sent, at: time)
            if changed != nil && previous > 0 {
                for _ in 0..<100 { pacer.enqueue(Data(count: 1_000), .video) }
                XCTAssertTrue(pacer.beginKeyframe(datagrams: 100, fps: 60,
                                                   keyframeKbps: controller.keyframeKbps(at: time), at: time))
                pacer.follow(controller, at: time)
                let sent = drain(&pacer, from: time, until: time + 40 * ms)
                XCTAssertEqual(sent.count, 100)
                return
            }
            previous = controller.kbps
            pacer.follow(controller, at: time)
        }
        XCTFail("Expected clean video delivery to support growth")
    }

    func testNoKeyframeAccelerationWithoutHeadroomOrWithEarlierVideoStillQueued() {
        var pacer = DirectPacer(videoKbps: 5_000)
        for _ in 0..<100 { pacer.enqueue(Data(count: 1_000), .video) }
        XCTAssertFalse(pacer.beginKeyframe(datagrams: 100, fps: 60, keyframeKbps: nil, at: 0))
        XCTAssertFalse(pacer.beginKeyframe(datagrams: 100, fps: 60, keyframeKbps: 12_000, at: 0))
        XCTAssertFalse(pacer.beginKeyframe(datagrams: 99, fps: 60, keyframeKbps: 25_000, at: 0))
        pacer.setRate(videoKbps: 5_000, capacityKbps: 6_000)
        XCTAssertFalse(pacer.beginKeyframe(datagrams: 100, fps: 60, keyframeKbps: 25_000, at: 0))
    }

    func testKeyframeBudgetAndCongestionRetreatPreserveAudioPriority() {
        var pacer = DirectPacer(videoKbps: 5_000)
        for _ in 0..<500 { pacer.enqueue(Data(count: 1_000), .video) }
        var normal = pacer
        XCTAssertTrue(pacer.beginKeyframe(datagrams: 500, fps: 60, keyframeKbps: 80_000, at: 0))
        var large = pacer
        let extra = drain(&large, until: 100 * ms).count - drain(&normal, until: 100 * ms).count
        XCTAssertTrue((63...66).contains(extra))
        _ = drain(&pacer, until: 10 * ms)
        pacer.enqueue(Data(count: 150), .audio)
        XCTAssertEqual(pacer.next(now: 10 * ms), .send(Data(count: 150), .audio))
        var failure = pacer
        failure.completed(failed: true)
        pacer.completed()
        pacer.setRate(videoKbps: 5_000, capacityKbps: 6_000)
        let afterCapacity = drain(&pacer, from: 10 * ms, until: 30 * ms)
        XCTAssertTrue((14...16).contains(afterCapacity.count))
        let afterError = drain(&failure, from: 10 * ms, until: 30 * ms)
        XCTAssertTrue((30...32).contains(afterError.count))
    }

    func testKeyframeLeavesAtTheHeadroomRateAfterAShortBurst() {
        // 8 Mbps video paces at 20 Mbps: 2.5 MB/s, about 2.2 datagrams per ms.
        var pacer = DirectPacer(videoKbps: 8_000)
        let datagram = Data(count: 1146)
        for _ in 0..<500 { pacer.enqueue(datagram, .video) }
        XCTAssertEqual(pacer.queuedVideoBytes, 500 * 1146)
        XCTAssertEqual(pacer.videoBacklogSeconds, Double(500 * 1146) / 2_500_000, accuracy: 1e-9)
        let released = drain(&pacer, until: 1_000 * ms)
        XCTAssertEqual(released.count, 500)
        XCTAssertEqual(pacer.queuedVideoBytes, 0)
        // The bucket starts with 2 ms of tokens: 5,000 bytes release five datagrams at once.
        XCTAssertEqual(pacer.burstBytes, 5_000)
        XCTAssertEqual(released.filter { $0.time == 0 }.count, 5)
        let seconds = Double(released.last!.time) / 1e9
        let rate = Double(495 * 1146) / seconds
        XCTAssertEqual(rate, 2_500_000, accuracy: 2_500_000 * 0.01)
        // Then one datagram leaves every 458 microseconds: never more than three in 1 ms.
        let steady = Array(released.dropFirst(5))
        var windowStart = 0
        for (index, item) in steady.enumerated() {
            while steady[windowStart].time + ms <= item.time { windowStart += 1 }
            XCTAssertLessThanOrEqual(index - windowStart + 1, 3)
        }
        XCTAssertTrue(released.allSatisfy { $0.priority == .video })
    }

    func testAudioGoesFirstWithoutWaitingForTokens() {
        var pacer = DirectPacer(videoKbps: 1_000)
        for _ in 0..<4 { pacer.enqueue(Data(count: 1146), .video) }
        let audio = Data(count: 160)
        pacer.enqueue(audio, .audio)
        guard case .send(let first, .audio) = pacer.next(now: 0) else { return XCTFail("Audio waited") }
        XCTAssertEqual(first, audio)
        pacer.completed()
        // The video bucket is now short. More audio still leaves at once.
        XCTAssertEqual(pacer.next(now: 0), .send(Data(count: 1146), .video))
        pacer.completed()
        XCTAssertEqual(pacer.next(now: 0), .send(Data(count: 1146), .video))
        pacer.completed()
        guard case .wait = pacer.next(now: 0) else { return XCTFail("Video ignored the bucket") }
        pacer.enqueue(audio, .audio)
        XCTAssertEqual(pacer.next(now: 0), .send(audio, .audio))
    }

    func testTheStackHoldsABoundedNumberOfDatagrams() {
        var pacer = DirectPacer(videoKbps: 150_000)
        XCTAssertEqual(pacer.maximumInFlight, 64)
        XCTAssertEqual(DirectPacer(videoKbps: 1_000).maximumInFlight, 8)
        for _ in 0..<200 { pacer.enqueue(Data(count: 1146), .video) }
        let released = drain(&pacer, until: 1_000 * ms, completeImmediately: false)
        XCTAssertEqual(released.count, 64)
        XCTAssertEqual(pacer.next(now: 1_000 * ms), .blocked)
        pacer.completed()
        guard case .send = pacer.next(now: 1_000 * ms) else { return XCTFail("Completion did not free a slot") }
    }

    func testRateChangesApplyToTheNextDatagramAndRemovalKeepsInFlight() {
        var pacer = DirectPacer(videoKbps: 40_000)
        for _ in 0..<100 { pacer.enqueue(Data(count: 1000), .video) }
        _ = drain(&pacer, until: 5 * ms)
        pacer.setRate(videoKbps: 4_000)
        let before = pacer.queuedVideoBytes
        let released = drain(&pacer, until: 105 * ms)
        // 4 Mbps paces at 10 Mbps: 1.25 MB/s, about 125 KB per 100 ms.
        let bytes = released.reduce(0) { $0 + $1.size }
        XCTAssertLessThan(bytes, 140_000)
        XCTAssertEqual(pacer.queuedVideoBytes, before - bytes)
        pacer.enqueue(Data(count: 10), .audio)
        guard case .send = pacer.next(now: 200 * ms) else { return XCTFail("Audio not released") }
        pacer.removeQueued()
        XCTAssertEqual(pacer.queuedDatagrams, 0)
        XCTAssertEqual(pacer.queuedVideoBytes, 0)
        XCTAssertEqual(pacer.inFlight, 1)
        pacer.completed()
        XCTAssertEqual(pacer.next(now: 300 * ms), .idle)
    }

    func testAKnownCapacityLowersThePaceButNeverRaisesIt() {
        var pacer = DirectPacer(videoKbps: 4_000)
        XCTAssertEqual(pacer.bytesPerSecond, 4_000 * 125 * DirectPacer.headroom)
        // A path that carried 6 Mbps paces below the default 10 Mbps.
        pacer.setRate(videoKbps: 4_000, capacityKbps: 6_000)
        XCTAssertEqual(pacer.bytesPerSecond, 6_000 * 125)
        pacer.setRate(videoKbps: 4_000, capacityKbps: 20_000)
        XCTAssertEqual(pacer.bytesPerSecond, 4_000 * 125 * DirectPacer.headroom)
        for _ in 0..<100 { pacer.enqueue(Data(count: 1000), .video) }
        pacer.setRate(videoKbps: 4_000, capacityKbps: 6_000)
        let released = drain(&pacer, until: 100 * ms)
        // 750 KB/s releases about 75 KB in 100 ms, plus the initial burst.
        XCTAssertEqual(Double(released.reduce(0) { $0 + $1.size }), 75_000, accuracy: 4_000)
    }
}
