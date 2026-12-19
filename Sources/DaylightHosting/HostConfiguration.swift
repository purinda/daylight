import AppKit
import Network
import SystemConfiguration

/// Instantiating the source does not enumerate interfaces, inspect privacy
/// settings or start capture. The Host page owns the network subscription.
@MainActor
struct HostConfigurationSource {
    var networks: @MainActor () -> AsyncStream<[HostNetworkChoice]>
    var displays: @MainActor () -> [HostDisplayChoice]
    var screenAccess: @MainActor () -> Bool
    var inputAccess: @MainActor () -> Bool
    var requestScreenAccess: @MainActor () -> Bool
    var requestInputAccess: @MainActor () -> Bool
    var openSettings: @MainActor (HostPermission) -> Bool

    static let live = Self(
        networks: HostNetworkChoice.monitor,
        displays: HostDisplayChoice.connected,
        screenAccess: CGPreflightScreenCaptureAccess,
        inputAccess: CGPreflightPostEventAccess,
        requestScreenAccess: CGRequestScreenCaptureAccess,
        requestInputAccess: CGRequestPostEventAccess,
        openSettings: { permission in
            guard let url = permission.settingsURL else { return false }
            return NSWorkspace.shared.open(url)
        }
    )
}

enum HostPermission: Sendable {
    case screenRecording, accessibility

    var settingsURL: URL? {
        let security = "x-apple.systempreferences:com.apple.preference.security"
        switch self {
        case .screenRecording:
            return URL(string: security + "?Privacy_ScreenCapture")
        case .accessibility:
            // macOS 27 separates keyboard and pointer access from Accessibility.
            if #available(macOS 27, *) { return URL(string: security) }
            return URL(string: security + "?Privacy_Accessibility")
        }
    }
}

struct HostDisplayChoice: Identifiable, Equatable, Sendable {
    let id: CGDirectDisplayID
    let title: String

    @MainActor
    static func connected() -> [Self] {
        let screens = NSScreen.screens.compactMap { screen -> Self? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  CGDisplayIsActive(number.uint32Value) != 0 else { return nil }
            return Self(id: number.uint32Value, title: screen.localizedName)
        }
        return distinctLabels(screens)
    }

    static func distinctLabels(_ screens: [Self]) -> [Self] {
        let groups = Dictionary(grouping: screens, by: \.title)
        return screens.map { screen in
            guard let group = groups[screen.title], group.count > 1,
                  let index = group.firstIndex(of: screen) else { return screen }
            return Self(id: screen.id, title: "\(screen.title) (\(index + 1))")
        }
    }
}

struct HostNetworkChoice: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let address: String
    private let resolve: @Sendable (String) -> HostRoute?

    init(id: String, title: String, address: String, route: @escaping @Sendable (String) -> HostRoute?) {
        self.id = id
        self.title = title
        self.address = address
        resolve = route
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.address == rhs.address
    }

    func route(peer: String) -> HostRoute? {
        resolve(peer.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    init?(link: HostRoute.Link, index: Int, type: NWInterface.InterfaceType,
          connect: @escaping @Sendable (HostSource?) -> HostRoute?) {
        let label: String
        switch type {
        case .wiredEthernet: label = "Ethernet"
        case .wifi: label = "Wi-Fi"
        default: return nil
        }
        guard let index = UInt32(exactly: index), index > 0 else { return nil }
        let address = link.local.literal
        self.init(id: "\(link.name):\(index):\(address):\(link.mask)",
                  title: "\(label) · \(address)", address: address) { literal in
            // Only an empty field removes the restriction. Never interpret a
            // malformed or stale address as permission to accept any source.
            if literal.isEmpty { return connect(nil) }
            guard let peer = HostSource(literal),
                  HostRoute.Binding(index: index, local: link.local, mask: link.mask, allowed: peer).valid
            else { return nil }
            return connect(peer)
        }
    }

    static func monitor() -> AsyncStream<[Self]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                continuation.yield(choices(for: path.availableInterfaces))
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "app.daylight.host.networks", qos: .utility))
        }
    }

    private static func choices(for interfaces: [NWInterface]) -> [Self] {
        // NWPath supplies the scoped interface used by the listener. Intersect
        // it with configured hardware ports to exclude bridges and tunnels.
        let hardware = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        let names = Set(hardware.compactMap { port -> String? in
            let kind = SCNetworkInterfaceGetInterfaceType(port) as String?
            guard kind == kSCNetworkInterfaceTypeEthernet as String ||
                    kind == kSCNetworkInterfaceTypeIEEE80211 as String else { return nil }
            return SCNetworkInterfaceGetBSDName(port) as String?
        })
        let links = HostRoute.activeAddresses()
        var choices: [Self] = []
        var seen = Set<String>()
        for interface in interfaces where names.contains(interface.name) {
            for link in links where link.name == interface.name {
                let choice = Self(link: link, index: interface.index, type: interface.type) { peer in
                    // Recheck the interface identity and live subnet at Start.
                    guard !links.contains(where: { $0.local.number == peer?.number }),
                          let route = HostRoute(interface: interface, local: link.local, peer: peer),
                          route.binding.mask == link.mask else { return nil }
                    return route
                }
                if let choice, seen.insert(choice.id).inserted { choices.append(choice) }
            }
        }
        return choices
    }
}
