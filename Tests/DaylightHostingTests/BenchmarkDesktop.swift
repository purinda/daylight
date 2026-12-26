#if DAYLIGHT_HOST_TESTS || DAYLIGHT_REFERENCE_STREAM
import CoreGraphics
import CoreText
import CoreVideo
import Darwin
import Foundation
import os
#if DAYLIGHT_HOST_TESTS
@testable import DaylightHosting
#endif

// This file is linked into the host module for dedicated field builds.
// Ordinary builds compile the fixture only in the test target.
#if !DAYLIGHT_REFERENCE_STREAM || !DAYLIGHT_HOST_TESTS

/// A scrolling synthetic dashboard. Draw the reference document once, then
/// scroll its rows into video-range NV12 buffers on the serial video worker.
/// No desktop capture, files, input device or application fonts are needed.
final class BenchmarkDesktop: HostMediaSource, @unchecked Sendable {
    final class Preparation: Sendable {
        private let samples = OSAllocatedUnfairLock(initialState: [Double]())

        fileprivate func reserveSamples() { samples.withLock { $0.reserveCapacity(36_000) } }

        func record(_ elapsed: Duration) {
            samples.withLock { if $0.count < 36_000 { $0.append(elapsed / .milliseconds(1)) } }
        }

        #if DEBUG || DAYLIGHT_HOST_METRICS
        var distribution: DirectHostMetrics.Distribution? {
            DirectHostMetrics.Distribution(samples.withLock { $0 })
        }
        #endif
    }

    private static let header = 112
    private let width: Int
    private let height: Int
    private let page: [UInt8]
    private let pool: CVPixelBufferPool
    private let limit = [kCVPixelBufferPoolAllocationThresholdKey: 6] as CFDictionary
    private let preparation: Preparation
    private let reference: BenchmarkReference?
    private var index = 0

    init(width: Int, height: Int, preparation: Preparation,
         fps: Int = 60, reference: BenchmarkReference? = nil) throws {
        guard (640...4096).contains(width), (360...4096).contains(height),
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              reference == nil || (width == 1920 && height == 1080 && fps == 60) else {
            throw HostVideoEncoder.Failure.configuration
        }
        self.reference = reference
        if reference != nil { preparation.reserveSamples() }
        self.width = width
        self.height = height
        self.preparation = preparation
        let attributes: [CFString: Any] = [
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess,
              let pool else { throw HostVideoEncoder.Failure.invalidFrame }
        self.pool = pool
        page = try Self.document(width: width, height: height)
    }

    /// Scrolling text at a range of sizes, fine rules and a histogram. Use
    /// fixed data so repeated runs need neither a recording nor a live app.
    private static func document(width: Int, height: Int) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 235, count: width * height)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let canvas = CGContext(data: bytes.baseAddress, width: width, height: height,
                                         bitsPerComponent: 8, bytesPerRow: width,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { throw HostVideoEncoder.Failure.invalidFrame }
            func ink(_ value: Int) { canvas.setFillColor(gray: CGFloat(value) / 255, alpha: 1) }
            let statuses = ["Completed", "Waiting", "Running", "Available"]
            for row in 0..<(height / 32) {
                let y = row * 32
                ink(row.isMultiple(of: 2) ? 228 : 235)
                canvas.fill(CGRect(x: 0, y: y, width: width, height: 32))
                ink(170)
                canvas.fill(CGRect(x: 0, y: y, width: width, height: 1))
                let font = CTFontCreateWithName("Menlo" as CFString, CGFloat(13 + row % 5), nil)
                let line = "Job \(1000 + row)    \(statuses[row % 4])    \(row * 73 % 487) ms     Render frame \(row * 217)    1920 × 1080"
                let text = NSAttributedString(string: line, attributes: [
                    .init(kCTFontAttributeName as String): font,
                    .init(kCTForegroundColorFromContextAttributeName as String): true
                ])
                ink(32)
                canvas.textPosition = CGPoint(x: 32, y: y + 9)
                CTLineDraw(CTLineCreateWithAttributedString(text), canvas)
                for column in 0..<48 {
                    ink(48 + (row * 13 + column * 29) % 100)
                    let bar = (row * 17 + column * 11) % 22 + 1
                    canvas.fill(CGRect(x: width / 2 + column * width / 104, y: y + 4,
                                       width: max(2, width / 104 - 3), height: bar))
                }
            }
        }
        return pixels
    }

    func start() async throws {}
    func stop() {}
    func drainStereo(into buffer: UnsafeMutableBufferPointer<Float>) { buffer.update(repeating: 0) }
    var hasVideo: Bool { true }

    func latestVideo() -> CVPixelBuffer? {
        let start = ContinuousClock.now
        var pixels: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &pixels) == kCVReturnSuccess,
              let pixels else { return nil }
        if let reference {
            guard reference.render({ draw(into: pixels, index: $0, ordinal: $1) }) else { return nil }
        } else {
            guard draw(into: pixels, index: index) else { return nil }
            index += 1
        }
        preparation.record(start.duration(to: .now))
        return pixels
    }

    private func draw(into pixels: CVPixelBuffer, index: Int, ordinal: Int = 0) -> Bool {
        guard CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(pixels, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(pixels, 1) else { return false }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)
        memset(uv, 128, uvStride * height / 2)
        memset(y, 42, stride * Self.header)
        // The client samples these eight stationary luma patches for PSNR.
        for row in 24..<88 {
            for tile in 0..<8 {
                memset(y + row * stride + 32 + tile * 64, Int32(24 + tile * 28), 64)
            }
        }
        reference?.draw(tick: index, ordinal: ordinal, y: y, stride: stride, uv: uv, uvStride: uvStride)
        // A moving playhead separates the fixed reference from the scrolling rows.
        let x = (index * 8) % (width - 32)
        for row in 100..<108 { memset(y + row * stride + x, 230, 32) }
        return page.withUnsafeBytes { bytes in
            guard let source = bytes.baseAddress else { return false }
            for row in Self.header..<height {
                let offset = ((row - Self.header + index * 3) % height) * width
                memcpy(y + row * stride, source + offset, width)
            }
            return true
        }
    }
}

