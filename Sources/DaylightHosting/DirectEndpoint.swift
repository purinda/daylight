import Foundation
import Network

enum DirectError: Error, Equatable {
    case invalidAddress, network, invalidResponse, untrustedPeer, unavailable, timedOut
}

/// A UDP address where a device can be reached from the internet, never a
/// hostname to resolve or an address on either device's own network. Loopback
/// is for isolated tests.
struct DirectEndpoint: Hashable, Sendable {
    let address: IPv4Address
    let port: UInt16

    init(_ address: IPv4Address, _ port: UInt16) throws {
        guard port >= 1024, address.interface == nil,
              address == .loopback || Self.isPublic(address) else { throw DirectError.invalidAddress }
        self.address = address
        self.port = port
    }

    private static func isPublic(_ address: IPv4Address) -> Bool {
        let b = [UInt8](address.rawValue)
        switch (b[0], b[1], b[2]) {
        case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _),
             (172, 16...31, _), (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _),
             (198, 18...19, _), (198, 51, 100), (203, 0, 113), (224..., _, _): return false
        default: return true
        }
    }

    /// Six bytes as `wire` gives them.
    init(wire bytes: Data) throws {
        guard bytes.count == 6, let address = IPv4Address(Data(bytes.prefix(4)))
        else { throw DirectError.invalidAddress }
        try self.init(address, bytes.suffix(2).reduce(UInt16(0)) { ($0 << 8) | UInt16($1) })
    }

    var wire: Data { address.rawValue + Data([UInt8(port >> 8), UInt8(truncatingIfNeeded: port)]) }
    var endpoint: NWEndpoint { .hostPort(host: .ipv4(address), port: .init(rawValue: port)!) }
    var isLoopback: Bool { address == .loopback }

    /// Whether a device at this endpoint can meet a peer that says it is at
    /// `other`: elsewhere, and on the internet if this one is.
    func canMeet(_ other: DirectEndpoint) -> Bool { self != other && isLoopback == other.isLoopback }
}
