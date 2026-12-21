import Foundation
import Security

/// A Keychain call failed with this status.
struct AppleKeychainError: Error, Equatable {
    let status: OSStatus
}

/// One opaque record per account name. The live store is this Mac's keychain.
protocol AppleSessionStorage: Sendable {
    func read(account: String) throws -> Data?
    /// Adds the record, or replaces the one already stored under `account`.
    func write(_ data: Data, account: String) throws
    /// Also succeeds when nothing is stored under `account`.
    func delete(account: String) throws
}

/// The Security calls the keychain store makes. Tests replace them, so no test
/// reads or writes a real keychain.
struct AppleKeychainCalls: Sendable {
    var copy: @Sendable (CFDictionary) -> (OSStatus, CFTypeRef?)
    var add: @Sendable (CFDictionary) -> OSStatus
    var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
    var delete: @Sendable (CFDictionary) -> OSStatus

    static let system = AppleKeychainCalls(
        copy: { query in
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query, &item)
            return (status, item)
        },
        add: { SecItemAdd($0, nil) },
        update: { SecItemUpdate($0, $1) },
        delete: { SecItemDelete($0) }
    )
}

/// The login keychain, as for pairings: one generic password per coordinator
/// origin that never synchronizes to other devices and that this Mac reads
/// only while unlocked. It needs no entitlement or access group, so a
/// Developer ID build can use it. Access failures are reported, never worked
/// around with another store.
struct AppleKeychain: AppleSessionStorage {
    static let service = "app.daylight.mac.account"
    static let label = "Daylight account session"
    private let calls: AppleKeychainCalls

    init(calls: AppleKeychainCalls = .system) {
        self.calls = calls
    }

    /// Matches only this app's non-synchronizing item for `account`.
    static func query(account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: service,
         kSecAttrAccount: account,
         kSecAttrSynchronizable: false]
    }

    /// Set whenever the item is written, so a replaced item keeps the policy.
    static var protection: [CFString: Any] { [kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] }

    func read(account: String) throws -> Data? {
        var request = Self.query(account: account)
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        let (status, item) = calls.copy(request as CFDictionary)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw AppleKeychainError(status: status) }
        guard let data = item as? Data else { throw AppleKeychainError(status: errSecDecode) }
        return data
    }

    func write(_ data: Data, account: String) throws {
        var item = Self.query(account: account).merging(Self.protection) { $1 }
        item[kSecAttrLabel] = Self.label
        item[kSecValueData] = data
        var status = calls.add(item as CFDictionary)
        if status == errSecDuplicateItem {
            let changes = Self.protection.merging([kSecValueData: data]) { $1 }
            status = calls.update(Self.query(account: account) as CFDictionary, changes as CFDictionary)
        }
        guard status == errSecSuccess else { throw AppleKeychainError(status: status) }
    }

    func delete(account: String) throws {
        let status = calls.delete(Self.query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AppleKeychainError(status: status)
        }
    }
}
