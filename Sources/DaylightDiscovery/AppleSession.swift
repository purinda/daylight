import Foundation

/// A coordinator session from signing in with Apple: an opaque bearer token
/// for finding this account's Macs over the internet, and nothing more. Each
/// Mac still requires its own pairing and permissions before it shares
/// anything. Keep the token out of URLs, logs and preferences; descriptions
/// of a session never include it.
///
/// Only `AppleAccount` makes sessions, so each one holds a well-formed token
/// and remembers the coordinator that issued it.
package struct AppleSession: Equatable, Sendable {
    /// 64 lowercase hex digits. Send it only to the coordinator that issued
    /// it, as `Authorization: Bearer`, as the account directory does.
    package let token: String
    /// When the coordinator stops accepting the token: at most 30 days after
    /// sign-in, however the session is used.
    package let expiresAt: Date
    /// The serialized origin of the coordinator that issued it.
    let origin: String

    init(token: String, expiresAt seconds: Int64, origin: String) {
        self.token = token
        expiresAt = Date(timeIntervalSince1970: TimeInterval(seconds))
        self.origin = origin
    }

    /// The expiry in whole Unix seconds, as the coordinator states it.
    var expirySeconds: Int64 { Int64(expiresAt.timeIntervalSince1970) }
}

extension AppleSession: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package var description: String {
        "AppleSession(origin: \(origin), expiresAt: \(expiresAt), token: <redacted>)"
    }

    package var debugDescription: String { description }

    package var customMirror: Mirror {
        Mirror(self, children: ["origin": origin, "expiresAt": expiresAt, "token": "<redacted>"],
               displayStyle: .struct)
    }
}

/// Keeps at most one session per coordinator: only its token and expiry,
/// under the coordinator's serialized origin. One lock orders every read and
/// write, so removing an expired record never removes one stored meanwhile.
final class AppleSessionVault: Sendable {
    private struct Record: Codable {
        let token: String
        let expiresAt: Int64

        private enum CodingKeys: String, CodingKey {
            case token
            case expiresAt = "expires_at"
        }
    }

    /// Far more than a record needs, so a corrupt item is never decoded whole.
    static let largestRecord = 1024
    private let storage: any AppleSessionStorage
    private let account: String
    private let lock = NSLock()

    init(storage: any AppleSessionStorage, account: String) {
        self.storage = storage
        self.account = account
    }

    /// The kept session while it is unexpired at `now`. An expired or
    /// unreadable record is removed, best-effort, and reported as none.
    func load(at now: Date) throws -> AppleSession? {
        try lock.withLock {
            guard let data = try storage.read(account: account) else { return nil }
            guard let session = decode(data), session.expiresAt > now else {
                try? storage.delete(account: account)
                return nil
            }
            return session
        }
    }

    /// Keeps `session` in place of the current one, and returns the one it
    /// replaced if that was readable.
    func replace(with session: AppleSession) throws -> AppleSession? {
        let record = Record(token: session.token, expiresAt: session.expirySeconds)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(record)
        return try lock.withLock {
            // An unreadable earlier record leaves nothing to revoke.
            let replaced = (try? storage.read(account: account)).flatMap(decode)
            try storage.write(data, account: account)
            return replaced
        }
    }

    func remove() throws {
        try lock.withLock { try storage.delete(account: account) }
    }

    private func decode(_ data: Data) -> AppleSession? {
        guard data.count <= Self.largestRecord,
              let record = try? JSONDecoder().decode(Record.self, from: data),
              AppleHex.isSecret(record.token), record.expiresAt > 0
        else { return nil }
        return AppleSession(token: record.token, expiresAt: record.expiresAt, origin: account)
    }
}
