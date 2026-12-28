import CoreMedia
import Foundation
import Network
import os

/// Client media for one direct desktop, supplied by the media pipeline.
protocol DirectClientMedia: AnyObject, Sendable {
    /// Begin reading media datagrams. Call once.
    func start()
    func receiveControl(_ message: Data)
    /// The change to suggest for the next automatic session, in percent.
    /// Readable from any thread, including from a callback or while `stop()`
    /// waits for one, and kept once the media ends.
    var bitrateAdjustmentPercent: Int { get }
    /// End the media at once. Idempotent. No callback starts after this
    /// returns, and one already running is never waited for, so a stuck
    /// decoder cannot hold the caller. That callback may still return later.
    func cancel()
    /// Cancel, then wait for a callback still running unless called from
    /// inside one. Idempotent. No callback runs once this returns.
    func stop()
}

typealias DirectClientMediaFactory = @Sendable (
    _ configuration: DirectMediaConfiguration, _ transport: DirectTransport,
    _ video: @escaping @Sendable (Data, CMVideoCodecType) -> Bool,
    _ sendControl: @escaping @Sendable (Data) -> Void, _ failed: @escaping @Sendable (Error) -> Void
) throws -> DirectClientMedia

/// The client side of one direct desktop over an authenticated link. The host
/// decides the configuration. Media starts only when the client plays, after
/// its receiver is reading. The desktop lasts only while its owner holds the
/// session: releasing one that has not ended ends it as `stop()` would. An
/// ending never waits for a picture still being decoded, so a stuck decoder
/// cannot keep the host, the link, other media or the owner waiting.
final class DirectClientSession: @unchecked Sendable {
    enum Failure: Error, Equatable {
        case refused(DirectRefusal)
        case ended(DirectEndReason)
        case timedOut
    }

    typealias Video = @Sendable (Data, CMVideoCodecType) -> Bool
    typealias Ended = @Sendable (DirectEndReason) -> Void

    private enum Phase { case launched, playing, ended(DirectEndReason) }

    /// An ending is best effort. The link closes after this delay regardless.
    static let endingGrace: DispatchTimeInterval = .milliseconds(300)
    /// Media that fails after the host has been silent this long lost the link.
    static let silentLink = Duration.seconds(4)

    let reply: DirectLaunchReply
    private let link: DirectSession
    private let queue: DispatchQueue
    private let channel: DirectControlChannel
    private let receivesFiles: Bool
    private let makeMedia: DirectClientMediaFactory
    private let accepting = OSAllocatedUnfairLock(initialState: false)
    private var phase = Phase.launched
    private var media: DirectClientMedia?
    private let suggestion = OSAllocatedUnfairLock(initialState: Suggestion.final(0))
    private var ended: Ended?

    /// Where the bitrate suggestion comes from: the receiver while it runs,
    /// then what it last suggested.
    private enum Suggestion {
        case receiver(DirectClientMedia)
        case final(Int)
    }

    private init(link: DirectSession, queue: DispatchQueue, channel: DirectControlChannel,
                 request: DirectLaunchRequest, reply: DirectLaunchReply, media: @escaping DirectClientMediaFactory) {
        self.link = link
        self.queue = queue
        self.channel = channel
        self.reply = reply
        receivesFiles = request.sharing.contains(.receiveFiles) && reply.sharing.contains(.sendFiles)
        makeMedia = media
    }

    /// The owner let go of a desktop it never stopped. Nothing here can hold
    /// the session, and `ended` is not called.
    deinit {
        if case .ended = phase { return }
        let (media, channel, link, queue) = (media, channel, link, queue)
        queue.async {
            media?.cancel()
            channel.finish(.end(.disconnected))
            queue.asyncAfter(deadline: .now() + Self.endingGrace) { link.stop() }
        }
    }

