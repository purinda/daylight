import CryptoKit
import Foundation
import Network
import Security

/// One authenticated, reliable stream on the UDP endpoint used for discovery.
/// Neither endpoint's address is a credential. The caller verifies the
/// certificate digest in its paired peer's signed connection claim first.
final class DirectTransport: @unchecked Sendable {
    enum Failure: Error, Equatable {
        case endpoint, identity, authentication, preface, timeout, closed
    }

    let connection: NWConnection

    private let group: NWConnectionGroup?

    private init(_ connection: NWConnection, group: NWConnectionGroup?) {
        self.group = group
        self.connection = connection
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
        connection.forceCancel()
        group?.cancel()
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
        private var pending: NWConnection?
        private var completion: CheckedContinuation<DirectTransport, Error>?
        private var finished = false
        private var exchanging = false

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
            quic.initialMaxStreamsBidirectional = 1
            quic.initialMaxStreamsUnidirectional = 0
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
            if !host { return attach(NWConnection(to: peer, using: parameters)) }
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

        // A plain listener creates a server-initiated stream. Accept the
        // multiplex group instead so we get the client's first stream.
        private func connect(_ group: NWConnectionGroup) {
            self.group = group
            group.stateUpdateHandler = { [weak self] state in
                guard let self, !self.finished else { return }
                switch state {
                // Network.framework reports .waiting(.ENETDOWN) while an
                // incoming group completes TLS, even on a healthy path.
                case .failed(let error): self.finish(.failure(error))
                case .cancelled: self.finish(.failure(Failure.closed))
                default: break
                }
            }
            group.newConnectionHandler = { [weak self] stream in
                guard let self, self.host, !self.finished, self.pending == nil else { return stream.cancel() }
                self.attach(stream)
            }
            group.start(queue: queue)
        }

        private func attach(_ connection: NWConnection) {
            pending = connection
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.finished else { return }
                switch state {
                case .ready: self.ready()
                case .failed(let error), .waiting(let error): self.finish(.failure(error))
                case .cancelled: self.finish(.failure(Failure.closed))
                default: break
                }
            }
            connection.start(queue: queue)
        }

        private func ready() {
            guard !exchanging, let connection = pending else { return }
            guard matches(connection.currentPath?.localEndpoint, local),
                  matches(connection.currentPath?.remoteEndpoint, peer) else {
                return finish(.failure(Failure.endpoint))
            }
            guard host || client.presented,
                  let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
                  metadata.negotiatedALPN == Self.alpn, metadata.streamIdentifier == 0,
                  !sec_protocol_metadata_get_early_data_accepted(metadata.securityProtocolMetadata) else {
                return finish(.failure(Failure.authentication))
            }
            var leaf: Data?
            let found = sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { item in
                if leaf == nil { leaf = Self.digest(sec_certificate_copy_ref(item).takeRetainedValue()) }
            }
            guard found, leaf == pin else { return finish(.failure(Failure.authentication)) }
            exchanging = true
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
            guard let connection = pending else { return }
            connection.stateUpdateHandler = nil
            pending = nil
            let group = self.group
            self.group = nil
            finish(.success(DirectTransport(connection, group: group)))
        }

        func finish(_ result: Result<DirectTransport, Error>) {
            guard !finished else { return }
            finished = true
            listener?.cancel()
            pending?.forceCancel()
            group?.cancel()
            completion?.resume(with: result)
            completion = nil
        }
    }
}
