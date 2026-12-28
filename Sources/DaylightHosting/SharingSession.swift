import DaylightClipboard
import Foundation
import os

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

/// One ordered TLS channel. Each direction has one storage operation
/// in flight. The Rust credit window bounds data awaiting a disk write.
final class SharingSession: @unchecked Sendable {
    let pipe: SharingChannel
    let events: AsyncStream<SharingEvent>
    private let sink: AsyncStream<SharingEvent>.Continuation
    private let queue: DispatchQueue
    private let reads = DispatchQueue(label: "app.daylight.sharing.reads", qos: .utility)
    private let writes = DispatchQueue(label: "app.daylight.sharing.writes", qos: .utility)
    private let engine: SharingProtocol
    private let destinationHint: SharingDestinationHint?
    private let hostCleanup: DispatchGroup?
    private let didClose: (SharingSession) -> Void
    private let sessionID = UUID()
    private var active = true
    // The consumer owns the text. Keep only the latest delivery identity.
    private weak var pendingClipboard: ClipboardDelivery?
    @MainActor private var readingClipboard = false
    private var writing = false
    private var pending: [(Data, () -> Void)] = []
    // A local send completion only means the network stack accepted the
    // bytes. Bound what can queue ahead of clipboard messages at the peer.
    private struct Outgoing {
        let id: UInt64
        let source: SharedFileSource
        var acknowledged: UInt64 = 0
        var chunkPending = false
        var waitingForPeer = false
    }
    private var sending: Outgoing?
    private final class Incoming {
        let id: UInt64
        let size: UInt64
        // Only this flag crosses queues. A blocked filesystem call can
        // finish, but the worker must not start another chunk afterwards.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let cleanup = DispatchGroup()
        var reserving = false
        var destination: SharedFileSink?
        var buffered = Data()
        var written: UInt64 = 0
        var busy = false
        var verified = false

        init(id: UInt64, size: UInt64) {
            self.id = id
            self.size = size
        }
    }
    private var receiving: Incoming?
    private let now: HostRuntime.Clock
    private var sendProgress: ContinuousClock.Instant
    private var receiveProgress: ContinuousClock.Instant
    private var writeProgress: ContinuousClock.Instant
    private var watchdog: DispatchSourceTimer?

    init(queue: DispatchQueue, pipe: SharingChannel, engine: SharingProtocol,
         destination: SharingDestinationHint? = nil,
         hostCleanup: DispatchGroup? = nil,
         now: @escaping HostRuntime.Clock = { .now }, didClose: @escaping (SharingSession) -> Void = { _ in }) {
        self.queue = queue
        self.pipe = pipe
        self.engine = engine
        destinationHint = engine.permissions.contains(.sendFiles) ? destination : nil
        self.hostCleanup = hostCleanup
        self.didClose = didClose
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

    /// Read when a file has been committed. Older clients send no hint.
    var destination: SharingDestination? { destinationHint?.value }

    /// Poll only for visible transfers. Keep per-chunk updates off the
    /// event stream and count only bytes written by the receiving peer.
    func transferredBytes(for transfer: FileTransferID) -> UInt64? {
        queue.sync {
            guard transfer.session == sessionID else { return nil }
            switch transfer.direction {
            case .incoming:
                guard let receiving, receiving.id == transfer.sequence else { return nil }
                return receiving.written
            case .outgoing:
                guard let sending, sending.id == transfer.sequence else { return nil }
                return sending.acknowledged
            }
        }
    }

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
        didClose(self)
    }

