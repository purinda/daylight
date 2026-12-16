import CMoonlight
import CoreMedia
import Foundation

// Substitutable at the C boundary so tests never need to open a connection.
struct StreamDriver {
    var start = LiStartConnection
    var interrupt = LiInterruptConnection
    var stop = LiStopConnection
    var rtt = LiGetEstimatedRttInfo
    var microseconds = LiGetMicroseconds
    var traffic = StreamTraffic.read
    var sendText: DLTextSender = LiSendUtf8TextEvent
}

/// One connection attempt. Run start and stop on a serial worker. Interrupt
/// may be called on any thread, including before that worker runs.
public final class StreamSession: @unchecked Sendable {
    // The upstream callbacks have no user context and the core is process-global.
    // Hold this lease until the core has joined its media workers. Never hold
    // the lock across start/stop, the video handler or the termination handler.
    private static let lock = NSLock()
    private static var active: StreamSession?
    // Unlike video/audio, upstream's AsyncTerm worker is detached and can
    // outlive stop(). Give a reconnect a different C entry point from its
    // predecessor so a delayed termination cannot immediately kill the retry.
    private static var alternateTermination = false

    private enum Phase { case idle, starting, running, stopping, finished }
    private let driver: StreamDriver
    private var phase = Phase.idle
    private var cancelled = false
    private var stage = STAGE_NONE
    private typealias VideoHandler = @Sendable (Data, CMVideoCodecType) -> Bool
    private var videoHandler: VideoHandler?
    private var negotiatedCodec: CMVideoCodecType?
    private var offersHEVC = false
    private var terminationHandler: (@Sendable (Int32) -> Void)?
    private var terminationCode: Int32?
    private var bitrateEvidence: BitrateEvidence?

    public convenience init() { self.init(driver: StreamDriver()) }
    init(driver: StreamDriver) { self.driver = driver }

    public var estimatedRTT: Int? {
        Self.lock.withLock {
            guard phase == .running, terminationCode == nil else { return nil }
            var milliseconds: UInt32 = 0
            return driver.rtt(&milliseconds, nil) ? Int(milliseconds) : nil
        }
    }

    /// Signed percentage points to apply once when saving the next connection's
    /// automatic rate. Zero means hold. The result remains readable after stop.
    public var bitrateAdjustmentPercent: Int {
        Self.lock.withLock { bitrateEvidence?.adjustment ?? 0 }
    }

    public func start(
        host: String, appVersion: String, gfeVersion: String?, codecSupport: UInt32,
        sessionURL: String?, inputKey: Data, inputIV: Data,
        width: Int, height: Int, fps: Int, bitrateKbps: Int,
        allowHEVC: Bool = false,
        video: @escaping @Sendable (Data, CMVideoCodecType) -> Bool,
        terminated: @escaping @Sendable (Int32) -> Void
    ) throws {
        guard !host.isEmpty, !appVersion.isEmpty, codecSupport & UInt32(SCM_H264) != 0,
              ![host, appVersion, gfeVersion, sessionURL].compactMap({ $0 }).contains(where: { $0.utf8.contains(0) })
        else { throw StreamError.invalidConfiguration }
        // Always retain H.264. Main10 and 4:4:4 flags do not imply Main 8-bit.
        let hevc = allowHEVC && codecSupport & UInt32(SCM_HEVC) != 0
        var config = try streamConfiguration(
            inputKey: inputKey, inputIV: inputIV, width: width, height: height,
            fps: fps, bitrateKbps: bitrateKbps, allowHEVC: hevc
        )
        var listener = CONNECTION_LISTENER_CALLBACKS()
        LiInitializeConnectionCallbacks(&listener)
        listener.stageStarting = { StreamSession.startingStage($0) }
        listener.connectionStatusUpdate = { StreamSession.updateStatus($0) }
        try Self.lock.withLock {
            guard !cancelled else { throw StreamError.cancelled }
            guard phase == .idle, Self.active == nil else { throw StreamError.busy }
            Self.active = self
            phase = .starting
            offersHEVC = hevc
            bitrateEvidence = BitrateEvidence(bitrateKbps: bitrateKbps)
            videoHandler = video
            terminationHandler = terminated
            Self.alternateTermination.toggle()
            if Self.alternateTermination {
                listener.connectionTerminated = { StreamSession.didTerminate($0, alternate: true) }
            } else {
                listener.connectionTerminated = { StreamSession.didTerminate($0, alternate: false) }
            }
        }

        var renderer = DECODER_RENDERER_CALLBACKS()
        LiInitializeVideoCallbacks(&renderer)
        renderer.setup = { format, _, _, _, _, _ in StreamSession.configureVideo(format) }
        // Use the core's decoder thread. Blocking the UDP receive thread on
        // VideoToolbox backpressure would prevent packet recovery.
        renderer.submitDecodeUnit = { StreamSession.submit($0) }
        var audio = DLAudioCallbacks()

        var server = SERVER_INFORMATION()
        LiInitializeServerInformation(&server)
        server.serverCodecModeSupport = Int32(bitPattern: codecSupport)
        let result = host.withCString { address in
            appVersion.withCString { version in
                withOptionalCString(gfeVersion) { gfe in
                    withOptionalCString(sessionURL) { url in
                        server.address = address
                        server.serverInfoAppVersion = version
                        server.serverInfoGfeVersion = gfe
                        server.rtspSessionUrl = url
                        return driver.start(&server, &config, &listener, &renderer, &audio, nil, 0, nil, 0)
                    }
                }
            }
        }

        let shouldStop = try Self.lock.withLock {
            if result != 0 {
                // LiStartConnection already unwound the failed connection.
                finishLocked()
                if cancelled { throw StreamError.cancelled }
                throw StreamError.connection(stage: stage, code: result)
            }
            phase = .running
            if cancelled { return true }
            if let terminationCode {
                notifyLocked(terminationCode)
            } else {
                DLSetTextSender(driver.sendText)
            }
            return false
        }
        if shouldStop {
            stop()
            throw StreamError.cancelled
        }
    }

