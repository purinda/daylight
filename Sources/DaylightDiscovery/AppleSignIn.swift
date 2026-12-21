import CryptoKit
import Foundation
import Security

/// Lowercase hexadecimal, the only form the account API uses for secrets.
enum AppleHex {
    private static let digits = Array("0123456789abcdef".utf8)

    static func encode<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        var text: [UInt8] = []
        for byte in bytes {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// A token, ticket, verifier or challenge: exactly 64 lowercase hex digits.
    static func isSecret(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Ties a sign-in to the app that started it. The coordinator keeps only the
/// challenge and redeems the callback's ticket only with the verifier, so a
/// ticket seen on its way back to the app is useless on its own.
struct AppleProof: Sendable {
    /// 32 random bytes as 64 lowercase hex digits. Sent only in the exchange body.
    let verifier: String
    /// The lowercase hex SHA-256 digest of the verifier's 64 ASCII characters.
    let challenge: String

    init(verifier: String) {
        self.verifier = verifier
        challenge = Self.challenge(for: verifier)
    }

    static func challenge(for verifier: String) -> String {
        AppleHex.encode(SHA256.hash(data: Data(verifier.utf8)))
    }

    /// A fresh proof from the system's secure random generator, or nil if it
    /// has nothing to give.
    static func random() -> AppleProof? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return AppleProof(verifier: AppleHex.encode(bytes))
    }
}

extension AppleProof: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "AppleProof(challenge: \(challenge), verifier: <redacted>)" }
    var debugDescription: String { description }
}

/// The coordinator an account belongs to: an HTTPS origin, or HTTP to a
/// coordinator listening on this Mac with an unprivileged port, for tests.
/// These are the account directory's rules for the same coordinator.
struct AppleOrigin: Equatable, Sendable {
    static let callbackPath = "/v1/auth/apple/callback"

    /// Lowercase.
    let host: String
    let port: Int
    /// HTTP to 127.0.0.1, for a coordinator on this Mac.
    let isLoopback: Bool
    /// `https://host[:port]`, without a default port: the Keychain account a
    /// session is stored under.
    let serialized: String
    private let base: URLComponents

    init?(_ url: URL) {
        guard url.baseURL == nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(),
              let host = parts.percentEncodedHost?.lowercased(), !host.isEmpty, !host.contains("%"),
              parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil,
              parts.percentEncodedQuery == nil, parts.percentEncodedFragment == nil,
              parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/"
        else { return nil }
        if scheme == "https" {
            port = parts.port ?? 443
            isLoopback = false
            guard (1...65535).contains(port) else { return nil }
        } else {
            // Cleartext only reaches a coordinator listening on this Mac.
            guard parts.scheme == "http", host == "127.0.0.1", let port = parts.port,
                  (1024...65535).contains(port) else { return nil }
            self.port = port
            isLoopback = true
        }
        parts.scheme = scheme
        parts.percentEncodedHost = host
        parts.port = !isLoopback && port == 443 ? nil : port
        parts.percentEncodedPath = ""
        guard let serialized = parts.string else { return nil }
        self.host = host
        self.serialized = serialized
        base = parts
    }

    /// An endpoint at this origin. `path` starts with a slash.
    func url(path: String) -> URL? {
        var parts = base
        parts.percentEncodedPath = path
        return parts.url
    }

    /// Whether `value` is this coordinator's callback for Apple, over HTTPS.
    /// A coordinator on this Mac stands in for a public one whose HTTPS origin
    /// it cannot share, so for it only the callback's path is checked.
    func isCallback(_ value: String) -> Bool {
        guard let url = URL(string: value, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https",
              let host = parts.percentEncodedHost?.lowercased(), !host.isEmpty, !host.contains("%"),
              parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil,
              parts.percentEncodedQuery == nil, parts.percentEncodedFragment == nil,
              parts.percentEncodedPath == Self.callbackPath,
              (1...65535).contains(parts.port ?? 443)
        else { return false }
        return isLoopback || (host == self.host && (parts.port ?? 443) == port)
    }
}

/// Apple's authorization page as the coordinator prepared it. Whatever the
/// coordinator returns, the app opens only Apple's own page, asking for an
/// authorization code posted back to this coordinator without a name or
/// email, and carrying the coordinator's single-use state and nonce.
enum AppleAuthorization {
    static let host = "appleid.apple.com"
    static let path = "/auth/authorize"
    static let maximumLength = 4096

    /// The page to open, or nil if this app must not open it.
    static func page(_ value: String, for origin: AppleOrigin) -> URL? {
        guard (1...maximumLength).contains(value.utf8.count),
              let url = URL(string: value, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.percentEncodedHost == host, parts.port == nil,
              parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil,
              parts.percentEncodedFragment == nil, parts.percentEncodedPath == path,
              let items = parts.queryItems
        else { return nil }
        var fields: [String: String] = [:]
        for item in items {
            // A repeated field could mean one thing here and another to Apple.
            guard fields.updateValue(item.value ?? "", forKey: item.name) == nil else { return nil }
        }
        // A code posted to the coordinator keeps it out of every URL, and no
        // scope means Apple shares neither a name nor an email address.
        guard fields["response_type"] == "code", fields["response_mode"] == "form_post",
              fields["scope", default: ""].isEmpty,
              let redirect = fields["redirect_uri"], origin.isCallback(redirect)
        else { return nil }
        for name in ["client_id", "state", "nonce"] {
            guard let value = fields[name], isOpaque(value) else { return nil }
        }
        return url
    }

    /// Visible ASCII of a sensible length, as identifiers and random values are.
    private static func isOpaque(_ value: String) -> Bool {
        (1...512).contains(value.utf8.count) && value.utf8.allSatisfy { (0x21...0x7e).contains($0) }
    }
}

/// How the coordinator sends the browser back to the app once Apple has
/// answered. Any page can open the app's scheme, so only this exact form is
/// accepted: `app.daylight.mac://auth/apple` with nothing but
/// `ticket=<64 lowercase hex>`, `error=cancelled` or `error=failed`.
enum AppleCallback: Equatable, Sendable {
    static let scheme = "app.daylight.mac"

    /// Single-use, short-lived, and redeemable only with the sign-in's verifier.
    case ticket(String)
    case cancelled
    case failed

    init?(_ url: URL) {
        guard url.baseURL == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == Self.scheme, parts.percentEncodedHost == "auth", parts.port == nil,
              parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil,
              parts.percentEncodedFragment == nil, parts.percentEncodedPath == "/apple",
              let query = parts.percentEncodedQuery
        else { return nil }
        switch query {
        case "error=cancelled":
            self = .cancelled
        case "error=failed":
            self = .failed
        default:
            let prefix = "ticket="
            let ticket = String(query.dropFirst(prefix.count))
            guard query.hasPrefix(prefix), AppleHex.isSecret(ticket) else { return nil }
            self = .ticket(ticket)
        }
    }
}

extension AppleCallback: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String {
        switch self {
        case .ticket: "AppleCallback.ticket(<redacted>)"
        case .cancelled: "AppleCallback.cancelled"
        case .failed: "AppleCallback.failed"
        }
    }

    var debugDescription: String { description }
}
