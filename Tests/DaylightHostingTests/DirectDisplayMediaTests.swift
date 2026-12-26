import Foundation
import os
import XCTest
@testable import DaylightHosting

final class DirectDisplayMediaTests: XCTestCase {
    func testFreshKeyframeAndStaleFailureAcrossRepeatedSwitches() async throws {
        let (host, client) = DirectMediaTestLink.pair()
        let probe = HostStreamActivityProbe()
        let session = try DirectMediaTestSession(.test(), desktop: probe.observing(.synthetic),
                                                 host: host, client: client)
        defer { session.stop() }
        try await session.start()
        let lateFailure = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let frames = OSAllocatedUnfairLock(initialState: [UInt32]())
        for index in 1...2 {
            let before = session.decoder.offered
            session.sender.switchDisplay(to: { width, height, fps, fail in
                if index == 1 { lateFailure.withLock { $0 = fail } }
                return try HostDesktop.synthetic.open(width, height, fps, fail)
            }) { number in
                if let number { frames.withLock { $0.append(number) } }
            }
            try await eventually { frames.withLock { $0.count } == index }
            try await eventually {
                session.decoder.offers.dropFirst(before).contains {
                    $0.accepted && DirectMediaTestDecoder.isKeyframe($0.bytes, codec: .h264)
                }
            }
        }
        let numbers = frames.withLock { $0 }
        XCTAssertGreaterThan(numbers[1], numbers[0])
        let previous = session.decoder.accepted
        lateFailure.withLock { $0 }?()
        try await eventually { session.decoder.accepted > previous + 3 }
        XCTAssertEqual(probe.starts, 1)
        XCTAssertTrue(probe.active)
        session.assertNoFailures()
    }

    func testStalledSecondScreenFailsOnceWithoutLosingOriginalStream() async throws {
        let (host, client) = DirectMediaTestLink.pair()
        let session = try DirectMediaTestSession(.test(), host: host, client: client)
        defer { session.stop() }
        try await session.start()
        let stalled = DirectMediaStalledSource()
        let replies = OSAllocatedUnfairLock(initialState: [UInt32?]())
        session.sender.switchDisplay(to: { _, _, _, _ in stalled }) { frame in
            replies.withLock { $0.append(frame) }
        }
        try await eventually { stalled.starts == 1 }
        session.sender.switchDisplay(to: HostDesktop.synthetic.open) { frame in
            replies.withLock { $0.append(frame) }
        }
        try await eventually { replies.withLock { $0.count } == 2 }
        XCTAssertEqual(replies.withLock { $0 }, [nil, nil])
        XCTAssertEqual(stalled.stops, 1)
        let previous = session.decoder.accepted
        try await eventually { session.decoder.accepted > previous + 3 }
        session.assertNoFailures()
    }
}
