import Dispatch
import Network

/// A host run owns its listeners as a group. State callbacks and admission
/// run on the same serial control queue as the host's lifetime transitions.
struct HostNetwork: Sendable {
    enum Channel: CaseIterable { case http, https, rtsp, sharing }
    typealias Bind = @Sendable (Channel, NWParameters) throws -> NWListener

    static let lanPort: NWEndpoint.Port = 47989
    static let bind: Bind = { _, parameters in try NWListener(using: parameters) }
    let route: HostRoute
    private let make: Bind
    private let failed: @Sendable () -> Void

    init(route: HostRoute = .loopback, bind: @escaping Bind = Self.bind,
         failed: @escaping @Sendable () -> Void = {}) {
        self.route = route
        self.make = bind
        self.failed = failed
    }

    /// A bound socket can survive a DHCP change. Recheck the selected link
    /// even when there are no new TCP connections during a long stream.
    func watch(on queue: DispatchQueue) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { [route, failed] in
            if !route.available { failed() }
        }
        timer.resume()
        return timer
    }

    func listener(_ channel: Channel, tls: NWProtocolTLS.Options?) throws -> NWListener {
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let port: NWEndpoint.Port = channel == .http && route.interface != nil ? Self.lanPort : .any
        parameters.requiredInterface = route.interface
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(route.local.address), port: port)
        return try make(channel, parameters)
    }

    func configure(_ listener: NWListener, retired: @escaping @Sendable () -> Bool = { false },
                   ready: @escaping @Sendable () -> Void,
                   ended: @escaping @Sendable (Error) -> Void,
                   accept: @escaping @Sendable (NWConnection) -> Void) {
        listener.stateUpdateHandler = { [failed] state in
            // A single-use sharing listener retires during a live run.
            // Losing a listener still in use must end the run.
            guard !retired() else { return }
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
        listener.newConnectionHandler = { [route, failed] connection in
            guard !retired(), route.permits(connection.endpoint) else { return connection.cancel() }
            guard route.available else {
                connection.cancel()
                return failed()
            }
            accept(connection)
        }
    }
}
