import XCTest
@testable import DaylightHosting

final class HostDisplaysTests: XCTestCase {
    private let first = HostDisplayChoice(id: 92, title: "Studio (1)")
    private let other = HostDisplayChoice(id: 44, title: "Studio (2)")
    private let new = HostDisplayChoice(id: 37, title: "Private")

    func testClientSelectionsDoNotChangeTheStartingDisplayOrGrantControl() {
        let screens = HostDisplays(choices: [first, other], first: other)
        let desktop = screens.desktop { _ in .synthetic }
        XCTAssertEqual(screens.active.token, 2)
        XCTAssertTrue(screens.activate(screens.entries[0]))
        XCTAssertEqual(screens.active.display, first)
        XCTAssertNil(desktop.displays?.open(first.id).input)
        _ = screens.desktop { _ in .synthetic }
        XCTAssertEqual(screens.active.display, other)
    }

    func testDisconnectOnlyShrinksTheOriginalListAndNeverReassignsIdentifiers() {
        let screens = HostDisplays(choices: [first, other], first: first)
        let previous = screens.first
        XCTAssertTrue(screens.activate(screens.entries[1]))
        XCTAssertTrue(screens.retain([new, other]))
        XCTAssertTrue(screens.retain([new, other, first]))
        XCTAssertEqual(screens.entries.map(\.token), [2])
        XCTAssertEqual(screens.first.display, other)
        XCTAssertFalse(screens.activate(previous))
        XCTAssertFalse(screens.retain([new, first]))
    }
}
