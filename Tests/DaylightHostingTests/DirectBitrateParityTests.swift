import XCTest
@testable import DaylightHosting

/// Tracing a keyframe request to a lost picture that went out without
/// parity, from the pictures the sender released and the client's reports.
final class DirectBitrateParityTests: XCTestCase {
    private static let millisecond: UInt64 = 1_000_000

    private static func picture(_ frame: UInt32, bytes: Int = 100_000, keyframe: Bool = false, parity: Bool = true,
                                kbps: Int = 100_000, generation: Int = 0,
                                at milliseconds: UInt64) -> DirectPictureLog.Picture {
        DirectPictureLog.Picture(frame: frame, bytes: bytes, keyframe: keyframe, parity: parity, kbps: kbps,
                                 generation: generation, time: milliseconds * millisecond)
    }

    /// A keyframe too large for parity, then two pictures that kept it.
    private static func busyStart() -> DirectPictureLog {
        var log = DirectPictureLog()
        log.record(picture(1, bytes: 1_800_000, keyframe: true, parity: false, at: 0))
        log.record(picture(2, bytes: 300_000, at: 17))
        log.record(picture(3, bytes: 400_000, at: 33))
        return log
    }

    func testARequestAfterLossOnAPictureWithoutParityGivesTheLargestRecentShare() {
        var log = Self.busyStart()
        // The client has seen through sequence 1,999 and received 1,989.
        log.reported(highestSequence: 1_999, receivedDatagrams: 1_989)
        XCTAssertEqual(log.lostWithoutParity(newestFrame: 3, at: 300 * Self.millisecond), 18)
        // Without the client having seen anything, every recent picture may be lost.
        XCTAssertEqual(log.lostWithoutParity(newestFrame: nil, at: 300 * Self.millisecond), 18)
    }

    func testARequestWithoutReportedLossProvesNothing() {
        // A decoder that refused a picture asks for a keyframe on a clean path.
        var log = Self.busyStart()
        log.reported(highestSequence: 1_999, receivedDatagrams: 2_000)
        XCTAssertNil(log.lostWithoutParity(newestFrame: 3, at: 300 * Self.millisecond))
        // Loss reported before the picture went out did not cost it.
        var early = DirectPictureLog()
        early.reported(highestSequence: 99, receivedDatagrams: 90)
        early.record(Self.picture(1, bytes: 1_800_000, keyframe: true, parity: false, at: 0))
        early.reported(highestSequence: 1_999, receivedDatagrams: 1_990)
        XCTAssertNil(early.lostWithoutParity(newestFrame: 1, at: 300 * Self.millisecond))
        early.reported(highestSequence: 2_999, receivedDatagrams: 2_989)
        XCTAssertNotNil(early.lostWithoutParity(newestFrame: 1, at: 300 * Self.millisecond))
    }

    func testOnlyTheNewestKeyframeSeenAndWhatFollowedCanBeLost() {
        var log = DirectPictureLog()
        log.record(Self.picture(1, keyframe: true, at: 0))
        log.record(Self.picture(2, bytes: 1_200_000, parity: false, at: 17))
        log.record(Self.picture(3, keyframe: true, at: 33))
        log.record(Self.picture(4, at: 50))
        log.record(Self.picture(5, bytes: 1_200_000, parity: false, at: 67))
        log.reported(highestSequence: 999, receivedDatagrams: 990)
        let now = 300 * Self.millisecond
        // Picture 2 is older than keyframe 3, which the client decodes whole,
        // and picture 5 is newer than anything it saw.
        XCTAssertNil(log.lostWithoutParity(newestFrame: 4, at: now))
        // Before keyframe 3 the client may have lost picture 2.
        XCTAssertEqual(log.lostWithoutParity(newestFrame: 2, at: now), 12)
        XCTAssertEqual(log.lostWithoutParity(newestFrame: 5, at: now), 12)
    }

    func testPicturesSubmittedBeforeTheTargetDroppedProveNothingMore() {
        var log = Self.busyStart()
        log.reported(highestSequence: 1_999, receivedDatagrams: 1_989)
        XCTAssertNotNil(log.lostWithoutParity(newestFrame: 3, at: 300 * Self.millisecond))
        log.consume()
        XCTAssertEqual(log.generation, 1)
        // The client asks again for the same loss, and another picture
        // submitted before the cut is lost too.
        log.record(Self.picture(4, bytes: 1_500_000, parity: false, generation: 0, at: 310))
        log.reported(highestSequence: 2_999, receivedDatagrams: 2_979)
        XCTAssertNil(log.lostWithoutParity(newestFrame: 4, at: 400 * Self.millisecond))
        // The cut allowed for 18 bytes per kilobit a second. A keyframe
        // submitted after it that still outgrew parity was relatively larger,
        // and is new evidence.
        log.record(Self.picture(5, bytes: 1_000_000, keyframe: true, parity: false, kbps: 46_800, generation: 1,
                                at: 420))
        log.reported(highestSequence: 3_999, receivedDatagrams: 3_969)
        let share = log.lostWithoutParity(newestFrame: 6, at: 700 * Self.millisecond)
        XCTAssertEqual(share ?? 0, 1_000_000 / 46_800.0, accuracy: 1e-9)
    }

    func testAPictureOlderThanASecondIsForgottenButTheNewestKeyframeStillSizesTheTarget() {
        var log = DirectPictureLog()
        log.record(Self.picture(1, bytes: 1_800_000, keyframe: true, parity: false, at: 0))
        for frame in UInt32(2)...UInt32(90) {
            log.record(Self.picture(frame, bytes: 200_000, at: UInt64(frame) * 17))
        }
        log.reported(highestSequence: 99_999, receivedDatagrams: 99_000)
        XCTAssertNil(log.lostWithoutParity(newestFrame: 90, at: 1_600 * Self.millisecond))
        log.record(Self.picture(91, bytes: 1_100_000, parity: false, at: 1_610))
        log.reported(highestSequence: 109_999, receivedDatagrams: 108_990)
        // The keyframe that answers the request is like the newest, at 18
        // bytes per kilobit a second, not like the lost picture at 11.
        XCTAssertEqual(log.lostWithoutParity(newestFrame: 92, at: 1_700 * Self.millisecond), 18)
    }

    func testFrameNumbersAndReportTotalsWrap() {
        var log = DirectPictureLog()
        log.record(Self.picture(.max, keyframe: true, at: 0))
        log.record(Self.picture(0, bytes: 1_200_000, parity: false, at: 17))
        log.record(Self.picture(1, at: 33))
        // Six missing, although both totals wrapped.
        log.reported(highestSequence: 4, receivedDatagrams: .max)
        XCTAssertEqual(log.lostWithoutParity(newestFrame: 1, at: 300 * Self.millisecond), 12)
        XCTAssertNil(log.lostWithoutParity(newestFrame: .max, at: 300 * Self.millisecond))
    }
}
