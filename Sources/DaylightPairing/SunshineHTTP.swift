import DaylightHosts
import Foundation
import Network
import Security
import dnssd

struct SunshineHTTP: Sendable {
    // SecIdentity is an immutable certificate/private-key pair.
    struct Trust: @unchecked Sendable {
        let port: Int
        let identity: SecIdentity
        let serverDER: Data
    }

    struct Reply: Sendable {
        let body: Data
        let authenticatedPeer: DaylightIPv4?
    }

    let endpoint: HostEndpoint
    let trust: Trust?

    func request(_ path: String, query: String, timeout: TimeInterval = 5,
                 post: Data? = nil, contentType: String? = nil) async throws -> Data {
        try await reply(path, query: query, timeout: timeout, post: post, contentType: contentType).body
    }

    func reply(_ path: String, query: String, timeout: TimeInterval,
               post: Data? = nil, contentType: String? = nil, connector: TCPConnector = .system) async throws -> Reply {
        try Task.checkCancellation()
        let port = trust?.port ?? endpoint.port
        let host = endpoint.host.contains(":")
            ? "[\(endpoint.host.replacingOccurrences(of: "%", with: "%25"))]" : endpoint.host
        let target = query.isEmpty ? path : "\(path)?\(query)"
        var headers = "\(post == nil ? "GET" : "POST") \(target) HTTP/1.1\r\n"
        headers += "Host: \(host):\(port)\r\nConnection: close\r\nAccept-Encoding: identity\r\n"
        if let post {
            headers += "Content-Length: \(post.count)\r\n"
            if let contentType { headers += "Content-Type: \(contentType)\r\n" }
        }
        var message = Data((headers + "\r\n").utf8)
        if let post { message.append(post) }
        let publicProbe = trust == nil && path == "/serverinfo" && query.isEmpty && post == nil
        do {
            return try await connector.open(timeout: timeout) { deadline, parameters in
                let connection = try Exchange(host: endpoint.host, port: port, trust: trust, parameters: parameters)
                return try await connection.run(message, deadline: deadline, publicProbe: publicProbe)
            }
        } catch is TCPConnector.SourcePortConflict {
            throw SessionError.network(.EADDRINUSE)
        }
    }
}

/// A waiting connection can still become ready, for example when a route
/// first becomes available. Never send a state-changing GET twice.
struct RequestProgress {
    private var sent = false
    private var routeIssue: SessionError?
    private var extended = false

    var deadlineError: SessionError { routeIssue ?? .timedOut }

    mutating func observedLocalNetworkBlock() {
        routeIssue = .localNetworkDenied
    }

    // The permission sheet can outlive the normal five-second lookup.
    // Keep this same unsent connection alive through one decision window.
    mutating func extendForPermission(publicProbe: Bool) -> Bool {
        guard publicProbe, !sent, routeIssue == .localNetworkDenied, !extended else { return false }
        extended = true
        return true
    }

    // Network.framework can drop currentPath before the state, send or receive
    // callback. Retain an explicit policy signal until the route works.
    func reason(for error: NWError, localNetworkDenied: Bool = false) -> SessionError {
        let failure = Self.failure(error)
        if failure == .tls { return failure }
        if localNetworkDenied { return .localNetworkDenied }
        if routeIssue == .localNetworkDenied {
            switch failure {
            case .network(.EPERM), .network(.EACCES), .network(.EADDRINUSE), .nameLookup: return .localNetworkDenied
            default: if failure.transientLookupFailure { return .localNetworkDenied }
            }
        }
        return failure
    }

    mutating func shouldSend(_ state: NWConnection.State, localNetworkDenied: Bool = false) throws -> Bool {
        if !sent, !localNetworkDenied, routeIssue != .localNetworkDenied,
           let conflict = TCPConnector.SourcePortConflict(state) {
            throw conflict
        }
        switch state {
        case .waiting(let error):
            let problem = reason(for: error, localNetworkDenied: localNetworkDenied)
            guard !sent, problem != .tls else { throw problem }
            routeIssue = problem
        case .failed(let error):
            throw reason(for: error, localNetworkDenied: localNetworkDenied)
        case .ready where !sent:
            routeIssue = nil
            sent = true
            return true
        default: break
        }
        return false
    }

