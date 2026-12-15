import Darwin
import Foundation
import Network

/// A validated GameStream HTTP endpoint, independent of how it was discovered.
public struct HostEndpoint: Hashable, Codable, Sendable {
    private static let defaultPort = 47989

    public let host: String
    public let port: Int

    public init(parsing input: String) throws {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // A bare IPv6 address never includes a port. Require brackets to disambiguate.
        if let colon = address.lastIndex(of: ":") {
            let host = address[..<colon]
            if !host.contains(":") || host.hasSuffix("]") {
                let digits = address[address.index(after: colon)...]
                guard digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                      let port = Int(digits) else { throw HostError.invalidPort }
                try self.init(host: String(host), port: port)
                return
            }
        }
        try self.init(host: address, port: Self.defaultPort)
    }

    public init(host: String, port: Int) throws {
        guard (1...65535).contains(port) else { throw HostError.invalidPort }
        self.host = try Self.normalize(host)
        self.port = port
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(host: values.decode(String.self, forKey: .host),
                      port: values.decode(Int.self, forKey: .port))
    }

    public var displayAddress: String {
        guard port != Self.defaultPort else { return host }
        return "\(bracketedHost):\(port)"
    }

    private var bracketedHost: String { host.contains(":") ? "[\(host)]" : host }

    var urlHost: String { bracketedHost.replacingOccurrences(of: "%", with: "%25") }

    private static func normalize(_ host: String) throws -> String {
        guard !host.isEmpty, host.utf8.count <= 254, !host.utf8.contains(0),
              host.utf8.allSatisfy({ $0 < 128 }) else { throw HostError.invalidAddress }

        if host.contains(":") { return try normalizeIPv6(host) }

        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard name.utf8.count <= 253, labels.allSatisfy({ label in
            (1...63).contains(label.count) && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }) else { throw HostError.invalidAddress }

        // Some resolvers also accept abbreviated, hexadecimal and octal IPv4.
        // Only allow four unambiguous decimal octets for numeric addresses.
        var address = in_addr()
        if inet_aton(name, &address) == 1 || name.allSatisfy({ $0.isNumber || $0 == "." }) {
            guard name == host, isIPv4(name[...]) else { throw HostError.invalidAddress }
        }
        return name.lowercased()
    }

    private static func isIPv4(_ host: Substring) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy { octet in
            UInt8(octet) != nil && (octet.count == 1 || octet.first != "0")
        }
    }

    private static func normalizeIPv6(_ host: String) throws -> String {
        let bracketed = host.hasPrefix("[") && host.hasSuffix("]")
        let literal = bracketed ? host.dropFirst().dropLast() : host[...]
        // Darwin can silently discard a malformed zone or embed it in the IP.
        let parts = literal.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        let ip = String(parts[0])
        if ip.contains("."), let tail = ip.split(separator: ":").last, !isIPv4(tail) {
            throw HostError.invalidAddress
        }
        var address = in6_addr()
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_pton(AF_INET6, ip, &address) == 1,
              inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            throw HostError.invalidAddress
        }
        let canonical = String(cString: buffer)
        guard parts.count == 2 else { return canonical }

        let zone = parts[1]
        let named = zone.first?.isLetter == true && zone.allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
        }
        let indexed = zone.allSatisfy(\.isNumber) && (UInt32(zone) ?? 0) > 0
        guard IPv6Address(ip)?.isLinkLocal == true, zone.count < IF_NAMESIZE, named || indexed else {
            throw HostError.invalidAddress
        }
        return "\(canonical)%\(zone)"
    }
}
