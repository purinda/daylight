import XCTest
@testable import DaylightHosting

final class DirectMediaPacingTests: XCTestCase {
    private let ms: UInt64 = 1_000_000

    private func drain(_ pacer: inout DirectPacer, until end: UInt64, completeImmediately: Bool = true)
        -> [(time: UInt64, size: Int, priority: DirectPacer.Priority)] {
        var released = [(time: UInt64, size: Int, priority: DirectPacer.Priority)]()
        var now: UInt64 = 0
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
