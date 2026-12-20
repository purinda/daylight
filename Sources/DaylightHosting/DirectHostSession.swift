import DaylightPairing
import Foundation
import Network

/// Host media for one direct desktop, supplied by the media pipeline.
protocol DirectHostMedia: AnyObject, Sendable {
    /// Opens the desktop source. The first picture is a keyframe.
    func start() async throws
    func receiveControl(_ message: Data)
    /// Idempotent. No callbacks follow its return.
    func stop()
}

typealias DirectHostMediaFactory = @Sendable (
    _ configuration: DirectMediaConfiguration, _ desktop: HostDesktop, _ transport: DirectTransport,
    _ sendControl: @escaping @Sendable (Data) -> Void, _ failed: @escaping @Sendable (Error) -> Void
) throws -> DirectHostMedia

/// The runtime's decision for one launch request on a direct link.
struct DirectAdmission: Sendable {
    let id: UUID
    let reply: DirectLaunchReply
    let desktop: HostDesktop
    let media: DirectHostMediaFactory
}

/// The host side of one direct desktop: launch negotiation, input and the
/// ending. The runtime admits a launch with the same saved access as a LAN
/// launch. A link that never sends a valid launch gains nothing.
///
/// The session calls the runtime only asynchronously, so the runtime may end
/// it synchronously from its own queue. Once `end` returns, no further input
/// reaches the desktop and media has stopped.
final class DirectHostSession: @unchecked Sendable {
    typealias Decision = Result<DirectAdmission, DirectRefusal>
    typealias Admit = @Sendable (DirectLaunchRequest, DirectHostSession,
                                 _ decide: @escaping @Sendable (Decision) -> Void) -> Void
    typealias Streaming = @Sendable (DirectHostSession, UUID, DirectMediaConfiguration) -> Void
    typealias Ended = @Sendable (DirectHostSession, DirectEndReason) -> Void

    private enum Phase { case idle, awaitingLaunch, admitting, awaitingPlay, starting, running, ended }

    /// A link must ask for a desktop promptly. It holds no host resources until then.
    private let launchTimeout: DispatchTimeInterval
    /// Matches the LAN wait for PLAY. The desktop stays reserved meanwhile.
    private let playTimeout: DispatchTimeInterval
    /// An ending is best effort. The link closes after this delay regardless.
    static let endingGrace: DispatchTimeInterval = .milliseconds(300)

    /// The verified pairing certificate of the controller.
    let peer: Data
    private let link: DirectSession
    private let queue = DispatchQueue(label: "app.daylight.direct.host", qos: .userInteractive)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let channel: DirectControlChannel
    private var phase = Phase.idle
    private var admission: DirectAdmission?
    private var media: DirectHostMedia?
    private var input: HostInputSink?
    private var timers = [DispatchSourceTimer]()
    private var streaming: Streaming?
    private var ended: Ended?

    init(link: DirectSession, peer: Data, launchTimeout: DispatchTimeInterval = .seconds(10),
         playTimeout: DispatchTimeInterval = .seconds(20)) {
        self.link = link
        self.peer = peer
        self.launchTimeout = launchTimeout
        self.playTimeout = playTimeout
        channel = DirectControlChannel(connection: link.transport.connection, queue: queue)
        queue.setSpecific(key: queueKey, value: true)
    }

    var isRevoked: Bool { link.isRevoked }

    /// The one additional stream the client opens on this desktop's
    /// connection. Waiting ends when the link closes.
    func acceptStream(on queue: DispatchQueue) async throws -> NWConnection {
        try await link.transport.acceptStream(on: queue)
    }

    /// Read the link until it ends. The runtime decides every launch request.
    func start(admit: @escaping Admit, streaming: @escaping Streaming, ended: @escaping Ended) {
        queue.async { [self] in
            guard phase == .idle else { return }
            phase = .awaitingLaunch
            self.streaming = streaming
            self.ended = ended
            channel.start { [weak self] result in self?.handle(result, admit: admit) }
            schedule(after: launchTimeout) { [weak self] in
                guard let self, self.phase == .awaitingLaunch else { return }
                self.finish(.protocolError, notify: true)
            }
        }
    }

    /// Whether this session's link holds `lease`.
    func holds(_ lease: DirectPeerLease) -> Bool { link.lease === lease }

    /// End the desktop for a runtime reason. Never call this from a queue the
    /// media pipeline can block on. Media has stopped when this returns.
    func end(_ reason: DirectEndReason) {
        if DispatchQueue.getSpecific(key: queueKey) == true { finish(reason, notify: true) }
        else { queue.sync { finish(reason, notify: true) } }
    }

