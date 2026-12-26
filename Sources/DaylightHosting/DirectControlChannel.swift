import Foundation
import Network
import os

/// Frames direct control messages on one ordered stream. Deliveries and
/// state changes run on the owner's serial queue. A receive failure ends
/// delivery but leaves the write side open, so the owner can still explain
/// a refusal or an ending before it stops the connection.
final class DirectControlChannel: @unchecked Sendable {
    typealias Receive = @Sendable (Result<DirectControlMessage, Error>) -> Void

    /// A peer that stops reading cannot make this endpoint buffer without bound.
    static let maximumPendingBytes = 1 << 20

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let clock = ContinuousClock()
    private var receive: Receive?
    private var reading = false
    private var writable = true
    private var pendingBytes = 0
    private var lastReceived: ContinuousClock.Instant
    private var keepAlive: DispatchSourceTimer?
    private var outstandingPing: (nonce: UInt64, sent: ContinuousClock.Instant)?
    #if DEBUG || DAYLIGHT_HOST_METRICS
    // Set only by a streaming host on this channel's serial queue.
    weak var hostMetrics: DirectHostMetrics?
    #endif
    private let rtt = OSAllocatedUnfairLock<Duration?>(initialState: nil)

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
        lastReceived = clock.now
    }

    deinit { keepAlive?.cancel() }

    /// The latest measured round trip on this stream, including the peer's queue.
    var estimatedRTT: Duration? { rtt.withLock { $0 } }

    /// How long since the peer last sent a message. Both ends ping, so a
    /// working link is never silent for much longer than the interval.
    var silence: Duration {
        dispatchPrecondition(condition: .onQueue(queue))
        return clock.now - lastReceived
    }

    /// Start reading. Pings follow `interval`; silence beyond `timeout` ends delivery.
    func start(keepAlive interval: Duration = .seconds(2), timeout: Duration = .seconds(10),
               _ receive: @escaping Receive) {
        queue.async { [self] in
            guard writable, self.receive == nil else { return }
            self.receive = receive
            reading = true
            lastReceived = clock.now
            readHeader()
            scheduleKeepAlive(interval: interval, timeout: timeout)
        }
    }

    func send(_ message: DirectControlMessage, completion: (@Sendable (Error?) -> Void)? = nil) {
        let frame = DirectControlFrame.encode(message)
        queue.async { [self] in write(frame, final: false, completion: completion) }
    }

    /// Send a last message, close the write side and stop reading.
    func finish(_ message: DirectControlMessage, completion: (@Sendable (Error?) -> Void)? = nil) {
        let frame = DirectControlFrame.encode(message)
        queue.async { [self] in
            write(frame, final: true, completion: completion)
            writable = false
            stopReading()
        }
    }

    /// Stop both directions without sending anything. Idempotent.
    func close() {
        queue.async { [self] in
            writable = false
            stopReading()
        }
    }

    private func write(_ frame: Data, final: Bool, completion: (@Sendable (Error?) -> Void)?) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard writable else { return completion?(DirectControlError.closed) ?? () }
        guard pendingBytes + frame.count <= Self.maximumPendingBytes else {
            completion?(DirectControlError.backlog)
            return fail(DirectControlError.backlog)
        }
        pendingBytes += frame.count
        connection.send(content: frame, contentContext: .defaultMessage,
                        isComplete: final, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.queue.async {
                self.pendingBytes -= frame.count
                completion?(error)
                if let error { self.fail(error) }
            }
        })
    }

    private func readHeader() {
        connection.receive(minimumIncompleteLength: DirectControlFrame.headerSize,
                           maximumLength: DirectControlFrame.headerSize) { [weak self] data, _, complete, error in
            guard let self else { return }
            self.queue.async {
                guard self.reading else { return }
                if let error { return self.fail(error) }
                guard let data, data.count == DirectControlFrame.headerSize, !complete else {
                    return self.fail(complete ? DirectControlError.closed : DirectControlError.malformed)
                }
                do {
                    let (kind, length) = try DirectControlFrame.header(data)
                    #if DAYLIGHT_HOST_METRICS
                    self.hostMetrics?.controlHeader()
                    #endif
                    self.readPayload(kind, length)
                } catch { self.fail(error) }
            }
        }
    }

    private func readPayload(_ kind: DirectControlFrame.Kind, _ length: Int) {
        connection.receive(minimumIncompleteLength: length, maximumLength: length) {
            [weak self] data, _, complete, error in
            guard let self else { return }
            self.queue.async {
                guard self.reading else { return }
                if let error { return self.fail(error) }
                guard let data, data.count == length else {
                    return self.fail(complete ? DirectControlError.closed : DirectControlError.malformed)
                }
                self.lastReceived = self.clock.now
                let message: DirectControlMessage
                do { message = try DirectControlFrame.decode(kind, data) }
                catch { return self.fail(error) }
                #if DAYLIGHT_HOST_METRICS
                self.hostMetrics?.controlMessage(message)
                #endif
                switch message {
                case .ping(let nonce): self.send(.pong(nonce))
                case .pong(let nonce): self.measure(nonce)
                default: self.receive?(.success(message))
                }
                // A stream's last bytes arrive together with its end. No
                // further read would complete, so report the close now.
                if complete { return self.fail(DirectControlError.closed) }
                // The owner may have finished or closed the channel during delivery.
                if self.reading { self.readHeader() }
            }
        }
    }

    private func measure(_ nonce: UInt64) {
        guard let ping = outstandingPing, ping.nonce == nonce else { return }
        outstandingPing = nil
        let elapsed = clock.now - ping.sent
        rtt.withLock { $0 = elapsed }
        #if DEBUG || DAYLIGHT_HOST_METRICS
        hostMetrics?.ping(elapsed)
        #endif
    }

    private func scheduleKeepAlive(interval: Duration, timeout: Duration) {
        guard interval > .zero else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let nanoseconds = Int(interval.components.seconds) * 1_000_000_000 +
            Int(interval.components.attoseconds / 1_000_000_000)
        timer.schedule(deadline: .now() + .nanoseconds(nanoseconds), repeating: .nanoseconds(nanoseconds),
                       leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self, self.reading else { return }
            if self.clock.now - self.lastReceived > timeout {
                return self.fail(DirectEndReason.timedOut)
            }
            // A new ping replaces an unanswered one; only the latest is measured.
            let nonce = UInt64.random(in: 1...UInt64.max)
            #if DEBUG || DAYLIGHT_HOST_METRICS
            if self.outstandingPing != nil { self.hostMetrics?.ping(nil) }
            #endif
            self.outstandingPing = (nonce, self.clock.now)
            self.send(.ping(nonce))
        }
        keepAlive = timer
        timer.resume()
    }

    private func stopReading() {
        reading = false
        keepAlive?.cancel()
        keepAlive = nil
        receive = nil
    }

    private func fail(_ error: Error) {
        guard reading else { return }
        let receive = self.receive
        stopReading()
        receive?(.failure(error))
    }
}
