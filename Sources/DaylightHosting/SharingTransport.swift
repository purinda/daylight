import DaylightHosts
import Foundation
import Network
import Security

enum SharingTransportError: Error, Equatable {
    case identity, connection, unavailable, timeout, network(POSIXErrorCode), tls(OSStatus)

    init(_ error: NWError) {
        switch error {
        case .posix(let code): self = .network(code)
        case .tls(let status): self = .tls(status)
        default: self = .connection
        }
    }
}

/// Use a dedicated TLS protocol so a paired control socket cannot accidentally
/// be used for sharing. Both sides authenticate against the paired leaf DER.
private enum SharingTLS {
    static let name = "daylight-sharing/1"

    static func options(queue: DispatchQueue, verify: @escaping (Data) -> Bool) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_add_tls_application_protocol(options, name)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_verify_block(options, { _, peer, complete in
            let trust = sec_trust_copy_ref(peer).takeRetainedValue()
            SecTrustSetNetworkFetchAllowed(trust, false)
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
            guard let leaf = chain?.first else { return complete(false) }
            complete(verify(SecCertificateCopyData(leaf) as Data))
        }, queue)
        return tls
    }

    private static func negotiated(_ metadata: sec_protocol_metadata_t) -> Bool {
        // Xcode 15 and early Xcode 16 SDKs expose only the borrowed string.
        #if compiler(>=6.2)
        if #available(macOS 15.5, *) {
            guard let value = sec_protocol_metadata_copy_negotiated_protocol(metadata) else { return false }
            defer { free(UnsafeMutableRawPointer(mutating: value)) }
            return String(cString: value) == name
        }
        #endif
        guard let value = sec_protocol_metadata_get_negotiated_protocol(metadata) else { return false }
        return String(cString: value) == name
    }

    static func peer(_ connection: NWConnection) -> Data? {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
              negotiated(tls.securityProtocolMetadata) else { return nil }
        var der: Data?
        let found = sec_protocol_metadata_access_peer_certificate_chain(tls.securityProtocolMetadata) { item in
            if der == nil { der = SecCertificateCopyData(sec_certificate_copy_ref(item).takeRetainedValue()) as Data }
        }
        return found ? der : nil
    }
}

/// A single ephemeral sharing listener. The application must still validate
/// the stream-specific ticket before accepting any sharing operation.
final class SharingListener: @unchecked Sendable {
    private let queue: DispatchQueue
    private let listener: NWListener
    private let verify: (Data) -> Bool
    private let accept: (Data, SharingPipe) -> Void

    // Never wait on the owner queue from stop(). The lock guards admission
    // and ownership only. All application callbacks run outside the lock.
    private let lock = NSLock()
    private enum Phase { case idle, starting((Result<UInt16, Error>) -> Void), listening, stopped }
    private var phase = Phase.idle
    private var pipes: [ObjectIdentifier: SharingPipe] = [:]

    init(queue: DispatchQueue, network: HostNetwork = .init(), source: HostSource = .loopback,
         identity: SecIdentity, verify: @escaping (Data) -> Bool,
         accept: @escaping (Data, SharingPipe) -> Void) throws {
        self.queue = queue
        self.verify = verify
        self.accept = accept
        guard let local = sec_identity_create(identity) else { throw SharingTransportError.identity }
        let tls = SharingTLS.options(queue: queue, verify: verify)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local)
        listener = try network.listener(.sharing, tls: tls)
        network.configure(listener, retired: { [weak self] in self?.retired ?? true }, ready: { [weak self] in
            self?.ready()
        }, ended: { [weak self] _ in self?.stop() }, accept: { [weak self] connection, remote in
            guard let self, source == remote else { return connection.cancel() }
            self.admit(connection)
        })
    }

    deinit { stop() }

    private var retired: Bool {
        lock.withLock {
            if case .stopped = phase { return true }
            return false
        }
    }

    func start() async throws -> UInt16 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                start { continuation.resume(with: $0) }
            }
        } onCancel: { self.stop() }
    }

    /// Resolve on the same queue as ticket creation, cancellation and TLS.
    func start(completion: @escaping (Result<UInt16, Error>) -> Void) {
        let started = lock.withLock {
            guard case .idle = phase else { return false }
            phase = .starting(completion)
            listener.start(queue: queue)
            return true
        }
        guard started else {
            return queue.async { completion(.failure(SharingTransportError.unavailable)) }
        }
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, case .starting = self.lock.withLock({ self.phase }) else { return }
            self.stop()
        }
    }

    private func ready() {
        guard let port = listener.port?.rawValue, port != 0 else { return stop() }
        let completion = lock.withLock { () -> ((Result<UInt16, Error>) -> Void)? in
            guard case .starting(let pending) = phase else { return nil }
            phase = .listening
            return pending
        }
        completion?(.success(port))
    }

    private func admit(_ connection: NWConnection) {
        let pipe = SharingPipe(connection: connection, queue: queue)
        let id = ObjectIdentifier(pipe)
        let admitted = lock.withLock {
            guard case .listening = phase, pipes.count < 8 else { return false }
            pipes[id] = pipe
            return true
        }
        guard admitted else { return pipe.stop() }
        pipe.open(ready: { [weak self, weak pipe] result in
            guard let self, let pipe, case .success(let der) = result, self.verify(der),
                  self.lock.withLock({ self.pipes[id] === pipe }) else {
                pipe?.stop()
                return
            }
            self.accept(der, pipe)
        }, ended: { [weak self] in
            guard let self else { return }
            _ = self.lock.withLock { self.pipes.removeValue(forKey: id) }
        })
    }

    /// On a successful binding, the session takes ownership of its pipe.
    /// Retire the listening socket and every other pending connection.
    func stop(keeping active: SharingPipe? = nil) {
        let closing = lock.withLock { () -> (Phase, [SharingPipe]) in
            defer {
                phase = .stopped
                pipes.removeAll()
            }
            return (phase, Array(pipes.values))
        }
        if case .stopped = closing.0 { return }
        listener.cancel()
        for pipe in closing.1 where pipe !== active { pipe.stop() }
        if case .starting(let pending) = closing.0 {
            queue.async { pending(.failure(CancellationError())) }
        }
    }
}

