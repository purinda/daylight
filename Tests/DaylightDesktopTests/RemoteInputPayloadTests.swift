import AppKit
import Carbon.HIToolbox
import CMoonlight
import XCTest
@testable import DaylightDesktop

/// The expected bytes follow moonlight-common-c's packet layouts for a
/// Sunshine-compatible host, which is what Daylight's own host accepts.
@MainActor
final class RemoteInputPayloadTests: XCTestCase {
    func testEventsEncodeExactlyAsMoonlightSendsThem() {
        let cases: [(RemoteEvent, [UInt8])] = [
            (.key(RemoteKey(0x41), down: true, modifiers: 0), [0, 0, 0, 10, 3, 0, 0, 0, 0, 0x41, 0x80, 0, 0, 0]),
            // Extended keys add the Sunshine modifier bit. Flags stay zero.
            (.key(RemoteKey(0xA3, extended: true), down: false, modifiers: CChar(MODIFIER_CTRL)),
             [0, 0, 0, 10, 4, 0, 0, 0, 0, 0xA3, 0x80, 0x12, 0, 0]),
            (.move(PointerPosition(x: 1919, y: 0, width: 1920, height: 1080)),
             [0, 0, 0, 14, 5, 0, 0, 0, 0x07, 0x7F, 0, 0, 0, 0, 0x07, 0x7F, 0x04, 0x37]),
            (.button(3, down: true), [0, 0, 0, 5, 8, 0, 0, 0, 3]),
            (.button(1, down: false), [0, 0, 0, 5, 9, 0, 0, 0, 1]),
            (.vertical(-120), [0, 0, 0, 10, 0x0A, 0, 0, 0, 0xFF, 0x88, 0xFF, 0x88, 0, 0]),
            (.horizontal(240), [0, 0, 0, 6, 0x01, 0, 0, 0x55, 0, 0xF0]),
        ]
        for (event, bytes) in cases {
            XCTAssertEqual(event.gameStreamPayload, Data(bytes), "\(event)")
        }
        // Moonlight sends nothing for a zero scroll.
        XCTAssertNil(RemoteEvent.vertical(0).gameStreamPayload)
        XCTAssertNil(RemoteEvent.horizontal(0).gameStreamPayload)
    }

    func testPayloadInputReportsTheSessionsAnswer() throws {
        var sent: [Data] = []
        var accept = true
        let input = RemoteInput(payloads: { payload in
            sent.append(payload)
            return accept
        })
        let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: 0, context: nil, characters: "a",
                                                  charactersIgnoringModifiers: "a", isARepeat: false,
                                                  keyCode: UInt16(kVK_ANSI_A)))
        XCTAssertEqual(input.keyboard(down, terminal: false), .remote)
        XCTAssertEqual(sent, [RemoteEvent.key(RemoteKey(0x41), down: true, modifiers: 0).gameStreamPayload])
        accept = false
        let up = try XCTUnwrap(NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: 0, context: nil, characters: "a",
                                                charactersIgnoringModifiers: "a", isARepeat: false,
                                                keyCode: UInt16(kVK_ANSI_A)))
        XCTAssertEqual(input.keyboard(up, terminal: false), .remote)
        // A refused release is retried once, as for a full moonlight queue.
        let release = RemoteEvent.key(RemoteKey(0x41), down: false, modifiers: 0).gameStreamPayload
        XCTAssertEqual(Array(sent.dropFirst()), [release, release])
    }
}
