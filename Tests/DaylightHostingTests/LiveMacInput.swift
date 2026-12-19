import AppKit
import Carbon.HIToolbox
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting

/// Real client event mapping and Mac host adapter. All geometry and requests
/// are synthetic. Record values on the media queue without posting any event.
final class LiveMacInput: Sendable {
    enum Loss { case geometry, permission }

    private struct Access {
        var loss: Loss?
        var observed = false
    }

    private struct Sample {
        let type: CGEventType
        let point: CGPoint
        let flags: CGEventFlags
        let key: Int64
        let lines: Int64
        let horizontalPoints: Int64

        init(_ event: CGEvent) {
            type = event.type
            point = event.location
            flags = event.flags
            key = event.getIntegerValueField(.keyboardEventKeycode)
            lines = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            horizontalPoints = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        }
    }

    private let events = OSAllocatedUnfairLock(initialState: [Sample]())
    private let access = OSAllocatedUnfairLock(initialState: Access())

    func make(width: Int, height: Int) -> HostInputSink? {
        MacInput(width: width, height: height, authorized: { [access] in
            access.withLock {
                if $0.loss == .permission { $0.observed = true; return false }
                return true
            }
        }, bounds: { [access] in
            access.withLock {
                if $0.loss == .geometry { $0.observed = true }
                return CGRect(x: $0.loss == .geometry ? 0 : -1440, y: -120, width: 1440, height: 900)
            }
        }, post: { [events] event in events.withLock { $0.append(Sample(event)) } })
    }

    @MainActor
    func interruptWhileIdle(_ loss: Loss, after held: Int, decoder: VideoDecoder) async throws {
        func awaitVideo() async throws {
            let before = try XCTUnwrap(decoder.latest?.number)
            let deadline = ContinuousClock.now + .seconds(2)
            while (decoder.latest?.number ?? 0) < before + 10, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(decoder.latest?.number), before + 10)
        }
        access.withLock { $0.loss = loss }
        let deadline = ContinuousClock.now + .seconds(2)
        while !access.withLock({ $0.observed }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(access.withLock { $0.observed }, "Input changes must be detected without a new event")
        try await awaitVideo()
        if loss == .geometry { checkRelease(after: held) }
        else { XCTAssertEqual(events.withLock { $0.count }, held) }
        // The selected display or permission can return. The old stream
        // must never silently regain input, even though its video is live.
        access.withLock { $0.loss = nil }
        XCTAssertTrue(RemoteEvent.key(RemoteKey(0x42), down: true, modifiers: 0).send())
        XCTAssertTrue(RemoteEvent.key(RemoteKey(0x42), down: false, modifiers: 0).send())
        try await awaitVideo()
        XCTAssertEqual(events.withLock { $0.count }, held + (loss == .geometry ? 3 : 0))
    }

    @MainActor
    private func after(_ send: () throws -> Void, matching: (Sample) -> Bool,
                       file: StaticString = #filePath, line: UInt = #line) async throws -> Sample {
        let start = events.withLock { $0.count }
        try send()
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let batch = events.withLock { $0.dropFirst(start) }
            if let found = batch.first(where: matching) { return found }
            try await Task.sleep(for: .milliseconds(2))
        }
        return try XCTUnwrap(events.withLock { $0.dropFirst(start).first(where: matching) },
                             "Timed out waiting for a recorded Mac event", file: file, line: line)
    }

    @MainActor
    func exerciseAndHold() async throws -> Int {
        let input = RemoteInput()
        // The client adds horizontal bars around the video. The host fits
        // a taller display into that video with another 64 pixels per side.
        let viewport = Viewport(bounds: CGRect(x: 0, y: 0, width: 1280, height: 960),
                                frameSize: CGSize(width: 1280, height: 720))
        func pointer(_ type: NSEvent.EventType, x: Int, y: Int) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                                         windowNumber: 0, context: nil, eventNumber: 1,
                                                         clickCount: 1, pressure: 1))
            input.pointer(event, at: CGPoint(x: x, y: y), in: viewport)
        }
        func key(_ code: Int, _ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags) async throws -> Sample {
            try await after({
                let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                                                           windowNumber: 0, context: nil, characters: "",
                                                           charactersIgnoringModifiers: "", isARepeat: false,
                                                           keyCode: UInt16(code)))
                _ = input.keyboard(event, terminal: false)
            }, matching: { [.keyDown, .keyUp, .flagsChanged].contains($0.type) })
        }
        let enter = try await key(kVK_ANSI_KeypadEnter, .keyDown, [])
        XCTAssertEqual(enter.key, Int64(kVK_ANSI_KeypadEnter))
        XCTAssertEqual(enter.type, .keyDown)
        let released = try await key(kVK_ANSI_KeypadEnter, .keyUp, [])
        XCTAssertEqual(released.key, enter.key)
        XCTAssertEqual(released.type, .keyUp)

        for y in [60, 180] {
            try pointer(.leftMouseDown, x: 12, y: y)
            try pointer(.leftMouseUp, x: 12, y: y)
        }
        let origin = try await after({ try pointer(.mouseMoved, x: 64, y: 120) }, matching: { $0.type == .mouseMoved })
        XCTAssertEqual(origin.point, CGPoint(x: -1440, y: -120))
        XCTAssertFalse(events.withLock { $0.contains { $0.type == .leftMouseDown || $0.type == .leftMouseUp } })
        let wheel = try await after({ input.scroll(x: 0, y: -1, precise: false) }, matching: { $0.type == .scrollWheel })
        XCTAssertEqual(wheel.lines, -1)
        let trackpad = try await after({ input.scroll(x: 7, y: 0, precise: true) }, matching: { $0.type == .scrollWheel })
        XCTAssertEqual(trackpad.horizontalPoints, 7)

        let shift = try await key(kVK_RightShift, .flagsChanged, .shift)
        XCTAssertEqual(shift.key, Int64(kVK_RightShift))
        XCTAssertTrue(shift.flags.contains(.maskShift))
        let letter = try await key(kVK_ANSI_A, .keyDown, .shift)
        XCTAssertEqual(letter.key, Int64(kVK_ANSI_A))
        XCTAssertTrue(letter.flags.contains(.maskShift))
        let press = try await after({ try pointer(.leftMouseDown, x: 64, y: 120) },
                                    matching: { $0.type == .leftMouseDown })
        XCTAssertEqual(press.point, origin.point)
        XCTAssertTrue(press.flags.contains(.maskShift))
        let drag = try await after({ try pointer(.leftMouseDragged, x: 1300, y: 900) },
                                   matching: { $0.type == .leftMouseDragged })
        XCTAssertEqual(drag.point, CGPoint(x: -1, y: 779))
        return events.withLock { $0.count }
    }

    func checkRelease(after count: Int) {
        let released = events.withLock { Array($0.dropFirst(count)) }
        XCTAssertEqual(released.count, 3)
        guard released.count == 3 else { return }
        XCTAssertEqual(released[0].type, .leftMouseUp)
        XCTAssertEqual(released[0].point, CGPoint(x: -1, y: 779))
        XCTAssertTrue(released[0].flags.contains(.maskShift))
        XCTAssertEqual(released[1].type, .keyUp)
        XCTAssertEqual(released[1].key, Int64(kVK_ANSI_A))
        XCTAssertTrue(released[1].flags.contains(.maskShift))
        XCTAssertEqual(released[2].key, Int64(kVK_RightShift))
        XCTAssertTrue(released[2].flags.isEmpty)
    }
}
