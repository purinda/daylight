#if DAYLIGHT_HOST_METRICS
import CoreVideo
import os
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting

final class RecoveryKeyframeTests: XCTestCase {
    func testBudgetTiersAndPartialBlock() throws {
        for (budget, block) in [(0, 32), (16_000, 32), (16_001, 24), (20_000, 24), (20_001, 16),
                                (34_000, 16), (34_001, 8), (56_000, 8), (56_001, 4)] {
            XCTAssertEqual(RecoveryKeyframe.blockSize(budgetBytes: budget), block)
        }
        let source = try HostVideoEncoder.testPattern(width: 10, height: 10)
        try fill(source)
        let result = try RecoveryKeyframe.filtered(source, budgetBytes: 24_000)
        XCTAssertEqual(try pixels(result, 0), [UInt8](repeating: 50, count: 100))
        XCTAssertEqual(try pixels(result, 1), Array(UInt8(100)...149))
        XCTAssertEqual(try pixels(source, 0), Array(UInt8(0)...99))
    }

    func testLargeBlocksPreserveTimingMarkerButReduceMovingDetail() throws {
        let desktop = try BenchmarkDesktop(width: 1920, height: 1080, preparation: .init(), reference: BenchmarkReference())
        let source = try XCTUnwrap(desktop.latestVideo())
        for budget in [16_000, 20_000, 24_000] {
            let result = try RecoveryKeyframe.filtered(source, budgetBytes: budget)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(result), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            XCTAssertEqual(CVPixelBufferGetWidth(result), 1920)
            XCTAssertEqual(CVPixelBufferGetHeight(result), 1080)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(source, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
            XCTAssertEqual(CVPixelBufferLockBaseAddress(result, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(result, .readOnly) }
            let input = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(source, 0))
            let output = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(result, 0))
            for row in 24..<88 {
                let before = input + row * CVPixelBufferGetBytesPerRowOfPlane(source, 0)
                let after = output + row * CVPixelBufferGetBytesPerRowOfPlane(result, 0)
                XCTAssertEqual(memcmp(before + 600, after + 600, 768), 0)
                XCTAssertNotEqual(memcmp(before + 1424, after + 1424, 384), 0)
            }
        }
    }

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

    func testBudgetedHEVCProducesSmallerIDRAndKeepsInterPicture() throws {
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
        try encoder.encodeRecovery(source, frame: 0, capacityKbps: 500)
        XCTAssertEqual(received.wait(timeout: .now() + 3), .success)
        let previousBytes = output.withLock { $0.0.count }
        try encoder.encodeBudgeted(source, frame: 60, forceKeyframe: true, budgetBytes: 24_000)
        XCTAssertEqual(received.wait(timeout: .now() + 3), .success)
        let (idr, forced) = output.withLock { $0 }
        XCTAssertTrue(forced)
        XCTAssertLessThan(idr.count, previousBytes)
        try encoder.encodeBudgeted(source, frame: 61, forceKeyframe: false, budgetBytes: 24_000)
        XCTAssertEqual(received.wait(timeout: .now() + 3), .success)
        let (delta, keyframe) = output.withLock { $0 }
        XCTAssertFalse(keyframe)
        XCTAssertLessThan(delta.count, idr.count)
        print("HEVC reference IDR bytes at 8px and 16px: \(previousBytes), \(idr.count), delta: \(delta.count)")

        let decoder = VideoDecoder()
        defer { decoder.shutdown() }
        XCTAssertTrue(decoder.submit(idr, codec: HostVideoCodec.hevc.type))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while decoder.latest == nil, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertEqual(decoder.latest?.size, CGSize(width: 1920, height: 1080))
    }
}
#endif
