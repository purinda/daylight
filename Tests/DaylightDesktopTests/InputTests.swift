import AppKit
import Carbon.HIToolbox
import CMoonlight
import XCTest
@testable import DaylightDesktop

@MainActor
final class InputTests: XCTestCase {
    private var events: [RemoteEvent] = []

    private func recordingInput(reject: Int? = nil) -> RemoteInput {
        events.removeAll()
        return RemoteInput { event in
            self.events.append(event)
            return self.events.count - 1 != reject
        }
    }

    private func key(_ code: Int, _ type: NSEvent.EventType = .keyDown,
                     _ flags: NSEvent.ModifierFlags = [], repeating: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                                       windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                       isARepeat: repeating, keyCode: UInt16(code)))
    }

    func testReservedShortcutsAndEscape() async throws {
        let input = recordingInput()
        for code in [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_Tab, kVK_Space, kVK_ANSI_N] {
            XCTAssertEqual(input.keyboard(try key(code, .keyDown, .command), terminal: false), .local)
        }
        XCTAssertEqual(input.keyboard(try key(kVK_ANSI_F, .keyDown, [.command, .control]), terminal: false), .local)
        XCTAssertEqual(input.keyboard(try key(kVK_UpArrow, .keyDown, .control), terminal: false), .local)
        XCTAssertEqual(input.keyboard(try key(kVK_Escape, .keyDown, [.option, .control]), terminal: true), .release)
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(input.keyboard(try key(kVK_Escape), terminal: false), .remote)
        input.releaseAll()
        XCTAssertEqual(events, [.key(RemoteKey(0x1B), down: true, modifiers: 0),
                                .key(RemoteKey(0x1B), down: false, modifiers: 0)])
    }

    func testProfileIsResolvedOnKeyDownAndCommandReleaseCleansUp() async throws {
        let input = recordingInput()
        let copy = try key(kVK_ANSI_C, .keyDown, .command)
        let save = try key(kVK_ANSI_S, .keyDown, .command)
        XCTAssertEqual(input.keyboard(save, terminal: true), .local)
        XCTAssertEqual(input.keyboard(copy, terminal: true), .remote)
        XCTAssertEqual(input.keyboard(try key(kVK_ANSI_C, .keyUp), terminal: false), .remote)
        XCTAssertEqual(events, [
            .key(.control, down: true, modifiers: 2), .key(.shift, down: true, modifiers: 3),
            .key(RemoteKey(0x43), down: true, modifiers: 3), .key(RemoteKey(0x43), down: false, modifiers: 3),
            .key(.shift, down: false, modifiers: 2), .key(.control, down: false, modifiers: 0)
        ])
        events.removeAll()
        XCTAssertEqual(input.keyboard(save, terminal: false), .remote)
        XCTAssertEqual(input.keyboard(try key(kVK_Command, .flagsChanged), terminal: true), .local)
        input.releaseAll()
        XCTAssertEqual(events, [
            .key(.control, down: true, modifiers: 2), .key(RemoteKey(0x53), down: true, modifiers: 2),
            .key(RemoteKey(0x53), down: false, modifiers: 2), .key(.control, down: false, modifiers: 0)
        ])
    }

    func testMacClipboardShortcutsUseCommandAndNeverStartLinuxClipboard() async throws {
        for terminal in [false, true] {
            for (code, key) in [(kVK_ANSI_C, RemoteKey(0x43)), (kVK_ANSI_V, RemoteKey(0x56))] {
                let input = recordingInput()
                let event = try self.key(code, .keyDown, .command)
                XCTAssertEqual(input.keyboard(event, terminal: terminal, macHost: true) { _ in
                    XCTFail("A Mac shortcut reached a Sunshine clipboard handler")
                    return true
                }, .remote)
                _ = input.keyboard(try self.key(kVK_Command, .flagsChanged), terminal: terminal, macHost: true)
                XCTAssertEqual(events, [
                    .key(.command, down: true, modifiers: 8), .key(key, down: true, modifiers: 8),
                    .key(key, down: false, modifiers: 8), .key(.command, down: false, modifiers: 0)
                ])
                XCTAssertEqual(input.keyboard(try self.key(kVK_ANSI_Q, .keyDown, .command),
                                              terminal: terminal, macHost: true), .local)
            }
        }
    }

    func testPhysicalControlAndShiftAreIndependentOfProfileAndSyntheticKeys() async throws {
        let input = recordingInput()
        _ = input.keyboard(try key(kVK_Control, .flagsChanged, .control), terminal: true)
        _ = input.keyboard(try key(kVK_ANSI_C, .keyDown, .control), terminal: true)
        _ = input.keyboard(try key(kVK_ANSI_C, .keyDown, .control, repeating: true), terminal: true)
        input.releaseAll()
        XCTAssertEqual(events, [
            .key(.control, down: true, modifiers: 2), .key(RemoteKey(0x43), down: true, modifiers: 2),
            .key(RemoteKey(0x43), down: false, modifiers: 2), .key(.control, down: false, modifiers: 0)
        ])
        events.removeAll()
        _ = input.keyboard(try key(kVK_Shift, .flagsChanged, .shift), terminal: false)
        _ = input.keyboard(try key(kVK_ANSI_Z, .keyDown, [.shift, .command]), terminal: false)
        _ = input.keyboard(try key(kVK_ANSI_Z, .keyUp, .shift), terminal: true)
        XCTAssertEqual(events.last, .key(.control, down: false, modifiers: 1))
        _ = input.keyboard(try key(kVK_Shift, .flagsChanged), terminal: true)
        XCTAssertEqual(events.last, .key(.shift, down: false, modifiers: 0))
        XCTAssertEqual(events.count, 6)
    }

    func testSymbolsOptionNavigationAndKeypad() {
        for (code, vk) in [(kVK_ANSI_Quote, 0xDE), (kVK_ANSI_Grave, 0xC0),
                           (kVK_ANSI_Backslash, 0xDC), (kVK_ANSI_LeftBracket, 0xDB),
                           (kVK_ANSI_Semicolon, 0xBA), (kVK_ANSI_Equal, 0xBB), (kVK_Tab, 9)] {
            XCTAssertEqual(RemoteKey.chord(code, flags: .option, terminal: true), [RemoteKey(Int16(vk))])
        }
        XCTAssertEqual(RemoteKey.chord(kVK_LeftArrow, flags: [], terminal: false), [RemoteKey(0x25, extended: true)])
        XCTAssertEqual(RemoteKey.chord(kVK_ANSI_KeypadEnter, flags: [], terminal: false),
                       [RemoteKey(0x0D, extended: true)])
        XCTAssertEqual(RemoteKey.chord(kVK_Return, flags: [], terminal: false), [RemoteKey(0x0D)])
    }

    func testMouseDragOutsideAndReleaseAll() async throws {
        let input = recordingInput()
        let viewport = Viewport(bounds: CGRect(x: 0, y: 0, width: 100, height: 200),
                                frameSize: CGSize(width: 200, height: 200))
        func mouse(_ type: NSEvent.EventType, y: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                                         windowNumber: 0, context: nil, eventNumber: 1,
                                                         clickCount: 1, pressure: 1))
            input.pointer(event, at: CGPoint(x: 10, y: y), in: viewport)
        }
        try mouse(.leftMouseDown, y: 49)
        try mouse(.leftMouseDragged, y: 100)
        try mouse(.leftMouseUp, y: 100)
        XCTAssertTrue(events.isEmpty)
        try mouse(.leftMouseDown, y: 50)
        try mouse(.leftMouseDragged, y: 160)
        try mouse(.leftMouseUp, y: 170)
        let top = RemoteEvent.move(PointerPosition(x: 20, y: 0, width: 200, height: 200))
        let bottom = RemoteEvent.move(PointerPosition(x: 20, y: 199, width: 200, height: 200))
        XCTAssertEqual(events, [top, .button(1, down: true), bottom, bottom, .button(1, down: false)])
        events.removeAll()
        try mouse(.rightMouseDown, y: 50)
        input.releaseAll()
        input.releaseAll()
        try mouse(.rightMouseUp, y: 50)
        XCTAssertEqual(events, [top, .button(3, down: true), .button(3, down: false)])
    }

    func testScrollAxesAndFractionsResetOnRelease() {
        let input = recordingInput()
        input.scroll(x: -1, y: 2, precise: false)
        input.scroll(x: 0.25, y: -0.25, precise: true)
        input.releaseAll()
        input.scroll(x: 0.25, y: -0.25, precise: true)
        XCTAssertEqual(events, [.vertical(240), .horizontal(120)])
        input.scroll(x: 0.25, y: -0.25, precise: true)
        XCTAssertEqual(events.suffix(2), [.vertical(-1), .horizontal(-1)])
    }

    func testViewCaptureAndShutdownAreIdempotent() async throws {
        _ = NSApplication.shared
        let view = DesktopView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        XCTAssertFalse(view.inputEnabled)
        XCTAssertFalse(view.acceptsFirstResponder)
        XCTAssertFalse(view.sendClipboardShortcut(paste: false))
        XCTAssertFalse(view.sendClipboardText("unfocused"))
        var released = 0
        view.onReleaseInput = { released += 1 }
        view.onClipboardShortcut = { _ in
            XCTFail("An unfocused view must not intercept input")
            return true
        }
        view.onClipboardTextInterrupted = { XCTFail("No paste to interrupt") }
        view.inputEnabled = true
        XCTAssertTrue(view.acceptsFirstResponder)
        // An enabled but unattached view has no focused session.
        XCTAssertFalse(view.sendClipboardShortcut(paste: true))
        XCTAssertFalse(view.sendClipboardText("unfocused"))
        XCTAssertFalse(view.performKeyEquivalent(with: try key(kVK_ANSI_V, .keyDown, .command)))
        _ = view.resignFirstResponder()
        XCTAssertFalse(view.inputEnabled)
        XCTAssertFalse(view.sendClipboardShortcut(paste: true))
        XCTAssertFalse(view.sendClipboardText("unfocused"))
        XCTAssertEqual(released, 1)
        view.inputEnabled = true
        view.releaseInput()
        view.releaseInput()
        XCTAssertEqual(released, 1)
        view.shutdown()
        view.shutdown()
        view.inputEnabled = true
        XCTAssertFalse(view.inputEnabled)
        XCTAssertNil(view.onReleaseInput)
        XCTAssertNil(view.onClipboardShortcut)
        XCTAssertNil(view.onClipboardTextInterrupted)
        XCTAssertFalse(view.sendClipboardShortcut(paste: false))
        XCTAssertFalse(view.sendClipboardText("unfocused"))
        XCTAssertFalse(view.submit(Data()))
        XCTAssertEqual(view.presentedFPS, 0)
        XCTAssertEqual(view.frameSize, .zero)
    }
}

