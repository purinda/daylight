import CDaylightHost
import Darwin
import DaylightHosts
import Network

/// A host run owns its listeners as a group. State callbacks and admission
/// run on the same serial control queue as the host's lifetime transitions.
struct HostNetwork: Sendable {
    enum Channel: CaseIterable { case http, https, rtsp, sharing }
    typealias Bind = @Sendable (Channel, NWParameters) throws -> NWListener

    static let bind: Bind = { _, parameters in try NWListener(using: parameters) }
    let local = DaylightIPv4.loopback
    var mediaRoute: DLMediaRoute {
        DLMediaRoute(interface_index: if_nametoindex("lo0"), local_ipv4: local.number,
                     peer_ipv4: local.number, netmask: 0xff00_0000)
    }
    private let make: Bind
    private let failed: @Sendable () -> Void

    init(bind: @escaping Bind = Self.bind, failed: @escaping @Sendable () -> Void = {}) {
        self.make = bind
        self.failed = failed
    }

    func listener(_ channel: Channel, tls: NWProtocolTLS.Options?) throws -> NWListener {
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(local.address), port: .any)
        return try make(channel, parameters)
    }

    func configure(_ listener: NWListener, ready: @escaping @Sendable () -> Void,
                   ended: @escaping @Sendable (Error) -> Void,
                   accept: @escaping @Sendable (NWConnection) -> Void) {
        listener.stateUpdateHandler = { [failed] state in
            switch state {
            case .ready: ready()
            case .failed(let error), .waiting(let error):
                ended(error)
                failed()
            case .cancelled:
                ended(CancellationError())
                failed()
            default: break
            }
        }
        listener.newConnectionHandler = accept
    }
}
