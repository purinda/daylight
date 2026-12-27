import Foundation
import Network
import os

/// Streams one direct desktop over an authenticated datagram link: capture,
/// hardware encoding, the existing GameStream packet and parity layouts and
/// a paced datagram train. Stereo Opus goes ahead of video when the launch
/// allows audio. The client's reports steer the video bitrate between a
/// floor and the user's ceiling. The owner creates it after admission and
/// keeps it for one launch. A serial media queue owns all mutable state and
/// runs every callback. Reading a surface and submitting it to VideoToolbox
/// can block, so one job at a time runs on a separate video worker.
final class DirectMediaSender: @unchecked Sendable {
    struct Statistics: Equatable, Sendable {
        var pictures = 0
        var keyframes = 0
        var acceleratedKeyframes = 0
        /// Opus packets sent, parity excluded.
        var audioPackets = 0
        var keyframeRequests = 0
        var forcedKeyframes = 0
        /// Picture intervals skipped because the pacer still held video.
        var skippedTicks = 0
        /// Picture intervals intentionally idle because capture hasn't changed.
        var idleTicks = 0
        var datagrams = 0
        var bytes = 0
        var sendErrors = 0
        #if DAYLIGHT_HOST_METRICS
        /// Local sends awaiting contentProcessed. This is not QUIC bytes in flight.
        var localPending = 0
        #endif
        var peakQueuedDatagrams = 0
        /// The encoder's and pacer's current video target.
        var bitrateKbps = 0
        var reports = 0
        var bitrateChanges = 0
        /// Changes the encoder refused. The pacer still followed them.
        var rateChangeFailures = 0
        /// Loss over the last second, and the newest report's standing queue.
        var lossPercent = 0
        var queueDelayMilliseconds = 0
        /// Pictures larger than the packetizer gives parity, sent as data alone.
        var unprotectedPictures = 0
        /// Keyframe requests traced to a lost picture without parity. Each
        /// held the target at most where pictures keep parity.
        var lostUnprotectedPictures = 0
        /// The highest target while pictures need it to keep parity, or zero.
        var parityCeilingKbps = 0
    }

    /// Check for missing reports this often.
    private static let feedbackInterval = DispatchTimeInterval.milliseconds(250)

    let configuration: DirectMediaConfiguration
    private let desktop: HostDesktop
    private let link: any DirectDatagramLink
    private let queue = DispatchQueue(label: "app.daylight.direct.media.send", qos: .userInteractive)
    private let videoWorker = DispatchQueue(label: "app.daylight.direct.media.video", qos: .userInteractive)
    private let key = DispatchSpecificKey<Bool>()
    private let epoch = DispatchTime.now().uptimeNanoseconds
    private let counters = OSAllocatedUnfairLock(initialState: Statistics())

    // Owned by the queue.
    private enum Phase { case idle, starting, running, stopped }
    private var phase = Phase.idle
    private var sendControl: (@Sendable (Data) -> Void)?
    private var failed: (@Sendable (Error) -> Void)?
    private var source: HostMediaSource?
    private var streamingActivity: HostStreamActivity?
    private var sourceID: UInt64 = 0
    private var nextSourceID: UInt64 = 0
    private struct Candidate {
        let id: UInt64
        let source: HostMediaSource
        let completion: @Sendable (UInt32?) -> Void
        var started = false
        var submittedAt: UInt64?
        var task: Task<Void, Never>?
    }
    private var candidate: Candidate?
    private var encoder: HostVideoEncoder?
    private var audio: DirectAudioSender?
    private let packetizer: DirectVideoSender
    private var pacer: DirectPacer
    private var keyframes = DirectKeyframePolicy()
    /// Created once media runs, so silence counts only from then.
    private var bitrate: DirectBitrateController?
    private var log = DirectSendLog()
    private var encodedBytes: UInt64 = 0
    private var feedbackTimer: DispatchSourceTimer?
    private var videoTimer: DispatchSourceTimer?
    private var audioTimer: DispatchSourceTimer?
    private var pacingTimer: DispatchSourceTimer?
    private var pacingDeadline: UInt64?
    private var keyframeTimer: DispatchSourceTimer?
    private var lastVideoTick: UInt64?
    private var cadence = DirectVideoCadence()
    private var preparingVideo = false
    private var forceKeyframe = true
    private var sequence: UInt32 = 0
    private var consecutiveSendErrors = 0
    /// Video datagrams queued and released so far, and the release count
    /// that completes the first keyframe, for the start that awaits it.
    private var videoQueued = 0
    private var videoReleased = 0
    private var firstKeyframeEnd: Int?
    /// The newest keyframe, and the video datagrams queued once it was,
    /// until its last one leaves.
    private var keyframeEnd: (frame: UInt32, end: Int)?
    private var firstKeyframeSent = false
    private var awaitingFirstKeyframe: CheckedContinuation<Void, Error>?
    /// Pictures handed to the encoder and not yet delivered, by timestamp,
    /// with the target and picture log generation they were submitted
    /// under. The encoder holds at most three.
    private struct Submission {
        let timestamp: UInt32
        let sourceID: UInt64
        let kbps, generation: Int
        #if DAYLIGHT_HOST_METRICS
        var budgetBytes: Int?
        #endif
        #if DEBUG || DAYLIGHT_HOST_METRICS
        let submittedAt = DispatchTime.now().uptimeNanoseconds
        #endif
    }
    private var submissions = [Submission]()
    #if DEBUG || DAYLIGHT_HOST_METRICS
    private var waitingOnStack = false
    let metrics = DirectHostMetrics.enabled ? DirectHostMetrics() : nil
    #endif
    #if DAYLIGHT_HOST_METRICS
    private var trace: DirectRecoveryTrace?
    private var recoveryWindow = RecoveryWindow()
    private var experiment: CongestionExperiment?

