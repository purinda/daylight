import Foundation
import XCTest
@testable import DaylightHosting

final class DirectDisplayControlTests: XCTestCase {
    func testCommandsAreBoundedAndMustCarryAValidSerial() {
        let id = DirectDisplayControl.Choice(token: 2, serial: 0x01020304)
        XCTAssertEqual(DirectDisplayControl(Data([1,10])), .list)
        XCTAssertEqual(DirectDisplayControl(Data([1,12,2,1,2,3,4])), .select(id))
        XCTAssertEqual(DirectDisplayControl(Data([1,14,2,1,2,3,4])), .displayed(id))
        for bytes: [UInt8] in [[1,10,0], [1,12,0,1,2,3,4], [2,12,1,1,2,3,4], [1,14,1,0,0,0,0], [1,14,2,1]] {
            XCTAssertNil(DirectDisplayControl(Data(bytes)))
        }
        XCTAssertEqual(id.result(firstFrame: 0), Data([1,13,2,1,2,3,4,1,0,0,0,0]))
        XCTAssertEqual(id.result(firstFrame: nil), Data([1,13,2,1,2,3,4,0,0,0,0,0]))
    }

    func testDisplayListCarriesOnlyBoundedLocalNamesAndTokens() throws {
        let first = HostDisplayChoice(id: 109, title: "A")
        let screens = HostDisplays(choices: [first, HostDisplayChoice(id: 77, title: "B")], first: first)
        XCTAssertEqual(DirectDisplayControl.list(screens.entries, active: 2), Data([1,11,2,2,1,1,65,2,1,66]))
        XCTAssertNil(DirectDisplayControl.list(screens.entries, active: 77))
        let long = HostDisplayChoice(id: 123, title: String(repeating: "🖥️", count: 50))
        let list = try XCTUnwrap(DirectDisplayControl.list([.init(token: 2, display: long)], active: 2))
        XCTAssertEqual(String(data: list.dropFirst(6), encoding: .utf8), "Display 2")
    }
}
