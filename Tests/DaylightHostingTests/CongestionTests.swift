#if DAYLIGHT_HOST_METRICS
import Foundation
import XCTest
@testable import DaylightHosting

final class CongestionTests: XCTestCase {
    private func policy(_ a: Bool, _ b: Bool, audio: Bool = true) -> CongestionExperiment {
        CongestionExperiment(bufferGuard: a, emergencyBudget: b, audio: audio, at: 0, released: 0)
    }

    private func report(_ sequence: UInt32, _ bytes: UInt32) -> DirectReceiverReport {
        .init(highestSequence: sequence, receivedDatagrams: sequence &+ 1, receivedBytes: bytes,
              queueDelayMilliseconds: 0, intervalMilliseconds: 100, skippedPictures: 0,
              recoveredPackets: 0, concealedAudio: 0)
    }

    private func sent(_ bytes: UInt32, ahead: UInt64 = 0) -> DirectSentTotals {
        .init(throughHighest: bytes, encoded: 0, released: UInt64(bytes) + ahead)
    }

    func testPauseNeedsOutstandingTrafficAndFreshEvidenceToResume() {
        var p = policy(true, false)
        p.tick(at: 500_000_000, released: 0)
        XCTAssertFalse(p.paused)
        p.tick(at: 520_000_000, released: 80_000)
        XCTAssertTrue(p.paused)
        XCTAssertFalse(p.emergency)
        XCTAssertFalse(p.canSubmit(at: 530_000_000, normal: 1000, urgent: true))
        XCTAssertEqual(p.videoKbps(normal: 1000), 1000)
        p.observe(report(1, 10_000), sent: sent(10_000, ahead: 70_000), queueMs: 100,
                  loss: 0, normal: 1000, at: 600_000_000)
        XCTAssertTrue(p.paused)
        p.observe(report(2, 20_000), sent: sent(81_000), queueMs: 10,
                  loss: 0, normal: 1000, at: 700_000_000)
        XCTAssertFalse(p.paused)
        XCTAssertFalse(p.accepts(submittedAt: 510_000_000))
        XCTAssertTrue(p.accepts(submittedAt: 710_000_000))
    }

    func testNoAudioCanProbeAfterLostTail() {
        var p = policy(true, true, audio: false)
        p.tick(at: 300_000_000, released: 90_000)
        XCTAssertTrue(p.paused && p.emergency)
        p.tick(at: 1_100_000_000, released: 90_000)
        XCTAssertFalse(p.paused)
        XCTAssertTrue(p.emergency)
        p.tick(at: 1_110_000_000, released: 90_010)
        XCTAssertFalse(p.paused)
    }

    func testBudgetOnlyUsesReceiverBytesAndLimitsCadenceUntilCleanGrowth() {
        var p = policy(false, true)
        p.observe(report(1, 100), sent: sent(100), queueMs: 0, loss: 0, normal: 1000, at: 0)
        p.observe(report(2, 6350), sent: sent(6350, ahead: 100_000), queueMs: 70, loss: 0,
                  normal: 1000, at: 100_000_000)
        XCTAssertFalse(p.paused)
        XCTAssertTrue(p.emergency)
        XCTAssertEqual(p.limitKbps, 450)
        XCTAssertEqual(p.videoKbps(normal: 1000), 243)
        p.submitted(at: 100_000_000)
        XCTAssertFalse(p.canSubmit(at: 200_000_000, normal: 1000, urgent: false))
        XCTAssertTrue(p.canSubmit(at: 200_000_000, normal: 1000, urgent: true))
        XCTAssertTrue(p.canSubmit(at: 300_000_000, normal: 1000, urgent: false))
        for n in 3...55 {
            let bytes = UInt32(n * 6000)
            p.observe(report(UInt32(n), bytes), sent: sent(bytes), queueMs: 0, loss: 0,
                      normal: 1000, at: UInt64(n) * 100_000_000)
            if n == 10 { XCTAssertEqual(p.limitKbps, 450) }
            if n == 11 { XCTAssertEqual(p.limitKbps, 562) }
        }
        XCTAssertFalse(p.emergency)
        XCTAssertEqual(p.videoKbps(normal: 1000), 1000)
    }

    func testBothRespondToGrowingBacklogBeforeSilenceAndIgnoreOldFeedback() {
        var p = policy(true, true)
        p.observe(report(10, 10_000), sent: sent(10000), queueMs: 10, loss: 0, normal: 1000, at: 0)
        p.observe(report(11, 16_000), sent: sent(16000, ahead: 80_000), queueMs: 100, loss: 0,
                  normal: 1000, at: 100_000_000)
        XCTAssertTrue(p.paused && p.emergency)
        p.observe(report(10, 10_000), sent: sent(120_000), queueMs: 0, loss: 0, normal: 1000, at: 150_000_000)
        XCTAssertTrue(p.paused)
        p.observe(report(12, 22_000), sent: sent(100_000), queueMs: 10, loss: 0, normal: 1000, at: 200_000_000)
        XCTAssertFalse(p.paused)
        XCTAssertTrue(p.emergency)
    }

    func testCancelKeepsAudioAndOutstandingCompletions() {
        var pacer = DirectPacer(videoKbps: 1000)
        let payload = Data(repeating: 0, count: 1200)
        for _ in 0..<5 { pacer.enqueue(payload, .video) }
        XCTAssertEqual(pacer.next(now: 0), .send(payload, .video))
        pacer.enqueue(payload, .audio)
        XCTAssertEqual(pacer.discardUnsentVideo(), 4)
        XCTAssertEqual(pacer.queuedVideoBytes, 0)
        XCTAssertEqual(pacer.next(now: 0), .send(payload, .audio))
        XCTAssertEqual(pacer.inFlight, 2)
        pacer.completed(failed: false)
        pacer.completed(failed: false)
        XCTAssertEqual(pacer.next(now: 0), .idle)
    }
}
#endif
