import Dispatch
import Foundation
import Network

/// A host run owns its listeners as a group. State callbacks and admission
/// run on the same serial control queue as the host's lifetime transitions.
struct HostNetwork: Sendable {
    enum Channel: CaseIterable { case http, https, rtsp, sharing }
    typealias Bind = @Sendable (Channel, NWParameters) throws -> NWListener
    /// Complete the write on the connection's serial owner queue.
    typealias Write = @Sendable (NWConnection, Data, @escaping @Sendable (Bool) -> Void) -> Void

    static let lanPort: NWEndpoint.Port = 47989
    static let bind: Bind = { channel, parameters in
        // A completed PIN exchange can outlive the listener in TCP TIME_WAIT.
        // Opt in on the first bind so a new host can reclaim the same endpoint.
        if channel == .http, case .hostPort(_, let port) = parameters.requiredLocalEndpoint, port != .any {
            parameters.allowLocalEndpointReuse = true
        }
        return try NWListener(using: parameters)
    }
    static let write: Write = { connection, bytes, completed in
        connection.send(content: bytes, completion: .contentProcessed { completed($0 == nil) })
    }
    let route: HostRoute
    let writeReply: Write
    private let make: Bind
    private let failed: @Sendable () -> Void

    init(route: HostRoute = .loopback, bind: @escaping Bind = Self.bind, write: @escaping Write = Self.write,
         failed: @escaping @Sendable () -> Void = {}) {
        self.route = route
        self.make = bind
        self.writeReply = write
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
                   accept: @escaping @Sendable (NWConnection, HostSource) -> Void) {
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
            guard !retired(), let source = route.binding.source(of: connection.endpoint) else { return connection.cancel() }
            guard route.available else {
                connection.cancel()
                return failed()
            }
            accept(connection, source)
        }
    }
}
