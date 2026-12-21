import CDaylightHost
import Foundation
import os
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting

/// Records the host end of the encrypted client input path. Never create
/// a native input device, request permissions or post a system event.
final class RecordingInput: HostInputSink, Sendable {
    let isAuthorized = true
    private struct State {
        var events: [(event: DLInput, received: ContinuousClock.Instant)] = []
        var text = ""
        var releases = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var releases: Int { state.withLock { $0.releases } }
    var count: Int { state.withLock { $0.events.count } }
    var text: String { state.withLock { $0.text } }

    func handle(_ event: DLInput) {
        let now = ContinuousClock.now
        state.withLock { $0.events.append((event, now)) }
    }
    func type(_ text: String) { state.withLock { $0.text += text } }
    func releaseAll() { state.withLock { $0.releases += 1 } }

    /// Sends through moonlight-common-c unless another client path is given.
    typealias Transmit = @MainActor (RemoteEvent) -> Bool

    @MainActor
    func send(_ remote: RemoteEvent, kind: Int32, via transmit: Transmit = { $0.send() }) async throws -> DLInput {
        try await timedSend(remote, kind: kind, via: transmit).event
    }

    /// Stop the clock on the host media queue, not in the polling loop.
    @MainActor
    private func timedSend(_ remote: RemoteEvent, kind: Int32,
                           via transmit: Transmit = { $0.send() }) async throws -> (event: DLInput, latency: Duration) {
        let start = count
        let sent = ContinuousClock.now
        XCTAssertTrue(transmit(remote))
        let deadline = sent.advanced(by: .seconds(2))
        while count == start, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let (event, received) = try XCTUnwrap(state.withLock { $0.events.dropFirst(start).first })
        XCTAssertEqual(Int32(event.kind), kind)
        return (event, sent.duration(to: received))
    }

    @MainActor
    func measureMove(_ sample: Int) async throws -> Duration {
        let position = PointerPosition(x: Int16(sample % 1280), y: 360, width: 1280, height: 720)
        let (event, latency) = try await timedSend(.move(position), kind: DL_INPUT_ABSOLUTE)
        XCTAssertEqual([event.x, event.y, event.max_x, event.max_y], [position.x, position.y, 1279, 719])
        return latency
    }

    @MainActor
    func exercise(via transmit: Transmit = { $0.send() }) async throws {
        let key = RemoteKey(0x41)
        let down = try await send(.key(key, down: true, modifiers: 1), kind: DL_INPUT_KEY_DOWN, via: transmit)
        XCTAssertEqual(down.code, 0x41)
        XCTAssertEqual(down.modifiers, 1)
        let up = try await send(.key(key, down: false, modifiers: 0), kind: DL_INPUT_KEY_UP, via: transmit)
        XCTAssertEqual(up.code, 0x41)
        let control = try await send(.key(RemoteKey(0xA3, extended: true), down: true, modifiers: 2),
                                     kind: DL_INPUT_KEY_DOWN, via: transmit)
        XCTAssertEqual([control.code, control.modifiers], [0xA3, 0x12])
        let position = PointerPosition(x: 1279, y: 320, width: 1280, height: 720)
        let move = try await send(.move(position), kind: DL_INPUT_ABSOLUTE, via: transmit)
        XCTAssertEqual([move.x, move.y, move.max_x, move.max_y], [1279, 320, 1279, 719])
        let press = try await send(.button(3, down: true), kind: DL_INPUT_BUTTON_DOWN, via: transmit)
        XCTAssertEqual(press.code, 3)
        let release = try await send(.button(3, down: false), kind: DL_INPUT_BUTTON_UP, via: transmit)
        XCTAssertEqual(release.code, 3)
        let vertical = try await send(.vertical(-120), kind: DL_INPUT_VERTICAL, via: transmit)
        XCTAssertEqual(vertical.y, -120)
        let horizontal = try await send(.horizontal(120), kind: DL_INPUT_HORIZONTAL, via: transmit)
        XCTAssertEqual(horizontal.x, 120)
    }
}
