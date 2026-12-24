import Carbon.HIToolbox
import CDaylightHost
import XCTest
@testable import DaylightHosting

/// Typed text against the layouts that come with macOS, whatever layout this
/// Mac uses. Events are recorded, never posted.
@MainActor
final class MacTypingTests: XCTestCase {
    private final class Recorder {
        var allowed = true
        var events = [CGEvent]()

        func make(_ layout: KeyboardLayout?, gate: HostInputGate? = nil) -> MacInput? {
            MacInput(width: 1024, height: 768, authorized: { self.allowed },
                     bounds: { CGRect(x: 0, y: 0, width: 1024, height: 768) }, gate: gate,
                     layout: { layout }, post: { self.events.append($0) })
        }
    }

    private func layout(_ name: String) throws -> KeyboardLayout {
        let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout.\(name)"] as CFDictionary
        let list = try XCTUnwrap(TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource])
        return try XCTUnwrap(KeyboardLayout(source: XCTUnwrap(list.first)))
    }

    /// The payload a phone sends, through the same decoder as every input.
    private func text(_ characters: String) -> Data {
        let size = UInt32(4 + characters.utf8.count)
        return withUnsafeBytes(of: size.bigEndian) { Data($0) } + [0x17, 0, 0, 0] + Data(characters.utf8)
    }

    private func key(_ kind: Int32, _ code: UInt8, modifiers: UInt8 = 0) -> DLInput {
        DLInput(kind: UInt8(kind), code: code, modifiers: modifiers, flags: 0, x: 0, y: 0, max_x: 0, max_y: 0)
    }

    private func code(_ event: CGEvent) -> Int { Int(event.getIntegerValueField(.keyboardEventKeycode)) }

    private func characters(_ event: CGEvent) -> String {
        var units = [UniChar](repeating: 0, count: 64)
        var count = 0
        event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &count, unicodeString: &units)
        return String(decoding: units.prefix(count), as: UTF16.self)
    }

    func testTextArrivesExactlyOnAnyLayout() throws {
        let typed = "aZ1é?👨‍👩‍👧‍👦ñ я"
        for layout in [try layout("US"), try layout("French"), try layout("Russian"), nil] {
            let recorder = Recorder()
            let input = try XCTUnwrap(recorder.make(layout))
            input.receive(text(typed))
            let presses = recorder.events.filter { $0.type == .keyDown }
            XCTAssertEqual(presses.map(characters), typed.map(String.init))
            XCTAssertEqual(recorder.events.map(\.type), typed.flatMap { _ in [.keyDown, .keyUp] })
            XCTAssertTrue(recorder.events.allSatisfy { HostInputGate.isRemote($0) })
            input.releaseAll()
            XCTAssertEqual(recorder.events.count, typed.count * 2, "Typed text must leave nothing held.")
        }
    }

    func testTextUsesTheKeyThatTypesItHere() throws {
        for (name, character, expected, shift) in [
            ("US", "a", kVK_ANSI_A, false), ("French", "a", kVK_ANSI_Q, false), ("US", "A", kVK_ANSI_A, true),
            ("US", "1", kVK_ANSI_1, false), ("French", "1", kVK_ANSI_1, true), ("German", "z", kVK_ANSI_Y, false),
            ("US", "?", kVK_ANSI_Slash, true)
        ] {
            let recorder = Recorder()
            try XCTUnwrap(recorder.make(layout(name))).receive(text(character))
            XCTAssertEqual(recorder.events.map(code), [expected, expected], "\(character) on \(name)")
            XCTAssertEqual(recorder.events.first?.flags.contains(.maskShift), shift, "\(character) on \(name)")
        }
    }

    func testShortcutPressesTheKeyForItsCharacter() throws {
        // A phone's keyboard may send a capital, which doesn't mean Shift.
        for (name, character, expected) in [
            ("US", "c", kVK_ANSI_C), ("US", "C", kVK_ANSI_C), ("French", "a", kVK_ANSI_Q),
            ("German", "z", kVK_ANSI_Y), ("US", "1", kVK_ANSI_1), ("Russian", "c", kVK_ANSI_C), ("Russian", "с", kVK_ANSI_C)
        ] {
            let recorder = Recorder()
            let input = try XCTUnwrap(recorder.make(layout(name)))
            input.handle(key(DL_INPUT_KEY_DOWN, 0x5B, modifiers: 8))
            input.receive(text(character))
            input.handle(key(DL_INPUT_KEY_UP, 0x5B))
            XCTAssertEqual(recorder.events.map(code), [kVK_Command, expected, expected, kVK_Command],
                           "Command-\(character) on \(name)")
            guard recorder.events.count == 4 else { continue }
            XCTAssertEqual(recorder.events[1].flags.intersection([.maskCommand, .maskShift]), .maskCommand)
            XCTAssertTrue(recorder.events[3].flags.isEmpty)
        }
    }

    func testShortcutKeepsHeldShiftAndAddsItOnlyWhereTheLayoutNeedsIt() throws {
        let recorder = Recorder()
        let input = try XCTUnwrap(recorder.make(layout("US")))
        input.handle(key(DL_INPUT_KEY_DOWN, 0x5B, modifiers: 8))
        input.receive(text("?"))
        XCTAssertEqual(recorder.events.suffix(2).map(code), [kVK_ANSI_Slash, kVK_ANSI_Slash])
        XCTAssertTrue(recorder.events.suffix(2).allSatisfy { $0.flags.contains([.maskCommand, .maskShift]) })
        input.handle(key(DL_INPUT_KEY_DOWN, 0xA0, modifiers: 9))
        input.receive(text("z"))
        XCTAssertEqual(recorder.events.suffix(2).map(code), [kVK_ANSI_Z, kVK_ANSI_Z])
        XCTAssertTrue(recorder.events.suffix(2).allSatisfy { $0.flags.contains([.maskCommand, .maskShift]) })
    }

    func testShortcutWithoutAKeyPressesNothing() throws {
        for layout in [try layout("US"), nil] {
            let recorder = Recorder()
            let input = try XCTUnwrap(recorder.make(layout))
            input.handle(key(DL_INPUT_KEY_DOWN, 0x5B, modifiers: 8))
            input.receive(text(layout == nil ? "c" : "é"))
            XCTAssertEqual(recorder.events.map(code), [kVK_Command])
        }
    }

    func testShortcutLeavesAHeldKeyHeld() throws {
        let recorder = Recorder()
        let input = try XCTUnwrap(recorder.make(layout("US")))
        input.handle(key(DL_INPUT_KEY_DOWN, 0x43))
        input.handle(key(DL_INPUT_KEY_DOWN, 0x5B, modifiers: 8))
        input.receive(text("c"))
        XCTAssertEqual(recorder.events.map(code), [kVK_ANSI_C, kVK_Command])
    }

    func testTextStopsWithTheSamePermissionsAsKeys() throws {
        let recorder = Recorder()
        let gate = HostInputGate()
        let input = try XCTUnwrap(recorder.make(layout("US"), gate: gate))
        input.receive(text("a"))
        XCTAssertTrue(recorder.events.isEmpty, "The operator's sheet pauses typing.")
        gate.paused = false
        input.receive(text("a"))
        XCTAssertEqual(recorder.events.count, 2)
        recorder.allowed = false
        input.receive(text("b"))
        recorder.allowed = true
        input.receive(text("c"))
        XCTAssertEqual(recorder.events.count, 2, "Revoked access retires this device.")
    }

    func testFollowsTheSelectedLayout() async throws {
        let selected = SelectedKeyboardLayout()
        for _ in 0..<200 where selected.current == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(selected.current)
    }
}