/// A clock-driven source trace independent of the encoder's pull cadence.
/// Only the final report snapshots the trace. Nothing here touches the wire.
final class BenchmarkReference: Sendable {
    private struct Trace {
        var epoch: ContinuousClock.Instant?
        var ticks = [Int]()
    }

    private static let maximumPictures = 36_000
    private let trace = OSAllocatedUnfairLock(initialState: Trace())
    private let now: @Sendable () -> ContinuousClock.Instant
    // Each row is a 384-byte slice of a repeating pattern. Allow for up
    // to 62 bytes of motion and 32 bytes of phase offset on alternate rows.
    private let luma: [UInt8] = (0..<480).map { ($0 / 8).isMultiple(of: 2) ? 192 : 64 }
    private let chroma: [UInt8] = (0..<480).map {
        ($0 / 32).isMultiple(of: 2) == $0.isMultiple(of: 2) ? 160 : 96
    }

    static func from(profile: Data) throws -> BenchmarkReference? {
        struct Selection: Decodable { let workload: String? }
        let selection = try JSONDecoder().decode(Selection.self, from: profile)
        return selection.workload == "reference-v2" ? BenchmarkReference() : nil
    }

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        trace.withLock { $0.ticks.reserveCapacity(Self.maximumPictures) }
    }

    var ticks: [Int] { trace.withLock { $0.ticks } }

    /// Round to the nearest 60 Hz scene tick, with ties going to the later
    /// tick. The ordinal identifies the individual surface even on repeats.
    func render(_ draw: (_ tick: Int, _ ordinal: Int) -> Bool) -> Bool {
        let time = now()
        let (epoch, ordinal) = trace.withLock { ($0.epoch ?? time, $0.ticks.count) }
        let scaled = epoch.duration(to: time) * 60 + Duration.milliseconds(500)
        let tick = Int(scaled.components.seconds)
        // Never issue a picture without a matching trace entry or wrap its ID.
        guard ordinal < Self.maximumPictures, UInt16(exactly: tick) != nil,
              draw(tick, ordinal) else { return false }
        return trace.withLock {
            guard $0.ticks.count == ordinal else { return false }
            if $0.epoch == nil { $0.epoch = time }
            $0.ticks.append(tick)
            return true
        }
    }

    fileprivate func draw(tick: Int, ordinal: Int, y: UnsafeMutableRawPointer, stride: Int,
                          uv: UnsafeMutableRawPointer, uvStride: Int) {
        let check = 0xa5 ^ (ordinal >> 8) ^ (ordinal & 255) ^ (tick >> 8) ^ (tick & 255)
        let marker = 0xd70000000000 | (ordinal << 24) | (tick << 8) | check
        let top = y + 24 * stride + 600
        let bottom = top + 32 * stride
        for bit in 0..<48 {
            let high = marker & (1 << (47 - bit)) != 0
            memset(top + bit * 16, high ? 224 : 32, 16)
            memset(bottom + bit * 16, high ? 32 : 224, 16)
        }
        for row in 1..<32 {
            memcpy(top + row * stride, top, 768)
            memcpy(bottom + row * stride, bottom, 768)
        }
        let phase = (tick * 2) % 64
        luma.withUnsafeBufferPointer { bytes in
            let start = bytes.baseAddress! + phase
            for row in 0..<64 {
                memcpy(y + (row + 24) * stride + 1424, start + (row & 8), 384)
            }
        }
        chroma.withUnsafeBufferPointer { bytes in
            let start = bytes.baseAddress! + phase
            for row in 0..<32 {
                memcpy(uv + (row + 12) * uvStride + 1424, start + (row / 16) * 32, 384)
            }
        }
    }
}

#endif

#if DAYLIGHT_HOST_TESTS
/// Includes the fixture and simulated network in this process. Darwin
/// reports resident high-water usage in bytes, including startup.
struct BenchmarkUsage {
    private let timestamp: ContinuousClock.Instant
    private let cpuSeconds: Double
    let peakRSSBytes: Int

    init() throws {
        var sample = rusage()
        guard getrusage(RUSAGE_SELF, &sample) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        timestamp = .now
        let seconds = sample.ru_utime.tv_sec + sample.ru_stime.tv_sec
        let micros = sample.ru_utime.tv_usec + sample.ru_stime.tv_usec
        cpuSeconds = Double(seconds) + Double(micros) / 1_000_000
        peakRSSBytes = Int(sample.ru_maxrss)
    }

    func cpuPercent(since previous: Self) -> Double? {
        let elapsed = previous.timestamp.duration(to: timestamp) / .seconds(1)
        guard elapsed > 0 else { return nil }
        return 100 * (cpuSeconds - previous.cpuSeconds) / elapsed
    }
}
#endif
#endif