extension InputTests {
    private func expectedShortcut(paste: Bool, terminal: Bool) -> [RemoteEvent] {
        let key = RemoteKey(paste ? 0x56 : 0x43)
        let flags: CChar = terminal ? 3 : 2
        var events: [RemoteEvent] = [.key(.control, down: true, modifiers: 2)]
        if terminal { events.append(.key(.shift, down: true, modifiers: 3)) }
        events.append(.key(key, down: true, modifiers: flags))
        events.append(.key(key, down: false, modifiers: flags))
        if terminal { events.append(.key(.shift, down: false, modifiers: 2)) }
        events.append(.key(.control, down: false, modifiers: 0))
        return events
    }

    func testConsumedGestureSendsNothingUntilExplicitShortcutInEitherProfile() async throws {
        for terminal in [false, true] {
            for paste in [false, true] {
                let code = paste ? kVK_ANSI_V : kVK_ANSI_C
                let input = recordingInput()
                var requests: [Bool] = []
                let consume: (Bool) -> Bool = {
                    requests.append($0)
                    return true
                }
                let down = try key(code, .keyDown, .command)
                let repeated = try key(code, .keyDown, .command, repeating: true)
                XCTAssertEqual(input.keyboard(down, terminal: terminal, onClipboardShortcut: consume), .remote)
                XCTAssertEqual(input.keyboard(repeated, terminal: terminal, onClipboardShortcut: consume), .remote)
                _ = input.keyboard(try key(kVK_Command, .flagsChanged), terminal: terminal)
                XCTAssertEqual(input.keyboard(try key(code, .keyUp), terminal: !terminal), .remote)
                XCTAssertTrue(events.isEmpty)
                XCTAssertEqual(requests, [paste])

                XCTAssertTrue(input.sendClipboardShortcut(paste: paste, terminal: terminal))
                input.releaseAll()
                XCTAssertEqual(events, expectedShortcut(paste: paste, terminal: terminal))
                XCTAssertEqual(requests, [paste])
            }
        }
    }

