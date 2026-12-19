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
            Data(), Data([0xff]), Data(count: 65537), try altered("version", 2),
            try altered("trusted", [pin, pin]), try altered("trusted", [Data([0xff])]),
            try altered("trusted", Array(repeating: pin, count: 33)),
            mismatched, try altered("credentials", credentials)
        ] {
            let broken = MemoryHostIdentityStorage(item: data)
            XCTAssertThrowsError(try HostIdentityStore(storage: broken).loadOrCreate()) {
                XCTAssertEqual($0 as? HostIdentityError, .invalidRecord)
            }
            XCTAssertTrue(try broken.read() == data)
        }
    }
}
