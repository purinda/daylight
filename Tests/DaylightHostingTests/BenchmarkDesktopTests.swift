import CoreVideo
import XCTest
@testable import DaylightHosting

final class BenchmarkDesktopTests: XCTestCase {
    func testTheReferenceStaysFixedAndEachFrameScrollsThreeRows() throws {
        let timing = BenchmarkDesktop.Preparation()
        let desktop = try BenchmarkDesktop(width: 1920, height: 1080, preparation: timing)
        let first = try XCTUnwrap(desktop.latestVideo())
        let second = try XCTUnwrap(desktop.latestVideo())
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(first), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        for index in 0..<8 {
            let patch = (32 + index * 64)..<(96 + index * 64)
            let expected = [UInt8](repeating: UInt8(24 + 28 * index), count: 64)
            XCTAssertEqual(try row(first, 24, patch), expected)
            XCTAssertEqual(try row(second, 87, patch), expected)
        }
        XCTAssertNotEqual(try row(first, 100, 0..<32), try row(second, 100, 0..<32))
        for y in 112..<176 {
            XCTAssertEqual(try row(first, y + 3, 0..<1920), try row(second, y, 0..<1920))
        }
        #if DEBUG || DAYLIGHT_HOST_METRICS
        XCTAssertEqual(timing.distribution?.count, 2)
        #endif
    }

    #if DEBUG || DAYLIGHT_HOST_METRICS
    func testSurfaceP99AndAudioConcealmentAreReported() {
        let timing = BenchmarkDesktop.Preparation()
        for value in 1...100 { timing.record(.milliseconds(value)) }
        XCTAssertEqual(timing.distribution?.p99, 99)
        var measurements = DirectHostMetrics.Measurements()
        XCTAssertNil(measurements.summary(duration: 0).concealedAudio)
        measurements.feedback(DirectReceiverReport(highestSequence: 9, receivedDatagrams: 9,
            receivedBytes: 1024, queueDelayMilliseconds: 3, intervalMilliseconds: 100,
            skippedPictures: 0, recoveredPackets: 1, concealedAudio: 2))
        XCTAssertEqual(measurements.summary(duration: 1).concealedAudio, 2)
    }
    #endif

    func testRejectsPicturesTooSmallForTheReference() {
        XCTAssertThrowsError(try BenchmarkDesktop(width: 320, height: 240, preparation: .init()))
    }

    private func row(_ picture: CVPixelBuffer, _ y: Int, _ columns: Range<Int>) throws -> [UInt8] {
        guard CVPixelBufferLockBaseAddress(picture, .readOnly) == kCVReturnSuccess else {
            throw HostVideoEncoder.Failure.invalidFrame
        }
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(picture, 0))
        let row = base + y * CVPixelBufferGetBytesPerRowOfPlane(picture, 0)
        return Array(UnsafeBufferPointer(start: (row + columns.lowerBound).assumingMemoryBound(to: UInt8.self),
                                         count: columns.count))
    }
}