/// One ordered, full-duplex stream. Each direction allows one outstanding
/// operation. Delivery callbacks run exactly once on the supplied serial queue.
protocol SharingChannel: AnyObject, Sendable {
    var isReady: Bool { get }
    func send(_ frame: Data, completion: @escaping (Bool) -> Void)
    func receive(_ completion: @escaping (Data?) -> Void)
    func stop()
}

final class SharingPipe: SharingChannel, @unchecked Sendable {
    static let maximumFrame = 65_558
    private let connection: NWConnection
    private let queue: DispatchQueue

    private let lock = NSLock()
    fileprivate typealias OpenCompletion = (Result<Data, Error>) -> Void
    private enum Phase { case idle, opening(OpenCompletion), ready, stopped }
    private var phase = Phase.idle
    private var ended: (() -> Void)?
    private var sending: ((Bool) -> Void)?
    private var receiving: ((Data?) -> Void)?

    fileprivate init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    deinit { stop() }

    /// A ready stream inside a direct transport, which authenticated both
    /// paired certificates before the stream existed. It must already run on
    /// `queue`. Framing, limits and failure handling match the TLS pipe.
    static func established(_ connection: NWConnection, queue: DispatchQueue) -> SharingPipe {
        let pipe = SharingPipe(connection: connection, queue: queue)
        pipe.lock.withLock {
            pipe.phase = .ready
            connection.stateUpdateHandler = { [weak pipe] state in
                switch state {
                case .failed, .cancelled: pipe?.stop()
                default: break
                }
            }
        }
        return pipe
    }

    static func connect(queue: DispatchQueue, address destination: DaylightIPv4, port: UInt16,
                        identity: SecIdentity, serverDER: Data,
                        connector: TCPConnector = .system) async throws -> SharingPipe {
        do {
            return try await connector.open(timeout: 5) { deadline, parameters in
                try await openClient(queue: queue, address: destination, port: port, identity: identity,
                                     serverDER: serverDER, deadline: deadline, parameters: parameters)
            }
        } catch is TCPConnector.SourcePortConflict {
            throw SharingTransportError.network(.EADDRINUSE)
        }
    }

