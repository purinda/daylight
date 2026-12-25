import AppKit
import os
import XCTest
@testable import DaylightHosting

/// Where the Mac says its pointer is. `pointer-v1.json` is the same file as
/// the kit's, so that a change on either side which the other can't read
/// fails here. No display or real pointer is read.
final class HostPointerTests: XCTestCase {
    func testCursorRecordUsesTheKitWireFormatAndNormalisedHotSpot() {
        var cursor = HostCursor(place: .shown(x: 0, y: .max), display: CGSize(width: 1920, height: 1080),
                                appearance: .init(shape: .pointingHand))
        XCTAssertEqual(HostCursor.request, Data([1, 6]))
        XCTAssertEqual(cursor.wire(acknowledging: 0x12345678),
                       Data([1, 7, 3, 0, 0, 255, 255, 2, 0x12, 0x34, 0x56, 0x78, 7, 128, 4, 56]))
        cursor.appearance.visible = false
        XCTAssertEqual(cursor.wire(acknowledging: 0)[2], 1)
        XCTAssertFalse(HostCursor.canDescribe(.infinite))
        XCTAssertFalse(HostCursor.canDescribe(.zero))
        XCTAssertFalse(HostCursor.canDescribe(CGRect(x: 0, y: 0, width: 65536, height: 4)))
    }

    @MainActor func testSystemCursorCopiesAreRecognisedWithoutSendingImages() {
        _ = NSApplication.shared
        let examples: [(NSCursor, HostCursor.Shape)] = [
            (.arrow, .arrow), (.iBeam, .iBeam), (.pointingHand, .pointingHand),
            (.crosshair, .crosshair), (.openHand, .openHand), (.closedHand, .closedHand),
            (.resizeLeftRight, .resizeHorizontal), (.resizeUpDown, .resizeVertical),
            (.operationNotAllowed, .notAllowed)
        ]
        for (example, expected) in examples {
            let copy = NSCursor(image: example.image, hotSpot: example.hotSpot)
            XCTAssertEqual(HostCursor.Appearance.read(copy), .init(shape: expected))
        }
        XCTAssertEqual(HostCursor.Appearance.read(nil), .init(shape: .arrow))
    }

    private struct Vectors: Decodable {
        struct Message: Decodable { let name, bytes: String }
        struct Place: Decodable {
            let name, bytes: String
            let display, picture, pointer: [Double]
        }

        let requests, elsewhere, ignored: [Message]
        let places: [Place]
    }

