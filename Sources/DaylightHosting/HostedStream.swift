import CDaylightHost
import Foundation

/// One stream from launch until disconnect.
/// Own all mutable transport resources on the media queue. The control
/// queue can drain this queue on shutdown, never the reverse.
final class HostedStream: @unchecked Sendable {
    enum Failure: Error { case sockets, codec }
    let endpoints: StreamEndpoints
    private let queue = DispatchQueue(label: "app.daylight.host.media", qos: .userInteractive)
    private let videoWorker = DispatchQueue(label: "app.daylight.host.video", qos: .userInteractive)
    private let desktop: HostDesktop
    private var input: HostInputSink?
    private var nextInputCheck = DispatchTime.now()
    private var source: HostMediaSource?
    private var streamingActivity: HostStreamActivity?
    private var startup: Task<Void, Never>?
    private var audio: HostAudioEncoder?
    private var audioRecovery: OpaquePointer?
    private var audioParity = [UInt8](repeating: 0, count: 560)
    private var sourceReady = false
    private var sockets: OpaquePointer?
    private var packetizer: OpaquePointer?
    private var encoder: HostVideoEncoder?
    private var cipher: MediaCipher?
    private var videoTimer: DispatchSourceTimer?
    private var pump: DispatchSourceTimer?
    private var controlBuffer = [UInt8](repeating: 0, count: 16 * 1024)
    private static let timeout = DispatchTimeInterval.seconds(10)
    private var controlDeadline = DispatchTime.now()
    // The authenticated start arms the first-picture deadline. Valid
    // control records and complete pictures then renew separate clocks.
    private var pictureDeadline = DispatchTime.distantFuture
    private var expiry: DispatchTime { min(controlDeadline, pictureDeadline) }
    private var authenticated = false
    private var hasSentKeyframe = false
    private var forceIDR = true
    private var lastVideoTick: UInt64?
    private var preparingVideo = false
    private var audioSequence: UInt16 = 0
    private var audioTimestamp: UInt32 = 0
    private var connected: (@Sendable () -> Void)?
    private var end: (@Sendable () -> Void)?

    init(desktop: HostDesktop, route: DLMediaRoute) throws {
        self.desktop = desktop
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        func token() -> String { String((0..<16).map { _ in alphabet.randomElement()! }) }
        let audio = token(), video = token(), control = UInt32.random(in: 1...UInt32.max)
        var ports = DLMediaPorts()
        guard let sockets = dl_media_create(route, audio, video, control, &ports) else { throw Failure.sockets }
        self.sockets = sockets
        endpoints = StreamEndpoints(audio: ports.audio, video: ports.video, control: ports.control,
                                    audioPing: audio, videoPing: video, connectData: control)
    }

    deinit { releaseResources() }

    func play(launch: MediaLaunch, media: RTSPMediaParameters,
              connected: @escaping @Sendable () -> Void, ended: @escaping @Sendable () -> Void) {
        queue.async { [weak self] in
            guard let self, self.sockets != nil, self.pump == nil else { return }
            self.connected = connected
            self.end = ended
            do {
                try self.begin(launch, media: media)
            } catch { self.finish() }
        }
    }

    /// PLAY can reach the controller before its write completion arrives.
    /// Only the media queue can tell whether control has already started.
    func playReplyFailed() {
        queue.async { [weak self] in
            guard let self, self.end != nil, !self.authenticated else { return }
            self.finish()
        }
    }

    func stop() {
        queue.sync {
            end = nil
            releaseResources()
        }
    }