    private static func openClient(queue: DispatchQueue, address destination: DaylightIPv4, port: UInt16,
                                   identity: SecIdentity, serverDER: Data, deadline: DispatchTime,
                                   parameters: TCPConnector.Parameters) async throws -> SharingPipe {
        guard port > 0, let port = NWEndpoint.Port(rawValue: port),
              let local = sec_identity_create(identity), !serverDER.isEmpty else {
            throw SharingTransportError.identity
        }
        // These TLS callbacks and open completion all use the same serial queue.
        // Present our identity only to the pinned server.
        var pinned = false, presented = false
        let tls = SharingTLS.options(queue: queue) { der in
            pinned = der == serverDER
            return pinned
        }
        sec_protocol_options_set_challenge_block(tls.securityProtocolOptions, { _, reply in
            guard pinned else { return reply(nil) }
            presented = true
            reply(local)
        }, queue)
        let connection = NWConnection(host: .ipv4(destination.address), port: port, using: parameters(tls))
        let pipe = SharingPipe(connection: connection, queue: queue)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pipe.open(deadline: deadline, ready: { result in
                    switch result {
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    case .success(let der) where pinned && presented && der == serverDER:
                        continuation.resume(returning: pipe)
                    case .success:
                        pipe.stop()
                        continuation.resume(throwing: SharingTransportError.connection)
                    }
                }, ended: nil)
            }
        } onCancel: { pipe.stop(openingError: CancellationError()) }
    }

    fileprivate func open(deadline: DispatchTime = .now() + 5, ready: @escaping OpenCompletion,
                          ended: (() -> Void)?) {
        guard DispatchTime.now() < deadline else {
            return queue.async { ready(.failure(SharingTransportError.timeout)) }
        }
        let started = lock.withLock {
            guard case .idle = phase else { return false }
            phase = .opening(ready)
            self.ended = ended
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.connected()
                case .failed(let error), .waiting(let error):
                    guard let self else { return }
                    if let conflict = TCPConnector.SourcePortConflict(state),
                       self.connection.currentPath?.unsatisfiedReason != .localNetworkDenied {
                        self.stop(openingError: conflict)
                    } else {
                        self.stop(openingError: SharingTransportError(error))
                    }
                case .cancelled: self?.stop()
                default: break
                }
            }
            connection.start(queue: queue)
            return true
        }
        guard started else { return queue.async { ready(.failure(SharingTransportError.connection)) } }
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, case .opening = self.lock.withLock({ self.phase }) else { return }
            self.stop(openingError: SharingTransportError.timeout)
        }
    }

    private func connected() {
        guard let der = SharingTLS.peer(connection) else { return stop() }
        let ready = lock.withLock { () -> OpenCompletion? in
            guard case .opening(let pending) = phase else { return nil }
            phase = .ready
            return pending
        }
        ready?(.success(der))
    }

    var isReady: Bool {
        lock.withLock {
            guard case .ready = phase, case .ready = connection.state else { return false }
            return true
        }
    }

    func send(_ frame: Data, completion: @escaping (Bool) -> Void) {
        send(frame, using: HostNetwork.write, completion: completion)
    }

    func send(_ frame: Data, using write: HostNetwork.Write, completion: @escaping (Bool) -> Void) {
        guard (1...Self.maximumFrame).contains(frame.count) else {
            stop()
            return queue.async { completion(false) }
        }
        let admitted = lock.withLock {
            guard case .ready = phase, sending == nil else { return false }
            sending = completion
            return true
        }
        guard admitted else { return queue.async { completion(false) } }
        var message = withUnsafeBytes(of: UInt32(frame.count).bigEndian) { Data($0) }
        message.append(frame)
        write(connection, message) { [weak self] delivered in
            guard let self else { return }
            guard delivered else { return self.stop() }
            let done = self.lock.withLock {
                defer { self.sending = nil }
                return self.sending
            }
            done?(true)
        }
    }

    func receive(_ completion: @escaping (Data?) -> Void) {
        let admitted = lock.withLock {
            guard case .ready = phase, receiving == nil else { return false }
            receiving = completion
            return true
        }
        guard admitted else { return queue.async { completion(nil) } }
        read(4, header: true)
    }

    // Network.framework returns the requested byte count or a partial read
    // on EOF/error. Read the prefix first so an oversized body is never buffered.
    private func read(_ count: Int, header: Bool) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) {
            [weak self] bytes, _, end, error in
            guard let self else { return }
            guard error == nil, let bytes, bytes.count == count else { return self.stop() }
            if header {
                let length = bytes.reduce(0) { $0 << 8 | Int($1) }
                guard !end, (1...Self.maximumFrame).contains(length) else { return self.stop() }
                self.read(length, header: false)
            } else {
                let done = self.lock.withLock {
                    defer { self.receiving = nil }
                    return self.receiving
                }
                done?(bytes)
                if end { self.stop() }
            }
        }
    }

    func stop() { stop(openingError: SharingTransportError.connection) }

    /// Only an opening socket can report a setup failure to the connector.
    /// Once ready, any loss ends the channel without replaying a ticket.
    private func stop(openingError: Error) {
        let closing = lock.withLock {
            defer {
                phase = .stopped
                sending = nil
                receiving = nil
                ended = nil
            }
            return (phase, sending, receiving, ended)
        }
        if case .stopped = closing.0 { return }
        connection.forceCancel()
        queue.async {
            if case .opening(let ready) = closing.0 { ready(.failure(openingError)) }
            closing.1?(false)
            closing.2?(nil)
            closing.3?()
        }
    }
}
