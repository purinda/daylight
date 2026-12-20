import DaylightPairing
import Foundation
import XCTest
@testable import DaylightHosting

/// Host tests inject generated records only. This implementation has no
/// connection to the user's Keychain or client pairing store.
final class MemoryHostIdentityStorage: HostIdentityStorage, @unchecked Sendable {
    enum Fault: Error { case read, create, replace }
    private let lock = NSLock()
    private var item: Data?
    private var fault: Fault?
    private let competingCreation: Data?

    init(item: Data? = nil, competingCreation: Data? = nil) {
        self.item = item
        self.competingCreation = competingCreation
    }

    func fail(_ operation: Fault?) { lock.withLock { fault = operation } }

    func read() throws -> Data? {
        try lock.withLock {
            if fault == .read { throw Fault.read }
            return item
        }
    }

    func create(_ data: Data) throws -> Bool {
        try lock.withLock {
            if fault == .create { throw Fault.create }
            guard item == nil else { return false }
            if let competingCreation {
                item = competingCreation
                return false
            }
            item = data
            return true
        }
    }

    func replace(_ data: Data) throws {
        try lock.withLock {
            guard item != nil, fault != .replace else { throw Fault.replace }
            item = data
        }
    }
}

final class HostIdentityStoreTests: XCTestCase {
    private func peer() throws -> Data {
        try ClientCredentials.certificateDER(ClientCredentials.generate().certificate)
    }

    func testManagingDevicesWithoutAListenerDoesNotCreateOrResetIdentity() throws {
        let storage = MemoryHostIdentityStorage()
        let store = HostIdentityStore(storage: storage)
        let one = try peer(), two = try peer()
        XCTAssertTrue(try store.devices().isEmpty)
        XCTAssertTrue(try store.devices(removing: one).isEmpty)
        XCTAssertNil(try storage.read())
        var record = try store.loadOrCreate()
        record.trusted = [one, two]
        try store.save(record)
        let manager = HostIdentityStore(storage: storage)
        storage.fail(.replace)
        XCTAssertThrowsError(try manager.devices(removing: one))
        XCTAssertEqual(Set(try manager.devices()), record.trusted)
        storage.fail(nil)
        XCTAssertEqual(try manager.devices(removing: one), [two])
        XCTAssertThrowsError(try store.save(record))
        XCTAssertEqual(try store.loadOrCreate().credentials.id, record.credentials.id)
        XCTAssertEqual(try store.devices(), [two])
    }

    func testStableIdentityAndPinsAcrossRunsAndRevocation() throws {
        let storage = MemoryHostIdentityStorage()
        let first = HostIdentityStore(storage: storage)
        var initial = try first.loadOrCreate()
        XCTAssertTrue(initial.trusted.isEmpty)
        let one = try peer(), two = try peer()
        initial.trusted = [one, two]
        try first.save(initial)

        let second = HostIdentityStore(storage: storage)
        var restored = try second.loadOrCreate()
        XCTAssertEqual(restored.credentials.id, initial.credentials.id)
        XCTAssertEqual(restored.credentials.certificate, initial.credentials.certificate)
        XCTAssertNoThrow(try restored.credentials.identity())
        XCTAssertEqual(restored.trusted, [one, two])
        restored.trusted.remove(one)
        try second.save(restored)

        // A stale run cannot restore the revoked peer.
        XCTAssertThrowsError(try first.save(initial))
        let final = try HostIdentityStore(storage: storage).loadOrCreate()
        XCTAssertEqual(final.trusted, [two])
        XCTAssertEqual(final.credentials.id, initial.credentials.id)
    }

    func testConcurrentCreationUsesWinningIdentityAndPins() throws {
        let winner = MemoryHostIdentityStorage()
        let store = HostIdentityStore(storage: winner)
        var initial = try store.loadOrCreate()
        initial.trusted.insert(try peer())
        try store.save(initial)
        let storage = MemoryHostIdentityStorage(competingCreation: try XCTUnwrap(winner.read()))
        let actual = try HostIdentityStore(storage: storage).loadOrCreate()
        XCTAssertEqual(actual.credentials.id, initial.credentials.id)
        XCTAssertEqual(actual.trusted, initial.trusted)
    }

