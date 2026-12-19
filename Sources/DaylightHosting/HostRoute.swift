import CDaylightHost
import Darwin
import DaylightHosts
import Network

/// One immutable interface, local address and allowed controller per run.
/// A change to any of them requires the operator to start a new run.
struct HostRoute: Sendable {
    let interface: NWInterface?
    let local: DaylightIPv4
    let peer: DaylightIPv4
    let media: DLMediaRoute
    private let current: @Sendable () -> Bool

    static let loopback = HostRoute()

    init(loopbackIndex: @escaping @Sendable () -> UInt32 = { if_nametoindex("lo0") }) {
        interface = nil
        local = .loopback
        peer = .loopback
        let index = loopbackIndex()
        media = DLMediaRoute(interface_index: index, local_ipv4: local.number,
                             peer_ipv4: peer.number, netmask: 0xff00_0000)
        current = { loopbackIndex() == index }
    }

    /// Allow only directly connected private addresses on a selected physical
    /// network. Never pick an interface based on the default internet route.
    init?(interface: NWInterface, local: DaylightIPv4, peer: DaylightIPv4) {
        guard interface.type == .wiredEthernet || interface.type == .wifi,
              local != .loopback, peer != .loopback,
              let index = UInt32(exactly: interface.index), index > 0,
              let mask = Self.netmask(interface, local) else { return nil }
        let route = DLMediaRoute(interface_index: index, local_ipv4: local.number,
                                 peer_ipv4: peer.number, netmask: mask)
        guard dl_media_route_valid(route) else { return nil }
        self.interface = interface
        self.local = local
        self.peer = peer
        media = route
        current = { Self.netmask(interface, local) == mask }
    }

    var available: Bool { dl_media_route_valid(media) && current() }

    func permits(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(.ipv4(let ip), let port) = endpoint, port != .any,
              ip.rawValue == peer.address.rawValue else { return false }
        if let scope = ip.interface { return scope.index == media.interface_index }
        return true
    }

    private static func netmask(_ interface: NWInterface, _ local: DaylightIPv4) -> UInt32? {
        guard if_nametoindex(interface.name) == interface.index else { return nil }
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(first) }
        return netmask(named: interface.name, local: local, addresses: first)
    }

    static func netmask(named name: String, local: DaylightIPv4,
                        addresses: UnsafeMutablePointer<ifaddrs>) -> UInt32? {
        var cursor: UnsafeMutablePointer<ifaddrs>? = addresses
        while let item = cursor?.pointee {
            cursor = item.ifa_next
            let flags = Int32(bitPattern: item.ifa_flags)
            let required = IFF_UP | IFF_RUNNING | IFF_BROADCAST
            guard flags & required == required, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let itemName = item.ifa_name, String(cString: itemName) == name,
                  let address = item.ifa_addr, address.pointee.sa_family == AF_INET,
                  address.pointee.sa_len >= MemoryLayout<sockaddr_in>.size,
                  let mask = item.ifa_netmask, mask.pointee.sa_len <= MemoryLayout<sockaddr_in>.size,
                  mask.pointee.sa_family == AF_INET || mask.pointee.sa_family == AF_UNSPEC
            else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            guard UInt32(bigEndian: ip) == local.number else { continue }
            // A BSD mask can omit trailing zero bytes. Copy just the reported
            // length, then apply the same subnet validation as the media sockets.
            var subnet = sockaddr_in()
            memcpy(&subnet, mask, Int(mask.pointee.sa_len))
            let bits = UInt32(bigEndian: subnet.sin_addr.s_addr)
            return bits == 0 ? nil : bits
        }
        return nil
    }
}
