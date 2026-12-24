import CoreMedia
import Foundation
import Network
import os

/// Receives one direct desktop's media datagrams: rebuilds pictures with
/// the existing parity, hands them to the decoder in order and asks the host
/// for a keyframe when loss or the decoder leaves no way forward. Audio, when
/// the launch allows it, plays on an output opened by the first packet.
/// Reports on what arrives let the host steer its bitrate. When pictures
/// stop decoding, whether or not other media still arrives, the receiver
/// asks for keyframes and then fails, so the desktop never takes input
/// behind a frozen picture for long. One serial queue owns the receive
/// loop, its state and the audio output. The owner's callbacks run on
/// delivery queues of their own, so a slow decoder never stalls the link
/// or the feedback, and only a few pictures ever wait for it.
final class DirectMediaReceiver: @unchecked Sendable {
    struct Statistics: Equatable, Sendable {
        var datagrams = 0
        var bytes = 0
        var invalid = 0
        var pictures = 0
        var decoded = 0
        var refused = 0
        var discarded = 0
        /// Times pictures waiting for a slow decoder found no room, so that
        /// decoding resumed at the next keyframe.
        var overflows = 0
        var recoveredPackets = 0
        var skippedPictures = 0
        var keyframeRequests = 0
        /// Opus packets accepted, parity excluded.
        var audioPackets = 0
        var concealedAudio = 0
        /// Lost or late audio packets rebuilt from parity in their turn.
        var recoveredAudio = 0
        /// Packets of concealment added to grow the audio buffer.
        var stretchedAudio = 0
        var lateAudio = 0
        var droppedAudio = 0
        /// Times audio started or resumed after the output drained.
        var audioFills = 0
        var reports = 0
        /// The host's newest video target.
        var bitrateKbps = 0
    }

    /// Repeat an unanswered keyframe request no sooner than this.
    static let keyframeInterval: UInt64 = 250_000_000
    /// After the first datagram, wait this long for the first keyframe.
    static let startupGrace: UInt64 = 300_000_000
    static let firstMediaTimeout: UInt64 = 10_000_000_000
    static let mediaTimeout: UInt64 = 5_000_000_000
    /// Timeouts, keyframe repeats and reports to the host.
    private static let checkInterval = DispatchTimeInterval.nanoseconds(Int(DirectMediaFeedback.reportInterval))
    private static let audioInterval = DispatchTimeInterval.milliseconds(DirectAudioPacket.duration)
    private static let invalidLimit = 256

    let configuration: DirectMediaConfiguration
    private let videoLimits: DirectVideoWatchdog.Limits
    private let link: any DirectDatagramLink
    private let queue = DispatchQueue(label: "app.daylight.direct.media.receive", qos: .userInteractive)
    private let key = DispatchSpecificKey<Bool>()
    private let counters = OSAllocatedUnfairLock(initialState: Statistics())
    private var delivery: DirectMediaDelivery!

    // Owned by the queue.
    private enum Phase { case idle, running, stopped }
    private var phase = Phase.idle
    private let video: DirectVideoReceiver
    private let audio: DirectAudioReceiver?
    private let openAudio: DirectAudioOutputFactory?
    private var audioOutput: (any DirectAudioOutput)?
    private var audioOpened = false
    private var audioTimer: DispatchSourceTimer?
    private var checks: DispatchSourceTimer?
    private var started: UInt64 = 0
    private var lastDatagram: UInt64?
    private var firstVideo: UInt64?
    private var deliveredAny = false
    private var decoderStopped = false
    /// The newest picture the decoder refused since it last decoded one.
    private var refusedFrame: UInt32?
    private var lastKeyframeRequest: UInt64?
    private var videoSinceRequest = 0
    private var watchdog: DirectVideoWatchdog
    /// The decoder's count of accepted pictures at the last check.
    private var decodedPictures = 0
    private var consecutiveInvalid = 0
    private var feedback: DirectMediaFeedback
    private var evidence: DirectBitrateEvidence
    private let adjustment = OSAllocatedUnfairLock(initialState: 0)

    /// `audio` opens the output when the launch allows audio. Without it,
    /// audio is checked and counted but not played. `videoLimits` bound how
    /// long pictures may stop decoding while other media arrives, after
    /// which the receiver fails with `noVideo`. It fails as timed out only
    /// when no media arrives at all.
    init(configuration: DirectMediaConfiguration, link: any DirectDatagramLink,
         video: @escaping @Sendable (Data, CMVideoCodecType) -> Bool, audio: DirectAudioOutputFactory? = nil,
         sendControl: @escaping @Sendable (Data) -> Void, failed: @escaping @Sendable (Error) -> Void,
         videoLimits: DirectVideoWatchdog.Limits = DirectVideoWatchdog.Limits()) throws {
        guard link.maximumDatagramLength >= DirectMediaDatagram.headerSize + DirectMediaDatagram.videoStride
        else { throw DirectError.unavailable }
        self.configuration = configuration
        self.link = link
        self.videoLimits = videoLimits
        self.video = DirectVideoReceiver(codec: configuration.codec)
        self.audio = configuration.audio ? DirectAudioReceiver() : nil
        openAudio = configuration.audio ? audio : nil
        let time = DispatchTime.now().uptimeNanoseconds
        watchdog = DirectVideoWatchdog(limits: videoLimits, at: time)
        feedback = DirectMediaFeedback(at: time)
        evidence = DirectBitrateEvidence(startKbps: configuration.startBitrateKbps,
                                         maximumKbps: configuration.maximumBitrateKbps, at: time)
        counters.withLock { $0.bitrateKbps = configuration.startBitrateKbps }
        queue.setSpecific(key: key, value: true)
        delivery = DirectMediaDelivery(codec: configuration.codec, decode: video, control: sendControl,
                                       failure: failed) { [weak self] frame in
            self?.queue.async { self?.decoderRefused(frame) }
        }
    }

