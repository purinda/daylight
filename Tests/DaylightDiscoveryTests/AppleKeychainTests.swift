import Security
import XCTest
@testable import DaylightDiscovery

/// Stands in for the SecItem calls: records each one and keeps items in
/// memory, so no test reads or writes a real keychain.
private final class FakeSecurity: @unchecked Sendable {
    struct Call {
        let name: String
        let query: [String: Any]
        let changes: [String: Any]?
    }

    private let lock = NSLock()
    private var log: [Call] = []
    private var items: [String: Data] = [:]
    private var refusals: [String: OSStatus] = [:]
    private var answersWithText = false

    var calls: [Call] { lock.withLock { log } }

    func refuse(_ name: String, with status: OSStatus) { lock.withLock { refusals[name] = status } }
    func answerWithText() { lock.withLock { answersWithText = true } }

    var keychain: AppleKeychain {
        AppleKeychain(calls: AppleKeychainCalls(
            copy: { [self] query in copy(query) },
            add: { [self] item in add(item) },
            update: { [self] query, changes in update(query, changes) },
            delete: { [self] query in delete(query) }
        ))
    }

    private func copy(_ query: CFDictionary) -> (OSStatus, CFTypeRef?) {
        lock.withLock {
            let query = Self.fields(query)
            log.append(Call(name: "copy", query: query, changes: nil))
            if let status = refusals["copy"] { return (status, nil) }
            guard let data = items[Self.account(query)] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, answersWithText ? "text" as CFString : data as CFData)
        }
    }

    private func add(_ item: CFDictionary) -> OSStatus {
        lock.withLock {
            let item = Self.fields(item)
            log.append(Call(name: "add", query: item, changes: nil))
            if let status = refusals["add"] { return status }
            let account = Self.account(item)
            guard items[account] == nil else { return errSecDuplicateItem }
            items[account] = item[kSecValueData as String] as? Data
            return errSecSuccess
        }
    }

    private func update(_ query: CFDictionary, _ changes: CFDictionary) -> OSStatus {
        lock.withLock {
            let query = Self.fields(query)
            let changes = Self.fields(changes)
            log.append(Call(name: "update", query: query, changes: changes))
            if let status = refusals["update"] { return status }
            let account = Self.account(query)
            guard items[account] != nil else { return errSecItemNotFound }
            items[account] = changes[kSecValueData as String] as? Data
            return errSecSuccess
        }
    }

    private func delete(_ query: CFDictionary) -> OSStatus {
        lock.withLock {
            let query = Self.fields(query)
            log.append(Call(name: "delete", query: query, changes: nil))
            if let status = refusals["delete"] { return status }
            return items.removeValue(forKey: Self.account(query)) == nil ? errSecItemNotFound : errSecSuccess
        }
    }

    private static func fields(_ dictionary: CFDictionary) -> [String: Any] {
        (dictionary as NSDictionary) as? [String: Any] ?? [:]
    }

    private static func account(_ query: [String: Any]) -> String {
        query[kSecAttrAccount as String] as? String ?? ""
    }
}

final class AppleKeychainTests: XCTestCase {
    private let account = "https://coordinator.example"
    private let identity: Set<String> = [kSecClass as String, kSecAttrService as String, kSecAttrAccount as String,
                                         kSecAttrSynchronizable as String]

