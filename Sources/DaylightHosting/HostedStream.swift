import CDaylightHost
import CoreVideo
import Foundation

/// One stream from launch until disconnect.
/// Own all mutable transport resources on the media queue. The control
/// queue can drain this queue on shutdown, never the reverse.
final class HostedStream: @unchecked Sendable {
    enum Failure: Error { case sockets, codec }
    let endpoints: StreamEndpoints
    private let queue = DispatchQueue(label: "app.daylight.host.media", qos: .userInteractive)
    private let desktop: HostDesktop
    private var input: HostInputSink?
    private var nextInputCheck = DispatchTime.now()
    private var source: HostMediaSource?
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
    /// Starts with the first complete keyframe. Control traffic cannot
    /// keep a stalled video sender, input device or sharing session alive.
    private var pictureDeadline: DispatchTime?
    private var authenticated = false
    private var forceIDR = true
    private var lastVideoTick: UInt64?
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
        encoder = try HostVideoEncoder(width: launch.width, height: launch.height, fps: launch.fps,
                                       bitrateKbps: media.bitrate, codec: media.codec) { [weak self] bytes, idr, timestamp in
            self?.queue.async { [weak self] in
                self?.sendFrame(bytes, keyframe: idr, timestamp: timestamp)
            }
        }
        controlDeadline = .now() + Self.timeout
        let network = DispatchSource.makeTimerSource(queue: queue)
        network.schedule(deadline: .now(), repeating: .milliseconds(audioMs), leeway: .microseconds(200))
        let width = launch.width, height = launch.height, fps = launch.fps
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
        guard now < controlDeadline else { return finish() }
        if let pictureDeadline, now >= pictureDeadline { return finish() }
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
            let count = dl_media_poll(sockets, &controlBuffer, controlBuffer.count)
            if count < 0 { return finish() }
            if count == 0 { break }
            guard let message = try? cipher.control(Data(controlBuffer.prefix(Int(count)))) else { continue }
            if message.type == 0x0302 { forceIDR = true }
            if message.type == 0x0307, message.payload == Data([0]), !authenticated {
                authenticated = true
                controlDeadline = now + Self.timeout
            }
            // The controller must have a picture before it can interact.
            if pictureDeadline != nil {
                if message.type == 0x0206, source?.latestVideo() != nil {
                    input?.receive(message.payload)
                }
                controlDeadline = now + Self.timeout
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
        guard sourceReady, let videoTimer, let encoder else { return }
        // Dispatch coalesces timer firings while the queue is busy. Advance
        // presentation time through every missed tick, including encoder
        // backpressure, but submit only the newest surface. The packetizer
        // numbers the pictures that actually reach it independently.
        let tick = lastVideoTick.map { $0 + UInt64(max(1, videoTimer.data)) } ?? 0
        guard let buffer = source?.latestVideo() else {
            if lastVideoTick != nil { lastVideoTick = tick }
            return
        }
        lastVideoTick = tick
        do {
            try encoder.encode(buffer, frame: tick, forceKeyframe: forceIDR)
            forceIDR = false
        } catch HostVideoEncoder.Failure.backpressure {
            // Keep the queue bounded and let the next timer tick retry.
        } catch { finish() }
    }

    private func sendFrame(_ bytes: Data, keyframe: Bool, timestamp: UInt32) {
        guard let packetizer else { return }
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
        if pictureDeadline == nil {
            guard keyframe, let pixels = source?.latestVideo() else { return }
            input = desktop.input?(CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels))
            connected?()
            connected = nil
        }
        pictureDeadline = .now() + Self.timeout
    }

    private func sendPacket(_ packet: UnsafeRawBufferPointer, frame: UInt32) -> Bool {
        guard let sockets, let bytes = try? cipher?.video(packet, frame: frame) else { return false }
        return desktop.sendVideo(sockets, bytes, frame)
    }
}