    public func interrupt() {
        Self.lock.withLock { cancelStartupLocked() }
    }

    public func stop() {
        let needsStop = Self.lock.withLock {
            guard phase == .running else {
                cancelStartupLocked()
                return false
            }
            DLSetTextSender(nil)
            phase = .stopping
            return true
        }
        if needsStop {
            driver.stop()
            Self.lock.withLock { finishLocked() }
        }
    }

    private func cancelStartupLocked() {
        if phase == .idle || phase == .starting { cancelled = true }
        if phase == .starting { driver.interrupt() }
    }

    private func finishLocked() {
        phase = .finished
        Self.active = nil
        terminationHandler = nil
        videoHandler = nil
    }

    private static func startingStage(_ stage: Int32) {
        lock.withLock {
            guard let session = active else { return }
            session.stage = stage
            // LiStartConnection resets the global interruption flag before
            // stage one. Reassert an interrupt that raced that reset.
            if session.cancelled { session.driver.interrupt() }
        }
    }

    // The authenticated codec mask is a capability list. Only the RTSP
    // selection passed to setup identifies the bitstream that follows.
    private static func configureVideo(_ format: Int32) -> Int32 {
        lock.withLock {
            guard let session = active, session.phase == .starting, !session.cancelled else { return -1 }
            switch format {
            case VIDEO_FORMAT_H264: session.negotiatedCodec = kCMVideoCodecType_H264
            case VIDEO_FORMAT_H265 where session.offersHEVC: session.negotiatedCodec = kCMVideoCodecType_HEVC
            default: return -1
            }
            return 0
        }
    }

    private static func updateStatus(_ status: Int32) {
        lock.withLock {
            guard let session = active, session.terminationCode == nil,
                  session.phase == .starting || session.phase == .running else { return }
            session.bitrateEvidence?.updateStatus(status)
        }
    }

    private static func submit(_ unit: PDECODE_UNIT?) -> Int32 {
        let destination = lock.withLock { () -> (StreamSession, VideoHandler, CMVideoCodecType)? in
            guard let session = active, !session.cancelled,
                  session.phase == .starting || session.phase == .running,
                  let handler = session.videoHandler, let codec = session.negotiatedCodec else { return nil }
            return (session, handler, codec)
        }
        guard let (session, handler, codec) = destination else { return DR_OK }
        let data = unit.flatMap { copyAccessUnit($0.pointee) }
        let accepted = data.map { handler($0, codec) } ?? false
        lock.withLock {
            guard session.phase == .running, session.terminationCode == nil else { return }
            session.bitrateEvidence?.submitted(
                accepted: accepted, enqueuedUs: unit?.pointee.enqueueTimeUs ?? 0,
                nowUs: session.driver.microseconds(), traffic: session.driver.traffic
            )
        }
        return accepted ? DR_OK : DR_NEED_IDR
    }

    private static func didTerminate(_ code: Int32, alternate: Bool) {
        lock.withLock {
            guard alternate == alternateTermination, let session = active, session.terminationCode == nil,
                  session.phase == .starting || session.phase == .running else { return }
            session.terminationCode = code
            if session.phase == .running {
                DLSetTextSender(nil)
                session.notifyLocked(code)
            }
        }
    }

    private func notifyLocked(_ code: Int32) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let handler = Self.lock.withLock { self?.phase == .running ? self?.terminationHandler : nil }
            handler?(code)
        }
    }
}

private func withOptionalCString<T>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
    guard let string else { return body(nil) }
    return string.withCString { body($0) }
}

// The core releases every LENTRY immediately after submitDecodeUnit returns.
// Copy the whole access unit, including any VPS, SPS and PPS, exactly once.
func copyAccessUnit(_ unit: DECODE_UNIT) -> Data? {
    let count = Int(unit.fullLength)
    guard count > 0, count <= 32 * 1024 * 1024 else { return nil }
    var data = Data(count: count)
    let valid = data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Bool in
        var entry = unit.bufferList
        var offset = 0
        while let fragment = entry?.pointee {
            let length = Int(fragment.length)
            guard let bytes = fragment.data, length > 0, length <= count - offset else { return false }
            buffer.baseAddress!.advanced(by: offset).copyMemory(from: bytes, byteCount: length)
            offset += length
            entry = fragment.next
        }
        return offset == count
    }
    return valid ? data : nil
}
