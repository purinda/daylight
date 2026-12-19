import Foundation
import Network

/// Client TCP setup. Each attempt owns its TLS callbacks and its socket.
package struct TCPConnector: Sendable {
    package typealias Parameters = @Sendable (NWProtocolTLS.Options?) -> NWParameters
    package static let system = TCPConnector { NWParameters(tls: $0, tcp: NWProtocolTCP.Options()) }

    let parameters: Parameters

    /// Report only during setup. Once ready, a transport may have sent
    /// a state-changing request and must return its ordinary error.
    package struct SourcePortConflict: Error {
        package init?(_ state: NWConnection.State) {
            switch state {
            case .waiting(.posix(.EADDRINUSE)), .failed(.posix(.EADDRINUSE)): break
            default: return nil
            }
        }
    }

    package func open<T>(timeout: TimeInterval,
                         _ attempt: (DispatchTime, Parameters) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let deadline = DispatchTime.now() + timeout
        do {
            return try await attempt(deadline, parameters)
        } catch let conflict as SourcePortConflict {
            try Task.checkCancellation()
            guard DispatchTime.now() < deadline else { throw conflict }
            // A new NWConnection can inherit the same occupied local port
            // from a cached path. Give one fresh socket its own path cache.
            return try await attempt(deadline) { tls in
                let fresh = parameters(tls)
                fresh.setPrivacyContext(.init(description: "app.daylight.tcp.rebind"))
                return fresh
            }
        }
    }
}
