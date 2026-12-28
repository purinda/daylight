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
    let destinationHint = SharingDestinationHint()
    private let link: DirectSession
    private let queue = DispatchQueue(label: "app.daylight.direct.host", qos: .userInteractive)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let channel: DirectControlChannel
    #if DEBUG || DAYLIGHT_HOST_METRICS
    private var metricsStarted: ContinuousClock.Instant?
    #endif
    #if DAYLIGHT_REFERENCE_STREAM
    private var referenceStart: ReferenceHost.Start?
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
    private var followsPointer = false
    private var requestedDisplays = false
    private var advertisedDisplays: [HostDisplays.Entry] = []
    private var currentDesktop: HostDesktop?
    private var handoff: Handoff?
    private var nextSelection = ContinuousClock.now
    private struct Handoff {
        let choice: DirectDisplayControl.Choice
        let target: HostDisplays.Entry
        let desktop: HostDesktop
        let sample: HostCursorSource.Sample?
        let controlling: Bool
        var awaitingDecode = false
    }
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
            guard phase == .running, handoff == nil, let sink = input else { return }
            // A lost macOS permission or local takeover retires the device.
            guard sink.isAuthorized else { return retireInput() }
            sink.receive(payload)
        case .success(.input) where phase == .awaitingPlay:
            // A client may send these as soon as it presents. As on LAN,
            // nothing reaches the desktop before the first keyframe has left,
            // and nothing is kept to replay later.
            break
        case .success(.media(let message)) where phase == .starting || phase == .running:
            if let destination = SharingDestination(wire: message) {
                if admission?.reply.sharing.contains(.sendFiles) == true { destinationHint.record(destination) }
                return
            }
            #if DEBUG || DAYLIGHT_HOST_METRICS
            if let metrics = channel.hostMetrics, let ms = DirectHostMetrics.recoveryMilliseconds(message) {
                metrics.recovered(milliseconds: ms)
                return
            }
            #endif
            if let display = DirectDisplayControl(message) {
                handleDisplay(display)
                return
            }
            if case .pointerPlaces(let wanted)? = DirectMediaControl(wire: message) {
                // Zoom may stop following, but an independent cursor is
                // required throughout playback once omitted from capture.
                followsPointer = wanted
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
            media = try granted.media(configuration, desktop, link.transport, { [weak self] message in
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
        #if DAYLIGHT_REFERENCE_STREAM
        if granted.desktop.reference != nil {
            referenceStart = ReferenceHost.Start()
            // Bound the host even when a connected controller never ends
            // its 150-second run or keeps sending feedback after a stall.
            schedule(after: ReferenceHost.limit) { [weak self] in self?.finish(.timedOut, notify: true) }
        }
        #endif
        currentDesktop = granted.desktop
        let sample = wantsCursor && granted.reply.inputAllowed && granted.desktop.input != nil
            ? granted.desktop.cursor?.begin() : nil
        separateCursor.withLock { $0 = sample != nil }
        installPointer(for: granted.desktop, configuration: configuration, sample: sample)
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
        #if DAYLIGHT_REFERENCE_STREAM
        // The same synthetic desktop serves both local and account sessions.
        // Wait until the first keyframe has left the pacer, as in loopback.
        if granted.desktop.reference != nil, let sender = media as? DirectMediaSender {
            sender.startRecoveryTrace(paceFromDelivery: false, waitForProgress: false, compactAudio: false,
                                      smallKeyframes: false, probeDeliveryCapacity: false, traceDelivery: false,
                                      bufferGuard: true, emergencyBudget: true)
        }
        #endif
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
        if requestedDisplays { advertiseDisplays() }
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
        #if DAYLIGHT_REFERENCE_STREAM
        let measurements = channel.hostMetrics?.referenceMeasurements
        #endif
        #if DEBUG || DAYLIGHT_HOST_METRICS
        reportMetrics(ending: true)
        #endif
        media?.stop()
        #if DAYLIGHT_REFERENCE_STREAM
        if let start = referenceStart, let reference = admission?.desktop.reference,
           let sender = media as? DirectMediaSender {
            sender.settleReferenceFrames()
            do {
                try reference.finish(start: start, local: source != nil, counters: sender.statistics,
                                     measurements: measurements, recovery: sender.recoveryTrace())
            } catch {
                Logger(subsystem: "app.daylight", category: "benchmark").error("Could not write host measurements")
            }
        }
        #endif
        media = nil
        handoff = nil
        currentDesktop = nil
        if let screens = admission?.desktop.displays?.screens { _ = screens.activate(screens.first) }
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

private extension DirectHostSession {
    func installPointer(for desktop: HostDesktop, configuration: DirectMediaConfiguration,
                        sample: HostCursorSource.Sample?) {
        let send: HostPointerReporter.Send = { [channel] message, sent in
            channel.send(.media(message)) { _ in sent() }
        }
        if let sample {
            pointer = HostPointerReporter(queue: queue, record: { [weak self] in
                let cursor = sample(configuration.width, configuration.height, self?.input)
                return cursor.wire(acknowledging: self?.processedInputs ?? 0)
            }, send: send)
            pointer?.request(true)
        } else if let place = desktop.pointer {
            pointer = HostPointerReporter(queue: queue, place: {
                place(configuration.width, configuration.height)
            }, send: send)
            pointer?.request(followsPointer)
        } else { pointer = nil }
    }

    func advertiseDisplays() {
        guard phase == .running, handoff == nil, let screens = admission?.desktop.displays?.screens else { return }
        let entries = screens.entries
        guard entries != advertisedDisplays,
              let list = DirectDisplayControl.list(entries, active: screens.active.token) else { return }
        advertisedDisplays = entries
        channel.send(.media(list))
    }

    func handleDisplay(_ command: DirectDisplayControl) {
        guard let selection = admission?.desktop.displays, let media = media as? DirectDisplayMedia else { return }
        switch command {
        case .list:
            guard !requestedDisplays else { return }
            requestedDisplays = true
            advertiseDisplays()
            schedule(after: .milliseconds(500), repeating: .milliseconds(500)) { [weak self] in
                self?.advertiseDisplays()
            }
        case .select(let choice):
            guard phase == .running, requestedDisplays, handoff == nil else { return }
            let screens = selection.screens
            guard ContinuousClock.now >= nextSelection,
                  let target = advertisedDisplays.first(where: { $0.token == choice.token }),
                  target != screens.active, screens.entries.contains(target) else {
                channel.send(.media(choice.result(firstFrame: nil)))
                return
            }
            nextSelection = .now + .milliseconds(200)
            let desktop = selection.open(target.display.id)
            let independent = separateCursor.withLock { $0 }
            let sample = independent ? desktop.cursor?.begin() : nil
            guard !independent || sample != nil else {
                channel.send(.media(choice.result(firstFrame: nil)))
                return
            }
            // Release held keys on the old screen before opening the next.
            // An input grant retired earlier cannot be restored by a switch.
            let controlling = input?.isAuthorized == true
            retireInput()
            pointer?.stop()
            handoff = Handoff(choice: choice, target: target, desktop: desktop, sample: sample,
                              controlling: controlling)
            let open = independent ? desktop.cursor?.open ?? desktop.open : desktop.open
            media.switchDisplay(to: open) { [weak self] frame in
                self?.queue.async { self?.didSwitch(choice, firstFrame: frame) }
            }
        case .displayed(let choice):
            guard let change = handoff, change.choice == choice, change.awaitingDecode else { return }
            resumeInteraction(change)
        }
    }

    func didSwitch(_ choice: DirectDisplayControl.Choice, firstFrame: UInt32?) {
        guard phase == .running, let change = handoff, change.choice == choice,
              let granted = admission, let screens = granted.desktop.displays?.screens else { return }
        if firstFrame != nil {
            guard screens.activate(change.target) else { return finish(.mediaFailed, notify: true) }
            currentDesktop = change.desktop
            installPointer(for: change.desktop, configuration: granted.reply.media, sample: change.sample)
            handoff?.awaitingDecode = true
            // Never send input blindly if the new picture couldn't be decoded.
            queue.asyncAfter(deadline: .now() + .seconds(6)) { [weak self] in
                guard let self, self.handoff?.choice == choice else { return }
                self.finish(.timedOut, notify: true)
            }
        }
        channel.send(.media(choice.result(firstFrame: firstFrame)))
        if firstFrame == nil { resumeInteraction(change) }
    }

    private func resumeInteraction(_ change: Handoff) {
        guard let config = admission?.reply.media else { return }
        handoff = nil
        if change.controlling { input = currentDesktop?.input?(config.width, config.height) }
        pointer?.begin()
        advertiseDisplays()
    }
}
