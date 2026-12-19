import Network

/// Canonical network identity of an incoming connection, independent of any
/// fields in its requests. The listener validates the interface and policy.
struct HostSource: Equatable, Sendable {
    static let loopback = HostSource(.loopback)
    let number: UInt32

    var literal: String {
        [24, 16, 8, 0].map { String((number >> $0) & 255) }.joined(separator: ".")
    }

    init(_ address: IPv4Address) {
        number = address.rawValue.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    init?(_ literal: String) {
        guard let ip = IPv4Address(literal) else { return nil }
        self.init(ip)
        guard self.literal == literal else { return nil }
    }
}