    /// Never waits for the decoder, so the last owner letting go is never held.
    deinit { cancel() }

    var statistics: Statistics {
        var value = counters.withLock { $0 }
        let decoding = delivery.statistics
        value.decoded = decoding.decoded
        value.refused = decoding.refused
        value.discarded = decoding.discarded
        value.overflows = decoding.overflows
        return value
    }

    /// Signed percentage points to apply once to the next automatic
    /// session's rate. Zero means hold. Readable after stop.
    var bitrateAdjustmentPercent: Int { adjustment.withLock { $0 } }

    func start() {
        queue.async { [self] in
            guard phase == .idle else { return }
            phase = .running
            started = now
            watchdog = DirectVideoWatchdog(limits: videoLimits, at: started)
            feedback = DirectMediaFeedback(at: started)
            evidence = DirectBitrateEvidence(startKbps: configuration.startBitrateKbps,
                                             maximumKbps: configuration.maximumBitrateKbps, at: started)
            receiveNext()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.checkInterval, repeating: Self.checkInterval,
                           leeway: .milliseconds(10))
            timer.setEventHandler { [weak self] in self?.check() }
            checks = timer
            timer.resume()
        }
    }

    func receiveControl(_ message: Data) {
        queue.async { [self] in
            guard phase == .running, let control = DirectMediaControl(wire: message) else { return }
            switch control {
            case .bitrate(let kbps): hostRetargeted(kbps)
            case .keyframeRequest, .report, .pointerPlaces, .pointerPlace: break
            }
        }
    }

    /// End the receiver at once: the receive loop, checks, reports and audio
    /// stop, and no callback starts after this returns. A picture the decoder
    /// already has is never waited for, so a stuck decoder cannot hold the
    /// caller. Idempotent.
    func cancel() {
        if DispatchQueue.getSpecific(key: key) == nil { queue.sync(execute: teardown) } else { teardown() }
        delivery?.cancel()
    }

    /// Idempotent. No callback starts after this returns, and one in
    /// progress has finished unless stop() was called from inside it.
    func stop() {
        cancel()
        delivery?.stop()
    }

    private var now: UInt64 { DispatchTime.now().uptimeNanoseconds }

    private func teardown() {
        guard phase != .stopped else { return }
        phase = .stopped
        checks?.cancel()
        checks = nil
        audioTimer?.cancel()
        audioTimer = nil
        audioOutput?.stop()
        audioOutput = nil
    }

    private func fail(_ error: Error) {
        guard phase != .stopped else { return }
        teardown()
        delivery.fail(error)
    }

    // MARK: Receive loop

    private func receiveNext() {
        link.receiveDatagram { [weak self] data, error in
            self?.queue.async { self?.received(data, error) }
        }
    }

    private func received(_ data: Data?, _ error: NWError?) {
        guard phase == .running else { return }
        if error == .posix(.EMSGSIZE) {
            // The link discarded one datagram of an unusable size. The flow continues.
            invalid()
        } else {
            guard error == nil, let data else { return fail(DirectMediaError.link) }
            let time = now
            lastDatagram = time
            handle(data, at: time)
        }
        if phase == .running { receiveNext() }
    }

    private func handle(_ data: Data, at time: UInt64) {
        guard let datagram = try? DirectMediaDatagram(data) else { return invalid() }
        feedback.received(sequence: datagram.sequence, sent: datagram.sent, length: data.count, at: time)
        counters.withLock {
            $0.datagrams += 1
            $0.bytes += data.count
        }
        switch datagram.channel {
        case .video: receiveVideo(datagram.payload, at: time)
        case .audio: receiveAudio(datagram.payload, at: time)
        }
    }

    private func invalid() {
        counters.withLock { $0.invalid += 1 }
        consecutiveInvalid += 1
        if consecutiveInvalid >= Self.invalidLimit { fail(DirectMediaError.malformed) }
    }

    // MARK: Video

    private func receiveVideo(_ packet: Data, at time: UInt64) {
        if firstVideo == nil { firstVideo = time }
        videoSinceRequest += 1
        do {
            var picture = try video.receive(packet)
            consecutiveInvalid = 0
            while let ready = picture {
                deliveredAny = true
                delivery.picture(ready)
                counters.withLock { $0.pictures += 1 }
                picture = video.takeReady()
            }
        } catch {
            invalid()
        }
        let recovered = video.recoveredPackets, skipped = video.skippedPictures
        counters.withLock {
            $0.recoveredPackets = recovered
            $0.skippedPictures = skipped
        }
        if video.needsKeyframe { requestKeyframe(at: time) }
    }

    // MARK: Audio

    private func receiveAudio(_ packet: Data, at time: UInt64) {
        // Only a launch that allows audio carries it.
        guard let audio else { return invalid() }
        do {
            try audio.receive(packet, at: time)
        } catch {
            return invalid()
        }
        consecutiveInvalid = 0
        if !audioOpened { openAudioOutput() }
        serviceAudio()
    }

    /// The first packet opens the output and the timer that tops it up
    /// between arrivals.
    private func openAudioOutput() {
        audioOpened = true
        guard let output = openAudio?() else { return }
        audioOutput = output
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.audioInterval, repeating: Self.audioInterval,
                       leeway: .microseconds(500))
        timer.setEventHandler { [weak self] in self?.serviceAudio() }
        audioTimer = timer
        timer.resume()
    }

    private func serviceAudio() {
        guard phase == .running, let audio else { return }
        if let audioOutput { audio.play(to: audioOutput, at: now) }
        let statistics = audio.statistics
        counters.withLock {
            $0.audioPackets = statistics.packets
            $0.concealedAudio = statistics.concealed
            $0.recoveredAudio = statistics.recovered
            $0.stretchedAudio = statistics.stretched
            $0.lateAudio = statistics.late
            $0.droppedAudio = statistics.dropped
            $0.audioFills = statistics.fills
        }
    }

    // MARK: Video recovery

    private func decoderRefused(_ frame: UInt32) {
        guard phase == .running else { return }
        decoderStopped = true
        refusedFrame = DirectKeyframePolicy.newer(refusedFrame, frame)
        requestKeyframe(at: now)
    }

    /// Ask the host for a keyframe at most every `keyframeInterval`, and
    /// only once pictures are flowing. The host ignores a request that a
    /// keyframe already in flight answers.
    private func requestKeyframe(at time: UInt64) {
        guard phase == .running else { return }
        if !deliveredAny, let firstVideo, time - firstVideo < Self.startupGrace { return }
        if let lastKeyframeRequest, time - lastKeyframeRequest < Self.keyframeInterval { return }
        lastKeyframeRequest = time
        videoSinceRequest = 0
        watchdog.requested(at: time)
        counters.withLock { $0.keyframeRequests += 1 }
        // A refused picture arrived whole, so a keyframe with its number cannot help.
        let newest = DirectKeyframePolicy.newer(video.newest, refusedFrame.map { $0 &+ 1 })
        delivery.send(DirectMediaControl.keyframeRequest(newestFrame: newest).wire)
    }

    private func check() {
        guard phase == .running else { return }
        let time = now
        let silence = time - (lastDatagram ?? started)
        if silence > (lastDatagram == nil ? Self.firstMediaTimeout : Self.mediaTimeout) {
            return fail(DirectMediaError.timedOut)
        }
        if decoderStopped && !delivery.statistics.awaitingKeyframe {
            decoderStopped = false
            refusedFrame = nil
        }
        // Repeat while pictures keep arriving that cannot be decoded.
        if (video.needsKeyframe || decoderStopped), videoSinceRequest > 0, firstVideo != nil {
            requestKeyframe(at: time)
        }
        let decoded = delivery.statistics.decoded
        if decoded != decodedPictures {
            decodedPictures = decoded
            watchdog.decoded(at: time)
        }
        switch watchdog.check(at: time) {
        case .wait: break
        case .requestKeyframe: requestKeyframe(at: time)
        case .fail:
            // Once nothing at all arrives, the silence above says so instead.
            if silence < watchdog.limits.stall { return fail(DirectMediaError.noVideo) }
        }
        report(at: time)
    }

    // MARK: Bitrate feedback

    private func report(at time: UInt64) {
        let active = feedback.active
        let report = feedback.report(skippedPictures: video.skippedPictures, recoveredPackets: video.recoveredPackets,
                                     concealedAudio: audio?.statistics.concealed ?? 0, at: time)
        delivery.send(DirectMediaControl.report(report).wire)
        counters.withLock { $0.reports += 1 }
        evidence.update(active: active, at: time)
        publishAdjustment()
    }

    private func hostRetargeted(_ kbps: Int) {
        evidence.bitrate(kbps, at: now)
        counters.withLock { $0.bitrateKbps = kbps }
        publishAdjustment()
    }

    private func publishAdjustment() {
        let percent = evidence.adjustment
        adjustment.withLock { $0 = percent }
    }
}

extension DirectMediaReceiver: DirectClientMedia {
    /// The pipeline a direct client session reads before it asks to play.
    /// Audio plays on the system's default output.
    static let make: DirectClientMediaFactory = { configuration, transport, video, sendControl, failed in
        try DirectMediaReceiver(configuration: configuration, link: transport, video: video,
                                audio: DirectAudioDevice.open, sendControl: sendControl, failed: failed)
    }
}
