import AudioToolbox
import CoreMedia
import ScreenCaptureKit

/// A single authenticated launch owns one capture. Opening or closing the
/// stream never blocks the media clock, even if ScreenCaptureKit is busy.
final class DisplayCapture: VersionedVideoSource, @unchecked Sendable {
    enum Failure: Error { case invalidConfiguration, permissionDenied, displayUnavailable, invalidAudio }

    protocol Session: AnyObject, Sendable {
        func start(_ completion: @escaping @Sendable (Error?) -> Void)
        func stop()
    }

    typealias Open = @Sendable (CGDirectDisplayID, SCStreamConfiguration, DisplayCapture) async throws -> any Session

    private let displayID: CGDirectDisplayID
    private let width: Int
    private let height: Int
    private let fps: Int
    private let systemAudio: Bool
    private let showsCursor: Bool
    private let failed: @Sendable () -> Void
    private let open: Open
    private let control = DispatchQueue(label: "app.daylight.host.capture.control", qos: .userInitiated)

    // The transport and the capture delegate are on different queues. Hold
    // this lock only for state changes and bounded copies, never SDK calls.
    private let lock = NSLock()
    private var started = false
    private var stopped = false
    private var session: (any Session)?
    private var pending: CheckedContinuation<Void, Error>?
    private var latest: CVPixelBuffer?
    private var generation: UInt64 = 0
    private var audio = StereoRing()

    init(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, systemAudio: Bool,
         showsCursor: Bool = true, open: @escaping Open = { try await NativeSession.open($0, $1, $2) },
         failed: @escaping @Sendable () -> Void) {
        self.displayID = displayID
        self.width = width
        self.height = height
        self.fps = fps
        self.systemAudio = systemAudio
        self.showsCursor = showsCursor
        self.failed = failed
        self.open = open
    }

    deinit { stop() }

    func start() async throws {
        try lock.withLock {
            guard !stopped else { throw CancellationError() }
            guard !started, displayID != kCGNullDirectDisplay, (1...240).contains(fps),
                  [width, height].allSatisfy({ (2...4096).contains($0) && $0.isMultiple(of: 2) })
            else { throw Failure.invalidConfiguration }
            started = true
        }
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let stream = try await open(displayID, configuration(), self)
                try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                    lock.withLock {
                        guard !stopped else {
                            control.async { stream.stop() }
                            return completion.resume(throwing: CancellationError())
                        }
                        session = stream
                        pending = completion
                        control.async { [weak self] in
                            guard let self, !self.lock.withLock({ self.stopped }) else { return }
                            stream.start { [weak self] error in self?.didStart(error) }
                        }
                    }
                }
                try Task.checkCancellation()
            } onCancel: { stop() }
        } catch {
            stop()
            throw error
        }
    }

    private func didStart(_ error: Error?) {
        let completion = lock.withLock {
            defer { pending = nil }
            return pending
        }
        if let error { completion?.resume(throwing: error) }
        else { completion?.resume() }
    }

    func stop() { finish(reportFailure: false) }

    private func finish(reportFailure: Bool) {
        let notify = lock.withLock {
            guard !stopped else { return false }
            stopped = true
            latest = nil
            audio.clear()
            pending?.resume(throwing: CancellationError())
            pending = nil
            if let session { control.async { session.stop() } }
            session = nil
            return reportFailure
        }
        if notify { failed() }
    }

    var hasVideo: Bool { lock.withLock { latest != nil } }
    var videoGeneration: UInt64 { lock.withLock { generation } }

    func latestVideo() -> CVPixelBuffer? {
        lock.withLock { latest }
    }

    func drainStereo(into buffer: UnsafeMutableBufferPointer<Float>) {
        lock.withLock { audio.drain(into: buffer) }
    }

    /// A faster negotiated clock cannot make a slower display produce more
    /// surfaces. Zero denotes unknown or variable refresh. Keep the requested
    /// rate then, and round fractional modes such as 59.94 Hz up to 60.
    static func captureRate(requested: Int, refresh: Double) -> Int {
        guard requested > 60, refresh >= 1, refresh < Double(requested) else { return requested }
        return Int(refresh.rounded(.up))
    }

    private func configuration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        let refresh = fps > 60 ? CGDisplayCopyDisplayMode(displayID)?.refreshRate ?? 0 : 0
        let rate = Self.captureRate(requested: fps, refresh: refresh)
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(rate))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.itur_709
        config.backgroundColor = CGColor.black
        config.preservesAspectRatio = true
        config.showsCursor = showsCursor
        // Three surfaces in VideoToolbox, the newest frame and a free slot.
        config.queueDepth = 5
        config.capturesAudio = systemAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        return config
    }

    func receive(_ sample: CMSampleBuffer, type: SCStreamOutputType) {
        guard lock.withLock({ session != nil }) else { return }
        if type == .screen {
            guard let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let raw = info.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
            else { return finish(reportFailure: true) }
            // The initial status can precede the first surface. An idle
            // desktop still needs the previous picture for IDR requests.
            if status == .idle || (status == .started && sample.imageBuffer == nil) { return }
            guard status == .complete || status == .started, sample.isValid, CMSampleBufferDataIsReady(sample),
                  let pixels = sample.imageBuffer, CVPixelBufferGetWidth(pixels) == width,
                  CVPixelBufferGetHeight(pixels) == height,
                  CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            else { return finish(reportFailure: true) }
            lock.withLock {
                if !stopped {
                    latest = pixels
                    generation &+= 1
                }
            }
        } else if type == .audio, systemAudio {
            do { try receiveAudio(sample) }
            catch { finish(reportFailure: true) }
        }
    }

    private func receiveAudio(_ sample: CMSampleBuffer) throws {
        guard sample.isValid, CMSampleBufferDataIsReady(sample),
              let format = sample.formatDescription?.audioStreamBasicDescription,
              format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate == 48_000,
              format.mChannelsPerFrame == 2, format.mBitsPerChannel == 32,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
        else { throw Failure.invalidAudio }
        let frames = sample.numSamples
        if frames == 0 { return }
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        guard (1...48_000).contains(frames), format.mBytesPerFrame == (planar ? 4 : 8)
        else { throw Failure.invalidAudio }
        try sample.withAudioBufferList(flags: .audioBufferListAssure16ByteAlignment) { buffers, _ in
            guard buffers.count == (planar ? 2 : 1), buffers.allSatisfy({
                $0.mNumberChannels == (planar ? 1 : 2) && Int($0.mDataByteSize) >= frames * Int(format.mBytesPerFrame)
            }), let first = buffers[0].mData, let last = buffers[planar ? 1 : 0].mData
            else { throw Failure.invalidAudio }
            let left = first.assumingMemoryBound(to: Float.self)
            let right = last.assumingMemoryBound(to: Float.self) + (planar ? 0 : 1)
            lock.withLock {
                if !stopped { audio.append(left: left, right: right, stride: planar ? 1 : 2, frames: frames) }
            }
        }
    }
}

