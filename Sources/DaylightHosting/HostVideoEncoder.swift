import Foundation
import os
import VideoToolbox

/// The raw value is the GameStream ANNOUNCE bitStreamFormat.
enum HostVideoCodec: UInt32, Sendable {
    case h264 = 0, hevc = 1

    var type: CMVideoCodecType {
        self == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
    }

    // Single-layer HEVC has a two-byte header and a nonzero temporal ID plus one.
    func nalType(_ first: UInt8, _ second: UInt8?) -> UInt8? {
        guard first & 0x80 == 0 else { return nil }
        if self == .h264 { return first & 31 }
        guard let second, first & 1 == 0, second & 0xf8 == 0, second & 7 != 0 else { return nil }
        return first >> 1
    }
}

/// A hardware-only SDR stream. Submit monotonically numbered frames and
/// leave the source surfaces immutable while VideoToolbox retains them.
final class HostVideoEncoder: @unchecked Sendable {
    enum Failure: Error, Equatable {
        case configuration, invalidFrame, stopped, backpressure, malformedOutput
        case videoToolbox(OSStatus)
    }

    private let width: Int
    private let height: Int
    private let fps: Int
    private let codec: HostVideoCodec
    private let maximumKeyframeSeconds: Int?
    private var burstLimit: BurstLimit?
    private let submission = NSLock()
    private var session: VTCompressionSession?
    private var lastFrame: UInt64?

    // A synchronous VT callback cannot take the submission lock. Include
    // queued deliveries in the bound so a slow consumer cannot build a backlog.
    private struct State {
        var pending = Set<UInt64>()
        var failure: Failure?
        var forceNext = true
        var stopped = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let delivery = DispatchQueue(label: "app.daylight.host.encoded", qos: .userInteractive)
    private let key = DispatchSpecificKey<Bool>()
    private let output: @Sendable (Data, Bool, UInt32) -> Void

    /// Leave headroom over the average for a recovery picture. A strict
    /// multiple of a temporarily reduced bitrate degraded small text after
    /// a second request. Scale the minimum burst budget with pixels
    /// while the average and the network pacer still follow the lower rate.
    private struct BurstLimit {
        private static let seconds = 0.5
        private let minimumKbps: Int
        private let apply: (VTCompressionSession, [NSNumber]) -> OSStatus
        private var appliedBytes: Int?

        init(width: Int, height: Int, apply: @escaping (VTCompressionSession, [NSNumber]) -> OSStatus) {
            minimumKbps = 5_000 * width * height / (1920 * 1080)
            self.apply = apply
        }

        mutating func update(_ session: VTCompressionSession, kbps: Int) -> Bool {
            let bytesPerSecond = max(minimumKbps, kbps) * 1_000 / 8
            let bytes = Int(Double(bytesPerSecond) * 1.5 * Self.seconds)
            guard bytes != appliedBytes else { return true }
            let limit = [NSNumber(value: bytes), NSNumber(value: Self.seconds)]
            guard apply(session, limit) == noErr else { return false }
            appliedBytes = bytes
            return true
        }
    }

    init(width: Int, height: Int, fps: Int, bitrateKbps: Int, codec: HostVideoCodec = .h264,
         maximumKeyframeSeconds: Int? = nil, limitVideoBursts: Bool = false,
         setBurstLimit: @escaping (VTCompressionSession, [NSNumber]) -> OSStatus = { session, values in
             VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: values as CFArray)
         },
         output: @escaping @Sendable (Data, Bool, UInt32) -> Void) throws {
        guard Self.validSize(width, height), (1...240).contains(fps),
              maximumKeyframeSeconds.map({ (1...Int(Int32.max) / fps).contains($0) }) ?? true,
              (1...500_000).contains(bitrateKbps) else { throw Failure.configuration }
        self.width = width
        self.height = height
        self.fps = fps
        self.codec = codec
        self.maximumKeyframeSeconds = maximumKeyframeSeconds
        self.output = output
        delivery.setSpecific(key: key, value: true)

        // Low-latency H.264 can accept the property without enforcing it.
        if limitVideoBursts && codec == .hevc {
            burstLimit = BurstLimit(width: width, height: height, apply: setBurstLimit)
        }
        session = try makeSession(bitrateKbps: bitrateKbps, useLimit: burstLimit != nil)
    }