    // Synthetic fixtures only. Both arm after the initial keyframe.
    func startRecoveryTrace(paceFromDelivery: Bool, waitForProgress: Bool, compactAudio: Bool,
                            smallKeyframes: Bool, probeDeliveryCapacity: Bool, traceDelivery: Bool,
                            bufferGuard: Bool = false, emergencyBudget: Bool = false) {
        queue.sync {
            bitrate?.paceFromDelivery = paceFromDelivery
            bitrate?.probeDeliveryCapacity = probeDeliveryCapacity
            keyframes.waitForProgress = waitForProgress
            trace = DirectRecoveryTrace(start: now, paceFromDelivery: bitrate?.paceFromDelivery == true,
                                        waitForProgress: keyframes.waitForProgress,
                                        compactAudio: compactAudio, smallKeyframes: smallKeyframes,
                                        probeDeliveryCapacity: bitrate?.probeDeliveryCapacity == true,
                                        traceDelivery: traceDelivery,
                                        bufferGuard: bufferGuard, emergencyBudget: emergencyBudget)
            if bufferGuard || emergencyBudget {
                experiment = CongestionExperiment(bufferGuard: bufferGuard, emergencyBudget: emergencyBudget,
                                                  audio: audio != nil, at: now, released: log.released)
            }
        }
    }

    func recoveryTrace() -> DirectRecoveryTrace? {
        queue.sync {
            guard var snapshot = trace else { return nil }
            if phase != .stopped { snapshot.record(.end, at: now, rates: rates) }
            return snapshot
        }
    }

    private var rates: DirectRecoveryTrace.Rates {
        .init(targetKbps: targetKbps,
              pacingKbps: Int((pacer.bytesPerSecond / 125).rounded()), queuedBytes: pacer.queuedVideoBytes,
              capacityKbps: bitrate?.capacityKbps.map { Int($0.rounded()) },
              releasedKbps: bitrate?.releasedKbps.map { Int($0.rounded()) },
              receivedKbps: bitrate?.latest.map { Int($0.wireKbps.rounded()) })
    }

    private func applyExperiment(_ next: CongestionExperiment, at time: UInt64) {
        guard let previous = experiment else { return }
        experiment = next
        if next.paused != previous.paused {
            if next.paused {
                trace?.discardPending(pacer.discardUnsentVideo())
                // Advance only the local video ordinal. Neither the actual
                // wire sequence nor any delivery count includes a discard.
                videoReleased = videoQueued
                keyframeEnd = nil
            } else {
                forceKeyframe = true
            }
            trace?.transition(next.paused ? .guardPause : .guardResume, at: time, rates: rates)
        }
        if previous.emergency != next.emergency {
            trace?.transition(next.emergency ? .emergencyEnter : .emergencyExit, at: time, rates: rates)
        }
    }
    #endif
    private static let submissionLimit = 8
    private var pictureLog = DirectPictureLog()

    init(configuration: DirectMediaConfiguration, desktop: HostDesktop, link: any DirectDatagramLink,
         sendControl: @escaping @Sendable (Data) -> Void, failed: @escaping @Sendable (Error) -> Void) throws {
        guard link.maximumDatagramLength >= DirectMediaDatagram.headerSize + DirectMediaDatagram.videoStride
        else { throw DirectError.unavailable }
        self.configuration = configuration
        self.desktop = desktop
        self.link = link
        self.sendControl = sendControl
        self.failed = failed
        packetizer = try DirectVideoSender(codec: configuration.codec)
        pacer = DirectPacer(videoKbps: configuration.startBitrateKbps, datagramLength: link.maximumDatagramLength)
        counters.withLock { $0.bitrateKbps = configuration.startBitrateKbps }
        queue.setSpecific(key: key, value: true)
        audio = try configuration.audio ? DirectAudioSender() : nil
        // The direct receiver explicitly requests recovery. Keep a periodic
        // safety net without a large picture interrupting motion every GOP.
        encoder = try HostVideoEncoder(width: configuration.width, height: configuration.height,
                                       fps: configuration.fps, bitrateKbps: configuration.startBitrateKbps,
                                       codec: configuration.codec, maximumKeyframeSeconds: 120) {
            [weak self] bytes, keyframe, ticks in
            self?.queue.async { self?.send(bytes, keyframe: keyframe, ticks: ticks) }
        }
    }