private extension DisplayCapture {
    /// Keep the newest 60 ms of system sound. Left and right always move
    /// together, even on overflow or a short read from the system.
    struct StereoRing {
        private static let capacity = 48 * 60
        private var samples = [Float](repeating: 0, count: capacity * 2)
        private var head = 0
        private var count = 0

        mutating func append(left: UnsafePointer<Float>, right: UnsafePointer<Float>, stride: Int, frames: Int) {
            let kept = min(frames, Self.capacity)
            let dropped = max(0, count + kept - Self.capacity)
            head = (head + dropped) % Self.capacity
            count -= dropped
            for frame in (frames - kept)..<frames {
                let index = ((head + count) % Self.capacity) * 2
                samples[index] = left[frame * stride]
                samples[index + 1] = right[frame * stride]
                count += 1
            }
        }

        mutating func drain(into buffer: UnsafeMutableBufferPointer<Float>) {
            let frames = min(buffer.count / 2, count)
            for frame in 0..<frames {
                buffer[frame * 2] = samples[head * 2]
                buffer[frame * 2 + 1] = samples[head * 2 + 1]
                head = (head + 1) % Self.capacity
            }
            count -= frames
            buffer[(frames * 2)...].update(repeating: 0)
        }

        mutating func clear() {
            samples.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
            head = 0
            count = 0
        }
    }

    /// ScreenCaptureKit retains its outputs. Holding the owner weakly lets
    /// deinitialisation tear down the session even with callbacks in flight.
    final class NativeSession: NSObject, Session, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        private weak var owner: DisplayCapture?
        private var stream: SCStream?
        private let queue = DispatchQueue(label: "app.daylight.host.capture.samples", qos: .userInteractive)

        static func open(_ id: CGDirectDisplayID, _ config: SCStreamConfiguration,
                         _ owner: DisplayCapture) async throws -> NativeSession {
            guard CGPreflightScreenCaptureAccess() else { throw Failure.permissionDenied }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first(where: { $0.displayID == id })
            else { throw Failure.displayUnavailable }
            let session = NativeSession()
            session.owner = owner
            // Exclude the entire operator application, including future PIN,
            // clipboard and file consent windows opened during the stream.
            guard let app = content.applications.first(where: { $0.processID == getpid() })
            else { throw Failure.displayUnavailable }
            let filter = SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: [])
            let stream = SCStream(filter: filter, configuration: config, delegate: session)
            try stream.addStreamOutput(session, type: .screen, sampleHandlerQueue: session.queue)
            if config.capturesAudio {
                do { try stream.addStreamOutput(session, type: .audio, sampleHandlerQueue: session.queue) }
                catch {
                    try? stream.removeStreamOutput(session, type: .screen)
                    throw error
                }
            }
            session.stream = stream
            return session
        }

        func start(_ completion: @escaping @Sendable (Error?) -> Void) {
            stream?.startCapture(completionHandler: completion)
        }

        func stop() {
            guard let stream else { return }
            self.stream = nil
            try? stream.removeStreamOutput(self, type: .screen)
            try? stream.removeStreamOutput(self, type: .audio)
            stream.stopCapture { _ in }
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
            owner?.receive(sample, type: type)
        }

        func stream(_ stream: SCStream, didStopWithError error: Error) {
            owner?.finish(reportFailure: true)
        }
    }
}
