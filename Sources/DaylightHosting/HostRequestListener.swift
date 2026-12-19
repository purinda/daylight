import Foundation
import Network

/// One bounded exchange per TCP connection on this Mac. Readers run on the
/// serial owner queue. Returning nil asks for more bytes, throwing closes the
/// connection, and returning a reply completes one exchange.
final class HostRequestListener: @unchecked Sendable {
    enum Reply {
        case immediate(Data, undelivered: (() -> Void)? = nil)
        case deferred(start: (@escaping (Data?) -> Void) -> Void, cancel: () -> Void)
    }
    typealias Read = (Data, NWConnection) throws -> Reply?
    private enum Failure: Error { case unavailable, alreadyStarted }
    private enum Phase {
        case idle, starting(CheckedContinuation<UInt16, Error>), ready, stopped
    }

    private let queue: DispatchQueue
    private let listener: NWListener
    private let write: HostNetwork.Write
    private let maximumBytes: Int
    private let makeReader: (HostSource) -> Read?
    private let requestTimeout: DispatchTimeInterval

    // Stop can arrive from app termination or task cancellation. Never wait
    // for the callback queue, or invoke a handler while holding this lock.
    private let lock = NSLock()
    private var phase = Phase.idle
    private var active: [ObjectIdentifier: Exchange] = [:]

    // Register rollback under the lifecycle lock before writing a response.
    // Only one exchange at a time can wait for local approval, but a launch
    // or resume reply can be in flight independently of that approval.
    private final class Exchange: @unchecked Sendable {
        let connection: NWConnection
        var undelivered: (() -> Void)?
        var sending = false // owner queue only

        init(_ connection: NWConnection) { self.connection = connection }
    }
    private var pending: Exchange?

    init(queue: DispatchQueue, network: HostNetwork, channel: HostNetwork.Channel,
         tls: NWProtocolTLS.Options? = nil, maximumBytes: Int,
         requestTimeout: DispatchTimeInterval = .seconds(5), makeReader: @escaping (HostSource) -> Read?) throws {
        self.queue = queue
        self.write = network.writeReply
        self.maximumBytes = maximumBytes
        self.requestTimeout = requestTimeout
        self.makeReader = makeReader
        listener = try network.listener(channel, tls: tls)
        network.configure(listener, ready: { [weak self] in
            self?.ready()
        }, ended: { [weak self] error in self?.close(error) }, accept: { [weak self] connection, source in
            guard let self else { return connection.cancel() }
            self.accept(connection, source: source)
        })
    }

    deinit { stop() }

    var port: UInt16? { listener.port?.rawValue }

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
        let closing = lock.withLock { () -> (Phase, [Exchange]) in
            defer { phase = .stopped }
            return (phase, drainConnections())
        }
        if case .stopped = closing.0 { return }
        listener.cancel()
        cancel(closing.1)
        if case .starting(let pending) = closing.0 { pending.resume(throwing: error) }
    }

    private func accept(_ connection: NWConnection, source: HostSource) {
        let accepted = lock.withLock {
            guard case .ready = phase, active.count < 16 else { return false }
            active[ObjectIdentifier(connection)] = Exchange(connection)
            connection.start(queue: queue)
            return true
        }
        guard accepted else { return connection.cancel() }
        // Keep the original absolute deadline for every ordinary exchange.
        queue.asyncAfter(deadline: .now() + requestTimeout) { [weak self, weak connection] in
            guard let self, let connection,
                  !self.lock.withLock({ self.pending?.connection === connection }) else { return }
            self.finish(connection)
        }
        guard let reader = makeReader(source) else { return finish(connection) }
        read(connection, remaining: maximumBytes, reader: reader)
    }

    /// Cancel unfinished exchanges without closing the bound port on resume.
    func resetConnections() {
        cancel(lock.withLock { drainConnections() })
    }

    // Caller holds the lifecycle lock. Notify the owner only after unlocking.
    private func drainConnections() -> [Exchange] {
        defer {
            active.removeAll()
            pending = nil
        }
        return Array(active.values)
    }

    private func cancel(_ batch: [Exchange]) {
        for exchange in batch {
            exchange.connection.forceCancel()
            if exchange.undelivered != nil { queue.async { exchange.undelivered?() } }
        }
    }

    private func finish(_ connection: NWConnection, delivered: Bool = false) {
        dispatchPrecondition(condition: .onQueue(queue))
        let removed = lock.withLock {
            if pending?.connection === connection { pending = nil }
            return active.removeValue(forKey: ObjectIdentifier(connection))
        }
        guard let removed else { return }
        connection.cancel()
        if !delivered { removed.undelivered?() }
    }

    private func isActive(_ connection: NWConnection) -> Bool {
        lock.withLock { active[ObjectIdentifier(connection)] != nil }
    }

    private func read(_ connection: NWConnection, remaining: Int, reader: @escaping Read) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) {
            [weak self, weak connection] data, _, end, error in
            guard let self, let connection, self.isActive(connection) else { return }
            guard error == nil, let data, !data.isEmpty else { return self.finish(connection) }
            do {
                guard let response = try reader(data, connection) else {
                    guard !end, data.count < remaining else { return self.finish(connection) }
                    return self.read(connection, remaining: remaining - data.count, reader: reader)
                }
                switch response {
                case .immediate(let bytes, let undelivered):
                    self.send(bytes, on: connection, undelivered: undelivered)
                case .deferred(let start, let cancel):
                    guard !end else {
                        cancel()
                        return self.finish(connection)
                    }
                    self.wait(on: connection, start: start, cancel: cancel)
                }
            } catch {
                self.finish(connection)
            }
        }
    }

    private func wait(on connection: NWConnection, start: (@escaping (Data?) -> Void) -> Void,
                      cancel: @escaping () -> Void) {
        let request = lock.withLock { () -> Exchange? in
            guard pending == nil, let request = active[ObjectIdentifier(connection)] else { return nil }
            request.undelivered = cancel
            pending = request
            return request
        }
        guard let request else {
            cancel()
            return finish(connection)
        }
        // One bodyless request per connection. Any further byte, EOF or
        // network error invalidates the outstanding local approval.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak request] _, _, _, _ in
            guard let request else { return }
            self?.finish(request.connection)
        }
        queue.asyncAfter(deadline: .now() + 100) { [weak self, weak request] in
            guard let request else { return }
            self?.finish(request.connection)
        }
        start { [weak self, weak request] response in
            self?.queue.async { [weak self, weak request] in
                guard let self, let request, !request.sending,
                      self.lock.withLock({ self.pending === request }) else { return }
                guard let response else { return self.finish(request.connection) }
                request.sending = true
                self.queue.asyncAfter(deadline: .now() + self.requestTimeout) { [weak self, weak request] in
                    guard let request else { return }
                    self?.finish(request.connection)
                }
                self.send(response, on: request.connection)
            }
        }
    }

    private func send(_ data: Data, on connection: NWConnection, undelivered: (() -> Void)? = nil) {
        let registered = lock.withLock {
            guard let request = active[ObjectIdentifier(connection)] else { return false }
            if let undelivered { request.undelivered = undelivered }
            return true
        }
        guard registered else {
            undelivered?()
            return
        }
        write(connection, data) { [weak self, weak connection] delivered in
            guard let connection else { return }
            self?.finish(connection, delivered: delivered)
        }
    }
}
