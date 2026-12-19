import CMoonlight
import CoreImage
import CoreVideo
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting

/// Measure only the path from the host's ready surface to a decoded client
/// surface. Embed the sequence in the image so encoder drops, loss or slow
/// sampling cannot silently pair a picture with the wrong start time.
final class MotionFixture: HostMediaSource, @unchecked Sendable {
    enum Failure: Error { case surface, marker, stalled, thermal }

    private let pool: CVPixelBufferPool
    private let width: Int
    private let height: Int
    private let overlay: (@Sendable (CVPixelBuffer) -> Bool)?
    private let starts = OSAllocatedUnfairLock(initialState: [ContinuousClock.Instant]())
    private let failed = OSAllocatedUnfairLock(initialState: false)
    private static let bits = 12
    private static let tile = 32

    init(width: Int, height: Int, overlay: (@Sendable (CVPixelBuffer) -> Bool)? = nil) throws {
        guard width >= Self.bits * Self.tile, height >= Self.tile * 4 else { throw Failure.surface }
        self.width = width
        self.height = height
        self.overlay = overlay
        let attributes: [CFString: Any] = [
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == 0,
              let pool else { throw Failure.surface }
        self.pool = pool
    }

    func start() async throws {}
    func stop() {}
    func drainStereo(into buffer: UnsafeMutableBufferPointer<Float>) { buffer.update(repeating: 0) }

    var hasVideo: Bool { !failed.withLock { $0 } }

    // Only the host's serial video worker produces surfaces. A pool never
    // returns an image still retained by the hardware encoder.
    func latestVideo() -> CVPixelBuffer? {
        let index = starts.withLock { $0.count }
        var pixels: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 6] as CFDictionary
        guard index < 1 << Self.bits,
              CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &pixels) == 0,
              let pixels, draw(index, into: pixels), overlay?(pixels) ?? true else {
            failed.withLock { $0 = true }
            return nil
        }
        starts.withLock { $0.append(.now) }
        return pixels
    }

    private func draw(_ index: Int, into pixels: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(pixels, []) == 0 else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(pixels, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(pixels, 1) else { return false }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        memset(chroma, 128, CVPixelBufferGetBytesPerRowOfPlane(pixels, 1) * height / 2)
        memset(luma, 40, stride * height)
        // Scroll a striped panel beneath two complementary rows of sequence bits.
        let left = (index * 16) % (width * 2 / 3)
        for y in (height / 2)..<height {
            memset(luma + y * stride + left, (y / 16).isMultiple(of: 2) ? 220 : 100, width / 3)
        }
        for bit in 0..<Self.bits {
            let white = index & (1 << bit) != 0
            for y in 0..<Self.tile {
                let cell = luma + y * stride + bit * Self.tile
                memset(cell, white ? 235 : 16, Self.tile)
                memset(cell + Self.tile * stride, white ? 16 : 235, Self.tile)
            }
        }
        return true
    }

    // VideoToolbox can return a compressed IOSurface. Render only the
    // marker with Core Image instead of interpreting its raw tile layout.
    private func read(_ pixels: CVPixelBuffer, context: CIContext) throws -> Int {
        guard CVPixelBufferGetWidth(pixels) == width, CVPixelBufferGetHeight(pixels) == height
        else { throw Failure.surface }
        let stride = Self.bits * Self.tile
        let rows = Self.tile * 2
        var luma = [UInt8](repeating: 0, count: stride * rows)
        context.render(CIImage(cvPixelBuffer: pixels), toBitmap: &luma, rowBytes: stride,
                       bounds: CGRect(x: 0, y: height - rows, width: stride, height: rows),
                       format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        var index = 0
        for bit in 0..<Self.bits {
            let offset = stride * (Self.tile / 2) + bit * Self.tile + Self.tile / 2
            let upper = Int(luma[offset])
            let lower = Int(luma[offset + stride * Self.tile])
            guard abs(upper - lower) > 100 else { throw Failure.marker }
            if upper > lower { index |= 1 << bit }
        }
        return index
    }

    /// Compare source and decoder submission numbers independently of
    /// observation frequency. Only encoder submissions read surfaces.
    @MainActor
    func measure(_ decoder: VideoDecoder, duration: Duration) async throws {
        let context = CIContext()
        guard let warmup = decoder.latest else { throw Failure.stalled }
        _ = try read(warmup.pixels, context: context)
        var sampled = warmup.number
        let started = ContinuousClock.now
        var first: ContinuousClock.Instant?
        var previous = started
        var peak = ProcessInfo.processInfo.thermalState.rawValue
        var last: (index: Int, number: UInt64)?
        var missing = 0, unseen = 0
        var delays = [Double]()
        while ContinuousClock.now - started < duration {
            try await Task.sleep(for: .milliseconds(1))
            if failed.withLock({ $0 }) { throw Failure.surface }
            guard ContinuousClock.now - previous < .seconds(2) else { throw Failure.stalled }
            guard let frame = decoder.latest, frame.number > sampled else { continue }
            sampled = frame.number
            let observed = ContinuousClock.now
            let index = try autoreleasepool { try read(frame.pixels, context: context) }
            let ready = try starts.withLock { times in
                guard times.indices.contains(index) else { throw Failure.marker }
                return times[index]
            }
            guard ready <= observed else { throw Failure.marker }
            guard ready >= started else { continue }
            if let last {
                let submitted = Int(frame.number - last.number)
                guard index - last.index >= submitted else { throw Failure.marker }
                missing += index - last.index - submitted
                unseen += submitted - 1
            } else {
                first = observed
            }
            last = (index, frame.number)
            previous = observed
            delays.append((observed - ready) / .milliseconds(1))
            peak = max(peak, ProcessInfo.processInfo.thermalState.rawValue)
            guard peak < ProcessInfo.ThermalState.serious.rawValue else { throw Failure.thermal }
        }
        guard let first, delays.count >= 10, ContinuousClock.now - previous < .milliseconds(500)
        else { throw Failure.stalled }
        let seconds = (previous - first) / .seconds(1)
        delays.sort()
        func percentile(_ p: Int) -> String {
            String(format: "%.2f", delays[(delays.count * p - 1) / 100])
        }
        var rtp = RTP_VIDEO_STATS()
        LiGetRTPVideoStats(&rtp)
        XCTAssertEqual(rtp.packetCountInvalid, 0)
        XCTAssertEqual(rtp.packetCountFecInvalid, 0)
        XCTAssertGreaterThan(rtp.packetCountVideo, 0)
        let fps = String(format: "%.2f", Double(delays.count + unseen - 1) / seconds)
        print("Motion \(width)x\(height) fps=\(fps) observed=\(delays.count) missingBeforeDecoder=\(missing) " +
              "unobservedSubmissions=\(unseen) p50ms=\(percentile(50)) p95ms=\(percentile(95)) " +
              "recoveredPackets=\(rtp.packetCountFecRecovered) failedRecovery=\(rtp.packetCountFecFailed) " +
              "thermalPeak=\(peak)")
    }
}
