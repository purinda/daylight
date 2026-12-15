import AppKit
import Carbon.HIToolbox
import XCTest
@testable import DaylightDesktop

@MainActor
final class InputTests: XCTestCase {
    private func key(_ code: Int, _ type: NSEvent.EventType = .keyDown,
                     _ flags: NSEvent.ModifierFlags = [], repeating: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                                       windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                       isARepeat: repeating, keyCode: UInt16(code)))
    }

    func testReservedShortcutsAndEscape() async throws {
        var events: [RemoteEvent] = []
        let input = RemoteInput { events.append($0) }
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
        var events: [RemoteEvent] = []
        let input = RemoteInput { events.append($0) }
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

    func testPhysicalControlAndShiftAreIndependentOfProfileAndSyntheticKeys() async throws {
        var events: [RemoteEvent] = []
        let input = RemoteInput { events.append($0) }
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
        var events: [RemoteEvent] = []
        let input = RemoteInput { events.append($0) }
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
        var events: [RemoteEvent] = []
        let input = RemoteInput { events.append($0) }
        input.scroll(x: -1, y: 2, precise: false)
        input.scroll(x: 0.25, y: -0.25, precise: true)
        input.releaseAll()
        input.scroll(x: 0.25, y: -0.25, precise: true)
        XCTAssertEqual(events, [.vertical(240), .horizontal(120)])
        input.scroll(x: 0.25, y: -0.25, precise: true)
        XCTAssertEqual(events.suffix(2), [.vertical(-1), .horizontal(-1)])
    }

    func testViewCaptureAndShutdownAreIdempotent() async {
        _ = NSApplication.shared
        let view = DesktopView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        XCTAssertFalse(view.inputEnabled)
        XCTAssertFalse(view.acceptsFirstResponder)
        var released = 0
        view.onReleaseInput = { released += 1 }
        view.inputEnabled = true
        XCTAssertTrue(view.acceptsFirstResponder)
        _ = view.resignFirstResponder()
        XCTAssertFalse(view.inputEnabled)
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
        XCTAssertFalse(view.submit(Data()))
        XCTAssertEqual(view.presentedFPS, 0)
        XCTAssertEqual(view.frameSize, .zero)
    }
}
