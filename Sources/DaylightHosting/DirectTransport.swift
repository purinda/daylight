import CryptoKit
import Foundation
import Network
import Security
import os

/// Reliable control and unreliable media share one authenticated QUIC connection.
/// Neither endpoint's address is a credential. The caller verifies the
/// certificate digest in its paired peer's signed connection claim first.
final class DirectTransport: @unchecked Sendable {
    enum Failure: Error, Equatable {
        case endpoint, identity, authentication, preface, timeout, closed
    }

    static let maximumDatagramSize = 1152
    let connection: NWConnection

    private let group: NWConnectionGroup
    private let datagrams: NWConnection
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    private init(_ connection: NWConnection, datagrams: NWConnection, group: NWConnectionGroup) {
        self.group = group
        self.connection = connection
        self.datagrams = datagrams
    }

    private var ready: Bool {
        !stopped.withLock { $0 } && connection.state == .ready && datagrams.state == .ready
    }

    /// Completion means the stack consumed the packet. The peer may still lose it.
    func sendDatagram(_ data: Data, completion: @escaping @Sendable (NWError?) -> Void) {
        guard (1...Self.maximumDatagramSize).contains(data.count) else {
            return completion(.posix(.EMSGSIZE))
        }
        guard ready else { return completion(.posix(.ECANCELED)) }
        datagrams.send(content: data, completion: .contentProcessed(completion))
    }

    /// Deliver one whole packet. The consumer controls when to request the next one.
    func receiveDatagram(_ completion: @escaping @Sendable (Data?, NWError?) -> Void) {
        guard ready else { return completion(nil, .posix(.ECANCELED)) }
        datagrams.receiveMessage { [weak self] data, _, complete, error in
            if let error { return completion(nil, error) }
            guard self?.ready == true else { return completion(nil, .posix(.ECANCELED)) }
            guard complete, let data, (1...Self.maximumDatagramSize).contains(data.count) else {
                return completion(nil, .posix(.EMSGSIZE))
            }
            completion(data, nil)
        }
    }

