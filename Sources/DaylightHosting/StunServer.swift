import Darwin
import Foundation
import Network
import Security

/// A public STUN server. It tells a device which address and port the
/// internet sees one of its UDP sockets as, and learns nothing else: no
/// account, no pairing and no host. A wrong answer can only stop a connection
/// from forming, as both devices still authenticate each other.
package struct StunServer: Hashable, Sendable {
    let name: String
    let port: UInt16

    /// Free, and needs no account.
    package static let cloudflare = StunServer(name: "stun.cloudflare.com", port: 3478)
    private static let loopback = "127.0.0.1"

    private init(name: String, port: UInt16) {
        self.name = name
        self.port = port
    }

    /// Development builds name their own server, such as one on loopback.
    package static func configured(in environment: [String: String]) -> StunServer? {
        guard let parts = environment["DAYLIGHT_STUN"]?.split(separator: ":", omittingEmptySubsequences: false),
              parts.count == 2, (1...253).contains(parts[0].utf8.count),
              parts[0].utf8.allSatisfy({ [45, 46].contains($0) || (48...57).contains($0) || (97...122).contains($0) }),
              let port = UInt16(parts[1]), port >= 1024, String(port) == parts[1] else { return nil }
        return StunServer(name: String(parts[0]), port: port)
    }

    var isLoopback: Bool { name == Self.loopback }

    /// The server's IPv4 address. Only a server named by its loopback address
    /// has one, so a name never leads back to this Mac or its own network.
    func resolve() async throws -> DirectEndpoint {
        let addresses = await withCheckedContinuation { continuation in
            // The system's lookup blocks its thread and can't be cancelled.
            // An attempt that ends doesn't wait for it.
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: Self.lookUp(name)) }
        }
        try Task.checkCancellation()
        let usable = addresses.lazy.compactMap { try? DirectEndpoint($0, port) }
        guard let endpoint = usable.first(where: { $0.isLoopback == isLoopback }) else { throw DirectError.network }
        return endpoint
    }

    private static func lookUp(_ name: String) -> [IPv4Address] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }
        return sequence(first: first, next: { $0.pointee.ai_next }).compactMap { entry in
            guard entry.pointee.ai_family == AF_INET, let address = entry.pointee.ai_addr else { return nil }
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                IPv4Address(withUnsafeBytes(of: $0.pointee.sin_addr.s_addr) { Data($0) })
            }
        }
    }
}

/// One STUN binding request (RFC 8489), sent again unchanged until its answer
/// arrives.
struct StunBinding {
    private static let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
    private static let header = 20

    /// Bytes 4 to 20 of the request and of its answer.
    private let identifier: Data

    init() throws {
        var transaction = Data(count: 12)
        let status = transaction.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 12, $0.baseAddress!) }
        guard status == errSecSuccess else { throw DirectError.network }
        self.init(transaction: transaction)
    }

    init(transaction: Data) {
        identifier = Data(Self.cookie) + transaction
    }

    /// A binding request without attributes.
    var request: Data { Data([0x00, 0x01, 0x00, 0x00]) + identifier }

    /// The address and port this answer reports, or nil if it does not answer
    /// this request.
    func mapping(in answer: Data) -> (address: IPv4Address, port: UInt16)? {
        let data = Data(answer)
        guard data.count >= Self.header, data.count % 4 == 0, data[0] == 0x01, data[1] == 0x01,
              Self.number(data[2..<4]) == data.count - Self.header, data[4..<Self.header] == identifier
        else { return nil }
        var offset = Self.header
        while offset + 4 <= data.count {
            let type = Self.number(data[offset..<offset + 2])
            let value = offset + 4 ..< offset + 4 + Self.number(data[offset + 2..<offset + 4])
            guard value.upperBound <= data.count else { return nil }
            // XOR-MAPPED-ADDRESS, for IPv4. The first one counts.
            if type == 0x0020, value.count == 8, data[value.lowerBound + 1] == 0x01 {
                let port = Self.unmasked(data[value.lowerBound + 2..<value.lowerBound + 4])
                let address = Self.unmasked(data[value.lowerBound + 4..<value.upperBound])
                return IPv4Address(address).map { ($0, UInt16(Self.number(port))) }
            }
            offset = (value.upperBound + 3) & ~3
        }
        return nil
    }

    private static func unmasked(_ bytes: Data) -> Data { Data(zip(bytes, cookie).map { $0 ^ $1 }) }
    private static func number(_ bytes: Data) -> Int { bytes.reduce(0) { $0 << 8 | Int($1) } }
}
