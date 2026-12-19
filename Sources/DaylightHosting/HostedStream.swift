import CDaylightHost
import CoreVideo
import Foundation

/// Local permissions are established before a launch and cannot be
/// changed by a client request. The synthetic desktop is view-only.
struct HostDesktop: Sendable {
    let input: HostInputFactory?

    static let synthetic = HostDesktop(input: nil)
}

/// One stream from launch until disconnect.
/// Own all mutable transport resources on the media queue. The control
/// queue can drain this queue on shutdown, never the reverse.
final class HostedStream: @unchecked Sendable {
    enum Failure: Error { case sockets, codec }
    let endpoints: StreamEndpoints
    private let queue = DispatchQueue(label: "app.daylight.host.media", qos: .userInteractive)
    private let desktop: HostDesktop
    private var input: HostInputSink?
    private var sockets: OpaquePointer?
    private var packetizer: OpaquePointer?
    private var encoder: HostVideoEncoder?
    private var cipher: MediaCipher?
    private var videoTimer: DispatchSourceTimer?
    private var pump: DispatchSourceTimer?
    private var controlBuffer = [UInt8](repeating: 0, count: 16 * 1024)
    private var deadline = DispatchTime.now()
    private var authenticated = false
    private var forceIDR = true
    private var frame: UInt64 = 0
    private var audioSequence: UInt16 = 0
    private var audioTimestamp: UInt32 = 0
    private var connected: (@Sendable () -> Void)?
    private var end: (@Sendable () -> Void)?

    init(desktop: HostDesktop) throws {
        self.desktop = desktop
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        func token() -> String { String((0..<16).map { _ in alphabet.randomElement()! }) }
        let audio = token(), video = token(), control = UInt32.random(in: 1...UInt32.max)
        var ports = DLMediaPorts()
        guard let sockets = dl_media_create(audio, video, control, &ports) else { throw Failure.sockets }
        self.sockets = sockets
        endpoints = StreamEndpoints(audio: ports.audio, video: ports.video, control: ports.control,
                                    audioPing: audio, videoPing: video, connectData: control)
    }

    deinit { releaseResources() }

    func play(launch: MediaLaunch, packetSize: Int, audioMs: Int, bitrate: Int,
              connected: @escaping @Sendable () -> Void, ended: @escaping @Sendable () -> Void) {
        queue.async { [weak self] in
            guard let self, self.sockets != nil, self.pump == nil else { return }
            self.connected = connected
            self.end = ended
            do {
                try self.begin(launch, packetSize: packetSize, audioMs: audioMs, bitrate: bitrate)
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
        videoTimer?.cancel()
        videoTimer = nil
        pump?.cancel()
        pump = nil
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

    private func begin(_ launch: MediaLaunch, packetSize: Int, audioMs: Int, bitrate: Int) throws {
        guard let video = dl_video_create(UInt32(packetSize)) else { throw Failure.codec }
        packetizer = video
        cipher = MediaCipher(launch)
        var bytes = [UInt8](repeating: 0, count: 1200)
        let count = dl_opus_silence(UInt32(audioMs), &bytes, Int32(bytes.count))
        guard count > 0 else { throw Failure.codec }
        let silence = Data(bytes.prefix(Int(count)))
        let pattern = try HostVideoEncoder.testPattern(width: launch.width, height: launch.height)
        encoder = try HostVideoEncoder(width: launch.width, height: launch.height, fps: launch.fps,
                                       bitrateKbps: bitrate) { [weak self] bytes, idr, timestamp in
            self?.queue.async { [weak self] in
                self?.sendFrame(bytes, keyframe: idr, timestamp: timestamp)
            }
        }
        deadline = .now() + .seconds(10)
        let network = DispatchSource.makeTimerSource(queue: queue)
        network.schedule(deadline: .now(), repeating: .milliseconds(audioMs), leeway: .microseconds(200))
        network.setEventHandler { [weak self] in self?.poll(silence: silence, audioMs: audioMs, width: launch.width, height: launch.height) }
        pump = network
        network.resume()
        let videoTimer = DispatchSource.makeTimerSource(queue: queue)
        videoTimer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / launch.fps),
                            leeway: .microseconds(500))
        videoTimer.setEventHandler { [weak self] in self?.submit(pattern) }
        self.videoTimer = videoTimer
        videoTimer.resume()
    }

    private func poll(silence: Data, audioMs: Int, width: Int, height: Int) {
        guard let sockets, let cipher else { return }
        guard DispatchTime.now() < deadline else { return finish() }
        for _ in 0..<32 {
            let count = dl_media_poll(sockets, &controlBuffer, controlBuffer.count)
            if count < 0 { return finish() }
            if count == 0 { break }
            guard let message = try? cipher.control(Data(controlBuffer.prefix(Int(count)))) else { continue }
            if message.type == 0x0302 { forceIDR = true }
            if message.type == 0x0307, message.payload == Data([0]), !authenticated {
                authenticated = true
                input = desktop.input?(width, height)
                connected?()
                connected = nil
            }
            if authenticated, message.type == 0x0206 {
                input?.receive(message.payload)
            }
            // Pre-start traffic cannot extend the fixed startup timeout.
            if authenticated { deadline = .now() + .seconds(10) }
        }
        guard authenticated, dl_media_ready(sockets, false) else { return }
        do {
            let data = try cipher.audio(silence, sequence: audioSequence, timestamp: audioTimestamp)
            _ = data.withUnsafeBytes {
                dl_media_send(sockets, false, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
            }
            audioSequence &+= 1
            audioTimestamp &+= UInt32(audioMs * 48)
        } catch { finish() }
    }

    private func submit(_ buffer: CVPixelBuffer) {
        guard authenticated, let sockets, dl_media_ready(sockets, true), let encoder else { return }
        do {
            try encoder.encode(buffer, frame: frame, forceKeyframe: forceIDR)
            forceIDR = false
            frame &+= 1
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
        if !sent { forceIDR = true }
    }

    private func sendPacket(_ packet: UnsafeRawBufferPointer, frame: UInt32) -> Bool {
        guard let sockets, let bytes = try? cipher?.video(packet, frame: frame) else { return false }
        return bytes.withUnsafeBytes {
            dl_media_send(sockets, true, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
        }
    }
}
