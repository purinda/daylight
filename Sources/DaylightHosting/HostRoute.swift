import CDaylightHost
import Darwin
import DaylightHosts
import Foundation
import Network

/// One immutable interface and local address per run. An optional filter
/// limits who can initiate a connection. Media still requires an exact peer.
struct HostRoute: Sendable {
    struct Binding: Sendable {
        let index: UInt32
        let local: DaylightIPv4
        let mask: UInt32
        let allowed: HostSource?

        var valid: Bool {
            if let allowed { return media(for: allowed) != nil }
            return index > 0 && dl_media_local_valid(local.number, mask)
        }

        func media(for source: HostSource) -> DLMediaRoute? {
            guard allowed == nil || allowed == source else { return nil }
            let route = DLMediaRoute(interface_index: index, local_ipv4: local.number,
                                     peer_ipv4: source.number, netmask: mask)
            return dl_media_route_valid(route) ? route : nil
        }

        func source(of endpoint: NWEndpoint) -> HostSource? {
            guard case .hostPort(.ipv4(let ip), let port) = endpoint, port != .any else { return nil }
            if let scope = ip.interface, scope.index != index { return nil }
            let source = HostSource(ip)
            return media(for: source) == nil ? nil : source
        }
    }

    let interface: NWInterface?
    let binding: Binding
    var local: DaylightIPv4 { binding.local }
    private let current: @Sendable () -> Bool

    static let loopback = HostRoute()

    init(loopbackIndex: @escaping @Sendable () -> UInt32 = { if_nametoindex("lo0") }) {
        interface = nil
        let index = loopbackIndex()
        binding = Binding(index: index, local: .loopback, mask: 0xff00_0000, allowed: .loopback)
        current = { loopbackIndex() == index }
    }

    /// Keep the local listener on the selected private hardware interface
    /// even if the remote controller reaches it through a router.
    init?(interface: NWInterface, local: DaylightIPv4, peer: HostSource?) {
        guard interface.type == .wiredEthernet || interface.type == .wifi,
              local != .loopback,
              let index = UInt32(exactly: interface.index), index > 0,
              let mask = Self.netmask(interface, local) else { return nil }
        binding = Binding(index: index, local: local, mask: mask, allowed: peer)
        guard binding.valid else { return nil }
        self.interface = interface
        current = { Self.netmask(interface, local) == mask }
    }

    var available: Bool { binding.valid && current() }

    func permits(_ endpoint: NWEndpoint) -> Bool {
        binding.source(of: endpoint) != nil
    }

    private static func netmask(_ interface: NWInterface, _ local: DaylightIPv4) -> UInt32? {
        guard if_nametoindex(interface.name) == interface.index else { return nil }
        return withAddresses { netmask(named: interface.name, local: local, addresses: $0) }
    }

    /// The picker and the running host must use the same link flags and
    /// address family. No pointers into the system list escape this call.
    private static func withAddresses<Result>(_ read: (UnsafeMutablePointer<ifaddrs>) -> Result?) -> Result? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(first) }
        return read(first)
    }

    static func activeAddresses() -> [Link] {
        withAddresses { first in
            var links = [Link]()
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let item = cursor?.pointee {
                cursor = item.ifa_next
                if let link = Link(item) { links.append(link) }
            }
            return links
        } ?? []
    }

    static func netmask(named name: String, local: DaylightIPv4,
                        addresses: UnsafeMutablePointer<ifaddrs>) -> UInt32? {
        var cursor: UnsafeMutablePointer<ifaddrs>? = addresses
        while let item = cursor?.pointee {
            cursor = item.ifa_next
            if let link = Link(item), link.name == name, link.local == local { return link.mask }
        }
        return nil
    }

    struct Link: Sendable {
        let name: String
        let local: DaylightIPv4
        let mask: UInt32

        init?(_ item: ifaddrs) {
            let flags = Int32(bitPattern: item.ifa_flags)
            let required = IFF_UP | IFF_RUNNING | IFF_BROADCAST
            guard flags & required == required, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let itemName = item.ifa_name,
                  let address = item.ifa_addr, address.pointee.sa_family == AF_INET,
                  address.pointee.sa_len >= MemoryLayout<sockaddr_in>.size,
                  let mask = item.ifa_netmask, mask.pointee.sa_len <= MemoryLayout<sockaddr_in>.size,
                  mask.pointee.sa_family == AF_INET || mask.pointee.sa_family == AF_UNSPEC
            else { return nil }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            guard let numeric = withUnsafeBytes(of: ip, { IPv4Address(Data($0)) }),
                  let local = DaylightIPv4(resolved: numeric), local != .loopback else { return nil }
            // A BSD mask can omit trailing zero bytes. Copy just the reported
            // length, then apply the same subnet validation as the media sockets.
            var subnet = sockaddr_in()
            memcpy(&subnet, mask, Int(mask.pointee.sa_len))
            let bits = UInt32(bigEndian: subnet.sin_addr.s_addr)
            guard dl_media_local_valid(local.number, bits) else { return nil }
            self.name = String(cString: itemName)
            self.local = local
            self.mask = bits
        }
    }
}
