import AppKit
import Carbon.HIToolbox
import CDaylightHost
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting

final class MacInputTests: XCTestCase {
    // Synthetic geometry and recorded events only. No permission checks or
    // interaction with the actual Mac's displays, keyboard or pointer.
    private final class Recorder {
        var allowed = true
        var display: CGRect? = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        var events = [CGEvent]()

        func make(width: Int = 1024, height: Int = 768, layout: KeyboardLayout? = nil) -> MacInput? {
            MacInput(width: width, height: height, authorized: { self.allowed },
                     bounds: { self.display }, clickInterval: 60, layout: { layout },
                     post: { self.events.append($0) })
        }
    }

    private func packet(_ kind: Int32, _ code: UInt8 = 0, modifiers: UInt8 = 0,
                        x: Int16 = 0, y: Int16 = 0, maxX: Int16 = 1023, maxY: Int16 = 767) -> DLInput {
        DLInput(kind: UInt8(kind), code: code, modifiers: modifiers, flags: 0, x: x, y: y, max_x: maxX, max_y: maxY)
    }

    func testNoPermissionOrInvalidGeometryDeniesInput() {
        let recorder = Recorder()
        recorder.allowed = false
        XCTAssertNil(recorder.make())
        recorder.allowed = true
        XCTAssertNil(recorder.make(width: 0))
        XCTAssertNil(recorder.make(height: 1))
        recorder.display = nil
        XCTAssertNil(recorder.make())
        recorder.display = .infinite
        XCTAssertNil(recorder.make())
        recorder.display = .zero
        XCTAssertNil(recorder.make())
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testOperatorSheetReleasesHeldInputAndFiltersRemoteEventsUntilDismissed() throws {
        let recorder = Recorder()
        let gate = HostInputGate()
        let input = try XCTUnwrap(MacInput(width: 1920, height: 1080, authorized: { recorder.allowed },
            bounds: { recorder.display }, gate: gate, post: { recorder.events.append($0) }))
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x41))
        XCTAssertTrue(recorder.events.isEmpty)
        gate.paused = false
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x41))
        gate.paused = true
        XCTAssertTrue(input.isAuthorized)
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x42))
        XCTAssertEqual(recorder.events.map(\.type), [.keyDown, .keyUp])
        gate.paused = false
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x43))
        XCTAssertEqual(recorder.events.last?.type, .keyDown)
        XCTAssertTrue(recorder.events.allSatisfy { HostInputGate.isRemote($0) })
        XCTAssertFalse(HostInputGate.isRemote(CGEvent(source: nil)))
    }

    func testRevokedPermissionPermanentlyStopsPosting() throws {
        let recorder = Recorder()
        let input = try XCTUnwrap(recorder.make())
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x41))
        recorder.allowed = false
        input.handle(packet(DL_INPUT_KEY_UP, 0x41))
        recorder.allowed = true
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x42))
        input.releaseAll()
        XCTAssertEqual(recorder.events.map(\.type), [.keyDown])
    }

    func testKeyboardRoundTripsDaylightPhysicalKeys() throws {
        let recorder = Recorder()
        let input = try XCTUnwrap(recorder.make())
        for code in 0...127 {
            guard let key = RemoteKey.chord(code, flags: [], terminal: false)?.first else { continue }
            let before = recorder.events.count
            let modifiers: UInt8 = key.extended ? 16 : 0
            input.handle(packet(DL_INPUT_KEY_DOWN, UInt8(key.vk), modifiers: modifiers))
            input.handle(packet(DL_INPUT_KEY_UP, UInt8(key.vk), modifiers: modifiers))
            // Both equal keys are encoded as VK_OEM_PLUS.
            let expected = code == kVK_ANSI_KeypadEquals ? kVK_ANSI_Equal : code
            let codes = recorder.events.dropFirst(before).map { $0.getIntegerValueField(.keyboardEventKeycode) }
            XCTAssertEqual(codes, [Int64(expected), Int64(expected)])
        }
        let before = recorder.events.count
        input.handle(packet(DL_INPUT_KEY_DOWN, 0xFF))
        input.handle(packet(DL_INPUT_KEY_UP, 0x41))
        XCTAssertEqual(recorder.events.count, before)
    }

    func testKeyboardModifiersRespectBothSidesAndPacketFlags() throws {
        let recorder = Recorder()
        let input = try XCTUnwrap(recorder.make())
        input.handle(packet(DL_INPUT_KEY_DOWN, 0xA0))
        input.handle(packet(DL_INPUT_KEY_DOWN, 0xA1))
        input.handle(packet(DL_INPUT_KEY_UP, 0xA0))
        XCTAssertTrue(try XCTUnwrap(recorder.events.last).flags.contains(.maskShift))
        input.handle(packet(DL_INPUT_KEY_UP, 0xA1, modifiers: 1))
        XCTAssertFalse(try XCTUnwrap(recorder.events.last).flags.contains(.maskShift))
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x41, modifiers: 15))
        let flags = try XCTUnwrap(recorder.events.last).flags
        XCTAssertTrue(flags.contains([.maskShift, .maskControl, .maskAlternate, .maskCommand]))
        input.handle(packet(DL_INPUT_KEY_UP, 0x41))
        XCTAssertTrue(try XCTUnwrap(recorder.events.last).flags.isEmpty)
    }

    func testDisplayChangeReleasesInReverseOrderAndRetiresDevice() throws {
        let recorder = Recorder()
        let input = try XCTUnwrap(recorder.make())
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x5B))
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x41))
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x41))
        input.handle(packet(DL_INPUT_RELATIVE, x: 1))
        input.handle(packet(DL_INPUT_BUTTON_DOWN, 1))
        input.handle(packet(DL_INPUT_BUTTON_DOWN, 1))
        XCTAssertEqual(recorder.events.count, 4)
        recorder.display?.origin.x = 0
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x42))
        recorder.display?.origin.x = -1920
        input.handle(packet(DL_INPUT_KEY_DOWN, 0x43))
        input.releaseAll()
        let releases = Array(recorder.events.dropFirst(4))
        XCTAssertEqual(releases.count, 3)
        guard releases.count == 3 else { return }
        XCTAssertEqual(releases[0].type, .leftMouseUp)
        XCTAssertTrue(releases[0].flags.contains(.maskCommand))
        XCTAssertEqual(releases[1].type, .keyUp)
        XCTAssertEqual(releases[1].getIntegerValueField(.keyboardEventKeycode), Int64(kVK_ANSI_A))
        XCTAssertTrue(releases[1].flags.contains(.maskCommand))
        XCTAssertEqual(releases[2].getIntegerValueField(.keyboardEventKeycode), Int64(kVK_Command))
        XCTAssertTrue(releases[2].flags.isEmpty)
    }

    func testLetterboxRejectsClickAndScrollButClampsDragOnNegativeDisplay() throws {
        let recorder = Recorder()
        let input = try XCTUnwrap(recorder.make())
        input.handle(packet(DL_INPUT_BUTTON_DOWN, 1))
        input.handle(packet(DL_INPUT_ABSOLUTE, y: 95))
        input.handle(packet(DL_INPUT_BUTTON_DOWN, 1))
        input.handle(packet(DL_INPUT_VERTICAL, y: 120))
        input.handle(packet(DL_INPUT_ABSOLUTE, maxX: 0))
        input.handle(packet(DL_INPUT_ABSOLUTE, y: 768))
        XCTAssertTrue(recorder.events.isEmpty)
        input.handle(packet(DL_INPUT_ABSOLUTE, y: 96))
        XCTAssertEqual(recorder.events.last?.location, CGPoint(x: -1920, y: -200))
        input.handle(packet(DL_INPUT_ABSOLUTE, x: 1023, y: 671))
        XCTAssertEqual(recorder.events.last?.location, CGPoint(x: -1, y: 879))
        input.handle(packet(DL_INPUT_BUTTON_DOWN, 1))
        input.handle(packet(DL_INPUT_ABSOLUTE, x: 0, y: 767))
        input.handle(packet(DL_INPUT_BUTTON_UP, 1))
        input.handle(packet(DL_INPUT_BUTTON_DOWN, 1))
        XCTAssertEqual(recorder.events.map(\.type),
                       [.mouseMoved, .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(recorder.events.last?.location, CGPoint(x: -1920, y: 879))
    }

    func testIndependentCursorStartsAtTheRealPointerAndRejectsStaleSamplesAfterPosting() throws {
        let recorder = Recorder()
        let input = try XCTUnwrap(recorder.make())
        let origin = CGPoint(x: -120, y: 17)
        let before = ContinuousClock.now
        XCTAssertEqual(input.reconcileCursor(origin, at: before), origin)
        input.handle(packet(DL_INPUT_RELATIVE, x: 1, y: 2))
        let moved = CGPoint(x: -119, y: 19)
        XCTAssertEqual(recorder.events.last?.location, moved)
        XCTAssertEqual(input.reconcileCursor(origin, at: before), moved)
        XCTAssertEqual(input.reconcileCursor(moved, at: .now), moved)

        // An external movement becomes the new origin immediately once
        // WindowServer has caught up, even if the next event follows it.
        XCTAssertEqual(input.reconcileCursor(origin, at: .now), origin)
        input.handle(packet(DL_INPUT_RELATIVE, x: -2, y: 7))
        XCTAssertEqual(recorder.events.last?.location, CGPoint(x: -122, y: 24))
        XCTAssertEqual(input.reconcileCursor(origin, at: .now + .milliseconds(40)), origin)
        XCTAssertNil(input.reconcileCursor(nil, at: .now))
    }

    func testIndependentCursorDoesNotReenableClicksOnLetterboxBars() throws {
        let recorder = Recorder()
        let input = try XCTUnwrap(recorder.make())
        let origin = CGPoint(x: -120, y: 17)
        _ = input.reconcileCursor(origin, at: .now)
        input.handle(packet(DL_INPUT_ABSOLUTE, y: 95))
        _ = input.reconcileCursor(origin, at: .now)
        input.handle(packet(DL_INPUT_BUTTON_DOWN, 1))
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testRelativeMovementAndAuxiliaryButtonsStayOnDisplay() throws {
        let recorder = Recorder()
        let input = try XCTUnwrap(recorder.make())
        input.handle(packet(DL_INPUT_RELATIVE, x: -1, y: 2))
        XCTAssertEqual(recorder.events.last?.location, CGPoint(x: -961, y: 342))
        for (code, button) in [(2, 2), (3, 1), (4, 3), (5, 4)] {
            input.handle(packet(DL_INPUT_BUTTON_DOWN, UInt8(code)))
            input.handle(packet(DL_INPUT_RELATIVE, x: .min, y: .max))
            XCTAssertEqual(recorder.events.last?.type, code == 3 ? .rightMouseDragged : .otherMouseDragged)
            XCTAssertEqual(recorder.events.last?.location, CGPoint(x: -1920, y: 879))
            input.handle(packet(DL_INPUT_BUTTON_UP, UInt8(code)))
            for event in recorder.events.suffix(3) {
                XCTAssertEqual(event.getIntegerValueField(.mouseEventButtonNumber), Int64(button))
            }
        }
        for count in 1...2 {
            input.handle(packet(DL_INPUT_BUTTON_DOWN, 1))
            input.handle(packet(DL_INPUT_BUTTON_UP, 1))
            XCTAssertEqual(recorder.events.last?.getIntegerValueField(.mouseEventClickState), Int64(count))
        }
    }

    func testScrollWheelDirectionAndSubpixelAccumulation() throws {
        let recorder = Recorder()
        let input = try XCTUnwrap(recorder.make())
        input.handle(packet(DL_INPUT_RELATIVE, y: 1))
        input.handle(packet(DL_INPUT_VERTICAL, y: 240))
        XCTAssertEqual(recorder.events.last?.getIntegerValueField(.scrollWheelEventDeltaAxis1), 2)
        input.handle(packet(DL_INPUT_HORIZONTAL, x: 120))
        XCTAssertEqual(recorder.events.last?.getIntegerValueField(.scrollWheelEventDeltaAxis2), -1)
        input.handle(packet(DL_INPUT_VERTICAL, y: -1))
        XCTAssertEqual(recorder.events.count, 3)
        input.handle(packet(DL_INPUT_HORIZONTAL, x: -120))
        XCTAssertEqual(recorder.events.last?.getIntegerValueField(.scrollWheelEventDeltaAxis2), 1)
        input.handle(packet(DL_INPUT_VERTICAL, y: -2))
        XCTAssertEqual(recorder.events.last?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), -1)
        input.handle(packet(DL_INPUT_HORIZONTAL, x: .min))
        XCTAssertEqual(recorder.events.last?.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), 10922)
        XCTAssertEqual(recorder.events.last?.location, CGPoint(x: -960, y: 341))
    }
}