    func testDecliningAndMissingHandlersKeepLinuxOnlyShortcuts() async throws {
        for terminal in [false, true] {
            for paste in [false, true] {
                let code = paste ? kVK_ANSI_V : kVK_ANSI_C
                let input = recordingInput()
                let down = try key(code, .keyDown, .command)
                let up = try key(code, .keyUp)
                let expected = expectedShortcut(paste: paste, terminal: terminal)
                _ = input.keyboard(down, terminal: terminal)
                _ = input.keyboard(up, terminal: terminal)
                XCTAssertEqual(events, expected)
                events.removeAll()
                _ = input.keyboard(down, terminal: terminal) { action in
                    XCTAssertEqual(action, paste)
                    return false
                }
                _ = input.keyboard(up, terminal: !terminal)
                input.releaseAll()
                XCTAssertEqual(events, expected)
            }
        }
    }

    func testOnlyPlainCommandCAndVRequestSharing() async throws {
        let input = recordingInput()
        let handler: (Bool) -> Bool = { _ in
            XCTFail("Unrelated shortcut invoked the clipboard handler")
            return true
        }
        _ = input.keyboard(try key(kVK_Control, .flagsChanged, .control), terminal: true)
        _ = input.keyboard(try key(kVK_ANSI_C, .keyDown, .control), terminal: true, onClipboardShortcut: handler)
        input.releaseAll()
        XCTAssertEqual(events, expectedShortcut(paste: false, terminal: false))
        for flags: NSEvent.ModifierFlags in [[], [.command, .shift], [.command, .control],
                                             [.command, .option], [.command, .function]] {
            _ = input.keyboard(try key(kVK_ANSI_V, .keyDown, flags), terminal: false, onClipboardShortcut: handler)
            input.releaseAll()
        }
        _ = input.keyboard(try key(kVK_ANSI_X, .keyDown, .command), terminal: false, onClipboardShortcut: handler)
        input.releaseAll()
    }