    static func failure(_ error: NWError) -> SessionError {
        switch error {
        case .tls: return .tls
        case .dns(let code) where code == kDNSServiceErr_PolicyDenied: return .localNetworkDenied
        case .dns(let code): return .nameLookup(code)
        case .posix(.ECONNRESET), .posix(.ECONNABORTED), .posix(.ENETRESET), .posix(.EPIPE):
            return .connectionLost
        case .posix(.ETIMEDOUT): return .timedOut
        case .posix(let code): return .network(code)
        default: return .unavailable(error.errorCode)
        }
    }
}

/// One socket per exchange. Never replay a submitted GET, follow redirects,
/// cache credentials or resume TLS.
private final class Exchange: @unchecked Sendable {
    // All mutable state, including TLS callbacks and cancellation, is confined to queue.
    private let queue = DispatchQueue(label: "app.daylight.mac.sunshine")
    private var connection: NWConnection!
    private var completion: CheckedContinuation<SunshineHTTP.Reply, Error>?
    private var authenticatedPeer: DaylightIPv4?
    private var cancelled = false
    private var response = HTTPResponse()
    private var progress = RequestProgress()
    private var pinMatched = false
    private var identityRequested = false
    private let secure: Bool

    init(host: String, port: Int, trust: SunshineHTTP.Trust?, parameters: TCPConnector.Parameters) throws {
        secure = trust != nil
        var tls: NWProtocolTLS.Options?
        if let trust {
            guard let identity = sec_identity_create(trust.identity) else { throw SessionError.crypto }
            let options = NWProtocolTLS.Options()
            let security = options.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
            sec_protocol_options_set_tls_resumption_enabled(security, false)
            sec_protocol_options_set_tls_tickets_enabled(security, false)
            sec_protocol_options_set_verify_block(security, { [weak self] _, peer, accept in
                let peerTrust = sec_trust_copy_ref(peer).takeRetainedValue()
                SecTrustSetNetworkFetchAllowed(peerTrust, false)
                let chain = SecTrustCopyCertificateChain(peerTrust) as? [SecCertificate]
                let matches = chain?.first.map { SecCertificateCopyData($0) as Data == trust.serverDER } == true
                self?.pinMatched = matches
                accept(matches)
                if !matches { self?.finish(.failure(SessionError.changedCertificate)) }
            }, queue)
            sec_protocol_options_set_challenge_block(security, { [weak self] _, reply in
                guard self?.pinMatched == true else { return reply(nil) }
                self?.identityRequested = true
                reply(identity)
            }, queue)
            tls = options
        }
        guard let raw = UInt16(exactly: port), let service = NWEndpoint.Port(rawValue: raw) else {
            throw SessionError.invalidResponse
        }
        connection = NWConnection(host: NWEndpoint.Host(host), port: service, using: parameters(tls))
    }

    func run(_ message: Data, deadline: DispatchTime, publicProbe: Bool) async throws -> SunshineHTTP.Reply {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { completion in
                queue.async {
                    self.completion = completion
                    guard !self.cancelled else { return self.finish(.failure(CancellationError())) }
                    guard DispatchTime.now() < deadline else { return self.finish(.failure(SessionError.timedOut)) }
                    self.connection.pathUpdateHandler = { [weak self = self] path in
                        if path.unsatisfiedReason == .localNetworkDenied {
                            self?.progress.observedLocalNetworkBlock()
                        }
                    }
                    self.connection.stateUpdateHandler = { state in
                        guard self.completion != nil else { return }
                        do {
                            if case .waiting = state {
                                // A new path must complete its own TLS checks.
                                self.pinMatched = false
                                self.identityRequested = false
                                self.authenticatedPeer = nil
                            }
                            guard try self.progress.shouldSend(state, localNetworkDenied: self.localNetworkDenied) else { return }
                            guard !self.secure || (self.pinMatched && self.identityRequested) else {
                                return self.finish(.failure(SessionError.tls))
                            }
                            // The original endpoint may be a Bonjour hostname. Only the
                            // pinned socket tells us which address actually answered.
                            if self.secure,
                               case .hostPort(.ipv4(let ip), _) = self.connection.currentPath?.remoteEndpoint {
                                self.authenticatedPeer = DaylightIPv4(resolved: ip)
                            }
                            self.connection.send(content: message, completion: .contentProcessed { error in
                                if let error { self.fail(error) } else { self.receive() }
                            })
                        } catch {
                            self.finish(.failure(error))
                        }
                    }
                    self.connection.start(queue: self.queue)
                    self.scheduleDeadline(deadline, publicProbe: publicProbe)
                }
            }
        } onCancel: {
            self.queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func scheduleDeadline(_ deadline: DispatchTime, publicProbe: Bool) {
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, self.completion != nil else { return }
            if self.progress.extendForPermission(publicProbe: publicProbe) {
                // Re-evaluate the route if an Allow decision did not trigger
                // a network change. restart() acts only in the waiting state.
                self.connection.restart()
                self.scheduleDeadline(.now() + 15, publicProbe: publicProbe)
            } else {
                self.finish(.failure(self.progress.deadlineError))
            }
        }
    }