    deinit { stop() }

    var statistics: Statistics { counters.withLock { $0 } }

    #if DAYLIGHT_REFERENCE_STREAM
    /// Call only after stop. A surface read already queued on this worker
    /// can finish after the encoder stops, so settle it before saving IDs.
    func settleReferenceFrames() { videoWorker.sync {} }
    #endif

    /// Open the desktop source and start streaming once it runs. Returns
    /// once every datagram of the first picture, a keyframe, has gone to
    /// the link, as a LAN stream opens input only after its first keyframe.
    /// Waits as long as no picture comes: the owner's deadline ends that.
    /// Throws CancellationError if stopped first. Call once.
    func start() async throws {
        let source: HostMediaSource = try await perform { [self] in
            guard phase == .idle else { throw phase == .stopped ? CancellationError() : DirectError.unavailable }
            phase = .starting
            let opened = try desktop.open(configuration.width, configuration.height, configuration.fps) {
                [weak self] in self?.queue.async { self?.captureFailed(0) }
            }
            self.source = opened
            return opened
        }
        do {
            try await withTaskCancellationHandler {
                try await source.start()
                try await perform { [self] in
                    guard phase == .starting else { throw CancellationError() }
                    phase = .running
                    streamingActivity = desktop.beginStreamingActivity()
                    startVideoClock()
                    if audio != nil { startAudioClock() }
                    startFeedbackClock()
                }
                try await waitForFirstKeyframe()
            } onCancel: { [weak self] in self?.stop() }
        } catch {
            stop()
            throw error
        }
    }