    private func vectors() throws -> Vectors {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "pointer-v1", withExtension: "json",
                                                  subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    private func data(_ text: String) -> Data {
        let digits = Array(text)
        return Data(stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(digits[$0...$0 + 1]), radix: 16) })
    }

    func testReadsTheKitsRequestsAndWritesThePlacesItReads() throws {
        let vectors = try vectors()
        XCTAssertEqual(vectors.requests.map { DirectMediaControl(wire: data($0.bytes)) },
                       [.pointerPlaces(wanted: true), .pointerPlaces(wanted: false)])
        XCTAssertEqual(vectors.places.count, 10)
        for vector in vectors.places {
            let place = HostPointerPlace(CGPoint(x: vector.pointer[0], y: vector.pointer[1]),
                                         on: CGSize(width: vector.display[0], height: vector.display[1]),
                                         in: CGSize(width: vector.picture[0], height: vector.picture[1]))
            XCTAssertEqual(DirectMediaControl.pointerPlace(place).wire, data(vector.bytes), vector.name)
        }
        XCTAssertEqual(vectors.elsewhere.map { data($0.bytes) }, [DirectMediaControl.pointerPlace(.elsewhere).wire])
        for vector in vectors.ignored {
            if case .pointerPlace? = DirectMediaControl(wire: data(vector.bytes)) { XCTFail(vector.name) }
        }
        XCTAssertNil(DirectMediaControl(wire: Data([1, 4])))
        XCTAssertNil(DirectMediaControl(wire: Data([1, 4, 2])))
    }

    func testAPointerOnAnotherDisplayIsElsewhere() {
        // A display to the left of the main one, and a little lower.
        let bounds = CGRect(x: -1920, y: 100, width: 1920, height: 1080)
        func place(_ x: Double, _ y: Double) -> HostPointerPlace {
            HostPointerPlace.place(of: CGPoint(x: x, y: y), on: bounds, width: 1280, height: 720)
        }
        XCTAssertEqual(place(-1920, 100), .shown(x: 0, y: 0))
        XCTAssertEqual(place(-960, 640), .shown(x: 32_768, y: 32_768))
        XCTAssertEqual(place(-0.001, 1179.999), .shown(x: 65_535, y: 65_535))
        // Its right edge is the main display's left one.
        for (x, y) in [(0.0, 640.0), (-960, 99), (-960, 1180), (-1921, 640), (500, 500)] {
            XCTAssertEqual(place(x, y), .elsewhere, "\(x), \(y)")
        }
        XCTAssertEqual(HostPointerPlace.place(of: .zero, on: .null, width: 1280, height: 720), .elsewhere)
        XCTAssertEqual(HostPointerPlace.place(of: .zero, on: .zero, width: 1280, height: 720), .elsewhere)
    }

    /// A pointer the test moves, and a connection it holds back.
    private final class Rig: @unchecked Sendable {
        let queue = DispatchQueue(label: "app.daylight.test.pointer")
        private let state = OSAllocatedUnfairLock(initialState: (x: UInt16(0), sent: [(place: UInt16, at: ContinuousClock.Instant)](),
                                                                 holding: false, held: [@Sendable () -> Void]()))
        private(set) var reporter: HostPointerReporter!

        init() {
            reporter = HostPointerReporter(queue: queue, place: { [state] in
                .shown(x: state.withLock { $0.x }, y: 0)
            }, send: { [state, queue] message, sent in
                guard case .pointerPlace(.shown(let x, _))? = DirectMediaControl(wire: message) else {
                    return XCTFail("Not a place")
                }
                let holds = state.withLock {
                    $0.sent.append((x, .now))
                    if $0.holding { $0.held.append(sent) }
                    return $0.holding
                }
                if !holds { queue.async(execute: sent) }
            })
        }

        var sent: [UInt16] { state.withLock { $0.sent.map(\.place) } }
        var times: [ContinuousClock.Instant] { state.withLock { $0.sent.map(\.at) } }
        func move(to x: UInt16) { state.withLock { $0.x = x } }
        func hold(_ holding: Bool) {
            let held = state.withLock { state in
                state.holding = holding
                defer { state.held = [] }
                return state.held
            }
            for sent in held { queue.async(execute: sent) }
        }
        func onQueue(_ body: @escaping (HostPointerReporter) -> Void) { queue.sync { body(reporter) } }
    }

    func testASlowConnectionGetsTheNewestPlaceAndNoOldOnes() async throws {
        let rig = Rig()
        rig.hold(true)
        rig.onQueue { $0.begin(); $0.request(true) }
        XCTAssertEqual(rig.sent, [0], "The answer is immediate")
        for x in 1...5 as ClosedRange<UInt16> {
            rig.move(to: x)
            try await Task.sleep(for: .milliseconds(25))
        }
        rig.onQueue { $0.request(true) }
        XCTAssertEqual(rig.sent, [0], "One place at a time")
        rig.hold(false)
        try await eventually { rig.sent == [0, 5] }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(rig.sent, [0, 5])
        rig.onQueue { $0.stop() }
        rig.move(to: 6)
        rig.onQueue { $0.request(true) }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(rig.sent, [0, 5], "Nothing follows the end of the desktop")
    }

    func testAMovingPointerIsFollowedAtMostSixtyTimesASecondToWhereItRests() async throws {
        let rig = Rig()
        rig.onQueue { $0.begin(); $0.request(true) }
        for x in 1...500 as ClosedRange<UInt16> {
            rig.move(to: x)
            try await Task.sleep(for: .milliseconds(1))
        }
        try await eventually { rig.sent.last == 500 }
        rig.onQueue { $0.stop() }
        let times = rig.times, sent = rig.sent
        XCTAssertEqual(sent, sent.sorted())
        XCTAssertEqual(Set(sent).count, sent.count)
        let seconds = try XCTUnwrap(times.last) - XCTUnwrap(times.first)
        XCTAssertGreaterThan(times.count, 10)
        XCTAssertLessThanOrEqual(Double(times.count - 1), seconds / .seconds(1) * 60 + 2)
    }
}