    func testSynchronousCallbackDoesNotReenterOrFallbackAfterAnAttempt() async throws {
        let down = try key(kVK_ANSI_V, .keyDown, .command)
        for reject in [nil, 0, 1, 2, 3, 4, 5] as [Int?] {
            let input = recordingInput(reject: reject)
            var requests = 0
            _ = input.keyboard(down, terminal: true) { paste in
                requests += 1
                _ = input.keyboard(down, terminal: true)
                _ = input.keyboard(down, terminal: true) { _ in
                    XCTFail("Nested shortcut callback")
                    return false
                }
                let sent = input.sendClipboardShortcut(paste: paste, terminal: true)
                XCTAssertEqual(sent, reject == nil)
                XCTAssertFalse(input.sendClipboardShortcut(paste: paste, terminal: true))
                return sent
            }
            _ = input.keyboard(try key(kVK_ANSI_V, .keyUp), terminal: true)
            let count = events.count
            input.releaseAll()
            XCTAssertEqual(events.count, count, "A single queue rejection must leave no keys down")
            XCTAssertEqual(requests, 1)
            let expected = expectedShortcut(paste: true, terminal: true)
            let downs = events.filter {
                if case .key(_, true, _) = $0 { return true }
                return false
            }
            XCTAssertEqual(downs, Array(expected.prefix(min(3, (reject ?? 3) + 1))))
            var held: [RemoteKey] = []
            for (index, event) in events.enumerated() where index != reject {
                guard case let .key(key, down, _) = event else { return XCTFail("Unexpected non-key event") }
                if down { held.append(key) } else { held.removeAll { $0 == key } }
            }
            XCTAssertTrue(held.isEmpty)
        }
    }

    func testReleaseDuringCallbackAndSuppressedKeyUpsDoNotLeakIntoNextGesture() async throws {
        let input = recordingInput()
        let down = try key(kVK_ANSI_C, .keyDown, .command)
        _ = input.keyboard(down, terminal: false) { _ in
            input.releaseAll()
            XCTAssertFalse(input.sendClipboardShortcut(paste: false, terminal: false))
            return false
        }
        XCTAssertTrue(events.isEmpty)
        _ = input.keyboard(down, terminal: false) { _ in true }
        _ = input.keyboard(try key(kVK_RightCommand, .flagsChanged), terminal: false)
        _ = input.keyboard(down, terminal: true) { _ in false }
        _ = input.keyboard(try key(kVK_ANSI_C, .keyUp), terminal: true)
        XCTAssertEqual(events, expectedShortcut(paste: false, terminal: true))
    }

