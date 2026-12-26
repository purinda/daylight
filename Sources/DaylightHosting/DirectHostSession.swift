import DaylightPairing
import Foundation
import Network
import os

/// Host media for one direct desktop, supplied by the media pipeline.
protocol DirectHostMedia: AnyObject, Sendable {
    /// Opens the desktop source and returns once the first picture, a
    /// keyframe, has been handed to the link. Waits while no picture comes.
    /// Input reaches the desktop only after this returns. Throws
    /// `CancellationError` if `stop` runs meanwhile.
    func start() async throws
    func receiveControl(_ message: Data)
    /// Idempotent. No callbacks follow its return.
    func stop()
}

typealias DirectHostMediaFactory = @Sendable (
    _ configuration: DirectMediaConfiguration, _ desktop: HostDesktop, _ transport: DirectTransport, _ overInternet: Bool,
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
///
/// As on LAN, input reaches the desktop only once the first keyframe has
/// been sent, and a desktop whose first picture does not leave in time ends.
final class DirectHostSession: @unchecked Sendable {
    /// How long each step of a desktop may wait before it ends.
    struct Timeouts: Sendable {
        /// A link must ask for a desktop promptly. It holds no host resources until then.
        var launch: DispatchTimeInterval = .seconds(10)
        /// Matches the LAN wait for PLAY. The desktop stays reserved meanwhile.
        var play: DispatchTimeInterval = .seconds(20)
        /// Matches the LAN wait for a first picture after PLAY.
        var start: DispatchTimeInterval = .seconds(10)

        static let standard = Timeouts()
    }

    typealias Decision = Result<DirectAdmission, DirectRefusal>
    typealias Admit = @Sendable (DirectLaunchRequest, DirectHostSession,
                                 _ decide: @escaping @Sendable (Decision) -> Void) -> Void
    typealias Streaming = @Sendable (DirectHostSession, UUID, DirectMediaConfiguration) -> Void
    typealias Ended = @Sendable (DirectHostSession, DirectEndReason) -> Void

    private enum Phase { case idle, awaitingLaunch, admitting, awaitingPlay, starting, running, ended }

    private let timeouts: Timeouts
    /// An ending is best effort. The link closes after this delay regardless.
    static let endingGrace: DispatchTimeInterval = .milliseconds(300)

    /// The verified pairing certificate of the controller.
    let peer: Data
    private let link: DirectSession
    private let queue = DispatchQueue(label: "app.daylight.direct.host", qos: .userInteractive)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let channel: DirectControlChannel
    #if DEBUG || DAYLIGHT_HOST_METRICS
    private var metricsStarted: ContinuousClock.Instant?
    #endif
    private var phase = Phase.idle {
        didSet { if phase == .ended { endedFlag.withLock { $0 = true } } }
    }
    private let endedFlag = OSAllocatedUnfairLock(initialState: false)
    private var admission: DirectAdmission?
    private var media: DirectHostMedia?
    private var input: HostInputSink?
    private var pointer: HostPointerReporter?
    private var wantsCursor = false
    private var processedInputs: UInt32 = 0
    // Chosen once on the session queue before starting capture. Only the
    // media queue reads it afterwards, when opening this desktop's source.
    private let separateCursor = OSAllocatedUnfairLock(initialState: false)
    private var timers = [DispatchSourceTimer]()
    private var streaming: Streaming?
    private var ended: Ended?

    init(link: DirectSession, peer: Data, timeouts: Timeouts = .standard) {
        self.link = link
        self.peer = peer
        self.timeouts = timeouts
        channel = DirectControlChannel(connection: link.transport.connection, queue: queue)
        queue.setSpecific(key: queueKey, value: true)
    }

    var isRevoked: Bool { link.isRevoked }
    var source: HostSource? { link.source }

    /// Whether the desktop has ended or been refused, from any queue. An
    /// ended session never gains a desktop.
    var hasEnded: Bool { endedFlag.withLock { $0 } }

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
            schedule(after: timeouts.launch) { [weak self] in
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
        case .success(.media(let message)) where phase == .awaitingPlay:
            if message == HostCursor.request { wantsCursor = true }
        case .success(.input(let payload)) where phase == .starting || phase == .running:
            // Count every message after PLAY, including keys, unsupported
            // inputs and motion suppressed before the first picture. This
            // counts processed messages, not events posted to WindowServer.
            processedInputs &+= 1
            guard phase == .running, let sink = input else { return }
            // A lost macOS permission or local takeover retires the device.
            guard sink.isAuthorized else { return retireInput() }
            sink.receive(payload)
        case .success(.input) where phase == .awaitingPlay:
            // A client may send these as soon as it presents. As on LAN,
            // nothing reaches the desktop before the first keyframe has left,
            // and nothing is kept to replay later.
            break
        case .success(.media(let message)) where phase == .starting || phase == .running:
            #if DEBUG || DAYLIGHT_HOST_METRICS
            if let metrics = channel.hostMetrics, let ms = DirectHostMetrics.recoveryMilliseconds(message) {
                metrics.recovered(milliseconds: ms)
                return
            }
            #endif
            if case .pointerPlaces(let wanted)? = DirectMediaControl(wire: message) {
                // Zoom may stop following, but an independent cursor is
                // required throughout playback once omitted from capture.
                if !separateCursor.withLock({ $0 }) { pointer?.request(wanted) }
            } else if message != HostCursor.request { media?.receiveControl(message) }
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
        var desktop = granted.desktop
        if let cursor = desktop.cursor, granted.reply.inputAllowed, desktop.input != nil {
            let standard = desktop.open
            desktop.open = { [separateCursor] width, height, fps, failed in
                let open = separateCursor.withLock { $0 } ? cursor.open : standard
                return try open(width, height, fps, failed)
            }
        }
        do {
            media = try granted.media(configuration, desktop, link.transport, source == nil, { [weak self] message in
                self?.channel.send(.media(message))
            }, { [weak self] _ in self?.fail(.mediaFailed) })
        } catch {
            return finish(.mediaFailed, notify: true)
        }
        phase = .awaitingPlay
        channel.send(.launched(granted.reply))
        schedule(after: timeouts.play) { [weak self] in
            guard let self, self.phase == .awaitingPlay else { return }
            self.finish(.timedOut, notify: true)
        }
    }

    private func play() {
        guard let granted = admission, let media else { return finish(.protocolError, notify: true) }
        phase = .starting
        let configuration = granted.reply.media
        let send: HostPointerReporter.Send = { [channel] message, sent in
            channel.send(.media(message)) { _ in sent() }
        }
        if wantsCursor, granted.reply.inputAllowed, granted.desktop.input != nil,
           let sample = granted.desktop.cursor?.begin() {
            separateCursor.withLock { $0 = true }
            pointer = HostPointerReporter(queue: queue, record: { [weak self] in
                let cursor = sample(configuration.width, configuration.height, self?.input)
                return cursor.wire(acknowledging: self?.processedInputs ?? 0)
            }, send: send)
            pointer?.request(true)
        } else if let place = granted.desktop.pointer {
            pointer = HostPointerReporter(queue: queue, place: {
                place(configuration.width, configuration.height)
            }, send: send)
        }
        let id = granted.id
        // A first picture that never leaves would otherwise hold the desktop
        // and its link indefinitely, since keepalives continue.
        schedule(after: timeouts.start) { [weak self] in
            guard let self, self.phase == .starting else { return }
            self.finish(.mediaFailed, notify: true)
        }
        Task { [weak self] in
            do {
                try await media.start()
                self?.queue.async { self?.running(id) }
            } catch {
                self?.fail(.mediaFailed)
            }
        }
    }

    /// The first keyframe has been sent. Only now does the desktop open its
    /// input device. A start that completes after the desktop ended changes
    /// nothing.
    private func running(_ id: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard phase == .starting, let granted = admission, granted.id == id else { return }
        phase = .running
        let configuration = granted.reply.media
        #if DEBUG || DAYLIGHT_HOST_METRICS
        if let metrics = (media as? DirectMediaSender)?.metrics {
            channel.hostMetrics = metrics
            channel.send(.media(DirectHostMetrics.requestRecoveryTiming(true)))
            metricsStarted = .now
            metrics.record(local: source != nil, configuration: configuration, elapsed: .zero, final: false)
            schedule(after: .seconds(30), repeating: .seconds(30)) { [weak self] in
                self?.reportMetrics(ending: false)
            }
        }
        #endif
        if granted.reply.inputAllowed {
            input = granted.desktop.input?(configuration.width, configuration.height)
            // Held keys and buttons must not outlive a lost permission, even
            // when no further input arrives to notice it.
            schedule(after: .milliseconds(500), repeating: .milliseconds(500)) { [weak self] in
                guard let self, let sink = self.input, !sink.isAuthorized else { return }
                self.retireInput()
            }
        }
        pointer?.begin()
        streaming?(self, id, configuration)
    }

    #if DEBUG || DAYLIGHT_HOST_METRICS
    private func reportMetrics(ending: Bool) {
        guard let start = metricsStarted, let configuration = admission?.reply.media else { return }
        let elapsed = start.duration(to: .now)
        let final = ending || elapsed >= .seconds(DirectHostMetrics.seconds)
        channel.hostMetrics?.record(local: source != nil, configuration: configuration,
                                    elapsed: elapsed, final: final)
        if final {
            if !ending { channel.send(.media(DirectHostMetrics.requestRecoveryTiming(false))) }
            metricsStarted = nil
            channel.hostMetrics = nil
        }
    }
    #endif

    private func retireInput() {
        input?.releaseAll()
        input = nil
    }

    private func finish(_ reason: DirectEndReason, notify: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard phase != .ended else { return }
        phase = .ended
        cancelTimers()
        #if DEBUG || DAYLIGHT_HOST_METRICS
        reportMetrics(ending: true)
        #endif
        media?.stop()
        media = nil
        pointer?.stop()
        pointer = nil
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