    func testStorageErrorsDoNotGenerateOrReportUncommittedTrust() throws {
        let storage = MemoryHostIdentityStorage()
        let store = HostIdentityStore(storage: storage)
        for fault in [MemoryHostIdentityStorage.Fault.read, .create] {
            storage.fail(fault)
            XCTAssertThrowsError(try store.loadOrCreate())
            storage.fail(nil)
            XCTAssertNil(try storage.read())
        }
        var record = try store.loadOrCreate()
        let pin = try peer()
        record.trusted.insert(pin)
        storage.fail(.replace)
        XCTAssertThrowsError(try store.save(record))
        storage.fail(nil)
        let current = try HostIdentityStore(storage: storage).loadOrCreate()
        XCTAssertEqual(current.credentials.id, record.credentials.id)
        XCTAssertTrue(current.trusted.isEmpty)
        try store.save(record)
        XCTAssertEqual(try store.loadOrCreate().trusted, [pin])
    }

    func testInvalidSavesCannotReplaceCredentialsOrInstallInvalidPins() throws {
        let store = HostIdentityStore(storage: MemoryHostIdentityStorage())
        var record = try store.loadOrCreate()
        let other = HostIdentityRecord(credentials: try .generate(), trusted: [])
        XCTAssertThrowsError(try store.save(other))
        let own = try ClientCredentials.certificateDER(record.credentials.certificate)
        for bad in [Data(), Data([0xff]), own, Data(count: 8193)] {
            record.trusted = [bad]
            XCTAssertThrowsError(try store.save(record))
        }
        let restored = try store.loadOrCreate()
        XCTAssertTrue(restored.trusted.isEmpty)
        XCTAssertEqual(restored.credentials.id, record.credentials.id)
    }