    private func waitForFirstKeyframe() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                if firstKeyframeSent {
                    continuation.resume()
                } else if phase != .running {
                    continuation.resume(throwing: CancellationError())
                } else {
                    awaitingFirstKeyframe = continuation
                }
            }
        }
    }

    func receiveControl(_ message: Data) {
        queue.async { [self] in
            guard phase == .starting || phase == .running, let control = DirectMediaControl(wire: message) else {
                return
            }
            switch control {
            case .keyframeRequest(let newest): requestKeyframe(newestFrame: newest)
            case .report(let report): receiveReport(report)
            // The session answers for the pointer.
            case .bitrate, .pointerPlaces, .pointerPlace: break
            }
        }
    }

    /// Idempotent. Releases capture, the encoder and queued datagrams. No
    /// callback runs after this returns. Safe to call from a callback.
    func stop() {
        if DispatchQueue.getSpecific(key: key) == nil { queue.sync(execute: teardown) } else { teardown() }
    }

    private func perform<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: body)) }
        }
    }

    private var now: UInt64 { DispatchTime.now().uptimeNanoseconds }

    private func teardown() {
        guard phase != .stopped else { return }
        phase = .stopped
        sendControl = nil
        failed = nil
        awaitingFirstKeyframe?.resume(throwing: CancellationError())
        awaitingFirstKeyframe = nil
        for timer in [videoTimer, audioTimer, pacingTimer, keyframeTimer, feedbackTimer] { timer?.cancel() }
        videoTimer = nil
        audioTimer = nil
        feedbackTimer = nil
        audio = nil
        pacingTimer = nil
        keyframeTimer = nil
        candidate?.task?.cancel()
        candidate?.source.stop()
        candidate = nil
        source?.stop()
        source = nil
        // Waits for a delivery in progress, which only queues work here.
        encoder?.stop()
        encoder = nil
        #if DAYLIGHT_HOST_METRICS
        trace?.record(.end, at: now, rates: rates)
        #endif
        pacer.removeQueued()
        streamingActivity = nil
    }

    private func fail(_ error: Error) {
        guard phase != .stopped else { return }
        let failed = self.failed
        teardown()
        failed?(error)
    }

    // MARK: Video

    private func startVideoClock() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / configuration.fps),
                       leeway: .microseconds(500))
        timer.setEventHandler { [weak self] in self?.tick() }
        videoTimer = timer
        timer.resume()
    }

    private func tick() {
        guard phase == .running, let videoTimer else { return }
        #if DAYLIGHT_HOST_METRICS
        if var next = experiment {
            let time = now
            next.tick(at: time, released: log.released)
            if next.paused != experiment?.paused || next.limitKbps != experiment?.limitKbps {
                applyExperiment(next, at: time)
                retarget(nil)
            }
        }
        #endif
        // Count every elapsed interval, including coalesced timer firings.
        lastVideoTick = lastVideoTick.map { $0 + UInt64(max(1, videoTimer.data)) } ?? 0
        prepareLatestVideo()
    }

    /// Keep one job in progress. While busy, replace only the requested
    /// tick so the next job fetches the newest available surface.
    private func prepareLatestVideo() {
        guard phase == .running, !preparingVideo, let tick = lastVideoTick, let encoder else { return }
        // Keep encoding the old screen while the new capture warms up.
        // Once we submit its first IDR, wait for it before encoding more.
        let pending = candidate.flatMap { $0.started && $0.source.hasVideo ? $0 : nil }
        if pending == nil, candidate?.submittedAt != nil { return }
        guard let source = pending?.source ?? source, source.hasVideo else { return }
        if let submitted = pending?.submittedAt, now - submitted < 250_000_000 { return }
        let captureID = pending?.id ?? sourceID
        // The worker may see a newer surface. Recording this earlier generation
        // can repeat a picture but never hides an update between the two reads.
        let generation = (source as? VersionedVideoSource)?.videoGeneration
        let time = now
        let urgent = forceKeyframe || !firstKeyframeSent || pending != nil
        #if DAYLIGHT_HOST_METRICS
        if let experiment, !experiment.canSubmit(at: time, normal: targetKbps, urgent: urgent) {
            counters.withLock { $0.skippedTicks += 1 }
            return
        }
        #endif
        guard cadence.shouldSubmit(generation, forced: urgent, at: time) else {
            counters.withLock { $0.idleTicks += 1 }
            #if DEBUG || DAYLIGHT_HOST_METRICS
            metrics?.deferred(.idle)
            #endif
            return
        }
        // Never let video wait in the pacer for more than one picture interval.
        guard pacer.videoBacklogSeconds <= 1 / Double(configuration.fps) else {
            counters.withLock { $0.skippedTicks += 1 }
            #if DEBUG || DAYLIGHT_HOST_METRICS
            metrics?.deferred(.backlog)
            #endif
            return
        }
        preparingVideo = true
        #if DAYLIGHT_HOST_METRICS
        // One second of the video allocation, before parity and headers.
        let budget = experiment?.emergency == true ? targetKbps * 125 : nil
        experiment?.submitted(at: time)
        #endif
        // The video worker applies any later retarget after this picture.
        if let timestamp = HostVideoEncoder.timestamp(frame: tick, fps: configuration.fps) {
            submissions.append(Submission(timestamp: timestamp, sourceID: captureID, kbps: targetKbps,
                                          generation: pictureLog.generation))
            #if DAYLIGHT_HOST_METRICS
            submissions[submissions.count - 1].budgetBytes = budget
            #endif
            if submissions.count > Self.submissionLimit { submissions.removeFirst() }
        }
        if pending != nil { candidate?.submittedAt = time }
        let force = forceKeyframe || pending != nil
        #if DAYLIGHT_HOST_METRICS
        let reduce = force && pending == nil && firstKeyframeSent && trace?.smallKeyframes == true
            && recoveryWindow.active(at: time)
        let recoveryKbps = Int(bitrate?.capacityKbps ?? Double(targetKbps))
        #endif
        forceKeyframe = false
        videoWorker.async { [weak self] in
            let submitted: Bool
            do {
                if let buffer = source.latestVideo() {
                    #if DAYLIGHT_HOST_METRICS
                    if let budget {
                        try encoder.encodeBudgeted(buffer, frame: tick, forceKeyframe: force, budgetBytes: budget)
                    } else if reduce {
                        try encoder.encodeRecovery(buffer, frame: tick, capacityKbps: recoveryKbps)
                    } else {
                        try encoder.encode(buffer, frame: tick, forceKeyframe: force)
                    }
                    #else
                    try encoder.encode(buffer, frame: tick, forceKeyframe: force)
                    #endif
                    submitted = true
                } else { submitted = false }
            } catch HostVideoEncoder.Failure.backpressure {
                submitted = false
            } catch {
                self?.queue.async { self?.fail(DirectMediaError.encoder) }
                return
            }
            self?.queue.async {
                guard let self, self.encoder === encoder else { return }
                self.preparingVideo = false
                #if DAYLIGHT_HOST_METRICS
                if submitted, reduce { self.trace?.record(.smallRecovery, at: self.now, rates: self.rates) }
                #endif
                if submitted { self.cadence.submitted(generation, forced: urgent, at: time) }
                if !submitted, self.candidate?.id == captureID { self.candidate?.submittedAt = nil }
                if force && !submitted { self.forceKeyframe = true }
                if self.lastVideoTick != tick { self.prepareLatestVideo() }
            }
        }
    }

    private func send(_ bytes: Data, keyframe: Bool, ticks: UInt32) {
        guard phase == .running else { return }
        // An encoder callback can outlive a cancelled switch. Never send
        // pixels whose source cannot be tied to the active selection.
        guard let submission = submitted(ticks) else { forceKeyframe = true; return }
        #if DAYLIGHT_HOST_METRICS
        if experiment?.accepts(submittedAt: submission.submittedAt) == false { return }
        #endif
        let switching = submission.sourceID != sourceID
        if switching && (candidate?.id != submission.sourceID || !keyframe) {
            forceKeyframe = true
            return
        }
        #if DEBUG || DAYLIGHT_HOST_METRICS
        metrics?.frame(nanoseconds: now - submission.submittedAt)
        #endif
        var frame: UInt32?
        var parity = true
        #if DAYLIGHT_HOST_METRICS
        var packets = keyframe && trace?.delivery != nil ? DirectRecoveryTrace.Packets() : nil
        #endif
        let previous = videoQueued
        do {
            try packetizer.packetize(bytes, keyframe: keyframe, ticks: ticks) { packet in
                #if DAYLIGHT_HOST_METRICS
                packets?.observe(packet)
                #endif
                if frame == nil {
                    frame = DirectVideoSender.frame(of: packet)
                    parity = DirectVideoSender.hasParity(packet)
                }
                pacer.enqueue(DirectMediaDatagram.unsent(.video, packet), .video)
                videoQueued += 1
                return true
            }
        } catch {
            // The packetizer requires a keyframe after any failure.
            forceKeyframe = true
            return
        }
        if let frame {
            if switching { adoptCandidate(firstFrame: frame) }
            if keyframe { keyframes.emitted(keyframe: frame) }
            pictureLog.record(.init(frame: frame, bytes: bytes.count, keyframe: keyframe, parity: parity,
                                    kbps: submission.kbps,
                                    generation: submission.generation, time: now))
        }
        // Video leaves in the order it was queued.
        if keyframe, firstKeyframeEnd == nil { firstKeyframeEnd = videoQueued }
        if keyframe, let frame { keyframeEnd = (frame, videoQueued) }
        let time = now
        let accelerated = keyframe && pacer.beginKeyframe(datagrams: videoQueued - previous,
                                                         fps: configuration.fps,
                                                         keyframeKbps: bitrate?.keyframeKbps(at: time), at: time)
        #if DEBUG || DAYLIGHT_HOST_METRICS
        if keyframe, frame != nil { metrics?.queuedKeyframe(at: time, accelerated: accelerated, bytes: bytes.count) }
        #endif
        #if DAYLIGHT_HOST_METRICS
        if let budget = submission.budgetBytes, let frame {
            trace?.budgeted(picture: frame, keyframe: keyframe, bytes: bytes.count, budget: budget,
                            kbps: submission.kbps, at: time)
        }
        if keyframe, let frame {
            trace?.queued(frame, bytes: bytes.count, first: previous + 1, last: videoQueued,
                          rates: rates, at: time, packets: packets)
        }
        #endif
        encodedBytes += UInt64(bytes.count)
        let queued = pacer.queuedDatagrams, unprotected = !parity
        counters.withLock {
            $0.pictures += 1
            if keyframe { $0.keyframes += 1 }
            if accelerated { $0.acceleratedKeyframes += 1 }
            if unprotected { $0.unprotectedPictures += 1 }
            $0.peakQueuedDatagrams = max($0.peakQueuedDatagrams, queued)
        }
        pump()
    }

    /// What a delivered picture was submitted under. Earlier submissions,
    /// which the encoder dropped or never took, are discarded.
    private func submitted(_ ticks: UInt32) -> Submission? {
        while let first = submissions.first, Int32(bitPattern: first.timestamp &- ticks) < 0 {
            submissions.removeFirst()
        }
        guard let first = submissions.first, first.timestamp == ticks else { return nil }
        submissions.removeFirst()
        return first
    }

    /// The target the encoder follows.
    private var targetKbps: Int {
        let normal = bitrate?.kbps ?? configuration.startBitrateKbps
        #if DAYLIGHT_HOST_METRICS
        if let experiment { return experiment.videoKbps(normal: normal) }
        #endif
        return normal
    }

    // MARK: Audio

    private func startAudioClock() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(DirectAudioPacket.duration),
                       leeway: .microseconds(200))
        timer.setEventHandler { [weak self] in self?.audioTick() }
        audioTimer = timer
        timer.resume()
    }

    /// Each elapsed interval is one packet, so playback timing follows the
    /// host clock even when timer firings coalesce.
    private func audioTick() {
        guard phase == .running, let audioTimer, let audio else { return }
        #if DAYLIGHT_HOST_METRICS
        if let experiment, experiment.emergencyBudget { audio.compact = experiment.emergency }
        if trace?.compactAudio == true { audio.compact = recoveryWindow.active(at: now) }
        #endif
        do {
            for _ in 0..<audio.packetsDue(elapsedTicks: max(1, audioTimer.data)) {
                for packet in try audio.next(from: source) {
                    pacer.enqueue(DirectMediaDatagram.unsent(.audio, packet), .audio)
                }
                counters.withLock { $0.audioPackets += 1 }
            }
        } catch {
            return fail(DirectMediaError.encoder)
        }
        pump()
    }

    // MARK: Bitrate

    private func startFeedbackClock() {
        bitrate = DirectBitrateController(startKbps: configuration.startBitrateKbps,
                                          maximumKbps: configuration.maximumBitrateKbps, at: now)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.feedbackInterval, repeating: Self.feedbackInterval,
                       leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self, self.phase == .running else { return }
            #if DAYLIGHT_HOST_METRICS
            let prior = self.bitrate?.pacingKbps
            #endif
            let changed = self.bitrate?.tick(at: self.now)
            self.retarget(changed)
            #if DAYLIGHT_HOST_METRICS
            if changed == nil, let controller = self.bitrate, controller.probeDeliveryCapacity,
               controller.pacingKbps != prior {
                self.pacer.setRate(videoKbps: controller.kbps, capacityKbps: controller.pacingKbps)
            }
            #endif
        }
        feedbackTimer = timer
        timer.resume()
    }

    /// Reports that arrive before media runs have nothing to measure.
    private func receiveReport(_ report: DirectReceiverReport) {
        guard phase == .running, var bitrate else { return }
        let sent = DirectSentTotals(throughHighest: log.released(through: report.highestSequence),
                                    encoded: encodedBytes, released: log.released)
        #if DAYLIGHT_HOST_METRICS
        if keyframes.waitForProgress, report.receivedDatagrams > 0, sent.throughHighest != nil {
            keyframes.reported(through: report.highestSequence)
        }
        #endif
        #if DAYLIGHT_HOST_METRICS
        let previousTarget = bitrate.kbps
        let probes = bitrate.probeCount
        #endif
        let changed = bitrate.receive(report, sent: sent, at: now)
        self.bitrate = bitrate
        pictureLog.reported(highestSequence: report.highestSequence, receivedDatagrams: report.receivedDatagrams)
        pacer.setRate(videoKbps: bitrate.kbps, capacityKbps: bitrate.pacingKbps,
                      keyframeKbps: bitrate.keyframeKbps(at: now))
        #if DAYLIGHT_HOST_METRICS
        if var next = experiment {
            let time = now
            next.observe(report, sent: sent, queueMs: bitrate.queueDelayMilliseconds,
                         loss: bitrate.recentLoss ?? 0, normal: bitrate.kbps, at: time)
            applyExperiment(next, at: time)
        }
        #endif
        let loss = Int(((bitrate.recentLoss ?? 0) * 100).rounded()), queue = bitrate.queueDelayMilliseconds
        let ceiling = bitrate.parityCeilingKbps ?? 0
        counters.withLock {
            $0.reports += 1
            $0.lossPercent = loss
            $0.queueDelayMilliseconds = queue
            $0.parityCeilingKbps = ceiling
        }
        retarget(changed)
        #if DAYLIGHT_HOST_METRICS
        if trace != nil {
            recoveryWindow.observe(at: now, queueMs: bitrate.queueDelayMilliseconds, loss: bitrate.recentLoss ?? 0,
                                   cut: bitrate.kbps < previousTarget)
            if bitrate.probeCount > probes { trace?.record(.capacityProbe, at: now, rates: rates) }
        }
        trace?.record(.feedback, at: now, sequence: report.receivedDatagrams > 0 ? report.highestSequence : nil,
                      rates: rates)
        #endif
        #if DEBUG || DAYLIGHT_HOST_METRICS
        metrics?.feedback(report, target: targetKbps, pacing: pacer.bytesPerSecond / 125)
        #endif
    }

    /// The pacer follows a new target at once and the encoder from its next
    /// picture. The client hears of it for its own evidence. Once the path
    /// has shown its capacity, the pacer releases no faster than that.
    private func retarget(_ changed: Int?) {
        guard phase == .running else { return }
        #if DAYLIGHT_HOST_METRICS
        if let experiment {
            let kbps = targetKbps
            if let limit = experiment.limitKbps {
                pacer.setRate(videoKbps: kbps, capacityKbps: Double(limit))
            } else {
                pacer.setRate(videoKbps: kbps, capacityKbps: bitrate?.pacingKbps,
                              keyframeKbps: bitrate?.keyframeKbps(at: now))
            }
            if counters.withLock({ $0.bitrateKbps }) != kbps { applyTarget(kbps) }
            return
        }
        #endif
        guard let kbps = changed else { return }
        pacer.setRate(videoKbps: kbps, capacityKbps: bitrate?.pacingKbps)
        applyTarget(kbps)
    }

    private func applyTarget(_ kbps: Int) {
        if let encoder {
            videoWorker.async { [weak self] in
                do {
                    try encoder.setBitrate(kbps: kbps)
                } catch HostVideoEncoder.Failure.stopped {
                    // The sender stopped meanwhile.
                } catch {
                    self?.counters.withLock { $0.rateChangeFailures += 1 }
                }
            }
        }
        counters.withLock {
            $0.bitrateKbps = kbps
            $0.bitrateChanges += 1
        }
        sendControl?(DirectMediaControl.bitrate(kbps: kbps).wire)
        // A higher rate may release a datagram sooner than the timer planned.
        pump()
    }

    // MARK: Keyframes

    private func requestKeyframe(newestFrame: UInt32?) {
        counters.withLock { $0.keyframeRequests += 1 }
        #if DAYLIGHT_HOST_METRICS
        trace?.record(.request, at: now, picture: newestFrame)
        #endif
        protectPictures(newestFrame: newestFrame)
        switch keyframes.request(newestFrame: newestFrame, now: now) {
        case .force: forceNextPicture()
        case .ignore:
            #if DAYLIGHT_HOST_METRICS
            trace?.record(.ignored, at: now, picture: newestFrame)
            #endif
            break
        case .wait(let until):
            #if DAYLIGHT_HOST_METRICS
            trace?.record(.deferred, at: now, picture: newestFrame)
            #endif
            scheduleKeyframe(at: until)
        }
    }

    /// A request traced to a lost picture without parity lowers the target
    /// before the keyframe that answers it is submitted, so that the
    /// keyframe keeps parity.
    private func protectPictures(newestFrame: UInt32?) {
        guard phase == .running, var bitrate,
              let bytesPerKbps = pictureLog.lostWithoutParity(newestFrame: newestFrame, at: now) else { return }
        let changed = bitrate.lostWithoutParity(bytesPerKbps: bytesPerKbps,
                                                limitBytes: packetizer.protectedPictureBytes, at: now)
        self.bitrate = bitrate
        pictureLog.consume()
        let ceiling = bitrate.parityCeilingKbps ?? 0
        counters.withLock {
            $0.lostUnprotectedPictures += 1
            $0.parityCeilingKbps = ceiling
        }
        retarget(changed)
    }

    private func forceNextPicture() {
        forceKeyframe = true
        #if DAYLIGHT_HOST_METRICS
        trace?.record(.force, at: now)
        #endif
        counters.withLock { $0.forcedKeyframes += 1 }
    }

    private func scheduleKeyframe(at deadline: UInt64) {
        if keyframeTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                guard let self, self.phase == .running, self.keyframes.fire(now: self.now) else { return }
                self.forceNextPicture()
            }
            timer.resume()
            keyframeTimer = timer
        }
        keyframeTimer?.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), leeway: .milliseconds(1))
    }

    // MARK: Pacing

    /// Release whatever the pacer allows now, then wait for a completion or
    /// the time at which the next datagram may leave.
    private func pump() {
        guard phase == .running else { return }
        let time = now
        let sent = UInt32(truncatingIfNeeded: (time - epoch) / 1000)
        while true {
            switch pacer.next(now: time) {
            case .send(var datagram, let priority):
                DirectMediaDatagram.stamp(&datagram, sequence: sequence, sent: sent)
                let size = datagram.count
                log.release(sequence, bytes: size)
                sequence &+= 1
                counters.withLock {
                    $0.datagrams += 1
                    $0.bytes += size
                    #if DAYLIGHT_HOST_METRICS
                    if trace != nil { $0.localPending = pacer.inFlight }
                    #endif
                }
                link.sendDatagram(datagram) { [weak self] error in
                    self?.queue.async { self?.completed(error) }
                }
                #if DAYLIGHT_HOST_METRICS
                if priority == .audio {
                    trace?.releasedAudio(bytes: size, compact: datagram[DirectMediaDatagram.headerSize + 1]
                                         == DirectAudioPacket.compactType)
                }
                #endif
                if priority == .video {
                    videoReleased += 1
                    #if DAYLIGHT_HOST_METRICS
                    trace?.released(video: videoReleased, bytes: size, sequence: sequence &- 1, at: time)
                    #endif
                    if !firstKeyframeSent, let end = firstKeyframeEnd, videoReleased >= end {
                        firstKeyframeSent = true
                        awaitingFirstKeyframe?.resume()
                        awaitingFirstKeyframe = nil
                    }
                    if let keyframe = keyframeEnd, videoReleased >= keyframe.end {
                        keyframeEnd = nil
                        keyframes.sent(keyframe: keyframe.frame, at: time, finalSequence: sequence &- 1)
                        #if DEBUG || DAYLIGHT_HOST_METRICS
                        metrics?.releasedKeyframe(at: now)
                        #endif
                    }
                }
            case .blocked:
                #if DEBUG || DAYLIGHT_HOST_METRICS
                if !waitingOnStack {
                    waitingOnStack = true
                    metrics?.stackBlocked(true, at: now)
                }
                #endif
                return
            case .idle:
                return
            case .wait(let until):
                return schedulePacing(at: until)
            }
        }
    }

    private func schedulePacing(at deadline: UInt64) {
        if let pacingDeadline, pacingDeadline <= deadline { return }
        pacingDeadline = deadline
        if pacingTimer == nil {
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.setEventHandler { [weak self] in
                self?.pacingDeadline = nil
                self?.pump()
            }
            timer.resume()
            pacingTimer = timer
        }
        pacingTimer?.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), leeway: .microseconds(50))
    }

    private func completed(_ error: NWError?) {
        guard phase == .running else { return }
        #if DEBUG || DAYLIGHT_HOST_METRICS
        if waitingOnStack {
            waitingOnStack = false
            metrics?.stackBlocked(false, at: now)
        }
        #endif
        pacer.completed(failed: error != nil)
        #if DAYLIGHT_HOST_METRICS
        if trace != nil { counters.withLock { $0.localPending = pacer.inFlight } }
        #endif
        if let error {
            counters.withLock { $0.sendErrors += 1 }
            consecutiveSendErrors += 1
            // A cancelled flow never recovers. Persistent refusals mean the same.
            if error == .posix(.ECANCELED) || consecutiveSendErrors >= 64 { return fail(DirectMediaError.link) }
        } else {
            consecutiveSendErrors = 0
        }
        pump()
    }
}

