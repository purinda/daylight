import CryptoKit
import DaylightPairing
import Foundation
import Security

/// Only the host identity and paired leaf certificates survive a host run.
/// Session permissions, PINs and transport credentials are never encoded.
struct HostIdentityRecord: Sendable {
    static let maximumPeers = 32
    let credentials: ClientCredentials
    var trusted: Set<Data>
}

protocol HostIdentityStorage: Sendable {
    /// Only a missing item returns nil. Locked or unreadable items must throw.
    func read() throws -> Data?
    /// Return false if another creator has already installed an identity.
    func create(_ data: Data) throws -> Bool
    /// Atomically update an existing item. Never insert a missing item here.
    func replace(_ data: Data) throws
}

enum HostIdentityError: Error, Equatable {
    case invalidRecord, conflict, keychain(OSStatus)
}

/// The control queue owns a record for the lifetime of a host run. Serialise
/// read-modify-write across store instances in this process and reject stale
/// writers so a previous run cannot silently restore a revoked certificate.
final class HostIdentityStore: @unchecked Sendable {
    private static let lock = NSLock()
    private let storage: any HostIdentityStorage
    private var loaded: (id: UUID, certificate: Data, digest: SHA256.Digest)?

    init(storage: any HostIdentityStorage) {
        self.storage = storage
    }

    /// Managing devices while stopped must not create a new identity. The
    /// active listener owns its in-memory copy and handles its own revocations.
    func devices(removing peer: Data? = nil) throws -> [Data] {
        try Self.lock.withLock {
            guard let data = try storage.read() else { return [] }
            var record = try load(data)
            if let peer, record.trusted.remove(peer) != nil {
                let updated = try Archive(record).encoded()
                try storage.replace(updated)
                remember(record, updated)
            }
            return record.trusted.sorted { $0.lexicographicallyPrecedes($1) }
        }
    }

    func loadOrCreate() throws -> HostIdentityRecord {
        try Self.lock.withLock {
            loaded = nil
            if let data = try storage.read() { return try load(data) }
            let record = HostIdentityRecord(credentials: try .generate(), trusted: [])
            let data = try Archive(record).encoded()
            if try storage.create(data) {
                remember(record, data)
                return record
            }
            // A concurrent first start won. Never overwrite its identity.
            guard let winner = try storage.read() else { throw HostIdentityError.conflict }
            return try load(winner)
        }
    }

    func save(_ record: HostIdentityRecord) throws {
        try Self.lock.withLock {
            guard let loaded, loaded.id == record.credentials.id,
                  loaded.certificate == record.credentials.certificate,
                  let current = try storage.read(), current.count <= Archive.limit,
                  SHA256.hash(data: current) == loaded.digest else { throw HostIdentityError.conflict }
            let data = try Archive(record).encoded()
            try storage.replace(data)
            remember(record, data)
        }
    }

    private func remember(_ record: HostIdentityRecord, _ data: Data) {
        loaded = (record.credentials.id, record.credentials.certificate, SHA256.hash(data: data))
    }

    private func load(_ data: Data) throws -> HostIdentityRecord {
        guard !data.isEmpty, data.count <= Archive.limit,
              let archive = try? PropertyListDecoder().decode(Archive.self, from: data)
        else { throw HostIdentityError.invalidRecord }
        let record = try archive.validated()
        remember(record, data)
        return record
    }

    private struct Archive: Codable {
        static let limit = 64 * 1024
        let version: Int
        let credentials: ClientCredentials
        // Decode as an array so duplicate pins cannot silently collapse.
        let trusted: [Data]

        init(_ record: HostIdentityRecord) {
            version = 1
            credentials = record.credentials
            trusted = record.trusted.sorted { $0.lexicographicallyPrecedes($1) }
        }

        func encoded() throws -> Data {
            _ = try validated()
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(self)
            guard data.count <= Self.limit else { throw HostIdentityError.invalidRecord }
            return data
        }

        func validated() throws -> HostIdentityRecord {
            guard version == 1, trusted.count <= HostIdentityRecord.maximumPeers,
                  credentials.id.uuidString != "00000000-0000-0000-0000-000000000000",
                  let host = try? ClientCredentials.certificateDER(credentials.certificate),
                  Self.validCertificate(host),
                  (try? credentials.identity()) != nil else { throw HostIdentityError.invalidRecord }
            var peers = Set<Data>()
            for der in trusted {
                guard der != host, Self.validCertificate(der), peers.insert(der).inserted else {
                    throw HostIdentityError.invalidRecord
                }
            }
            return HostIdentityRecord(credentials: credentials, trusted: peers)
        }

        private static func validCertificate(_ der: Data) -> Bool {
            guard (1...8192).contains(der.count),
                  let certificate = SecCertificateCreateWithData(nil, der as CFData),
                  SecCertificateCopyData(certificate) as Data == der,
                  let key = SecCertificateCopyKey(certificate),
                  [256, 384, 512].contains(SecKeyGetBlockSize(key))
            else { return false }
            return SecKeyIsAlgorithmSupported(key, .verify, .rsaSignatureMessagePKCS1v15SHA256)
        }
    }
}

/// Use the default Mac Keychain and its access controls, like the client.
/// Local builds have no provisioned Keychain group. Keep the service separate
/// and never fall back to temporary credentials or a file if access is denied.
struct HostKeychainStorage: HostIdentityStorage {
    private func query() -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "app.daylight.mac.host",
         kSecAttrAccount: "identity"]
    }

    func read() throws -> Data? {
        var request = query()
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw HostIdentityError.keychain(status) }
        guard let data = item as? Data else { throw HostIdentityError.invalidRecord }
        return data
    }

    func create(_ data: Data) throws -> Bool {
        var item = query()
        item[kSecAttrLabel] = "Daylight host identity"
        item[kSecValueData] = data
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem { return false }
        guard status == errSecSuccess else { throw HostIdentityError.keychain(status) }
        return true
    }

    func replace(_ data: Data) throws {
        let update = [kSecValueData: data] as CFDictionary
        let status = SecItemUpdate(query() as CFDictionary, update)
        guard status == errSecSuccess else { throw HostIdentityError.keychain(status) }
    }
}