    private func releaseResources() {
        connected = nil
        input?.releaseAll()
        input = nil
        startup?.cancel()
        startup = nil
        source?.stop()
        source = nil
        audio = nil
        if let audioRecovery { dl_audio_recovery_destroy(audioRecovery) }
        audioRecovery = nil
        sourceReady = false
        videoTimer?.cancel()
        videoTimer = nil
        pump?.cancel()
        pump = nil
        // A host-initiated stop should reach the controller before its
        // network timeout. Never wait for a peer or delay local cleanup.
        if authenticated, let sockets, let cipher, let record = try? cipher.termination() {
            _ = record.withUnsafeBytes {
                dl_media_terminate(sockets, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
            }
        }
        encoder?.stop()
        encoder = nil
        cipher = nil
        if let packetizer { dl_video_destroy(packetizer) }
        packetizer = nil
        if let sockets { dl_media_destroy(sockets) }
        sockets = nil
        streamingActivity = nil
    }

    private func finish() {
        releaseResources()
        end?()
        end = nil
    }

    private func begin(_ launch: MediaLaunch, media: RTSPMediaParameters) throws {
        let audioMs = media.audioDuration
        guard let video = dl_video_create_fec_for_format(UInt32(media.packetSize), media.codec.rawValue,
                                                        dl_fec_encode) else { throw Failure.codec }
        packetizer = video
        cipher = MediaCipher(launch)
        audio = try HostAudioEncoder(durationMs: audioMs)
        audioRecovery = dl_audio_recovery_create(UInt32(audioMs), dl_audio_fec_encode)
        guard audioRecovery != nil else { throw Failure.codec }
        let width = launch.width, height = launch.height, fps = launch.fps
        encoder = try HostVideoEncoder(width: width, height: height, fps: fps,
                                       bitrateKbps: media.bitrate, codec: media.codec) { [weak self] bytes, idr, timestamp in
            self?.queue.async { [weak self] in
                self?.sendFrame(bytes, keyframe: idr, timestamp: timestamp, width: width, height: height)
            }
        }
        controlDeadline = .now() + Self.timeout
        let network = DispatchSource.makeTimerSource(queue: queue)
        network.schedule(deadline: .now(), repeating: .milliseconds(audioMs), leeway: .microseconds(200))
        network.setEventHandler { [weak self] in
            self?.poll(width: width, height: height, fps: fps)
        }
        pump = network
        network.resume()
        let videoTimer = DispatchSource.makeTimerSource(queue: queue)
        videoTimer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / launch.fps),
                            leeway: .microseconds(500))
        videoTimer.setEventHandler { [weak self] in self?.submit() }
        self.videoTimer = videoTimer
        videoTimer.resume()
    }

    /// Never block the network clock waiting for the screen capture service.
    /// This stream owns one source. Late callbacks can only target this stream.
    private func startSource(width: Int, height: Int, fps: Int) {
        let failed: @Sendable () -> Void = { [weak self] in
            self?.queue.async { [weak self] in self?.finish() }
        }
        do {
            let capture = try desktop.open(width, height, fps, failed)
            source = capture
            startup = Task { [weak self] in
                do {
                    try await capture.start()
                    try Task.checkCancellation()
                    self?.queue.async { [weak self] in
                        guard let self, self.source === capture else { return }
                        self.streamingActivity = self.desktop.beginStreamingActivity()
                        self.sourceReady = true
                        self.startup = nil
                    }
                } catch { failed() }
            }
        } catch { finish() }
    }

    private func poll(width: Int, height: Int, fps: Int) {
        guard let sockets, let cipher else { return }
        let now = DispatchTime.now()
        guard now < expiry else { return finish() }
        // Held keys and drags can outlive the last input packet. Use the
        // existing media clock to withdraw a lost grant even while idle.
        if let input, now >= nextInputCheck {
            nextInputCheck = now + .milliseconds(250)
            if !input.isAuthorized {
                input.releaseAll()
                self.input = nil
            }
        }
        for _ in 0..<32 {
            let count = controlBuffer.withUnsafeMutableBufferPointer { desktop.pollControl(sockets, $0) }
            guard count >= 0, count <= controlBuffer.count else { return finish() }
            if count == 0 { break }
            guard let message = try? cipher.control(Data(controlBuffer.prefix(Int(count)))) else { continue }
            if message.type == 0x0302 { forceIDR = true }
            if message.type == 0x0307, message.payload == Data([0]), !authenticated {
                authenticated = true
                pictureDeadline = now + Self.timeout
            }
            guard authenticated else { continue }
            controlDeadline = now + Self.timeout
            // Control during capture startup proves liveness only.
            if hasSentKeyframe, message.type == 0x0206, source?.hasVideo == true {
                input?.receive(message.payload)
            }
        }
        guard authenticated, dl_media_ready(sockets, false), dl_media_ready(sockets, true) else { return }
        if source == nil { return startSource(width: width, height: height, fps: fps) }
        guard sourceReady, let pump, let audio, let audioRecovery else { return }
        do {
            for _ in 0..<audio.packetsDue(elapsedTicks: pump.data) {
                let packet = try audio.packet(from: source)
                let data = try cipher.audio(packet, sequence: audioSequence, timestamp: audioTimestamp)
                let capacity = audioParity.count
                let size = data.withUnsafeBytes {
                    Int(dl_audio_recovery_push(audioRecovery, $0.bindMemory(to: UInt8.self).baseAddress,
                                               $0.count, &audioParity, capacity))
                }
                guard (0...capacity / 2).contains(size) else { throw Failure.codec }
                desktop.sendAudio(sockets, data)
                if size > 0 {
                    desktop.sendAudio(sockets, Data(audioParity[..<size]))
                    desktop.sendAudio(sockets, Data(audioParity[size..<(2 * size)]))
                }
                audioSequence &+= 1
                // GameStream measures these RTP timestamps in milliseconds.
                audioTimestamp &+= UInt32(audio.durationMs)
            }
        } catch { finish() }
    }

    private func submit() {
        guard sourceReady, let videoTimer, lastVideoTick != nil || source?.hasVideo == true else { return }
        // Count every elapsed interval, including coalesced timer firings.
        // The packetizer numbers transmitted pictures independently.
        lastVideoTick = lastVideoTick.map { $0 + UInt64(max(1, videoTimer.data)) } ?? 0
        prepareLatestVideo()
    }

    /// Reading a surface and submitting to VideoToolbox can each block.
    /// Keep one job in progress. While busy, replace only the requested
    /// tick so the next job will fetch the newest available surface.
    private func prepareLatestVideo() {
        guard !preparingVideo, let tick = lastVideoTick, let source, let encoder else { return }
        preparingVideo = true
        let force = forceIDR
        forceIDR = false
        videoWorker.async { [weak self] in
            let submitted: Bool
            do {
                if let buffer = source.latestVideo() {
                    try encoder.encode(buffer, frame: tick, forceKeyframe: force)
                    submitted = true
                } else { submitted = false }
            } catch HostVideoEncoder.Failure.backpressure {
                submitted = false
            } catch {
                self?.queue.async { [weak self] in self?.finish() }
                return
            }
            self?.queue.async { [weak self] in
                guard let self, self.encoder === encoder else { return }
                self.preparingVideo = false
                if force && !submitted { self.forceIDR = true }
                if self.lastVideoTick != tick { self.prepareLatestVideo() }
            }
        }
    }

    private func sendFrame(_ bytes: Data, keyframe: Bool, timestamp: UInt32, width: Int, height: Int) {
        guard let packetizer, source?.hasVideo == true else { return }
        guard DispatchTime.now() < expiry else { return finish() }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let sent = bytes.withUnsafeBytes { raw in
            dl_video_packetize(packetizer, raw.bindMemory(to: UInt8.self).baseAddress,
                               raw.count, keyframe, timestamp, context) { context, packet, size, frame in
                guard let context, let packet else { return false }
                let stream = Unmanaged<HostedStream>.fromOpaque(context).takeUnretainedValue()
                return stream.sendPacket(UnsafeRawBufferPointer(start: packet, count: size), frame: frame)
            }
        }
        guard sent else { forceIDR = true; return }
        // A queued callback or slow send cannot revive an expired run
        // before the next media poll checks the clocks.
        let now = DispatchTime.now()
        guard now < expiry else { return finish() }
        if !hasSentKeyframe {
            guard keyframe else { return }
            hasSentKeyframe = true
            // The encoder checks every submitted surface against this mode.
            input = desktop.input?(width, height)
            connected?()
            connected = nil
        }
        pictureDeadline = now + Self.timeout
    }

    private func sendPacket(_ packet: UnsafeRawBufferPointer, frame: UInt32) -> Bool {
        guard let sockets, let bytes = try? cipher?.video(packet, frame: frame) else { return false }
        return desktop.sendVideo(sockets, bytes, frame)
    }
}
