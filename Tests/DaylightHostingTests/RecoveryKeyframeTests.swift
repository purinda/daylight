#if DAYLIGHT_HOST_METRICS
import CoreVideo
import os
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting

final class RecoveryKeyframeTests: XCTestCase {
    func testLumaAveragesPartialBlocksAndLeavesChromaAndSourceIntact() throws {
        let source = try HostVideoEncoder.testPattern(width: 10, height: 10)
        try fill(source)
        let low = try RecoveryKeyframe.filtered(source, capacityKbps: 1800)
        let high = try RecoveryKeyframe.filtered(source, capacityKbps: 1801)
        XCTAssertEqual(try pixels(low, 0).first, 39)  // Mean 38.5 in the first 8 × 8.
        XCTAssertEqual(try pixels(low, 0).last, 94)   // Mean 93.5 in the last 2 × 2.
        XCTAssertEqual(try pixels(high, 0).first, 17)
        XCTAssertEqual(try pixels(source, 0), Array(UInt8(0)...99))
        for buffer in [source, low, high] {
            XCTAssertEqual(try pixels(buffer, 1), Array(UInt8(100)...149))
        }
    }

    private func fill(_ buffer: CVPixelBuffer) throws {
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0...1 {
            let start = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                let row = (start + y * stride).assumingMemoryBound(to: UInt8.self)
                for x in 0..<10 { row[x] = UInt8(plane * 100 + y * 10 + x) }
            }
        }
    }

    private func pixels(_ buffer: CVPixelBuffer, _ plane: Int) throws -> [UInt8] {
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let start = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        return (0..<CVPixelBufferGetHeightOfPlane(buffer, plane)).flatMap { row in
            Array(UnsafeBufferPointer(start: (start + row * stride).assumingMemoryBound(to: UInt8.self), count: 10))
        }
    }

    func testReducedHEVCRecoveryDecodesIndependentlyAtNegotiatedSize() throws {
        let desktop = try BenchmarkDesktop(width: 1920, height: 1080, preparation: .init(), reference: BenchmarkReference())
        let source = try XCTUnwrap(desktop.latestVideo())
        let received = DispatchSemaphore(value: 0)
        let output = OSAllocatedUnfairLock(initialState: (Data(), false))
        let encoder = try HostVideoEncoder(width: 1920, height: 1080, fps: 60, bitrateKbps: 5000, codec: .hevc) {
            bytes, keyframe, _ in
            output.withLock { $0 = (bytes, keyframe) }
            received.signal()
        }
        defer { encoder.stop() }
        try encoder.encode(source, frame: 0, forceKeyframe: true)
        XCTAssertEqual(received.wait(timeout: .now() + 3), .success)
        let fullBytes = output.withLock { $0.0.count }
        try encoder.encodeRecovery(source, frame: 60, capacityKbps: 500)
        XCTAssertEqual(received.wait(timeout: .now() + 3), .success)
        let (bytes, isKeyframe) = output.withLock { $0 }
        XCTAssertTrue(isKeyframe)
        XCTAssertLessThan(bytes.count, fullBytes)
        let decoder = VideoDecoder()
        defer { decoder.shutdown() }
        XCTAssertTrue(decoder.submit(bytes, codec: HostVideoCodec.hevc.type))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while decoder.latest == nil, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertEqual(decoder.latest?.size, CGSize(width: 1920, height: 1080))
    }
}
#endif