    private func discardIncoming(reportCancellation: Bool = false) {
        guard let file = receiving else { return }
        receiving = nil
        file.cancelled.withLock { $0 = true }
        // Never make host revocation or input release wait for storage.
        // This runs after any in-flight append or flush on the same sink.
        if let destination = file.destination {
            writes.async(group: file.cleanup) { destination.cancel() }
        }
        // This session may be gone before a reservation returns or a
        // cancelled write finishes. Normal quit waits for removal in
        // either case, without retaining the session or its permissions.
        if let hostCleanup, file.reserving || file.destination != nil {
            hostCleanup.enter()
            file.cleanup.notify(queue: queue) { hostCleanup.leave() }
        }
        // A peer can observe cancellation before our filesystem returns.
        // Locally report it only once pending reservations and cleanup end.
        guard reportCancellation else { return }
        let id = transfer(file.id, .incoming)
        file.cleanup.notify(queue: queue) { [weak self] in
            guard let self, self.active else { return }
            self.publish(.cancelled(id))
        }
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
    func sendClipboard(from board: SharingPasteboard, matching preview: (count: Int, text: String)? = nil) async throws {
        try Task.checkCancellation()
        try queue.sync {
            guard active, pipe.isReady, engine.permissions.contains(.sendText) else { throw SharingFailure.denied }
            guard hasCapacity(for: .text) else { throw SharingFailure.busy }
        }
        // Keep at most one provider request in flight per endpoint. A
        // changed or cancelled selection must not consume a sequence.
        guard !readingClipboard else { throw SharingFailure.busy }
        readingClipboard = true
        defer { readingClipboard = false }
        if let preview, board.changeCount != preview.count { throw SharingFailure.denied }
        let (count, text) = try await board.read()
        // Another active Daylight session may own this exact pasteboard
        // change. Never relay its arrival to a different device.
        guard !board.isRemoteCopy, board.changeCount == count else { throw SharingFailure.denied }
        // A promised representation can change even without a new owner.
        // Compare the exact bytes the user reviewed, not Unicode equivalence.
        if let preview, count != preview.count || !text.utf8.elementsEqual(preview.text.utf8) {
            throw SharingFailure.denied
        }
        guard let count = UInt64(exactly: count) else { throw SharingFailure.malformed }
        try queue.sync {
            try Task.checkCancellation()
            // send checks the live channel, capacity and Rust grants again.
            _ = try send(.text, value: count, data: Data(text.utf8))
        }
    }

    /// Call only with local permission to receive text. Reject changed pasteboards,
    /// then suppress the resulting local change count on the return path.
    @MainActor
    func applyClipboard(_ delivery: ClipboardDelivery, to board: SharingPasteboard, ifUnchanged count: Int) throws {
        try queue.sync {
            guard active, pipe.isReady, engine.permissions.contains(.receiveText),
                  pendingClipboard === delivery else { throw SharingFailure.denied }
        }
        // Pasteboard writes are synchronous on the main actor. A local
        // change leaves this delivery eligible for an explicit retry.
        let written = try board.write(delivery.text, ifUnchanged: count, fromRemote: true)
        guard let change = UInt64(exactly: written) else { throw SharingFailure.malformed }
        try queue.sync {
            if pendingClipboard === delivery { pendingClipboard = nil }
            try engine.remoteWrite(change)
        }
    }

    private func prepare<T>(on worker: DispatchQueue, _ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { completion in
            worker.async { completion.resume(with: Result { try body() }) }
        }
    }

    private func transfer(_ sequence: UInt64, _ direction: FileTransferID.Direction) -> FileTransferID {
        FileTransferID(session: sessionID, direction: direction, sequence: sequence)
    }

    private func incomingID(_ transfer: FileTransferID) throws -> UInt64 {
        guard transfer.session == sessionID, transfer.direction == .incoming else { throw SharingFailure.denied }
        return transfer.sequence
    }

    /// Pin the selection before showing its name and size. Approval can
    /// consume this exact file once, only on the session that prepared it.
    final class PreparedFile {
        fileprivate let session: UUID
        fileprivate let source: SharedFileSource
        fileprivate var used = false
        var name: String { source.name }
        var size: UInt64 { source.size }

        fileprivate init(session: UUID, source: SharedFileSource) {
            self.session = session
            self.source = source
        }
    }

    func prepareOffer(_ url: URL) async throws -> PreparedFile {
        guard permissions.contains(.sendFiles) else { throw SharingFailure.denied }
        let source = try await prepare(on: reads) { try SharedFileSource(url: url) }
        try Task.checkCancellation()
        return PreparedFile(session: sessionID, source: source)
    }

    func offer(_ url: URL) async throws -> FileTransferID {
        let file = try await prepareOffer(url)
        return try offer(file)
    }

    func offer(_ file: PreparedFile) throws -> FileTransferID {
        return try queue.sync {
            try Task.checkCancellation()
            guard file.session == sessionID, !file.used else { throw SharingFailure.denied }
            guard sending == nil else { throw SharingFailure.busy }
            let id = try send(.offer, value: file.size, data: Data(file.name.utf8)).id
            file.used = true
            sending = Outgoing(id: id, source: file.source)
            return transfer(id, .outgoing)
        }
    }

    func accept(_ transfer: FileTransferID, at url: URL) async throws {
        try await accept(transfer) { try SharedFileDestination(url: url, size: $0) }
    }

    func accept(_ transfer: FileTransferID, makeDestination: @escaping (UInt64) throws -> SharedFileSink) async throws {
        let id = try incomingID(transfer)
        let file = try queue.sync {
            guard let incoming = receiving, incoming.id == id, incoming.destination == nil,
                  engine.permissions.contains(.receiveFiles), pipe.isReady else { throw SharingFailure.denied }
            guard !incoming.reserving else { throw SharingFailure.busy }
            incoming.reserving = true
            incoming.cleanup.enter()
            return incoming
        }
        defer {
            queue.sync { file.reserving = false }
            file.cleanup.leave()
        }
        let destination = try await prepare(on: writes) { [cancelled = file.cancelled, size = file.size] in
            guard !cancelled.withLock({ $0 }) else { throw SharingFailure.inactive }
            return try makeDestination(size)
        }
        do {
            try Task.checkCancellation()
            try queue.sync {
                guard receiving === file else { throw SharingFailure.inactive }
                _ = try send(.accept, id: id)
                file.destination = destination
                receiveProgress = now()
            }
        } catch {
            // The caller still owns this reservation. Finish discarding it
            // before reporting that acceptance failed, off the host queue.
            try await prepare(on: writes) { destination.cancel() }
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
        if sending {
            self.sending = nil
            publish(.cancelled(transfer(id, .outgoing)))
        } else {
            discardIncoming(reportCancellation: true)
        }
    }

    private func publish(_ event: SharingEvent) {
        guard case .enqueued = sink.yield(event) else { return close() }
    }

    private func hasCapacity(for action: ShareMessage.Kind) -> Bool {
        let userLimit = 8
        switch action {
        case .chunk, .finish, .cancelSender, .progress, .committed, .cancelReceiver:
            // Both lanes can already be active when new user requests fill
            // the queue. The sender needs one chunk or finish and a possible
            // cancel. The receiver can report two 256 KiB boundaries in
            // one 512 KiB window, then commit or cancel. Keep FIFO order.
            let senderReserve = 2
            let receiverReserve = 3
            return pending.count < userLimit + senderReserve + receiverReserve
        default:
            return pending.count < userLimit
        }
    }

    private func send(_ action: ShareMessage.Kind, id: UInt64 = 0, value: UInt64 = 0,
                      data: Data = Data(), then: @escaping () -> Void = {}) throws -> ShareMessage {
        guard active, pipe.isReady else { throw SharingFailure.inactive }
        guard hasCapacity(for: action) else { throw SharingFailure.busy }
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
            receiving = Incoming(id: id, size: event.value)
            publish(.offered(id: transfer(id, .incoming), name: String(decoding: event.data, as: UTF8.self),
                             size: event.value))
        case .accept:
            sendProgress = now()
            readSource(id: id)
        case .decline:
            sending = nil
            publish(.declined(transfer(id, .outgoing)))
        case .chunk, .finish:
            guard let file = receiving, file.id == id, file.destination != nil else {
                throw SharingFailure.malformed
            }
            // Rust checked the offset, remaining credit and (on finish) digest.
            // Keep reading so a slow disk cannot block clipboard or control.
            if event.kind == .finish { file.verified = true }
            else { file.buffered.append(event.data) }
            drain(file)
        case .committed:
            sending = nil
            publish(.sent(transfer(id, .outgoing)))
        case .cancelSender, .cancelReceiver:
            cancelled(id, sending: event.kind == .cancelReceiver)
        case .progress:
            guard sending?.id == id else { throw SharingFailure.malformed }
            sending?.acknowledged = event.value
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
        reads.async { [weak self] in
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

    private func drain(_ file: Incoming) {
        guard !file.busy, let destination = file.destination,
              file.verified || !file.buffered.isEmpty else { return }
        let id = file.id, offset = file.written
        let bytes = file.buffered
        file.buffered = Data()
        file.busy = true
        // An empty batch is possible only after verification, once all
        // previous batches have been staged (including a zero-length file).
        writes.async { [weak self, cancelled = file.cancelled] in
            let result = Result {
                func checkActive() throws {
                    guard !cancelled.withLock({ $0 }) else { throw SharingFailure.inactive }
                }
                if bytes.isEmpty {
                    try checkActive()
                    try destination.flush()
                } else {
                    try destination.appendBatch(bytes, offset: offset, checkActive: checkActive)
                }
            }
            self?.queue.async { [weak self] in
                guard let self, self.active, let current = self.receiving,
                      current.id == id, current.destination === destination else { return }
                do {
                    try result.get()
                    current.busy = false
                    self.receiveProgress = self.now()
                    if bytes.isEmpty {
                        // Rust verified the digest. Revalidate the live grant
                        // on the owner queue before publishing the file.
                        guard self.pipe.isReady, self.engine.permissions.contains(.receiveFiles),
                              self.hasCapacity(for: .committed) else { return self.close() }
                        try destination.commit()
                        self.receiving = nil
                        _ = try self.send(.committed, id: id)
                        self.publish(.received(self.transfer(id, .incoming)))
                    } else {
                        let end = offset + UInt64(bytes.count)
                        current.written = end
                        let interval: UInt64 = 256 * 1024
                        if !current.verified, offset / interval != end / interval {
                            _ = try self.send(.progress, id: id, value: end)
                        }
                        self.drain(current)
                    }
                } catch {
                    do { try self.abort(id, sending: false) }
                    catch { self.close() }
                }
            }
        }
    }
}