    func testCorruptionUnknownSchemaDuplicatePinsAndWrongKeyFailClosed() throws {
        let storage = MemoryHostIdentityStorage()
        _ = try HostIdentityStore(storage: storage).loadOrCreate()
        let bytes = try XCTUnwrap(storage.read())
        let root = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: bytes, format: nil) as? [String: Any])
        let pin = try peer()
        func altered(_ field: String, _ value: Any) throws -> Data {
            var changed = root
            changed[field] = value
            return try PropertyListSerialization.data(fromPropertyList: changed, format: .binary, options: 0)
        }
        var credentials = try XCTUnwrap(root["credentials"] as? [String: Any])
        credentials["certificate"] = try ClientCredentials.generate().certificate
        let mismatched = try altered("credentials", credentials)
        credentials = try XCTUnwrap(root["credentials"] as? [String: Any])
        credentials["id"] = "00000000-0000-0000-0000-000000000000"
        for data in [
            Data(), Data([0xff]), Data(count: 65537), try altered("version", 3),
            try altered("version", 1), try altered("trusted", [pin]),
            try altered("devices", [["certificate": pin], ["certificate": pin]]),
            try altered("devices", [["certificate": Data([0xff])]]),
            try altered("devices", Array(repeating: ["certificate": pin], count: 33)),
            mismatched, try altered("credentials", credentials)
        ] {
            let broken = MemoryHostIdentityStorage(item: data)
            XCTAssertThrowsError(try HostIdentityStore(storage: broken).loadOrCreate()) {
                XCTAssertEqual($0 as? HostIdentityError, .invalidRecord)
            }
            XCTAssertTrue(try broken.read() == data)
        }
    }

    func testLegacyTrustRemainsBlockedUntilReviewAndMigratesWithoutChangingIdentity() throws {
        struct Original: Encodable {
            let version = 1
            let credentials: ClientCredentials
            let trusted: [Data]
        }
        let one = try peer(), two = try peer()
        let old = Original(credentials: try .generate(), trusted: [one, two])
        for bad in [[one, one], [Data([0xff])], Array(repeating: one, count: 33)] {
            let bytes = try PropertyListEncoder().encode(Original(credentials: old.credentials, trusted: bad))
            let invalid = MemoryHostIdentityStorage(item: bytes)
            XCTAssertThrowsError(try HostIdentityStore(storage: invalid).accessList())
            XCTAssertEqual(try invalid.read(), bytes)
        }
        let data = try PropertyListEncoder().encode(old)
        let storage = MemoryHostIdentityStorage(item: data)
        let manager = HostIdentityStore(storage: storage)
        let initial = try manager.accessList()
        XCTAssertTrue(initial.permissions.isEmpty)
        XCTAssertEqual(Set(initial.certificates), [one, two])
        XCTAssertEqual(try storage.read(), data)
        let restricted = HostAccess(connections: true, audio: true, sharing: [.receiveFiles])
        let options: [Data: HostAccess] = [one: .review, two: restricted]
        storage.fail(.replace)
        XCTAssertThrowsError(try manager.updateAccess(options, expected: initial))
        XCTAssertEqual(try storage.read(), data)
        storage.fail(nil)
        let saved = try manager.updateAccess(options, expected: initial)
        XCTAssertEqual(saved.permissions, options)
        let loaded = try HostIdentityStore(storage: storage).loadOrCreate()
        XCTAssertEqual(loaded.accessList, saved)
        XCTAssertEqual(loaded.credentials.certificate, old.credentials.certificate)
        XCTAssertEqual(loaded.credentials.id, old.credentials.id)
        XCTAssertFalse(try XCTUnwrap(saved.permissions[one]).connections)
        XCTAssertTrue(try XCTUnwrap(saved.permissions[two]).connections)
    }

    func testAccessRejectsPartialStaleOrUnknownChoicesAndCannotReviveForgottenDevice() throws {
        let storage = MemoryHostIdentityStorage()
        let manager = HostIdentityStore(storage: storage)
        var record = try manager.loadOrCreate()
        let one = try peer(), two = try peer()
        record.trusted = [one, two]
        record.permissions = [one: .all, two: .review]
        try manager.save(record)
        let expected = try manager.accessList()
        let unknown = HostAccess(connections: true, sharing: SharingPermissions(rawValue: 0x80))
        XCTAssertThrowsError(try manager.updateAccess([one: .all], expected: expected))
        XCTAssertThrowsError(try manager.updateAccess([one: .all, try peer(): .all], expected: expected))
        XCTAssertThrowsError(try manager.updateAccess([one: unknown, two: .all], expected: expected))
        XCTAssertEqual(try manager.accessList(), expected)
        let blocked = try manager.updateAccess([one: .review, two: .review], expected: expected)
        XCTAssertThrowsError(try manager.updateAccess(expected.permissions, expected: expected))
        XCTAssertEqual(try manager.accessList(), blocked)
        let remaining = try manager.accessList(removing: one)
        XCTAssertEqual(remaining, HostAccessList(certificates: [two], permissions: [two: .review]))
        XCTAssertThrowsError(try manager.updateAccess(expected.permissions, expected: blocked))
        XCTAssertEqual(try HostIdentityStore(storage: storage).accessList(), remaining)
    }

    func testCorruptPermissionBitsAndMissingOptionsDoNotRestoreAccess() throws {
        let storage = MemoryHostIdentityStorage()
        let store = HostIdentityStore(storage: storage)
        var record = try store.loadOrCreate()
        let cert = try peer()
        record.trusted = [cert]
        record.permissions = [cert: .all]
        try store.save(record)
        var root = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: try XCTUnwrap(storage.read()), format: nil) as? [String: Any])
        var devices = try XCTUnwrap(root["devices"] as? [[String: Any]])
        var settings = try XCTUnwrap(devices[0]["access"] as? [String: Any])
        settings["sharing"] = 0x80
        devices[0]["access"] = settings
        root["devices"] = devices
        try storage.replace(PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0))
        XCTAssertThrowsError(try store.accessList())
        devices[0]["access"] = nil
        root["devices"] = devices
        try storage.replace(PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0))
        let reviewed = try store.accessList()
        XCTAssertTrue(reviewed.permissions.isEmpty)
        XCTAssertEqual(reviewed.certificates, [cert])
    }
}
