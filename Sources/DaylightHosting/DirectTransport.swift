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
    #if DAYLIGHT_HOST_METRICS
    // Advertise the outer receive limit to the peer. Leave the application's
    // DATAGRAM frame negotiation and media packetizer unchanged.
    static func applyBenchmarkMTU(_ options: NWProtocolQUIC.Options, local: NWEndpoint, peer: NWEndpoint,
                                  environment: [String: String]) {
        guard environment["DAYLIGHT_BENCHMARK"] == "1", environment["DAYLIGHT_BENCHMARK_MTU"] == "1500",
              case .hostPort(.ipv4(.loopback), _) = local, case .hostPort(.ipv4(.loopback), _) = peer else { return }
        options.maxUDPPayloadSize = 1500 - 20 - 8
    }
    #endif
    /// Client streams: the multiplex group's own stream (0), control (4) and
    /// one more that a session may open (8). The host never opens streams.
    private static let implicitStream: UInt64 = 0
    private static let controlStream: UInt64 = 4
    private static let auxiliaryStream: UInt64 = 8
    let connection: NWConnection

    private let host: Bool
    private let group: NWConnectionGroup
    /// The group's own queue. Network.framework creates streams only there.
    private let queue: DispatchQueue
    private let datagrams: NWConnection
    #if DAYLIGHT_HOST_METRICS
    var benchmarkDatagramConnection: NWConnection { datagrams }
    #endif
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private let streams: Streams

    private init(_ connection: NWConnection, datagrams: NWConnection, group: NWConnectionGroup,
                 queue: DispatchQueue, host: Bool, streams: Streams) {
        self.group = group
        self.queue = queue
        self.connection = connection
        self.datagrams = datagrams
        self.host = host
        self.streams = streams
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

    /// - Parameter listening: host only. Called once, on the setup queue,
    ///   when the host is ready for its peer, with the port the peer must
    ///   connect to. With it, the host's local port may be `.any`, so the
    ///   system chooses a port for this attempt alone. The peer's port may
    ///   be `.any` too. The host then takes a connection from any port at the
    ///   peer's address, and one that fails, for example because it has
    ///   another certificate, leaves it waiting for the peer.
    static func open(host: Bool, local: NWEndpoint, peer: NWEndpoint, identity: SecIdentity,
                     expectedPeerSHA256: Data, timeout: Duration,
                     interface: NWInterface? = nil,
                     listening: (@Sendable (NWEndpoint.Port) -> Void)? = nil) async throws -> DirectTransport {
        try Task.checkCancellation()
        guard timeout > .zero else { throw Failure.timeout }
        let setup = try Setup(host: host, local: local, peer: peer, identity: identity,
                              pin: expectedPeerSHA256, interface: interface, listening: listening)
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

    /// Client only: open the one additional reliable stream, started on
    /// `queue`. It shares this connection's authentication. Once per
    /// connection: a caller cancelled before the open leaves the stream for a
    /// later call, but one cancelled while it opens ends that stream.
    func openStream(on queue: DispatchQueue, timeout: Duration = .seconds(5)) async throws -> NWConnection {
        guard !host, !stopped.withLock({ $0 }) else { throw Failure.closed }
        try Task.checkCancellation()
        let created = await withCheckedContinuation { continuation in
            self.queue.async { [group, streams] in continuation.resume(returning: streams.open(in: group)) }
        }
        guard let stream = created else { throw Failure.closed }
        let opened = try await Self.start(stream, on: queue, timeout: timeout)
        guard Self.identifier(of: opened) == Self.auxiliaryStream else {
            opened.forceCancel()
            throw Failure.authentication
        }
        return opened
    }

    /// True while a host's accept waits for the client's stream. Read only.
    var isAwaitingStream: Bool { streams.isWaiting }

    /// Host only: the one additional stream the peer opened, started on
    /// `queue`. A stream that arrives before this call waits for it. Without
    /// a timeout, waiting ends only when the transport stops or the caller is
    /// cancelled.
    func acceptStream(on queue: DispatchQueue, within timeout: Duration? = nil) async throws -> NWConnection {
        guard host, !stopped.withLock({ $0 }) else { throw Failure.closed }
        let deadline = timeout.map { ContinuousClock.now + $0 }
        while true {
            let remaining = deadline.map { ContinuousClock.now.duration(to: $0) }
            if let remaining, remaining <= .zero { throw Failure.timeout }
            // The waiter exists before its cancellation handler, so even a
            // cancellation that lands before it asks ends it, and only it.
            let waiter = streams.waiter()
            let stream = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    streams.next(waiter, timeout: remaining) { continuation.resume(with: $0) }
                }
            } onCancel: { [streams] in
                streams.cancel(waiter)
            }
            let opening = Duration.seconds(5)
            let accepted = try await Self.start(stream, on: queue, timeout: remaining.map { min($0, opening) } ?? opening)
            switch Self.identifier(of: accepted) {
            case Self.auxiliaryStream:
                guard streams.spend(accepted) else {
                    accepted.forceCancel()
                    throw Failure.closed
                }
                return accepted
            case Self.implicitStream:
                // Resetting the group's own stream would stop the client
                // opening any other. Keep it, unread, until the transport stops.
                streams.retain(accepted)
            default:
                accepted.forceCancel()
                throw Failure.authentication
            }
        }
    }

    private static func identifier(of stream: NWConnection) -> UInt64? {
        (stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata)?.streamIdentifier
    }

    /// Start a stream of this connection on `queue` and wait until it is ready.
    private static func start(_ stream: NWConnection, on queue: DispatchQueue,
                              timeout: Duration) async throws -> NWConnection {
        let once = OSAllocatedUnfairLock(initialState: false)
        let result: Result<NWConnection, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                @Sendable func finish(_ result: Result<NWConnection, Error>) {
                    guard once.withLock({ done in
                        defer { done = true }
                        return !done
                    }) else { return }
                    stream.stateUpdateHandler = nil
                    if case .failure = result { stream.forceCancel() }
                    continuation.resume(returning: result)
                }
                stream.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(.success(stream))
                    // A stream of a live connection can report .waiting while
                    // it opens. The timeout bounds it.
                    case .failed(let error): finish(.failure(error))
                    case .cancelled: finish(.failure(Failure.closed))
                    default: break
                    }
                }
                let (seconds, fraction) = timeout.components
                queue.asyncAfter(deadline: .now() + Double(seconds) + Double(fraction) / 1e18) {
                    finish(.failure(Failure.timeout))
                }
                stream.start(queue: queue)
            }
        } onCancel: {
            queue.async { stream.forceCancel() }
        }
        return try claim(result, of: stream)
    }

    /// What a start hands its caller once the stream has settled. A caller
    /// cancelled after the stream became ready, too late for the start's
    /// cancellation handler, gets CancellationError, and the stream is
    /// cancelled rather than left open with no owner. Internal so that tests
    /// can reach that window.
    static func claim(_ result: Result<NWConnection, Error>, of stream: NWConnection) throws -> NWConnection {
        do {
            try Task.checkCancellation()
        } catch {
            stream.forceCancel()
            throw error
        }
        return try result.get()
    }

    func stop() {
        guard stopped.withLock({ value in
            defer { value = true }
            return !value
        }) else { return }
        streams.close()
        datagrams.forceCancel()
        connection.forceCancel()
        group.cancel()
    }

    deinit { stop() }

    /// Streams after setup. A client opens one. A host takes the first two
    /// the peer opens, which can only be a late implicit stream and the
    /// additional one, and refuses the rest. Stopping the transport ends
    /// every stream, including the one handed out, so whatever uses it
    /// ends with the link even when the peer cannot say so.
    private final class Streams: @unchecked Sendable {
        typealias Completion = (Result<NWConnection, Error>) -> Void
        private struct State {
            var opened = false
            var arrivals = 0
            var arrived: [NWConnection] = []
            /// Waiters that have not asked yet, each with whether it was
            /// cancelled meanwhile.
            var unasked: [UInt64: Bool] = [:]
            var waiting: (id: UInt64, completion: Completion)?
            var waits: UInt64 = 0
            var retained: [NWConnection]
            var issued: NWConnection?
            var spent = false
            var closed = false
        }
        private let state: OSAllocatedUnfairLock<State>

        init(retaining: [NWConnection]) {
            state = OSAllocatedUnfairLock(initialState: State(retained: retaining))
        }

        var isWaiting: Bool { state.withLock { $0.waiting != nil } }

        func open(in group: NWConnectionGroup) -> NWConnection? {
            state.withLock { state in
                guard !state.closed, !state.opened else { return nil }
                state.opened = true
                state.issued = group.extract()
                return state.issued
            }
        }

        func arrived(_ stream: NWConnection) {
            let (waiting, refused): (Completion?, Bool) = state.withLock { state in
                guard !state.closed, state.arrivals < 2 else { return (nil, true) }
                state.arrivals += 1
                if state.spent {
                    state.retained.append(stream)
                    return (nil, false)
                }
                if let waiting = state.waiting {
                    state.waiting = nil
                    return (waiting.completion, false)
                }
                state.arrived.append(stream)
                return (nil, false)
            }
            if let waiting { waiting(.success(stream)) } else if refused { stream.cancel() }
        }

        /// The additional stream is taken. A later arrival can only be a late
        /// implicit stream, so keep it unread. False once the transport stopped.
        func spend(_ stream: NWConnection) -> Bool {
            state.withLock { state in
                guard !state.closed else { return false }
                state.spent = true
                state.issued = stream
                state.retained += state.arrived
                state.arrived.removeAll()
                return true
            }
        }

        /// Name a waiter before anything can cancel it.
        func waiter() -> UInt64 {
            state.withLock { state in
                state.waits += 1
                state.unasked[state.waits] = false
                return state.waits
            }
        }

        /// One waiter at a time takes the next stream. A waiter cancelled
        /// before it asks takes none.
        func next(_ waiter: UInt64, timeout: Duration?, _ completion: @escaping Completion) {
            let (stream, failure): (NWConnection?, Error?) = state.withLock { state in
                if state.unasked.removeValue(forKey: waiter) == true { return (nil, CancellationError()) }
                guard !state.closed, !state.spent, state.waiting == nil else { return (nil, Failure.closed) }
                if !state.arrived.isEmpty { return (state.arrived.removeFirst(), nil) }
                state.waiting = (waiter, completion)
                return (nil, nil)
            }
            if let stream { return completion(.success(stream)) }
            if let failure { return completion(.failure(failure)) }
            guard let timeout else { return }
            let (seconds, fraction) = timeout.components
            DispatchQueue.global().asyncAfter(deadline: .now() + Double(seconds) + Double(fraction) / 1e18) {
                [weak self] in self?.resolve(waiter, Failure.timeout)
            }
        }

        /// End this waiter alone, whether it waits already or has yet to ask.
        func cancel(_ waiter: UInt64) {
            let asked = state.withLock { state in
                guard state.unasked[waiter] != nil else { return true }
                state.unasked[waiter] = true
                return false
            }
            if asked { resolve(waiter, CancellationError()) }
        }

        func retain(_ stream: NWConnection) {
            let closed = state.withLock { state in
                if !state.closed { state.retained.append(stream) }
                return state.closed
            }
            if closed { stream.forceCancel() }
        }

        func close() {
            let (streams, waiting): ([NWConnection], Completion?) = state.withLock { state in
                state.closed = true
                defer {
                    state.arrived.removeAll()
                    state.retained.removeAll()
                    state.issued = nil
                    state.waiting = nil
                }
                return (state.arrived + state.retained + [state.issued].compactMap { $0 }, state.waiting?.completion)
            }
            streams.forEach { $0.forceCancel() }
            waiting?(.failure(Failure.closed))
        }

        private func resolve(_ id: UInt64, _ error: Error) {
            let waiting: Completion? = state.withLock { state in
                guard let waiting = state.waiting, waiting.id == id else { return nil }
                state.waiting = nil
                return waiting.completion
            }
            waiting?(.failure(error))
        }
    }

    /// One connection on its way to becoming the transport. A host may have
    /// several, and dropping one leaves the others alone.
    private final class Candidate {
        let group: NWConnectionGroup
        var opening = [NWConnection]()
        /// Streams the peer opened during setup, and its group's own stream.
        var received = 0
        var implicit = [NWConnection]()
        var control: NWConnection?
        var datagrams: NWConnection?

        init(_ group: NWConnectionGroup) { self.group = group }

        func cancel() {
            (opening + implicit).forEach { $0.forceCancel() }
            opening.removeAll()
            implicit.removeAll()
            control?.forceCancel()
            datagrams?.forceCancel()
            group.cancel()
        }
    }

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
        /// Where the peer's connection must arrive. A host listening on any
        /// port learns its port when the listener is ready.
        private var local: NWEndpoint
        private let peer: NWEndpoint
        private let pin: Data
        private let listening: (@Sendable (NWEndpoint.Port) -> Void)?
        private var announced = false
        private let client = ClientChallenge()
        private let parameters: NWParameters
        private var listener: NWListener?
        /// The client's own connection, or those a host has yet to prove,
        /// oldest first.
        private var candidates = [Candidate]()
        /// A host for any port of its peer's address outlasts a connection
        /// that fails, because anyone at that address can start one.
        private let outlastsFailures: Bool
        /// Enough that a stranger holding connections open can't keep the
        /// peer out: a new one replaces the oldest.
        private static let maximumCandidates = 8
        private var completion: CheckedContinuation<DirectTransport, Error>?
        private var finished = false

        init(host: Bool, local: NWEndpoint, peer: NWEndpoint, identity: SecIdentity, pin: Data,
             interface: NWInterface?, listening: (@Sendable (NWEndpoint.Port) -> Void)?) throws {
            // Only a host that reports its port may let the system choose it.
            guard case .hostPort(.ipv4, let localPort) = local, host || listening == nil,
                  localPort != .any || listening != nil,
                  case .hostPort(.ipv4(let ip), let peerPort) = peer, peerPort != .any || listening != nil,
                  ip != .any, ip != .broadcast, !ip.isMulticast else { throw Failure.endpoint }
            guard pin.count == SHA256.byteCount, let own = sec_identity_create(identity) else {
                throw Failure.identity
            }
            self.host = host
            self.local = local
            self.peer = peer
            self.pin = pin
            self.listening = listening
            outlastsFailures = peerPort == .any
            let quic = NWProtocolQUIC.Options(alpn: [Self.alpn])
            quic.direction = .bidirectional
            // The outbound multiplex group reserves the first bidirectional
            // stream. Explicitly extract the next one for application control,
            // and allow one more for the session's own reliable data.
            quic.initialMaxStreamsBidirectional = 3
            quic.initialMaxStreamsUnidirectional = 0
            quic.maxDatagramFrameSize = 1200
            #if DAYLIGHT_HOST_METRICS
            DirectTransport.applyBenchmarkMTU(quic, local: local, peer: peer, environment: ProcessInfo.processInfo.environment)
            #endif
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
            parameters.requiredInterface = interface
            parameters.preferNoProxies = true
            parameters.setPrivacyContext(.init(description: "app.daylight.direct"))
        }

        private static func digest(_ certificate: SecCertificate) -> Data {
            Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
        }

        /// `.any` in the expected address or port matches every one.
        private func matches(_ endpoint: NWEndpoint?, _ expected: NWEndpoint) -> Bool {
            guard case .hostPort(.ipv4(let ip), let port) = endpoint,
                  case .hostPort(.ipv4(let wanted), let wantedPort) = expected else { return false }
            return (wantedPort == .any || port == wantedPort) && (wanted == .any || ip.rawValue == wanted.rawValue)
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
                    case .ready: self?.listened()
                    case .failed(let error), .waiting(let error): self?.finish(.failure(error))
                    case .cancelled: self?.finish(.failure(Failure.closed))
                    default: break
                    }
                }
                listener.newConnectionGroupHandler = { [weak self] group in
                    guard let self, !self.finished, self.outlastsFailures || self.candidates.isEmpty,
                          self.matches(group.descriptor.members.first, self.peer) else {
                        return group.cancel()
                    }
                    if self.candidates.count == Self.maximumCandidates { self.candidates.removeFirst().cancel() }
                    self.connect(group)
                }
                listener.start(queue: queue)
            } catch { finish(.failure(error)) }
        }

        /// The host's listener is ready. A host on any port takes the port it
        /// was given as the one connections must arrive on, and the caller
        /// learns the port once.
        private func listened() {
            guard !finished, !announced, case .hostPort(let address, let configured) = local else { return }
            announced = true
            if configured == .any {
                guard let port = listener?.port, port != .any else { return finish(.failure(Failure.endpoint)) }
                local = .hostPort(host: address, port: port)
            }
            if case .hostPort(_, let port) = local { listening?(port) }
        }

        /// Callbacks hold their candidate weakly, because it owns whatever
        /// they come from. Once it is dropped, they do nothing.
        private func connect(_ group: NWConnectionGroup) {
            let candidate = Candidate(group)
            candidates.append(candidate)
            group.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.isOpening(candidate) else { return }
                switch state {
                case .ready where !self.host && candidate.opening.isEmpty && candidate.control == nil:
                    guard let stream = candidate.group.extract() else { return self.fail(candidate, Failure.closed) }
                    self.attach(stream, to: candidate)
                // Network.framework reports .waiting(.ENETDOWN) while an
                // incoming group completes TLS, even on a healthy path.
                case .failed(let error): self.fail(candidate, error)
                case .cancelled: self.fail(candidate, Failure.closed)
                default: break
                }
            }
            group.newConnectionHandler = { [weak self, weak candidate] stream in
                // The client's group stream and control stream, in either order.
                guard let self, let candidate, self.host, self.isOpening(candidate), candidate.received < 2 else {
                    return stream.cancel()
                }
                candidate.received += 1
                self.attach(stream, to: candidate)
            }
            group.start(queue: queue)
        }

        private func isOpening(_ candidate: Candidate) -> Bool {
            !finished && candidates.contains { $0 === candidate }
        }

        /// This connection can't become the transport. Unless the host waits
        /// for another, neither can anything else.
        private func fail(_ candidate: Candidate, _ error: Error) {
            guard isOpening(candidate) else { return }
            guard outlastsFailures else { return finish(.failure(error)) }
            candidates.removeAll { $0 === candidate }
            candidate.cancel()
        }

        private func attach(_ connection: NWConnection, to candidate: Candidate) {
            candidate.opening.append(connection)
            connection.stateUpdateHandler = { [weak self, weak candidate, weak connection] state in
                guard let self, let candidate, let connection, self.isOpening(candidate) else { return }
                switch state {
                case .ready: self.ready(connection, of: candidate)
                case .failed(let error), .waiting(let error): self.fail(candidate, error)
                case .cancelled: self.fail(candidate, Failure.closed)
                default: break
                }
            }
            connection.start(queue: queue)
        }

        private func ready(_ connection: NWConnection, of candidate: Candidate) {
            guard let index = candidate.opening.firstIndex(where: { $0 === connection }) else { return }
            guard matches(connection.currentPath?.localEndpoint, local),
                  matches(connection.currentPath?.remoteEndpoint, peer) else {
                return fail(candidate, Failure.endpoint)
            }
            guard host || client.presented,
                  let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
                  metadata.negotiatedALPN == Self.alpn,
                  !sec_protocol_metadata_get_early_data_accepted(metadata.securityProtocolMetadata) else {
                return fail(candidate, Failure.authentication)
            }
            var leaf: Data?
            let found = sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { item in
                if leaf == nil { leaf = Self.digest(sec_certificate_copy_ref(item).takeRetainedValue()) }
            }
            guard found, leaf == pin else { return fail(candidate, Failure.authentication) }
            candidate.opening.remove(at: index)
            if candidate.datagrams !== connection {
                // Callbacks can arrive in either order. Never use the group's
                // implicit stream (0) as the application control stream (4),
                // and never reset it: the client could open no other stream.
                if host && metadata.streamIdentifier == DirectTransport.implicitStream {
                    connection.stateUpdateHandler = nil
                    candidate.implicit.append(connection)
                    return
                }
                guard metadata.streamIdentifier == DirectTransport.controlStream, candidate.control == nil else {
                    return fail(candidate, Failure.authentication)
                }
                candidate.control = connection
                let options = NWProtocolQUIC.Options()
                options.isDatagram = true
                guard let flow = candidate.group.extract(using: options) else {
                    return fail(candidate, Failure.closed)
                }
                candidate.datagrams = flow
                return attach(flow, to: candidate)
            }
            guard metadata.usableDatagramFrameSize >= DirectTransport.maximumDatagramSize else {
                return fail(candidate, Failure.endpoint)
            }
            // A remote QUIC stream becomes visible upon its first write.
            // Require a reply so a rejected client cannot return success.
            if host { receive(Self.hello, from: candidate) } else { send(Self.hello, to: candidate) }
        }

        private func send(_ bytes: Data, to candidate: Candidate) {
            candidate.control?.send(content: bytes, completion: .contentProcessed { [weak self, weak candidate] error in
                guard let self, let candidate, self.isOpening(candidate) else { return }
                if let error { return self.fail(candidate, error) }
                if self.host { self.succeed(candidate) } else { self.receive(Self.accepted, from: candidate) }
            })
        }

        private func receive(_ expected: Data, from candidate: Candidate) {
            candidate.control?.receive(minimumIncompleteLength: expected.count, maximumLength: expected.count) {
                [weak self, weak candidate] data, _, end, error in
                guard let self, let candidate, self.isOpening(candidate) else { return }
                if let error { return self.fail(candidate, error) }
                guard !end, data == expected else { return self.fail(candidate, Failure.preface) }
                if self.host { self.send(Self.accepted, to: candidate) } else { self.succeed(candidate) }
            }
        }

        private func succeed(_ candidate: Candidate) {
            guard let connection = candidate.control, let datagrams = candidate.datagrams,
                  connection.state == .ready, datagrams.state == .ready else {
                return fail(candidate, Failure.closed)
            }
            connection.stateUpdateHandler = nil
            datagrams.stateUpdateHandler = nil
            // The transport keeps the group's own stream, even one still opening.
            candidate.opening.forEach { $0.stateUpdateHandler = nil }
            let streams = Streams(retaining: candidate.implicit + candidate.opening)
            // Setup no longer owns the group. Only a host takes a peer's stream.
            let group = candidate.group
            group.newConnectionHandler = { [host] stream in
                if host { streams.arrived(stream) } else { stream.cancel() }
            }
            candidates.removeAll { $0 === candidate }
            finish(.success(DirectTransport(connection, datagrams: datagrams, group: group, queue: queue,
                                            host: host, streams: streams)))
        }

        func finish(_ result: Result<DirectTransport, Error>) {
            guard !finished else { return }
            finished = true
            listener?.cancel()
            candidates.forEach { $0.cancel() }
            candidates.removeAll()
            completion?.resume(with: result)
            completion = nil
        }
    }
}