    private func makeSession(bitrateKbps: Int, useLimit: Bool) throws -> VTCompressionSession {
        var specification = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        if codec == .h264 {
            // VT low-latency rate control selects H.264 High profile.
            specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
        }
        var encoder: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: codec.type,
            encoderSpecification: specification as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &encoder)
        guard status == noErr, let encoder else { throw Failure.videoToolbox(status) }
        var settings: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_AverageBitRate: bitrateKbps * 1000
        ]
        if let maximumKeyframeSeconds {
            settings[kVTCompressionPropertyKey_MaxKeyFrameInterval] = maximumKeyframeSeconds * fps
            settings[kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration] = maximumKeyframeSeconds
        }
        if codec == .hevc {
            // No lookahead or references spanning a forced random-access frame.
            settings[kVTCompressionPropertyKey_ProfileLevel] = kVTProfileLevel_HEVC_Main_AutoLevel
            settings[kVTCompressionPropertyKey_AllowOpenGOP] = false
            settings[kVTCompressionPropertyKey_MaxFrameDelayCount] = 0
        }
        let configured = VTSessionSetProperties(encoder, propertyDictionary: settings as CFDictionary)
        if configured == noErr, useLimit, burstLimit?.update(encoder, kbps: bitrateKbps) == false {
            burstLimit = nil
        }
        let ready = configured == noErr ? VTCompressionSessionPrepareToEncodeFrames(encoder) : configured
        guard ready == noErr else {
            VTCompressionSessionInvalidate(encoder)
            // Hardware may reject an accepted limit at prepare time.
            if configured == noErr, useLimit, burstLimit != nil {
                burstLimit = nil
                return try makeSession(bitrateKbps: bitrateKbps, useLimit: false)
            }
            throw Failure.videoToolbox(ready)
        }
        return encoder
    }

    deinit { stop() }

    func encode(_ buffer: CVPixelBuffer, frame: UInt64, forceKeyframe: Bool) throws {
        submission.lock()
        defer { submission.unlock() }
        guard let session else { throw Failure.stopped }
        guard let timestamp = Self.timestamp(frame: frame, fps: fps), lastFrame.map({ frame > $0 }) ?? true,
              CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height
        else { throw Failure.invalidFrame }
        let force = try state.withLock { state in
            if let failure = state.failure { throw failure }
            guard state.pending.count < 3 else {
                state.forceNext = state.forceNext || forceKeyframe
                throw Failure.backpressure
            }
            state.pending.insert(frame)
            defer { state.forceNext = false }
            return forceKeyframe || state.forceNext
        }
        let options = force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: Int64(frame), timescale: Int32(fps)),
            duration: CMTime(value: 1, timescale: Int32(fps)), frameProperties: options, infoFlagsOut: nil
        ) { [state, delivery, output, codec] status, flags, sample in
            guard status == noErr, !flags.contains(.frameDropped), let sample else {
                state.withLock {
                    $0.pending.remove(frame)
                    // A rate-control drop never became a reference picture.
                    // Repeating an IDR after every skipped P frame can consume
                    // the whole budget, especially at low bitrates in 4K.
                    $0.forceNext = $0.forceNext || force
                    if status != noErr { $0.failure = .videoToolbox(status) }
                    else if !flags.contains(.frameDropped) { $0.failure = .malformedOutput }
                }
                return
            }
            guard let (bytes, keyframe) = Self.annexB(sample, codec: codec) else {
                state.withLock {
                    $0.pending.remove(frame)
                    $0.failure = .malformedOutput
                }
                return
            }
            delivery.async {
                guard state.withLock({ !$0.stopped && $0.pending.contains(frame) }) else { return }
                output(bytes, keyframe, timestamp)
                state.withLock { _ = $0.pending.remove(frame) }
            }
        }
        guard status == noErr else {
            state.withLock {
                $0.pending.remove(frame)
                $0.forceNext = true
            }
            throw Failure.videoToolbox(status)
        }
        lastFrame = frame
    }

    /// The 90 kHz timestamp a picture with this frame number is delivered
    /// with, or nil when the frame number is too large to stamp.
    static func timestamp(frame: UInt64, fps: Int) -> UInt32? {
        let (ticks, overflow) = frame.multipliedReportingOverflow(by: 90_000)
        guard !overflow, fps > 0 else { return nil }
        return UInt32(truncatingIfNeeded: ticks / UInt64(fps))
    }

    /// Retarget the average bitrate of pictures submitted from now on, while
    /// the session runs. Accepts the same range as the initializer.
    func setBitrate(kbps: Int) throws {
        guard (1...500_000).contains(kbps) else { throw Failure.configuration }
        submission.lock()
        defer { submission.unlock() }
        guard let session else { throw Failure.stopped }
        let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                                          value: kbps * 1000 as CFNumber)
        if burstLimit != nil, status != noErr || burstLimit?.update(session, kbps: kbps) == false {
            // An empty limits array can report success yet leave the old
            // cap in place. Prepare an average-only encoder before retiring
            // the current one, preserving delivery order across the change.
            let replacement = try makeSession(bitrateKbps: kbps, useLimit: false)
            let drained = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            guard drained == noErr else {
                VTCompressionSessionInvalidate(replacement)
                throw Failure.videoToolbox(drained)
            }
            VTCompressionSessionInvalidate(session)
            self.session = replacement
            burstLimit = nil
            state.withLock { $0.forceNext = true }
            return
        }
        guard status == noErr else { throw Failure.videoToolbox(status) }
    }

    /// Cancel queued pictures and wait for an active delivery before returning.
    /// A consumer may also stop the encoder directly from its own callback.
    func stop() {
        submission.withLock {
            state.withLock { $0.stopped = true }
            if let session { VTCompressionSessionInvalidate(session) }
            session = nil
        }
        if DispatchQueue.getSpecific(key: key) == nil { delivery.sync {} }
    }

    private static func validSize(_ width: Int, _ height: Int) -> Bool {
        [width, height].allSatisfy { (2...4096).contains($0) && $0.isMultiple(of: 2) }
    }

    /// Keep all slices. Omit optional metadata and delimiters so the first
    /// GameStream packet starts with the complete parameter sets and IDR.
    private static func annexB(_ sample: CMSampleBuffer, codec: HostVideoCodec) -> (Data, Bool)? {
        guard let format = sample.formatDescription, CMFormatDescriptionGetMediaSubType(format) == codec.type,
              let length = format.nalUnitHeaderLength,
              [1, 2, 4].contains(length), let block = sample.dataBuffer else { return nil }
        return try? block.withContiguousStorage { bytes -> (Data, Bool)? in
            guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let start: [UInt8] = [0, 0, 0, 1]
            var result = Data(capacity: bytes.count + 128)
            var keyframe: Bool?
            var cursor = 0
            while cursor < bytes.count {
                guard length <= bytes.count - cursor else { return nil }
                let size = bytes[cursor..<(cursor + length)].reduce(0) { $0 * 256 + Int($1) }
                cursor += length
                guard size > 0, size <= bytes.count - cursor else { return nil }
                defer { cursor += size }
                guard let type = codec.nalType(bytes[cursor], size > 1 ? bytes[cursor + 1] : nil) else { return nil }
                let idr: Bool
                switch (codec, type) {
                case (.h264, 1), (.hevc, 0...9): idr = false
                case (.h264, 5), (.hevc, 19...20): idr = true
                case (.h264, 6...12), (.hevc, 32...40): continue
                default: return nil
                }
                if keyframe == nil, idr {
                    let order: [UInt8] = codec == .hevc ? [32, 33, 34] : [7, 8]
                    var next = 0
                    for parameter in format.parameterSets {
                        guard let byte = parameter.first,
                              let kind = codec.nalType(byte, parameter.dropFirst().first) else { return nil }
                        guard order.contains(kind) else { continue }
                        guard next < order.count, kind == order[next] else { return nil }
                        next += 1
                        result.append(contentsOf: start)
                        result.append(contentsOf: parameter)
                    }
                    guard next == order.count else { return nil }
                }
                if let keyframe, keyframe != idr { return nil }
                keyframe = idr
                result.append(contentsOf: start)
                result.append(base + cursor, count: size)
            }
            guard let keyframe else { return nil }
            return (result, keyframe)
        }
    }

    /// Generate an immutable IOSurface-backed pattern without screen access.
    /// Inverted luminance bars show orientation. The central checkerboard
    /// provides enough spatial detail to exercise multi-packet video frames.
    static func testPattern(width: Int, height: Int) throws -> CVPixelBuffer {
        guard validSize(width, height) else { throw Failure.configuration }
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         attributes as CFDictionary, &pixelBuffer)
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { throw Failure.videoToolbox(status) }
        let lock = CVPixelBufferLockBaseAddress(buffer, [])
        guard lock == kCVReturnSuccess else { throw Failure.videoToolbox(lock) }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { throw Failure.invalidFrame }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for y in 0..<height {
            let row = luma + y * stride
            for bar in 0..<8 {
                let start = bar * width / 8
                let end = (bar + 1) * width / 8
                let value = 16 + (y < height / 2 ? 7 - bar : bar) * 219 / 7
                memset(row + start, Int32(value), end - start)
            }
        }
        let tile = max(1, min(width / 48, height / 32))
        let columns = min(24, width / tile)
        let rows = min(16, height / tile)
        let left = (width - tile * columns) / 2
        let top = (height - tile * rows) / 2
        for y in 0..<(rows * tile) {
            let row = luma + (y + top) * stride + left
            for x in 0..<columns {
                let value = (x + y / tile).isMultiple(of: 2) ? 218 : 32
                memset(row + x * tile, Int32(value), tile)
            }
        }
        memset(chroma, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
        return buffer
    }
}
