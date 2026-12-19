import Foundation
import Network

/// One bounded exchange per TCP connection on this Mac. Readers run on the
/// serial owner queue. Returning nil asks for more bytes, throwing closes the
/// connection, and returning a reply sends it and closes the connection.
final class LoopbackListener: @unchecked Sendable {
    typealias Read = (Data, NWConnection) throws -> Data?
    private enum Failure: Error { case unavailable, alreadyStarted }
    private enum Phase {
        case idle, starting(CheckedContinuation<UInt16, Error>), ready, stopped
    }

    private let queue: DispatchQueue
    private let listener: NWListener
    private let maximumBytes: Int
    private let makeReader: () -> Read?
    private let requestTimeout: DispatchTimeInterval

    // Stop can arrive from app termination or task cancellation. Never wait
    // for the callback queue, or invoke a handler while holding this lock.
    private let lock = NSLock()
    private var phase = Phase.idle
    private var active: [ObjectIdentifier: NWConnection] = [:]

    init(queue: DispatchQueue, tls: NWProtocolTLS.Options? = nil, maximumBytes: Int,
         requestTimeout: DispatchTimeInterval = .seconds(5), makeReader: @escaping () -> Read?) throws {
        self.queue = queue
        self.maximumBytes = maximumBytes
        self.requestTimeout = requestTimeout
        self.makeReader = makeReader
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
        guard let reader = makeReader() else { return finish(connection) }
        read(connection, remaining: maximumBytes, reader: reader)
    }

    /// Cancel unfinished exchanges without closing the bound port on resume.
    func resetConnections() {
        let interrupted = lock.withLock {
            defer { active.removeAll() }
            return Array(active.values)
        }
        for connection in interrupted { connection.forceCancel() }
    }

    private func finish(_ connection: NWConnection) {
        if lock.withLock({ active.removeValue(forKey: ObjectIdentifier(connection)) }) != nil {
            connection.cancel()
        }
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
                guard self.isActive(connection) else { return }
                connection.send(content: response, completion: .contentProcessed {
                    [weak self, weak connection] _ in
                    guard let connection else { return }
                    self?.finish(connection)
                })
            } catch {
                self.finish(connection)
            }
        }
    }
}
