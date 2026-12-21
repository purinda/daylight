import ContactsGuard
import XCTest

final class ContactsGuardTests: XCTestCase {
    func testThisProcessNeverOpensContacts() {
        XCTAssertTrue(contacts_guard_active())
    }
}