    /// Ask the host for a desktop over a new link. Returns once the host has
    /// committed to a configuration. The link is closed on any failure.
    static func launch(_ request: DirectLaunchRequest, over link: DirectSession,
                       media: @escaping DirectClientMediaFactory,
                       timeout: Duration = .seconds(10)) async throws -> DirectClientSession {
        let queue = DispatchQueue(label: "app.daylight.direct.client", qos: .userInteractive)
        let channel = DirectControlChannel(connection: link.transport.connection, queue: queue)
        let router = Router()
        // Weak, so the channel never keeps itself or the session alive.
        channel.start { [router, weak channel] result in router.receive(result, channel: channel) }
        let reply: DirectLaunchReply
        do {
            reply = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    queue.async {
                        router.begin(continuation) { channel.send(.launch(request)) }
                    }
                    let nanoseconds = Int(timeout.components.seconds) * 1_000_000_000 +
                        Int(timeout.components.attoseconds / 1_000_000_000)
                    queue.asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) {
                        router.resolve(.failure(Failure.timedOut))
                    }
                }
            } onCancel: {
                queue.async { router.resolve(.failure(CancellationError())) }
            }
        } catch {
            channel.close()
            link.stop()
            throw error
        }
        let session = DirectClientSession(link: link, queue: queue, channel: channel,
                                          request: request, reply: reply, media: media)
        queue.async { router.attach(session) }
        return session
    }

    /// Arm the receiver, then ask the host to start capture. Throws if the
    /// desktop has already ended. `ended` reports a later ending once, on the
    /// session's queue, unless the owner lets go first: never wait there for
    /// another queue. It may release the session. No picture is offered once
    /// the desktop ends, though one the decoder already has may return after
    /// `ended`.
    func play(video: @escaping Video, ended: @escaping Ended) throws {
        dispatchPrecondition(condition: .notOnQueue(queue))
        try queue.sync {
            switch phase {
            case .ended(let reason): throw Failure.ended(reason)
            case .playing: return
            case .launched: break
            }
            let receiver: DirectClientMedia
            do {
                receiver = try makeMedia(reply.media, link.transport, video, { [weak self] message in
                    self?.channel.send(.media(message))
                }, { [weak self] _ in
                    self?.queue.async { self?.mediaFailed() }
                })
            } catch {
                finish(.mediaFailed, notify: true)
                throw Failure.ended(.mediaFailed)
            }
            media = receiver
            suggestion.withLock { $0 = .receiver(receiver) }
            self.ended = ended
            phase = .playing
            receiver.start()
            channel.send(.play)
            if receivesFiles { channel.send(.media(SharingDestination.macDownloads.wire)) }
            accepting.withLock { $0 = reply.inputAllowed }
        }
    }

    /// One GameStream input payload. False if the host does not accept input
    /// from this device, the desktop is not playing or the payload is invalid.
    @discardableResult
    func send(input payload: Data) -> Bool {
        guard (1...DirectControlFrame.maximumInput).contains(payload.count),
              accepting.withLock({ $0 }) else { return false }
        channel.send(.input(payload))
        return true
    }

    /// The one additional reliable stream on this desktop's connection.
    func openStream(on queue: DispatchQueue, timeout: Duration = .seconds(5)) async throws -> NWConnection {
        try await link.transport.openStream(on: queue, timeout: timeout)
    }

    /// The latest round trip measured on the control stream.
    var estimatedRTT: Duration? { channel.estimatedRTT }

    /// The receiver's suggestion for the next automatic session, in percent.
    /// Its last one remains readable once the desktop ends, including in `ended`.
    /// Readable from any thread, including a picture still decoding while the
    /// session's queue ends the desktop, since it never waits for that queue.
    var bitrateAdjustmentPercent: Int {
        // Copied out first, so no lock is held while the receiver answers.
        switch suggestion.withLock({ $0 }) {
        case .receiver(let media): media.bitrateAdjustmentPercent
        case .final(let percent): percent
        }
    }

    /// End the desktop from this side. Idempotent.
    func stop() {
        queue.async { [self] in finish(.disconnected, notify: true) }
    }

    fileprivate func handle(_ result: Result<DirectControlMessage, Error>) {
        dispatchPrecondition(condition: .onQueue(queue))
        if case .ended = phase { return }
        switch result {
        case .success(.media(let message)):
            media?.receiveControl(message)
        case .success(.end(let reason)):
            finish(reason, notify: false)
        case .failure(let error):
            let reason = Self.reason(for: error)
            finish(reason, notify: reason != .disconnected)
        case .success:
            finish(.protocolError, notify: true)
        }
    }

    /// Media stops first when the link itself goes: its datagrams stop or its
    /// connection closes. The control stream then knows the real reason.
    private func mediaFailed() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard case .playing = phase else { return }
        if channel.silence >= Self.silentLink { return finish(.timedOut, notify: true) }
        // A host's ending or a closed stream arrives within moments.
        queue.asyncAfter(deadline: .now() + Self.endingGrace) { [weak self] in
            self?.finish(.mediaFailed, notify: true)
        }
    }

    private func finish(_ reason: DirectEndReason, notify: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        if case .ended = phase { return }
        phase = .ended(reason)
        accepting.withLock { $0 = false }
        if let media {
            // Never waits for a picture the decoder still has, so a stuck
            // decode cannot hold the host, the link or the ending.
            media.cancel()
            // Read once it has ended, so a report it was still handling counts.
            let last = media.bitrateAdjustmentPercent
            suggestion.withLock { $0 = .final(last) }
        }
        media = nil
        if notify { channel.finish(.end(reason)) } else { channel.close() }
        queue.asyncAfter(deadline: .now() + Self.endingGrace) { [link] in link.stop() }
        let ended = self.ended
        self.ended = nil
        ended?(reason)
    }

    fileprivate static func reason(for error: Error) -> DirectEndReason {
        switch error {
        case DirectEndReason.timedOut: .timedOut
        case DirectControlError.closed: .disconnected
        default: .protocolError
        }
    }

    /// Owns deliveries until the session exists, then hands them over in order.
    /// It holds the session weakly, so the owner alone decides how long it lasts.
    private final class Router: @unchecked Sendable {
        private var negotiation: CheckedContinuation<DirectLaunchReply, Error>?
        private weak var session: DirectClientSession?
        private var attached = false
        private var early = [Result<DirectControlMessage, Error>]()
        private var negotiating = true
        private var failure: Error?

        /// A failure or cancellation can precede the request itself.
        func begin(_ continuation: CheckedContinuation<DirectLaunchReply, Error>, send: () -> Void) {
            guard negotiating else { return continuation.resume(throwing: failure ?? CancellationError()) }
            negotiation = continuation
            send()
        }

        func receive(_ result: Result<DirectControlMessage, Error>, channel: DirectControlChannel?) {
            guard negotiating else {
                if attached { session?.handle(result) } else { early.append(result) }
                return
            }
            switch result {
            case .success(.launched(let reply)): resolve(.success(reply))
            case .success(.refused(let refusal)): resolve(.failure(Failure.refused(refusal)))
            case .success(.end(let reason)): resolve(.failure(Failure.ended(reason)))
            case .failure(let error): resolve(.failure(Failure.ended(DirectClientSession.reason(for: error))))
            case .success:
                channel?.finish(.end(.protocolError))
                resolve(.failure(Failure.ended(.protocolError)))
            }
        }

        /// The first outcome wins. Later deliveries go to the session.
        func resolve(_ outcome: Result<DirectLaunchReply, Error>) {
            guard negotiating else { return }
            guard let negotiation else {
                if case .failure(let error) = outcome {
                    negotiating = false
                    failure = error
                }
                return
            }
            negotiating = false
            self.negotiation = nil
            negotiation.resume(with: outcome)
        }

        func attach(_ session: DirectClientSession) {
            self.session = session
            attached = true
            early.forEach(session.handle)
            early.removeAll()
        }
    }
}
