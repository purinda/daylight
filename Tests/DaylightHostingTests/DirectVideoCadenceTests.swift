import XCTest
@testable import DaylightHosting

final class DirectVideoCadenceTests: XCTestCase {
    func testRefinementAndKeepaliveWindowsAreIndependentOfFrameRate() {
        for fps: UInt64 in [30, 60, 120] {
            var cadence = DirectVideoCadence()
            var sent: [UInt64] = []
            for tick in 0...(2 * fps) {
                let time = tick * 1_000_000_000 / fps
                if cadence.shouldSubmit(1, forced: false, at: time) {
                    sent.append(time)
                    cadence.submitted(1, forced: false, at: time)
                }
            }
            XCTAssertEqual(sent.first, 0)
            XCTAssertEqual(sent.filter { $0 <= 250_000_000 }.count, 4)
            XCTAssertTrue((10...11).contains(sent.count))
            for (previous, next) in zip(sent, sent.dropFirst()) {
                XCTAssertLessThan(next - previous, 290_000_000)
            }
        }
    }

    func testRecoveryMotionAndUnversionedSourcesNeverWaitForIdleDeadline() {
        var cadence = DirectVideoCadence()
        for time: UInt64 in [0, 30, 90, 210, 460] {
            cadence.submitted(7, forced: false, at: time * 1_000_000)
        }
        let now: UInt64 = 461_000_000
        XCTAssertFalse(cadence.shouldSubmit(7, forced: false, at: now))
        XCTAssertTrue(cadence.shouldSubmit(7, forced: true, at: now))
        XCTAssertTrue(cadence.shouldSubmit(nil, forced: false, at: now))
        XCTAssertTrue(cadence.shouldSubmit(8, forced: false, at: now))
        // Backpressure on the first attempt must not hide the new generation.
        XCTAssertTrue(cadence.shouldSubmit(8, forced: false, at: now + 1))
        cadence.submitted(8, forced: false, at: now + 1)
        XCTAssertFalse(cadence.shouldSubmit(8, forced: false, at: now + 2))
        XCTAssertTrue(cadence.shouldSubmit(8, forced: false, at: now + 30_000_001))
    }
}