    private func fail(_ reason: DirectEndReason) {
        queue.async { [self] in finish(reason, notify: true) }
    }

    private func handle(_ result: Result<DirectControlMessage, Error>, admit: Admit) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard phase != .ended else { return }
        switch result {
        case .failure(DirectRefusal.unsupportedVersion) where phase == .awaitingLaunch:
            refuse(.unsupportedVersion)
        case .failure(let error):
            let reason: DirectEndReason = switch error {
            case DirectEndReason.timedOut: .timedOut
            case DirectControlError.closed: .disconnected
            default: .protocolError
            }
            finish(reason, notify: reason != .disconnected)
        case .success(.launch(let request)) where phase == .awaitingLaunch:
            phase = .admitting
            admit(request, self) { [weak self] decision in
                self?.queue.async { self?.admitted(decision) }
            }
        case .success(.play) where phase == .awaitingPlay:
            play()
        case .success(.input(let payload)) where phase == .starting || phase == .running:
            guard let sink = input else { return }
            // A lost macOS permission or local takeover retires the device.
            guard sink.isAuthorized else { return retireInput() }
            sink.receive(payload)
        case .success(.input) where phase == .awaitingPlay, .success(.media) where phase == .awaitingPlay:
            // A client may send these as soon as it presents. Nothing reaches
            // the desktop or the encoder before capture starts.
            break
        case .success(.media(let message)) where phase == .starting || phase == .running:
            media?.receiveControl(message)
        case .success(.end):
            finish(.disconnected, notify: false)
        case .success:
            finish(.protocolError, notify: true)
        }
    }

    private func admitted(_ decision: Decision) {
        guard phase == .admitting else { return }
        switch decision {
        case .failure(let refusal): refuse(refusal)
        case .success(let granted): launch(granted)
        }
    }

    private func refuse(_ refusal: DirectRefusal) {
        phase = .ended
        cancelTimers()
        channel.finish(.refused(refusal))
        closeLink()
        ended?(self, .disconnected)
        ended = nil
        streaming = nil
    }

    private func launch(_ granted: DirectAdmission) {
        admission = granted
        let configuration = granted.reply.media
        do {
            media = try granted.media(configuration, granted.desktop, link.transport, { [weak self] message in
                self?.channel.send(.media(message))
            }, { [weak self] _ in self?.fail(.mediaFailed) })
        } catch {
            return finish(.mediaFailed, notify: true)
        }
        phase = .awaitingPlay
        channel.send(.launched(granted.reply))
        schedule(after: playTimeout) { [weak self] in
            guard let self, self.phase == .awaitingPlay else { return }
            self.finish(.timedOut, notify: true)
        }
    }

    private func play() {
        guard let granted = admission, let media else { return finish(.protocolError, notify: true) }
        phase = .starting
        let configuration = granted.reply.media
        if granted.reply.inputAllowed {
            input = granted.desktop.input?(configuration.width, configuration.height)
            // Held keys and buttons must not outlive a lost permission, even
            // when no further input arrives to notice it.
            schedule(after: .milliseconds(500), repeating: .milliseconds(500)) { [weak self] in
                guard let self, let sink = self.input, !sink.isAuthorized else { return }
                self.retireInput()
            }
        }
        let id = granted.id
        Task { [weak self] in
            do {
                try await media.start()
                self?.queue.async {
                    guard let self, self.phase == .starting, self.admission?.id == id else { return }
                    self.phase = .running
                    self.streaming?(self, id, configuration)
                }
            } catch {
                self?.fail(.mediaFailed)
            }
        }
    }

    private func retireInput() {
        input?.releaseAll()
        input = nil
    }

    private func finish(_ reason: DirectEndReason, notify: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard phase != .ended else { return }
        phase = .ended
        cancelTimers()
        media?.stop()
        media = nil
        retireInput()
        if notify { channel.finish(.end(reason)) } else { channel.close() }
        closeLink()
        ended?(self, reason)
        ended = nil
        streaming = nil
    }

    /// Give a final message a moment to leave, then close regardless.
    private func closeLink() {
        queue.asyncAfter(deadline: .now() + Self.endingGrace) { [link] in link.stop() }
    }

    private func schedule(after delay: DispatchTimeInterval, repeating interval: DispatchTimeInterval = .never,
                          _ handler: @escaping () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay, repeating: interval)
        timer.setEventHandler(handler: handler)
        timers.append(timer)
        timer.resume()
    }

    private func cancelTimers() {
        timers.forEach { $0.cancel() }
        timers.removeAll()
    }
}