    private func receive() {
        guard completion != nil else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { data, _, end, error in
            do {
                if let body = try self.response.receive(data, end: end && error == nil) {
                    self.finish(.success(body))
                } else if let error {
                    self.fail(error)
                } else {
                    self.receive()
                }
            } catch {
                self.finish(.failure(error))
            }
        }
    }

    private var localNetworkDenied: Bool {
        connection.currentPath?.unsatisfiedReason == .localNetworkDenied
    }

    private func fail(_ error: NWError) {
        finish(.failure(progress.reason(for: error, localNetworkDenied: localNetworkDenied)))
    }

    private func finish(_ result: Result<Data, Error>) {
        guard let completion else { return }
        self.completion = nil
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil
        connection.cancel()
        completion.resume(with: result.map { SunshineHTTP.Reply(body: $0, authenticatedPeer: authenticatedPeer) })
    }
}

/// Sunshine's Simple-Web-Server sends uncompressed XML with a Content-Length
/// or closes after the response. Reject redirects and ambiguous framing.
struct HTTPResponse {
    private static let maxHeader = 16 * 1024
    private static let maxBody = 1024 * 1024
    private var buffer = Data()
    private var receivedHeaders = false
    private var length: Int?

    mutating func receive(_ data: Data?, end: Bool) throws -> Data? {
        if let data { buffer.append(data) }
        if !receivedHeaders {
            // A peer can close cleanly without sending any HTTP bytes. Only
            // the anonymous status check may recover from this interruption.
            if end && buffer.isEmpty { throw SessionError.connectionLost }
            guard let delimiter = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                guard !end, buffer.count <= Self.maxHeader else { throw SessionError.invalidResponse }
                return nil
            }
            guard delimiter.lowerBound <= Self.maxHeader,
                  let headers = String(data: buffer[..<delimiter.lowerBound], encoding: .utf8)
            else { throw SessionError.invalidResponse }
            try parse(headers)
            buffer.removeSubrange(..<delimiter.upperBound)
            receivedHeaders = true
        }
        guard buffer.count <= (length ?? Self.maxBody) else { throw SessionError.invalidResponse }
        if let length {
            if buffer.count == length { return buffer }
            if end { throw SessionError.invalidResponse }
        } else if end {
            return buffer
        }
        return nil
    }

    private mutating func parse(_ headers: String) throws {
        let lines = headers.components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ")
        guard status.count >= 2, status[0] == "HTTP/1.1" || status[0] == "HTTP/1.0" else {
            throw SessionError.invalidResponse
        }
        if status[1] == "401" { throw SessionError.unauthorized }
        guard status[1] == "200" else { throw SessionError.invalidResponse }
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { throw SessionError.invalidResponse }
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            switch line[..<separator].lowercased() {
            case "content-length":
                guard length == nil, let count = Int(value), (1...Self.maxBody).contains(count)
                else { throw SessionError.invalidResponse }
                length = count
            case "transfer-encoding": throw SessionError.invalidResponse
            case "content-encoding" where value.lowercased() != "identity": throw SessionError.invalidResponse
            default: break
            }
        }
    }
}