    func testKeepsOneLocalNonSynchronizingItemPerCoordinatorOrigin() throws {
        let security = FakeSecurity()
        let keychain = security.keychain
        let data = Data(#"{"expires_at":1,"token":"t"}"#.utf8)

        try keychain.write(data, account: account)
        XCTAssertEqual(try keychain.read(account: account), data)
        XCTAssertNil(try keychain.read(account: "https://other.example"))
        try keychain.delete(account: account)
        XCTAssertNil(try keychain.read(account: account))

        let calls = security.calls
        XCTAssertEqual(calls.map(\.name), ["add", "copy", "copy", "delete", "copy"])
        for call in calls { assertIdentity(call.query) }
        let added = calls[0].query
        XCTAssertEqual(added[kSecAttrAccount as String] as? String, account)
        XCTAssertEqual(added[kSecValueData as String] as? Data, data)
        XCTAssertEqual(added[kSecAttrLabel as String] as? String, "Daylight account session")
        XCTAssertEqual(added[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        // No access group or data protection keychain, which would need an
        // entitlement a Developer ID build lacks, and nothing that syncs.
        for key in [kSecAttrAccessGroup, kSecUseDataProtectionKeychain, kSecAttrAccessControl] {
            XCTAssertNil(added[key as String], key as String)
        }
        XCTAssertEqual(Set(added.keys), identity.union([kSecAttrLabel as String, kSecAttrAccessible as String,
                                                        kSecValueData as String]))
        let read = calls[1].query
        XCTAssertEqual(Set(read.keys), identity.union([kSecReturnData as String, kSecMatchLimit as String]))
        XCTAssertEqual(read[kSecReturnData as String] as? Bool, true)
        XCTAssertEqual(read[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
        XCTAssertEqual(calls[2].query[kSecAttrAccount as String] as? String, "https://other.example")
        XCTAssertEqual(Set(calls[3].query.keys), identity)
    }

    func testWritingAgainReplacesTheItemInPlaceAndKeepsItsProtection() throws {
        let security = FakeSecurity()
        let keychain = security.keychain
        let first = Data("first".utf8)
        let second = Data("second".utf8)

        try keychain.write(first, account: account)
        try keychain.write(second, account: account)
        XCTAssertEqual(try keychain.read(account: account), second)

        let calls = security.calls
        XCTAssertEqual(calls.map(\.name), ["add", "add", "update", "copy"])
        let update = calls[2]
        XCTAssertEqual(Set(update.query.keys), identity)
        assertIdentity(update.query)
        XCTAssertEqual(update.changes?[kSecValueData as String] as? Data, second)
        XCTAssertEqual(update.changes?[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    func testMissingItemsReadAsNoneAndDeletingThemSucceeds() throws {
        let keychain = FakeSecurity().keychain
        XCTAssertNil(try keychain.read(account: account))
        XCTAssertNoThrow(try keychain.delete(account: account))
    }

    func testRefusalsAreReportedAndNeverWorkedAround() throws {
        for (name, status) in [("copy", errSecInteractionNotAllowed), ("add", errSecAuthFailed),
                               ("delete", errSecInteractionNotAllowed)] {
            let security = FakeSecurity()
            security.refuse(name, with: status)
            let keychain = security.keychain
            let refusal = AppleKeychainError(status: status)
            switch name {
            case "copy":
                XCTAssertThrowsError(try keychain.read(account: account)) {
                    XCTAssertEqual($0 as? AppleKeychainError, refusal)
                }
            case "add":
                XCTAssertThrowsError(try keychain.write(Data("x".utf8), account: account)) {
                    XCTAssertEqual($0 as? AppleKeychainError, refusal)
                }
            default:
                XCTAssertThrowsError(try keychain.delete(account: account)) {
                    XCTAssertEqual($0 as? AppleKeychainError, refusal)
                }
            }
            // One call, no fallback to another item, store or attribute set.
            XCTAssertEqual(security.calls.map(\.name), [name])
        }

        let security = FakeSecurity()
        let keychain = security.keychain
        try keychain.write(Data("first".utf8), account: account)
        security.refuse("update", with: errSecAuthFailed)
        XCTAssertThrowsError(try keychain.write(Data("second".utf8), account: account)) {
            XCTAssertEqual($0 as? AppleKeychainError, AppleKeychainError(status: errSecAuthFailed))
        }
        XCTAssertEqual(security.calls.map(\.name), ["add", "add", "update"])
    }

    func testAnItemThatIsNotDataIsAnError() throws {
        let security = FakeSecurity()
        let keychain = security.keychain
        try keychain.write(Data("x".utf8), account: account)
        security.answerWithText()
        XCTAssertThrowsError(try keychain.read(account: account)) {
            XCTAssertEqual($0 as? AppleKeychainError, AppleKeychainError(status: errSecDecode))
        }
    }

    private func assertIdentity(_ query: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String,
                       file: file, line: line)
        XCTAssertEqual(query[kSecAttrService as String] as? String, "app.daylight.mac.account", file: file, line: line)
        XCTAssertNotNil(query[kSecAttrAccount as String] as? String, file: file, line: line)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false, file: file, line: line)
    }
}