extension DirectMediaSender: DirectHostMedia {
    /// The pipeline a direct host session starts once its client plays.
    static let make: DirectHostMediaFactory = { configuration, desktop, transport, sendControl, failed in
        try DirectMediaSender(configuration: configuration, desktop: desktop, link: transport,
                              sendControl: sendControl, failed: failed)
    }
}

extension DirectMediaSender: DirectDisplayMedia {
    /// Keep the transport, packet sequence, audio clock, codec and feedback
    /// history. Only the capture source changes. One warm-up at a time.
    func switchDisplay(to open: @escaping HostDesktop.Open, completion: @escaping @Sendable (UInt32?) -> Void) {
        queue.async { [self] in
            guard phase == .running, firstKeyframeSent, candidate == nil else {
                if phase != .stopped { completion(nil) }
                return
            }
            nextSourceID &+= 1
            let id = nextSourceID
            let opened: HostMediaSource
            do {
                opened = try open(configuration.width, configuration.height, configuration.fps) { [weak self] in
                    self?.queue.async { self?.captureFailed(id) }
                }
            } catch {
                completion(nil)
                return
            }
            candidate = Candidate(id: id, source: opened, completion: completion)
            candidate?.task = Task { [weak self] in
                do {
                    try await opened.start()
                    self?.queue.async {
                        guard self?.candidate?.id == id else { return }
                        self?.candidate?.started = true
                    }
                } catch {
                    self?.queue.async { self?.discardCandidate(id) }
                }
            }
            queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in self?.discardCandidate(id) }
        }
    }

    private func captureFailed(_ id: UInt64) {
        if id == sourceID { fail(DirectMediaError.capture) }
        else { discardCandidate(id) }
    }

    private func discardCandidate(_ id: UInt64) {
        guard let pending = candidate, pending.id == id else { return }
        candidate = nil
        pending.task?.cancel()
        pending.source.stop()
        // The encoder may have seen the other screen. Start a fresh chain
        // on the original screen even if that job is still completing.
        if pending.submittedAt != nil { forceKeyframe = true }
        pending.completion(nil)
    }

    private func adoptCandidate(firstFrame: UInt32) {
        guard let pending = candidate else { return }
        let previous = source
        candidate = nil
        sourceID = pending.id
        source = pending.source
        previous?.stop()
        pending.completion(firstFrame)
    }
}