    func testDelayedShortcutPreservesHeldModifiersAndRefusesConflict() async throws {
        let input = recordingInput()
        _ = input.keyboard(try key(kVK_Shift, .flagsChanged, .shift), terminal: true)
        XCTAssertFalse(input.sendClipboardShortcut(paste: true, terminal: false))
        XCTAssertTrue(input.sendClipboardShortcut(paste: true, terminal: true))
        XCTAssertEqual(events, [
            .key(.shift, down: true, modifiers: 1), .key(.control, down: true, modifiers: 3),
            .key(RemoteKey(0x56), down: true, modifiers: 3), .key(RemoteKey(0x56), down: false, modifiers: 3),
            .key(.control, down: false, modifiers: 1)
        ])
        input.releaseAll()
        XCTAssertEqual(events.last, .key(.shift, down: false, modifiers: 0))
        _ = input.keyboard(try key(kVK_ANSI_V), terminal: false)
        XCTAssertFalse(input.sendClipboardShortcut(paste: true, terminal: false))
        input.releaseAll()
        XCTAssertEqual(events.suffix(2), [.key(RemoteKey(0x56), down: true, modifiers: 0),
                                          .key(RemoteKey(0x56), down: false, modifiers: 0)])
    }
}

extension InputTests {
    private func capture(_ input: RemoteInput) {
        DLSetTextSender { _, _ in
            XCTFail("The Linux fallback must never use Unicode input packets")
            return -1
        }
        addTeardownBlock { DLSetTextSender(nil) }
        input.beginCapture()
    }

    /// Decode the actual key packets with an independent US keyboard map,
    /// requiring one matching release for every press. Shift is per packet.
    private func typed(_ events: [RemoteEvent]) throws -> String {
        let symbols: [Int16: String] = [
            0x09: "\t", 0x0D: "\n", 0x20: " ", 0xBA: ";:", 0xBB: "=+", 0xBC: ",<",
            0xBD: "-_", 0xBE: ".>", 0xBF: "/?", 0xC0: "`~", 0xDB: "[{", 0xDC: "\\|",
            0xDD: "]}", 0xDE: "'\""
        ]
        var output = ""
        var packets = events.makeIterator()
        while let event = packets.next() {
            guard case let .key(key, true, flags) = event else {
                XCTFail("Expected key down")
                break
            }
            XCTAssertFalse(key.extended)
            XCTAssertTrue(flags == 0 || flags == 1, "Only Shift may be requested")
            XCTAssertEqual(packets.next(), .key(key, down: false, modifiers: 0))
            switch key.vk {
            case 0x41...0x5A:
                let letter = String(UnicodeScalar(UInt8(key.vk)))
                output += flags == 0 ? letter.lowercased() : letter
            case 0x30...0x39:
                output.append(Array(flags == 0 ? "0123456789" : ")!@#$%^&*(")[Int(key.vk - 0x30)])
            default:
                let pair = try XCTUnwrap(symbols[key.vk])
                if pair.count == 1 { XCTAssertEqual(flags, 0) }
                output.append(flags == 0 ? pair.first! : pair.last!)
            }
        }
        return output
    }

