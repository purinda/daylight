import DaylightClipboard
import Foundation

/// A local decision applies to one authenticated arrival. Two copies of
/// identical text can represent separate decisions, even within a stream.
final class ClipboardDelivery: Sendable, Equatable, CustomStringConvertible {
    let text: String
    fileprivate init(_ text: String) { self.text = text }

    static func == (lhs: ClipboardDelivery, rhs: ClipboardDelivery) -> Bool { lhs === rhs }
    var description: String { "ClipboardDelivery(<redacted>)" }
}

/// Each sender starts numbering files at one on a new connection. Keep
/// the local session and direction with every asynchronous file decision.
struct FileTransferID: Sendable, Hashable {
    enum Direction: Sendable { case incoming, outgoing }
    fileprivate let session: UUID
    let direction: Direction
    let sequence: UInt64
}

enum SharingEvent: Sendable, Equatable {
    case text(ClipboardDelivery)
    case offered(id: FileTransferID, name: String, size: UInt64)
    case declined(FileTransferID)
    case sent(FileTransferID)
    case received(FileTransferID)
    case cancelled(FileTransferID)
}

/// One ordered TLS channel. Each direction has at most one file operation
/// in flight. A file cannot enqueue a second chunk before the first drains.
final class SharingSession: @unchecked Sendable {
    let pipe: SharingPipe
    let events: AsyncStream<SharingEvent>
    private let sink: AsyncStream<SharingEvent>.Continuation
    private let queue: DispatchQueue
    private let io = DispatchQueue(label: "app.daylight.sharing.files", qos: .utility)
    private let engine: SharingProtocol
    private let sessionID = UUID()
    private var active = true
    // The consumer owns the text. Keep only the latest delivery identity.
    private weak var pendingClipboard: ClipboardDelivery?
    private var writing = false
    private var pending: [(Data, () -> Void)] = []
    // A local send completion only means the network stack accepted the
    // bytes. Bound what can queue ahead of clipboard messages at the peer.
    private struct Outgoing {
        let id: UInt64
        let source: SharedFileSource
        var chunkPending = false
        var waitingForPeer = false
    }
    private var sending: Outgoing?
    private var receiving: (id: UInt64, size: UInt64, destination: SharedFileDestination?)?
    // Reserving a large destination can suspend. Track the preparation
    // before leaving the control queue so stop and decline can invalidate it.
    private final class Reservation {
        // Accessed on the I/O queue only.
        var cancelled = false
        var destination: SharedFileDestination?
    }
    private var reservation: Reservation?
    private let now: HostRuntime.Clock
    private var sendProgress: ContinuousClock.Instant
    private var receiveProgress: ContinuousClock.Instant
    private var writeProgress: ContinuousClock.Instant
    private var watchdog: DispatchSourceTimer?

