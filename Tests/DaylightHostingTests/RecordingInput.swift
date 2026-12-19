import CDaylightHost
import Foundation
import os
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting

/// Records the host end of the encrypted client input path. Never create
/// a native input device, request permissions or post a system event.
final class RecordingInput: HostInputSink, Sendable {
    private struct State {
        var events: [DLInput] = []
        var releases = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var releases: Int { state.withLock { $0.releases } }
    var count: Int { state.withLock { $0.events.count } }

    func handle(_ event: DLInput) { state.withLock { $0.events.append(event) } }
    func releaseAll() { state.withLock { $0.releases += 1 } }

    @MainActor
    func send(_ remote: RemoteEvent, kind: Int32) async throws -> DLInput {
        let start = count
        XCTAssertTrue(remote.send())
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while count == start, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let event = try XCTUnwrap(state.withLock { $0.events.dropFirst(start).first })
        XCTAssertEqual(Int32(event.kind), kind)
        return event
    }

    @MainActor
    func exercise() async throws {
        let key = RemoteKey(0x41)
        let down = try await send(.key(key, down: true, modifiers: 1), kind: DL_INPUT_KEY_DOWN)
        XCTAssertEqual(down.code, 0x41)
        XCTAssertEqual(down.modifiers, 1)
        let up = try await send(.key(key, down: false, modifiers: 0), kind: DL_INPUT_KEY_UP)
        XCTAssertEqual(up.code, 0x41)
        let position = PointerPosition(x: 1279, y: 320, width: 1280, height: 720)
        let move = try await send(.move(position), kind: DL_INPUT_ABSOLUTE)
        XCTAssertEqual([move.x, move.y, move.max_x, move.max_y], [1279, 320, 1279, 719])
        let press = try await send(.button(3, down: true), kind: DL_INPUT_BUTTON_DOWN)
        XCTAssertEqual(press.code, 3)
        let release = try await send(.button(3, down: false), kind: DL_INPUT_BUTTON_UP)
        XCTAssertEqual(release.code, 3)
        let vertical = try await send(.vertical(-120), kind: DL_INPUT_VERTICAL)
        XCTAssertEqual(vertical.y, -120)
        let horizontal = try await send(.horizontal(120), kind: DL_INPUT_HORIZONTAL)
        XCTAssertEqual(horizontal.x, 120)
    }
}