    func testActualUsesOnlyLiteralKeysWhileCommandHeldInBothProfiles() async throws {
        for terminal in [false, true] {
            let input = recordingInput()
            capture(input)
            input.onClipboardTextInterrupted = { XCTFail("Finished paste must stay silent") }
            _ = input.keyboard(try key(kVK_Command, .flagsChanged, .command), terminal: terminal)
            var requests = 0
            let handler: (Bool) -> Bool = { paste in
                requests += 1
                XCTAssertTrue(paste)
                XCTAssertTrue(input.sendClipboardText("actual"))
                XCTAssertFalse(input.sendClipboardText("duplicate"))
                XCTAssertFalse(input.sendClipboardShortcut(paste: true, terminal: terminal))
                return false // Attempted delivery still consumes the gesture.
            }
            let down = try key(kVK_ANSI_V, .keyDown, .command)
            let repeated = try key(kVK_ANSI_V, .keyDown, .command, repeating: true)
            XCTAssertEqual(input.keyboard(down, terminal: terminal, onClipboardShortcut: handler), .remote)
            XCTAssertEqual(input.keyboard(repeated, terminal: terminal, onClipboardShortcut: handler), .remote)
            XCTAssertEqual(input.keyboard(try key(kVK_ANSI_V, .keyUp, .command), terminal: terminal), .remote)
            if terminal { _ = input.keyboard(try key(kVK_Command, .flagsChanged), terminal: terminal) }
            await input.pasteTask?.value
            input.releaseAll()
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(events.count, 12)
            XCTAssertEqual(try typed(events), "actual")
        }
    }

    func testAllPrintableASCIIAndConfirmedTabsAndLineBreaks() async throws {
        let input = recordingInput()
        capture(input)
        let printable = String(decoding: UInt8(32)...126, as: UTF8.self)
        XCTAssertTrue(input.sendClipboardText(printable + "\t\r\n\n\r\r\nAaAa!!"))
        await input.pasteTask?.value
        XCTAssertNil(input.pasteTask)
        XCTAssertEqual(try typed(events), printable + "\t\n\n\n\nAaAa!!")
    }

    func testLiteralPastePreflightsWholeStringAndBounds() async throws {
        let input = recordingInput()
        capture(input)
        input.onClipboardTextInterrupted = { XCTFail("Immediate rejection is reported by return value") }
        let limit = String(repeating: "A", count: 1024)
        for invalid in ["", limit + "a", "valid\n💻", "x\tü", "µ", "a\0b", "a\u{1b}", "\u{1f}", "\u{7f}", "\u{80}"] {
            XCTAssertFalse(input.sendClipboardText(invalid))
        }
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(input.sendClipboardText(limit))
        XCTAssertEqual(events.count, 2, "Only the first key may be sent synchronously")
        await input.pasteTask?.value
        XCTAssertNil(input.pasteTask)
        XCTAssertEqual(try typed(events), limit)
    }

    func testLiteralPasteRejectsConflictingHeldKeysWithoutChangingTheirState() async throws {
        let input = recordingInput()
        capture(input)
        for (code, flag) in [(kVK_Shift, NSEvent.ModifierFlags.shift),
                             (kVK_RightControl, .control), (kVK_Option, .option)] {
            _ = input.keyboard(try key(code, .flagsChanged, flag), terminal: true)
            XCTAssertFalse(input.sendClipboardText("fixture"))
            _ = input.keyboard(try key(code, .flagsChanged), terminal: true)
            let modifier = try XCTUnwrap(RemoteKey.modifiers[code]?.key)
            XCTAssertEqual(events, [.key(modifier, down: true, modifiers: modifier.modifier),
                                    .key(modifier, down: false, modifiers: 0)])
            events.removeAll()
        }
        _ = input.keyboard(try key(kVK_ANSI_C, .keyDown, .command), terminal: true)
        XCTAssertFalse(input.sendClipboardText("fixture"))
        _ = input.keyboard(try key(kVK_ANSI_C, .keyUp), terminal: true)
        XCTAssertEqual(events, expectedShortcut(paste: false, terminal: true))
        XCTAssertTrue(input.sendClipboardText("!"))
    }

    func testQueueRejectionStopsWithoutAnotherPressOrShortcut() async throws {
        for failed in 0..<6 {
            let input = recordingInput(reject: failed)
            capture(input)
            var notices = 0
            input.onClipboardTextInterrupted = { notices += 1 }
            let down = try key(kVK_ANSI_V, .keyDown, .command)
            _ = input.keyboard(down, terminal: false) { _ in
                let accepted = input.sendClipboardText("A!b\n")
                XCTAssertEqual(accepted, failed >= 2)
                return accepted
            }
            await input.pasteTask?.value
            input.releaseAll()
            XCTAssertEqual(notices, failed >= 2 ? 1 : 0)
            events.remove(at: failed)
            XCTAssertEqual(try typed(events), String("A!b".prefix((failed + 1) / 2)))
        }
    }

