import os
import XCTest
@testable import DaylightHosting

/// Observe the real activity without extending its lifetime.
final class HostStreamActivityProbe: Sendable {
    private struct State {
        weak var activity: HostStreamActivity?
        var starts = 0
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    var active: Bool { state.withLockUnchecked { $0.activity != nil } }
    var starts: Int { state.withLockUnchecked { $0.starts } }

    func observing(_ desktop: HostDesktop) -> HostDesktop {
        var result = desktop
        result.beginStreamingActivity = { [state] in
            let activity = desktop.beginStreamingActivity()
            state.withLockUnchecked {
                $0.activity = activity
                $0.starts += 1
            }
            return activity
        }
        return result
    }
}

final class HostStreamActivityTests: XCTestCase {
    func testStreamingActivityDoesNotPreventDisplayOrSystemSleep() {
        let options = HostStreamActivity.options
        XCTAssertTrue(options.contains(.userInitiatedAllowingIdleSystemSleep))
        XCTAssertTrue(options.intersection([.idleDisplaySleepDisabled, .idleSystemSleepDisabled]).isEmpty)
    }

    func testDirectActivityIsScopedToPlaybackEvenWhenSenderIsRetained() async throws {
        let probe = HostStreamActivityProbe()
        let (host, client) = DirectMediaTestLink.pair()
        let session = try DirectMediaTestSession(.test(), desktop: probe.observing(.synthetic),
                                                host: host, client: client)
        defer { session.stop() }
        XCTAssertEqual(probe.starts, 0)
        try await session.start()
        XCTAssertTrue(probe.active)
        session.stop()
        session.stop()
        XCTAssertFalse(probe.active)
        XCTAssertEqual(probe.starts, 1)
    }
}
