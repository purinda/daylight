import Foundation
import os
import VideoToolbox

// The decoder owns writes. Consumers only read or retain these surfaces.
struct DecodedFrame: @unchecked Sendable {
    let number: UInt64
    let pixels: CVPixelBuffer

    var size: CGSize {
        CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
    }
}

/// State of one VideoToolbox configuration, protected by the output lock.
struct DecoderOutput {
    enum Admission {
        case accepted, rejected
        case awaitingCapacity(DispatchSemaphore, DispatchTime)
    }

    private let firstNumber: UInt64
    private var pending = 0
    private var startupDeadline: DispatchTime?
    private var waiter: DispatchSemaphore?
    private(set) var failed = false
    private(set) var latest: DecodedFrame?

    init(firstNumber: UInt64 = 1) { self.firstNumber = firstNumber }

    /// A GPU completion can arrive after a codec change or decoder reset.
    func contains(_ frame: DecodedFrame) -> Bool {
        !failed && frame.number >= firstNumber && frame.number <= (latest?.number ?? 0)
    }

    mutating func reserve(now: @autoclosure () -> DispatchTime = .now()) -> Admission {
        guard !failed else { return .rejected }
        // A cold configuration can leave several pictures in the client
        // queue. Give the first batch a single 60 Hz interval to drain.
        if pending == 0, latest == nil { startupDeadline = now() + .milliseconds(16) }
        if pending < 3 {
            pending += 1
            return .accepted
        }
        guard waiter == nil, let deadline = startupDeadline, now() < deadline else { return .rejected }
        let ready = DispatchSemaphore(value: 0)
        waiter = ready
        return .awaitingCapacity(ready, deadline)
    }

    mutating func complete(_ number: UInt64, pixels: CVPixelBuffer?) {
        guard number >= firstNumber else { return }
        pending -= 1
        if pending == 0 { startupDeadline = nil }
        defer {
            waiter?.signal()
            waiter = nil
        }
        guard let pixels else {
            failed = true
            return
        }
        // A slow display only ever sees the newest complete picture.
        if !failed, number > (latest?.number ?? 0) {
            latest = DecodedFrame(number: number, pixels: pixels)
        }
    }
}

/// VideoToolbox may call back inline or on another thread. Never hold the
/// output lock across a VT call or ask a VT callback to take the submit lock.
final class VideoDecoder: @unchecked Sendable {
    private let output = OSAllocatedUnfairLock(initialState: DecoderOutput())
    private let submitLock = NSLock()
    private var stopped = false
    private var number: UInt64 = 0
    private var codec: CMVideoCodecType?
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    var latest: DecodedFrame? { output.withLock { $0.latest } }
    func contains(_ frame: DecodedFrame) -> Bool { output.withLock { $0.contains(frame) } }

    func submit(_ data: Data, codec: CMVideoCodecType = kCMVideoCodecType_H264) -> Bool {
        submitLock.lock()
        defer { submitLock.unlock() }
        guard !stopped else { return false }
        return autoreleasepool {
            if self.codec != codec {
                invalidate()
                vps = nil
                sps = nil
                pps = nil
                self.codec = codec
            }
            guard let unit = try? VideoAccessUnit(annexB: data, codec: codec), submit(unit) else {
                // A dropped compressed picture may be a reference. Only resume
                // at a random access frame. Returning false asks the core to request one.
                invalidate()
                return false
            }
            return true
        }
    }

    private func submit(_ unit: VideoAccessUnit) -> Bool {
        if let newVPS = unit.vps, newVPS != vps {
            vps = newVPS
            invalidate()
        }
        if let newSPS = unit.sps, newSPS != sps {
            sps = newSPS
            invalidate()
        }
        if let newPPS = unit.pps, newPPS != pps {
            pps = newPPS
            invalidate()
        }
        if output.withLock({ $0.failed }) { invalidate() }
        if session == nil {
            guard unit.isRandomAccess, let sps, let pps, configure(sps, pps) else { return false }
        }
        guard let session, let format,
              let sample = try? CMSampleBuffer(dataBuffer: unit.block, formatDescription: format,
                                                numSamples: 1, sampleTimings: [],
                                                sampleSizes: [unit.block.dataLength]) else { return false }

        switch output.withLock({ $0.reserve() }) {
        case .accepted: break
        case .rejected: return false
        case .awaitingCapacity(let ready, let deadline):
            // Only the decoder thread waits, outside the output lock. A
            // failure or timeout still requests a new random access frame.
            guard ready.wait(timeout: deadline) == .success,
                  case .accepted = output.withLock({ $0.reserve() }) else { return false }
        }

        number += 1
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil
        ) { [output, number] status, _, pixels, _, _ in
            output.withLock { $0.complete(number, pixels: status == noErr ? pixels : nil) }
        }
        return status == noErr && !output.withLock { $0.failed }
    }

    private func configure(_ sps: Data, _ pps: Data) -> Bool {
        let description: CMVideoFormatDescription
        do {
            if codec == kCMVideoCodecType_HEVC {
                guard let vps else { return false }
                description = try CMVideoFormatDescription(hevcParameterSets: [vps, sps, pps])
            } else {
                description = try CMVideoFormatDescription(h264ParameterSets: [sps, pps])
            }
        } catch { return false }
        let size = description.dimensions
        guard (2...8192).contains(size.width), (2...8192).contains(size.height) else { return false }
        let specification = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true]
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: description,
                                           decoderSpecification: specification as CFDictionary,
                                           imageBufferAttributes: attributes as CFDictionary,
                                           outputCallback: nil, decompressionSessionOut: &session) == noErr,
              let session else { return false }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        format = description
        return true
    }

    private func invalidate() {
        output.withLock { $0 = DecoderOutput(firstNumber: number + 1) }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }

    func shutdown() {
        submitLock.withLock {
            stopped = true
            invalidate()
            vps = nil
            sps = nil
            pps = nil
        }
    }

    deinit { shutdown() }
}