    static func open(host: Bool, local: NWEndpoint, peer: NWEndpoint, identity: SecIdentity,
                     expectedPeerSHA256: Data, timeout: Duration) async throws -> DirectTransport {
        try Task.checkCancellation()
        guard timeout > .zero else { throw Failure.timeout }
        let setup = try Setup(host: host, local: local, peer: peer, identity: identity,
                              pin: expectedPeerSHA256)
        let transport = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                setup.queue.async { setup.start(timeout: timeout, continuation: continuation) }
            }
        } onCancel: {
            setup.queue.async { setup.finish(.failure(CancellationError())) }
        }
        try Task.checkCancellation()
        return transport
    }

    func stop() {
        guard stopped.withLock({ value in
            defer { value = true }
            return !value
        }) else { return }
        datagrams.forceCancel()
        connection.forceCancel()
        group.cancel()
    }

    deinit { stop() }

    /// Listener, TLS callbacks, preface and cancellation share this serial queue.
    private final class Setup: @unchecked Sendable {
        private final class ClientChallenge {
            var pinned = false
            var presented = false
        }

        private static let alpn = "daylight-direct/1"
        private static let hello = Data("DLDC1".utf8)
        private static let accepted = Data("DLDH1".utf8)
        let queue = DispatchQueue(label: "app.daylight.direct.open", qos: .userInitiated)
        private let host: Bool
        private let local: NWEndpoint
        private let peer: NWEndpoint
        private let pin: Data
        private let client = ClientChallenge()
        private let parameters: NWParameters
        private var group: NWConnectionGroup?
        private var listener: NWListener?
        private var opening = [NWConnection]()
        private var pending: NWConnection?
        private var datagrams: NWConnection?
        private var completion: CheckedContinuation<DirectTransport, Error>?
        private var finished = false

        init(host: Bool, local: NWEndpoint, peer: NWEndpoint, identity: SecIdentity, pin: Data) throws {
            guard case .hostPort(.ipv4, let localPort) = local, localPort != .any,
                  case .hostPort(.ipv4(let ip), let peerPort) = peer, peerPort != .any,
                  ip != .any, ip != .broadcast, !ip.isMulticast else { throw Failure.endpoint }
            guard pin.count == SHA256.byteCount, let own = sec_identity_create(identity) else {
                throw Failure.identity
            }
            self.host = host
            self.local = local
            self.peer = peer
            self.pin = pin
            let quic = NWProtocolQUIC.Options(alpn: [Self.alpn])
            quic.direction = .bidirectional
            // The outbound multiplex group reserves the first bidirectional
            // stream. Explicitly extract the next one for application control.
            quic.initialMaxStreamsBidirectional = 2
            quic.initialMaxStreamsUnidirectional = 0
            quic.maxDatagramFrameSize = 1200
            let tls = quic.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(tls, .TLSv13)
            sec_protocol_options_set_tls_resumption_enabled(tls, false)
            sec_protocol_options_set_tls_tickets_enabled(tls, false)
            sec_protocol_options_set_peer_authentication_required(tls, true)
            sec_protocol_options_set_verify_block(tls, { [client] _, peer, complete in
                let trust = sec_trust_copy_ref(peer).takeRetainedValue()
                SecTrustSetNetworkFetchAllowed(trust, false)
                let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
                client.pinned = chain?.first.map { Self.digest($0) } == pin
                complete(client.pinned)
            }, queue)
            if host {
                sec_protocol_options_set_local_identity(tls, own)
            } else {
                sec_protocol_options_set_challenge_block(tls, { [client] _, reply in
                    guard client.pinned else { return reply(nil) }
                    client.presented = true
                    reply(own)
                }, queue)
            }
            parameters = NWParameters(quic: quic)
            parameters.requiredLocalEndpoint = local
            parameters.preferNoProxies = true
            parameters.setPrivacyContext(.init(description: "app.daylight.direct"))
        }

        private static func digest(_ certificate: SecCertificate) -> Data {
            Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
        }

        private func matches(_ endpoint: NWEndpoint?, _ expected: NWEndpoint) -> Bool {
            guard case .hostPort(.ipv4(let ip), let port) = endpoint,
                  case .hostPort(.ipv4(let wanted), let wantedPort) = expected else { return false }
            return port == wantedPort && (wanted == .any || ip.rawValue == wanted.rawValue)
        }

        func start(timeout: Duration, continuation: CheckedContinuation<DirectTransport, Error>) {
            guard !finished else { return continuation.resume(throwing: CancellationError()) }
            completion = continuation
            let (seconds, fraction) = timeout.components
            let interval = Double(seconds) + Double(fraction) / 1e18
            queue.asyncAfter(deadline: .now() + interval) { [weak self] in
                self?.finish(.failure(Failure.timeout))
            }
            if !host {
                return connect(NWConnectionGroup(with: NWMultiplexGroup(to: peer), using: parameters))
            }
            do {
                let listener = try NWListener(using: parameters)
                self.listener = listener
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .failed(let error), .waiting(let error): self?.finish(.failure(error))
                    case .cancelled: self?.finish(.failure(Failure.closed))
                    default: break
                    }
                }
                listener.newConnectionGroupHandler = { [weak self] group in
                    guard let self, !self.finished, self.group == nil,
                          self.matches(group.descriptor.members.first, self.peer) else {
                        return group.cancel()
                    }
                    self.connect(group)
                }
                listener.start(queue: queue)
            } catch { finish(.failure(error)) }
        }

        private func connect(_ group: NWConnectionGroup) {
            self.group = group
            group.stateUpdateHandler = { [weak self] state in
                guard let self, !self.finished else { return }
                switch state {
                case .ready where !self.host && self.opening.isEmpty && self.pending == nil:
                    guard let stream = self.group?.extract() else { return self.finish(.failure(Failure.closed)) }
                    self.attach(stream)
                // Network.framework reports .waiting(.ENETDOWN) while an
                // incoming group completes TLS, even on a healthy path.
                case .failed(let error): self.finish(.failure(error))
                case .cancelled: self.finish(.failure(Failure.closed))
                default: break
                }
            }
            group.newConnectionHandler = { [weak self] stream in
                guard let self, self.host, !self.finished, self.pending == nil, self.opening.count < 2
                else { return stream.cancel() }
                self.attach(stream)
            }
            group.start(queue: queue)
        }

        private func attach(_ connection: NWConnection) {
            opening.append(connection)
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection, !self.finished else { return }
                switch state {
                case .ready: self.ready(connection)
                case .failed(let error), .waiting(let error): self.finish(.failure(error))
                case .cancelled: self.finish(.failure(Failure.closed))
                default: break
                }
            }
            connection.start(queue: queue)
        }

        private func ready(_ connection: NWConnection) {
            guard let index = opening.firstIndex(where: { $0 === connection }) else { return }
            guard matches(connection.currentPath?.localEndpoint, local),
                  matches(connection.currentPath?.remoteEndpoint, peer) else {
                return finish(.failure(Failure.endpoint))
            }
            guard host || client.presented,
                  let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
                  metadata.negotiatedALPN == Self.alpn,
                  !sec_protocol_metadata_get_early_data_accepted(metadata.securityProtocolMetadata) else {
                return finish(.failure(Failure.authentication))
            }
            var leaf: Data?
            let found = sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { item in
                if leaf == nil { leaf = Self.digest(sec_certificate_copy_ref(item).takeRetainedValue()) }
            }
            guard found, leaf == pin else { return finish(.failure(Failure.authentication)) }
            opening.remove(at: index)
            if datagrams !== connection {
                // Callbacks can arrive in either order. Never use the group's
                // implicit stream (0) as the application control stream (4).
                if host && metadata.streamIdentifier == 0 {
                    connection.stateUpdateHandler = nil
                    return connection.cancel()
                }
                guard metadata.streamIdentifier == 4, pending == nil else {
                    return finish(.failure(Failure.authentication))
                }
                pending = connection
                let options = NWProtocolQUIC.Options()
                options.isDatagram = true
                guard let flow = group?.extract(using: options) else { return finish(.failure(Failure.closed)) }
                datagrams = flow
                return attach(flow)
            }
            guard metadata.usableDatagramFrameSize >= DirectTransport.maximumDatagramSize else {
                return finish(.failure(Failure.endpoint))
            }
            // A remote QUIC stream becomes visible upon its first write.
            // Require a reply so a rejected client cannot return success.
            if host { receive(Self.hello) } else { send(Self.hello) }
        }

        private func send(_ bytes: Data) {
            pending?.send(content: bytes, completion: .contentProcessed { [weak self] error in
                guard let self, !self.finished else { return }
                if let error { return self.finish(.failure(error)) }
                if self.host { self.succeed() } else { self.receive(Self.accepted) }
            })
        }

        private func receive(_ expected: Data) {
            pending?.receive(minimumIncompleteLength: expected.count, maximumLength: expected.count) {
                [weak self] data, _, end, error in
                guard let self, !self.finished else { return }
                if let error { return self.finish(.failure(error)) }
                guard !end, data == expected else { return self.finish(.failure(Failure.preface)) }
                if self.host { self.send(Self.accepted) } else { self.succeed() }
            }
        }

        private func succeed() {
            guard let connection = pending, let group, let datagrams,
                  connection.state == .ready, datagrams.state == .ready else {
                return finish(.failure(Failure.closed))
            }
            connection.stateUpdateHandler = nil
            datagrams.stateUpdateHandler = nil
            pending = nil
            self.datagrams = nil
            self.group = nil
            finish(.success(DirectTransport(connection, datagrams: datagrams, group: group)))
        }

        func finish(_ result: Result<DirectTransport, Error>) {
            guard !finished else { return }
            finished = true
            listener?.cancel()
            opening.forEach { $0.forceCancel() }
            opening.removeAll()
            pending?.forceCancel()
            datagrams?.forceCancel()
            group?.cancel()
            completion?.resume(with: result)
            completion = nil
        }
    }
}
