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

    let endpoint: HostEndpoint
    let trust: Trust?

    func request(_ path: String, query: String, timeout: TimeInterval = 5,
                 post: Data? = nil, contentType: String? = nil) async throws -> Data {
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
        let connection = try Exchange(host: endpoint.host, port: port, trust: trust)
        let publicProbe = trust == nil && path == "/serverinfo" && query.isEmpty && post == nil
        return try await connection.run(message, timeout: timeout, publicProbe: publicProbe)
    }
}

/// A waiting connection can still become ready, for example when a route
/// first becomes available. Never send a state-changing GET twice.
struct RequestProgress {
    private var sent = false
    private var waiting: SessionError?
    private var extended = false

    var deadlineError: SessionError { waiting ?? .timedOut }

    mutating func observedLocalNetworkBlock() {
        if !sent { waiting = .localNetworkDenied }
    }

    // The permission sheet can outlive the normal five-second lookup.
    // Keep this same unsent connection alive through one decision window.
    mutating func extendForPermission(publicProbe: Bool) -> Bool {
        guard publicProbe, !sent, waiting == .localNetworkDenied, !extended else { return false }
        extended = true
        return true
    }

    mutating func shouldSend(_ state: NWConnection.State, localNetworkDenied: Bool = false) throws -> Bool {
        // Network.framework can drop currentPath before delivering the final
        // route error. Retain an explicit policy signal until the route works.
        func reason(_ error: NWError) -> SessionError {
            switch error {
            case .posix(.ENETDOWN), .posix(.ENETUNREACH), .posix(.EHOSTUNREACH), .dns:
                if waiting == .localNetworkDenied { return .localNetworkDenied }
            default: break
            }
            return Self.failure(error, localNetworkDenied: localNetworkDenied)
        }
        switch state {
        case .waiting(let error):
            let problem = reason(error)
            guard !sent, problem != .tls else { throw problem }
            waiting = problem
        case .failed(let error):
            throw reason(error)
        case .ready where !sent:
            waiting = nil
            sent = true
            return true
        default: break
        }
        return false
    }

    static func failure(_ error: NWError, localNetworkDenied: Bool = false) -> SessionError {
        if case .tls = error { return .tls }
        if localNetworkDenied { return .localNetworkDenied }
        switch error {
        case .dns(let code) where code == kDNSServiceErr_PolicyDenied: return .localNetworkDenied
        case .dns: return .nameLookup
        case .posix(.ECONNRESET), .posix(.ECONNABORTED), .posix(.ENETRESET), .posix(.EPIPE):
            return .connectionLost
        case .posix(.ETIMEDOUT): return .timedOut
        default: return .unavailable
        }
    }
}

/// One connection per request. No redirects, credential cache, TLS resumption,
/// or automatic GET retries (a launch request changes state on the host).
private final class Exchange: @unchecked Sendable {
    // All mutable state, including TLS callbacks and cancellation, is confined to queue.
    private let queue = DispatchQueue(label: "app.daylight.mac.sunshine")
    private var connection: NWConnection!
    private var completion: CheckedContinuation<Data, Error>?
    private var cancelled = false
    private var response = HTTPResponse()
    private var progress = RequestProgress()
    private var pinMatched = false
    private var identityRequested = false
    private let secure: Bool

    init(host: String, port: Int, trust: SunshineHTTP.Trust?) throws {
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
        connection = NWConnection(host: NWEndpoint.Host(host), port: service,
                                  using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
    }

    func run(_ message: Data, timeout: TimeInterval, publicProbe: Bool) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { completion in
                queue.async {
                    self.completion = completion
                    guard !self.cancelled else { return self.finish(.failure(CancellationError())) }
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
                            }
                            let denied = self.connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                            guard try self.progress.shouldSend(state, localNetworkDenied: denied) else { return }
                            guard !self.secure || (self.pinMatched && self.identityRequested) else {
                                return self.finish(.failure(SessionError.tls))
                            }
                            self.connection.send(content: message, completion: .contentProcessed { error in
                                if let error { self.fail(error) } else { self.receive() }
                            })
                        } catch {
                            self.finish(.failure(error))
                        }
                    }
                    self.connection.start(queue: self.queue)
                    self.scheduleDeadline(after: timeout, publicProbe: publicProbe)
                }
            }
        } onCancel: {
            self.queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func scheduleDeadline(after interval: TimeInterval, publicProbe: Bool) {
        queue.asyncAfter(deadline: .now() + interval) { [weak self] in
            guard let self, self.completion != nil else { return }
            if self.progress.extendForPermission(publicProbe: publicProbe) {
                // Re-evaluate the route if an Allow decision did not trigger
                // a network change. restart() acts only in the waiting state.
                self.connection.restart()
                self.scheduleDeadline(after: 15, publicProbe: publicProbe)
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

    private func fail(_ error: NWError) {
        finish(.failure(RequestProgress.failure(error)))
    }

    private func finish(_ result: Result<Data, Error>) {
        guard let completion else { return }
        self.completion = nil
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil
        connection.cancel()
        completion.resume(with: result)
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
