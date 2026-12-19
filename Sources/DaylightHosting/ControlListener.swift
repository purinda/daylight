import Foundation
import Network
import Security

/// One ephemeral loopback port for GameStream control. Create a new listener
/// for each start. TLS verification and request handling share a serial queue.
final class ControlListener: @unchecked Sendable {
    typealias Handler = (String, [String: String], Data?) throws -> String

    private enum Failure: Error { case identity, unavailable, alreadyStarted }
    private enum Phase {
        case idle, starting(CheckedContinuation<UInt16, Error>), ready, stopped
    }

    private let queue: DispatchQueue
    private let listener: NWListener
    private let secure: Bool
    private let verify: (Data) -> Bool
    private let handle: Handler
    private let requestTimeout: DispatchTimeInterval

    // Stop can arrive from app termination or task cancellation. Never wait
    // for the callback queue, or invoke a handler while holding this lock.
    private let lock = NSLock()
    private var phase = Phase.idle
    private var active: [ObjectIdentifier: NWConnection] = [:]

    init(queue: DispatchQueue, identity: SecIdentity?, verify: @escaping (Data) -> Bool,
         requestTimeout: DispatchTimeInterval = .seconds(5), handle: @escaping Handler) throws {
        self.queue = queue
        self.verify = verify
        self.handle = handle
        self.requestTimeout = requestTimeout
        secure = identity != nil
        var tls: NWProtocolTLS.Options?
        if let identity {
            guard let local = sec_identity_create(identity) else { throw Failure.identity }
            let options = NWProtocolTLS.Options()
            let security = options.securityProtocolOptions
            sec_protocol_options_set_local_identity(security, local)
            sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
            sec_protocol_options_set_tls_resumption_enabled(security, false)
            sec_protocol_options_set_tls_tickets_enabled(security, false)
            sec_protocol_options_set_peer_authentication_required(security, true)
            sec_protocol_options_set_verify_block(security, { _, peer, accept in
                let trust = sec_trust_copy_ref(peer).takeRetainedValue()
                SecTrustSetNetworkFetchAllowed(trust, false)
                let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
                guard let leaf = chain?.first else { return accept(false) }
                accept(verify(SecCertificateCopyData(leaf) as Data))
            }, queue)
            tls = options
        }

        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.ready()
            case .failed(let error), .waiting(let error): self?.close(error)
            case .cancelled: self?.stop()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            self.accept(connection)
        }
    }

    deinit { stop() }

    func start() async throws -> UInt16 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { completion in
                let started = lock.withLock {
                    guard case .idle = phase else { return false }
                    phase = .starting(completion)
                    listener.start(queue: queue)
                    return true
                }
                guard started else { return completion.resume(throwing: Failure.alreadyStarted) }
                queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                    guard let self, case .starting = self.lock.withLock({ self.phase }) else { return }
                    self.close(Failure.unavailable)
                }
            }
        } onCancel: { self.stop() }
    }

    private func ready() {
        guard let port = listener.port?.rawValue, port != 0 else { return close(Failure.unavailable) }
        let pending = lock.withLock { () -> CheckedContinuation<UInt16, Error>? in
            guard case .starting(let pending) = phase else { return nil }
            phase = .ready
            return pending
        }
        pending?.resume(returning: port)
    }

    func stop() { close(CancellationError()) }

    private func close(_ error: Error) {
        let closing = lock.withLock { () -> (Phase, [NWConnection]) in
            defer {
                phase = .stopped
                active.removeAll()
            }
            return (phase, Array(active.values))
        }
        if case .stopped = closing.0 { return }
        listener.cancel()
        for connection in closing.1 { connection.forceCancel() }
        if case .starting(let pending) = closing.0 { pending.resume(throwing: error) }
    }

    private func accept(_ connection: NWConnection) {
        let accepted = lock.withLock {
            guard case .ready = phase, active.count < 16 else { return false }
            active[ObjectIdentifier(connection)] = connection
            connection.start(queue: queue)
            return true
        }
        guard accepted else { return connection.cancel() }
        // One absolute deadline includes TLS, partial headers and writes.
        queue.asyncAfter(deadline: .now() + requestTimeout) { [weak self, weak connection] in
            guard let connection else { return }
            self?.finish(connection)
        }
        read(connection, buffer: ControlRequestBuffer())
    }

    private func finish(_ connection: NWConnection) {
        if lock.withLock({ active.removeValue(forKey: ObjectIdentifier(connection)) }) != nil {
            connection.cancel()
        }
    }

    private func isActive(_ connection: NWConnection) -> Bool {
        lock.withLock { active[ObjectIdentifier(connection)] != nil }
    }

    private func read(_ connection: NWConnection, buffer: ControlRequestBuffer) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: buffer.remaining) {
            [weak self, weak connection] data, _, end, error in
            guard let self, let connection, self.isActive(connection) else { return }
            guard error == nil, let data, !data.isEmpty else { return self.finish(connection) }
            do {
                guard let request = try buffer.append(data) else {
                    if end { return self.finish(connection) }
                    return self.read(connection, buffer: buffer)
                }
                var peer: Data?
                if self.secure {
                    guard let der = self.peerCertificate(connection), self.verify(der) else {
                        return self.finish(connection)
                    }
                    peer = der
                }
                guard self.isActive(connection) else { return }
                let body = try self.handle(request.path, request.query, peer)
                guard body.utf8.count <= 1024 * 1024 else { return self.finish(connection) }
                self.send(connection, status: "200 OK", body: body)
            } catch {
                self.send(connection, status: "400 Bad Request", body: "")
            }
        }
    }

    // Multiple handshakes can overlap. Read this connection's own TLS peer
    // and recheck authorisation in case it was revoked after the handshake.
    private func peerCertificate(_ connection: NWConnection) -> Data? {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition)
            as? NWProtocolTLS.Metadata else { return nil }
        var leaf: Data?
        let found = sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) {
            if leaf == nil { leaf = SecCertificateCopyData(sec_certificate_copy_ref($0).takeRetainedValue()) as Data }
        }
        return found ? leaf : nil
    }

    private func send(_ connection: NWConnection, status: String, body: String) {
        guard isActive(connection) else { return }
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/xml; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((header + body).utf8), completion: .contentProcessed {
            [weak self, weak connection] _ in
            guard let connection else { return }
            self?.finish(connection)
        })
    }
}