    init(queue: DispatchQueue, pipe: SharingPipe, engine: SharingProtocol,
         now: @escaping HostRuntime.Clock = { .now }) {
        self.queue = queue
        self.pipe = pipe
        self.engine = engine
        self.now = now
        let start = now()
        sendProgress = start
        receiveProgress = start
        writeProgress = start
        (events, sink) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(32))
    }

    deinit {
        watchdog?.cancel()
        pipe.stop()
        sink.finish()
    }

    var permissions: SharingPermissions { queue.sync { pipe.isReady ? engine.permissions : [] } }

    func stop() { queue.sync { close() } }

    func close() {
        guard active else { return }
        active = false
        pendingClipboard = nil
        watchdog?.cancel()
        watchdog = nil
        engine.close()
        pipe.stop()
        pending.removeAll()
        sending = nil
        discardIncoming()
        sink.finish()
    }

    private func discardIncoming() {
        if let reservation {
            io.sync {
                reservation.cancelled = true
                reservation.destination?.cancel()
                reservation.destination = nil
            }
            self.reservation = nil
        }
        if let destination = receiving?.destination {
            io.sync { destination.cancel() }
        }
        receiving = nil
    }

    func listen() {
        guard active else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: .seconds(5), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.checkProgress() }
        watchdog = timer
        timer.resume()
        readNext()
    }

    private func checkProgress() {
        guard active else { return }
        let instant = now()
        let limit = Duration.seconds(60)
        // A blocked TLS write prevents even cancellation from reaching
        // the peer. Otherwise cancel only the stalled transfer.
        if writing, writeProgress.duration(to: instant) >= limit { return close() }
        do {
            if let sending, sendProgress.duration(to: instant) >= limit {
                try abort(sending.id, sending: true)
            }
            if let receiving, receiveProgress.duration(to: instant) >= limit {
                try abort(receiving.id, sending: false)
            }
        } catch {
            // The peers cannot safely continue with differing file state.
            close()
        }
    }

    @MainActor
    func sendClipboard(from board: SharingPasteboard) throws {
        guard permissions.contains(.sendText) else { throw SharingFailure.denied }
        let (count, text) = try board.read()
        guard let count = UInt64(exactly: count) else { throw SharingFailure.malformed }
        try queue.sync { _ = try send(.text, value: count, data: Data(text.utf8)) }
    }

    /// Call only after explicit local approval. Reject changed pasteboards,
    /// then suppress the resulting local change count on the return path.
    @MainActor
    func applyClipboard(_ delivery: ClipboardDelivery, to board: SharingPasteboard, ifUnchanged count: Int) throws {
        try queue.sync {
            guard active, pipe.isReady, engine.permissions.contains(.receiveText),
                  pendingClipboard === delivery else { throw SharingFailure.denied }
        }
        // Pasteboard operations are synchronous on the main actor. A local
        // change leaves this delivery eligible for an explicit retry.
        let written = try board.write(delivery.text, ifUnchanged: count)
        guard let change = UInt64(exactly: written) else { throw SharingFailure.malformed }
        try queue.sync {
            if pendingClipboard === delivery { pendingClipboard = nil }
            try engine.remoteWrite(change)
        }
    }

    private func prepare<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { completion in
            io.async { completion.resume(with: Result { try body() }) }
        }
    }

    private func transfer(_ sequence: UInt64, _ direction: FileTransferID.Direction) -> FileTransferID {
        FileTransferID(session: sessionID, direction: direction, sequence: sequence)
    }

    private func incomingID(_ transfer: FileTransferID) throws -> UInt64 {
        guard transfer.session == sessionID, transfer.direction == .incoming else { throw SharingFailure.denied }
        return transfer.sequence
    }

    func offer(_ url: URL) async throws -> FileTransferID {
        guard permissions.contains(.sendFiles) else { throw SharingFailure.denied }
        let source = try await prepare { try SharedFileSource(url: url) }
        try Task.checkCancellation()
        return try queue.sync {
            guard sending == nil else { throw SharingFailure.busy }
            let id = try send(.offer, value: source.size, data: Data(source.name.utf8)).id
            sending = Outgoing(id: id, source: source)
            return transfer(id, .outgoing)
        }
    }

    func accept(_ transfer: FileTransferID, at url: URL) async throws {
        let id = try incomingID(transfer)
        let slot = Reservation()
        let size = try queue.sync {
            guard let incoming = receiving, incoming.id == id, incoming.destination == nil,
                  engine.permissions.contains(.receiveFiles), pipe.isReady else { throw SharingFailure.denied }
            guard reservation == nil else { throw SharingFailure.busy }
            reservation = slot
            return incoming.size
        }
        do {
            try await prepare {
                guard !slot.cancelled else { throw SharingFailure.inactive }
                slot.destination = try SharedFileDestination(url: url, size: size)
            }
            try Task.checkCancellation()
            try queue.sync {
                guard reservation === slot, receiving?.id == id else { throw SharingFailure.inactive }
                _ = try send(.accept, id: id)
                receiving?.destination = io.sync { slot.destination }
                reservation = nil
                receiveProgress = now()
            }
        } catch {
            queue.sync {
                if reservation === slot {
                    io.sync { slot.destination?.cancel() }
                    reservation = nil
                }
            }
            throw error
        }
    }

    func decline(_ transfer: FileTransferID) throws {
        let id = try incomingID(transfer)
        try queue.sync {
            _ = try send(.decline, id: id)
            discardIncoming()
        }
    }

    func cancel(_ transfer: FileTransferID) throws {
        guard transfer.session == sessionID else { throw SharingFailure.denied }
        try queue.sync { try abort(transfer.sequence, sending: transfer.direction == .outgoing) }
    }

    private func abort(_ id: UInt64, sending: Bool) throws {
        _ = try send(sending ? .cancelSender : .cancelReceiver, id: id)
        cancelled(id, sending: sending)
    }

    private func cancelled(_ id: UInt64, sending: Bool) {
        if sending { self.sending = nil } else { discardIncoming() }
        publish(.cancelled(transfer(id, sending ? .outgoing : .incoming)))
    }

    private func publish(_ event: SharingEvent) {
        guard case .enqueued = sink.yield(event) else { return close() }
    }

    private func send(_ action: ShareMessage.Kind, id: UInt64 = 0, value: UInt64 = 0,
                      data: Data = Data(), then: @escaping () -> Void = {}) throws -> ShareMessage {
        guard active, pipe.isReady else { throw SharingFailure.inactive }
        guard pending.count < 8 else { throw SharingFailure.busy }
        let frame = try engine.apply(action, id: id, value: value, data: data)
        pending.append((frame.data, then))
        if [.offer, .chunk, .finish].contains(action) { sendProgress = now() }
        writeNext()
        return frame
    }

    private func writeNext() {
        guard active, !writing, !pending.isEmpty else { return }
        let (data, next) = pending.removeFirst()
        writing = true
        writeProgress = now()
        pipe.send(data) { [weak self] success in
            guard let self, self.active else { return }
            guard success else { return self.close() }
            self.writing = false
            next()
            self.writeNext()
        }
    }

    private func readNext() {
        guard active else { return }
        pipe.receive { [weak self] bytes in
            guard let self, self.active else { return }
            guard let bytes else { return self.close() }
            do {
                let event = try self.engine.apply(.frame, data: bytes)
                try self.consume(event)
            } catch { self.close() }
        }
    }

    private func consume(_ event: ShareMessage) throws {
        let id = event.id
        switch event.kind {
        case .text:
            let delivery = ClipboardDelivery(String(decoding: event.data, as: UTF8.self))
            pendingClipboard = delivery
            publish(.text(delivery))
        case .offer:
            receiveProgress = now()
            receiving = (id, event.value, nil)
            publish(.offered(id: transfer(id, .incoming), name: String(decoding: event.data, as: UTF8.self),
                             size: event.value))
        case .accept:
            sendProgress = now()
            readSource(id: id)
        case .decline:
            sending = nil
            publish(.declined(transfer(id, .outgoing)))
        case .chunk, .finish:
            guard let destination = receiving?.destination, receiving?.id == id else {
                throw SharingFailure.malformed
            }
            writeDestination(destination, event: event)
            return // Resume receiving only after this bounded I/O completes.
        case .committed:
            sending = nil
            publish(.sent(transfer(id, .outgoing)))
        case .cancelSender, .cancelReceiver:
            cancelled(id, sending: event.kind == .cancelReceiver)
        case .progress:
            guard sending?.id == id else { throw SharingFailure.malformed }
            sendProgress = now()
            if sending?.waitingForPeer == true {
                sending?.waitingForPeer = false
                if sending?.chunkPending == false { readSource(id: id) }
            }
        case .ignored: break
        default: throw SharingFailure.malformed
        }
        readNext()
    }

    private func readSource(id: UInt64) {
        guard let transfer = sending, transfer.id == id, !transfer.waitingForPeer else { return }
        let source = transfer.source
        io.async { [weak self] in
            let result = Result { try source.read() }
            self?.queue.async { [weak self] in
                guard let self, self.sending?.id == id else { return }
                do {
                    switch result {
                    case .success(.some(let bytes)):
                        self.sending?.chunkPending = true
                        let frame = try self.send(.chunk, id: id, data: bytes) { [weak self] in
                            guard let self, self.sending?.id == id else { return }
                            self.sending?.chunkPending = false
                            self.readSource(id: id)
                        }
                        self.sending?.waitingForPeer = frame.value == 1
                    case .success(nil): _ = try self.send(.finish, id: id)
                    case .failure: try self.abort(id, sending: true)
                    }
                } catch { self.close() }
            }
        }
    }

    private func writeDestination(_ destination: SharedFileDestination, event: ShareMessage) {
        io.async { [weak self] in
            let result = Result {
                if event.kind == .finish { try destination.flush() }
                else { try destination.append(event.data, offset: event.value) }
            }
            self?.queue.async { [weak self] in
                guard let self, self.active else { return }
                defer { self.readNext() }
                guard self.receiving?.destination === destination else { return }
                do {
                    self.receiveProgress = self.now()
                    try result.get()
                    if event.kind == .finish {
                        // Rust verified the digest. Revalidate the live grant
                        // on the owner queue before publishing the file.
                        guard self.pipe.isReady, self.engine.permissions.contains(.receiveFiles) else { return self.close() }
                        try destination.commit()
                        self.receiving = nil
                        _ = try self.send(.committed, id: event.id)
                        self.publish(.received(self.transfer(event.id, .incoming)))
                    } else {
                        let end = event.value + UInt64(event.data.count)
                        let interval: UInt64 = 256 * 1024
                        if event.value / interval != end / interval {
                            _ = try self.send(.progress, id: event.id, value: end)
                        }
                    }
                } catch {
                    do { try self.abort(event.id, sending: false) }
                    catch { self.close() }
                }
            }
        }
    }
}