    func testBackpressureRetriesOnlyReleaseEvenAfterBlur() async throws {
        let input = RemoteInput { event in
            self.events.append(event)
            return self.events.count == 1 || self.events.count > 4
        }
        capture(input)
        XCTAssertFalse(input.sendClipboardText("A\n"))
        input.releaseAll()
        await input.releaseTask?.value
        XCTAssertNil(input.releaseTask)
        XCTAssertEqual(events.first, .key(RemoteKey(0x41), down: true, modifiers: 1))
        XCTAssertEqual(events.count, 5)
        XCTAssertTrue(events.dropFirst().allSatisfy { $0 == .key(RemoteKey(0x41), down: false, modifiers: 0) })
    }

    func testQueuedReleaseCannotLandOnAReplacementStream() async throws {
        let input = RemoteInput { event in
            self.events.append(event)
            return self.events.count == 1
        }
        capture(input)
        input.onClipboardTextInterrupted = { XCTFail("Immediate rejection") }
        XCTAssertFalse(input.sendClipboardText("A\n"))
        XCTAssertNotNil(input.releaseTask)
        let attempts = events.count
        DLSetTextSender(nil)
        DLSetTextSender { _, _ in XCTFail("Unexpected Unicode packet"); return -1 }
        await input.releaseTask?.value
        XCTAssertNil(input.releaseTask)
        input.releaseAll()
        XCTAssertEqual(events.count, attempts)
    }

    func testFocusClickAndNewKeyboardInputCancelRemainingKeysOnce() async throws {
        for reason in ["lostFocus", "click", "modifier", "key", "profile"] {
            let input = recordingInput()
            capture(input)
            var notices = 0
            input.onClipboardTextInterrupted = { notices += 1 }
            var focused = true
            XCTAssertTrue(input.sendClipboardText("Q\n") { focused })
            let task = input.pasteTask
            switch reason {
            case "lostFocus":
                focused = false
            case "click":
                let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1,
                    clickCount: 1, pressure: 1))
                let viewport = Viewport(bounds: CGRect(x: 0, y: 0, width: 100, height: 100),
                                        frameSize: CGSize(width: 100, height: 100))
                input.pointer(click, at: .zero, in: viewport)
            case "modifier":
                _ = input.keyboard(try key(kVK_Control, .flagsChanged, .control), terminal: true)
            case "key":
                _ = input.keyboard(try key(kVK_ANSI_X), terminal: true)
                _ = input.keyboard(try key(kVK_ANSI_X, .keyUp), terminal: true)
            default:
                input.cancelPaste()
            }
            await task?.value
            input.cancelPaste()
            input.releaseAll()
            XCTAssertEqual(notices, 1, reason)
            XCTAssertEqual(try typed(Array(events.prefix(2))), "Q")
            XCTAssertFalse(events.contains(.key(RemoteKey(0x0D), down: true, modifiers: 0)))
            if reason == "key" { XCTAssertEqual(try typed(events), "Qx") }
        }
    }

    func testLiteralPasteIsBoundToCaptureAndOriginalStream() async throws {
        let input = recordingInput()
        input.onClipboardTextInterrupted = { XCTFail("No notice after session closure") }
        XCTAssertFalse(input.sendClipboardText("x"))
        input.beginCapture(session: 0)
        XCTAssertFalse(input.sendClipboardText("x"))
        capture(input)
        let down = try key(kVK_ANSI_V, .keyDown, .command)
        _ = input.keyboard(down, terminal: false) { _ in
            input.releaseAll()
            input.beginCapture()
            XCTAssertFalse(input.sendClipboardText("interrupted"))
            return false
        }
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(input.sendClipboardText("A\n"))
        let pending = input.pasteTask
        input.releaseAll()
        XCTAssertFalse(input.sendClipboardText("released"))
        input.beginCapture()
        XCTAssertTrue(input.sendClipboardText("B\n"))
        let second = input.pasteTask
        DLSetTextSender(nil)
        DLSetTextSender { _, _ in XCTFail("Unexpected Unicode packet"); return -1 }
        await pending?.value
        await second?.value
        XCTAssertFalse(input.sendClipboardText("stale"))
        input.beginCapture()
        XCTAssertFalse(input.sendClipboardText("new session"))
        XCTAssertEqual(try typed(events), "AB")
    }
}