/// One bodyless GET per connection. Reject ambiguous request targets, repeated
/// keys and unsupported framing before a state-changing handler can see them.
final class ControlRequestBuffer {
    private enum Failure: Error { case malformed }
    private static let delimiter = Data("\r\n\r\n".utf8)
    private var bytes = Data()
    var remaining: Int { 16 * 1024 - bytes.count }

    func append(_ data: Data) throws -> (path: String, query: [String: String])? {
        guard data.count <= remaining else { throw Failure.malformed }
        let start = max(0, bytes.count - 3)
        bytes.append(data)
        guard let delimiter = bytes.range(of: Self.delimiter, in: start..<bytes.count) else {
            guard remaining > 0 else { throw Failure.malformed }
            return nil
        }
        guard delimiter.upperBound == bytes.endIndex,
              let headers = String(data: bytes[..<delimiter.lowerBound], encoding: .ascii)
        else { throw Failure.malformed }
        let lines = headers.components(separatedBy: "\r\n")
        guard lines.count <= 65, lines.allSatisfy({ $0.utf8.allSatisfy { (32...126).contains($0) } })
        else { throw Failure.malformed }
        let request = lines[0].components(separatedBy: " ")
        guard request.count == 3, request[0] == "GET", ["HTTP/1.1", "HTTP/1.0"].contains(request[2])
        else { throw Failure.malformed }
        var names = Set<String>()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw Failure.malformed }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
                  names.insert(name).inserted else { throw Failure.malformed }
            switch name {
            case "host" where value.isEmpty || value.contains(" "): throw Failure.malformed
            case "content-length" where value != "0": throw Failure.malformed
            case "transfer-encoding", "upgrade", "expect", "content-encoding": throw Failure.malformed
            default: break
            }
        }
        guard request[2] == "HTTP/1.0" || names.contains("host") else { throw Failure.malformed }

        let target = request[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard let path = target.first, path.hasPrefix("/"), path.count > 1,
              path.dropFirst().allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              !request[1].contains("#") else { throw Failure.malformed }
        var query: [String: String] = [:]
        if target.count == 2 {
            for item in target[1].split(separator: "&", omittingEmptySubsequences: false) {
                let fields = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard fields.count == 2, query.count < 64,
                      let name = fields[0].removingPercentEncoding, !name.isEmpty,
                      name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
                      let value = fields[1].removingPercentEncoding,
                      value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                      query.updateValue(value, forKey: name) == nil else { throw Failure.malformed }
            }
        }
        return (String(path), query)
    }
}
