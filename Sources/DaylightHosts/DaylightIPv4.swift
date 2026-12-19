import Network

/// Numeric addresses for the embedded host and its private sharing channel.
/// Existing Sunshine clients may continue to use names and other networks.
package struct DaylightIPv4: Hashable, Sendable {
    package static let loopback = DaylightIPv4(address: .loopback)
    package let address: IPv4Address

    /// Host-order integer for the C interface. The first octet is most significant.
    package var number: UInt32 { address.rawValue.reduce(0) { $0 << 8 | UInt32($1) } }
    package var literal: String { address.rawValue.map(String.init).joined(separator: ".") }

    private init(address: IPv4Address) {
        self.address = address
    }

    package init?(_ literal: String) {
        guard let address = IPv4Address(literal) else { return nil }
        self.init(resolved: address)
        guard self.literal == literal else { return nil }
    }

    package init?(resolved address: IPv4Address) {
        // A Network.framework path may include a scope. Retain just the
        // four address bytes, independent of how the hostname was written.
        guard let numeric = IPv4Address(address.rawValue) else { return nil }
        self.init(address: numeric)
        switch number {
        case Self.loopback.number, 0x0a00_0000...0x0aff_ffff,
             0xac10_0000...0xac1f_ffff, 0xc0a8_0000...0xc0a8_ffff:
            break
        default: return nil
        }
    }
}
