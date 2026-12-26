import CoreVideo
import XCTest
import os
@testable import DaylightHosting

final class BenchmarkDesktopTests: XCTestCase {
    func testTheReferenceStaysFixedAndEachFrameScrollsThreeRows() throws {
        let timing = BenchmarkDesktop.Preparation()
        let desktop = try BenchmarkDesktop(width: 1920, height: 1080, preparation: timing)
        let first = try XCTUnwrap(desktop.latestVideo())
        let second = try XCTUnwrap(desktop.latestVideo())
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(first), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(try row(first, 24, 600..<1808), [UInt8](repeating: 42, count: 1208))
        XCTAssertEqual(try row(first, 12, 1424..<1808, plane: 1), [UInt8](repeating: 128, count: 384))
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

    func testOnlyReferenceV2Requires1080p60() throws {
        XCTAssertNil(try BenchmarkReference.from(profile: Data("{}".utf8)))
        XCTAssertNil(try BenchmarkReference.from(profile: Data(#"{"workload":"scroll-v1"}"#.utf8)))
        let profile = Data(#"{"workload":"reference-v2"}"#.utf8)
        let reference = try XCTUnwrap(BenchmarkReference.from(profile: profile))
        XCTAssertThrowsError(try BenchmarkDesktop(width: 1280, height: 720, preparation: .init(), reference: reference))
        XCTAssertThrowsError(try BenchmarkDesktop(width: 1920, height: 1080, preparation: .init(),
                                                  fps: 30, reference: reference))
    }

    func testReferenceTickFollowsTheClockAndOnlyRecordsProducedFrames() throws {
        let start = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: start)
        let reference = BenchmarkReference { clock.withLock { $0 } }
        let desktop = try BenchmarkDesktop(width: 1920, height: 1080, preparation: .init(), reference: reference)
        XCTAssertFalse(reference.render { _, _ in false })
        let epoch = start + .seconds(1)
        clock.withLock { $0 = epoch }
        let first = try XCTUnwrap(desktop.latestVideo())
        clock.withLock { $0 = epoch + .nanoseconds(8_333_333) }
        let duplicate = try XCTUnwrap(desktop.latestVideo())
        clock.withLock { $0 = epoch + .nanoseconds(8_333_334) }
        let next = try XCTUnwrap(desktop.latestVideo())
        clock.withLock { $0 = epoch + .seconds(5) }
        let later = try XCTUnwrap(desktop.latestVideo())
        XCTAssertEqual(reference.ticks, [0, 0, 1, 300])
        for y in [100, 112, 130] {
            XCTAssertEqual(try row(first, y, 0..<1920), try row(duplicate, y, 0..<1920))
        }
        XCTAssertEqual(try row(first, 24, 1424..<1808), try row(duplicate, 24, 1424..<1808))
        XCTAssertNotEqual(try row(first, 24, 600..<1368), try row(duplicate, 24, 600..<1368))
        XCTAssertEqual(try row(first, 115, 0..<1920), try row(next, 112, 0..<1920))
        XCTAssertEqual(try row(first, 1012, 0..<1920), try row(later, 112, 0..<1920))
        XCTAssertEqual(try row(later, 100, 512..<544), [UInt8](repeating: 230, count: 32))
        XCTAssertEqual(try row(first, 87, 32..<544), try row(later, 87, 32..<544))

        // Ordinal 3 and tick 300 = 0x012c. Check both edges of each band.
        for y in [24, 55, 56, 87] {
            let band = try row(later, y, 599..<1369)
            XCTAssertEqual(band.first, 42)
            XCTAssertEqual(band.last, 42)
            for bit in 0..<48 {
                let high = (0xd70003012c8b & (1 << (47 - bit))) != 0
                let value: UInt8 = high == (y < 56) ? 224 : 32
                let offset = 1 + bit * 16
                XCTAssertTrue(band[offset..<(offset + 16)].allSatisfy { $0 == value })
            }
        }
    }

    func testHalfTickRoundsUpAndOverflowDoesNotIssueAnAmbiguousPicture() {
        let start = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: start)
        let reference = BenchmarkReference { clock.withLock { $0 } }
        // 25 ms is exactly 1.5 ticks. At 1092.25 seconds the tick is 65535.
        for ns in [0, 24_999_999, 25_000_000, 25_000_001, 1_092_250_000_000] {
            clock.withLock { $0 = start + .nanoseconds(ns) }
            XCTAssertTrue(reference.render { _, _ in true })
        }
        clock.withLock { $0 = start + .seconds(1093) }
        XCTAssertFalse(reference.render { _, _ in true })
        XCTAssertEqual(reference.ticks, [0, 1, 2, 2, 65535])
    }

    func testHalfMillisecondJitterKeepsOneDistinctTickPerPicture() {
        let start = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: start)
        let reference = BenchmarkReference { clock.withLock { $0 } }
        for index in 0..<900 {
            let jitter = index.isMultiple(of: 2) ? 500_000 : -500_000
            let offset = index * 1_000_000_000 / 60 + jitter
            clock.withLock { $0 = start + .nanoseconds(offset) }
            XCTAssertTrue(reference.render { tick, ordinal in tick == index && ordinal == index })
        }
        XCTAssertEqual(reference.ticks, Array(0..<900))
    }

    func testMovingDetailUsesVideoRangeNV12AndNeutralSurrounds() throws {
        let start = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: start)
        let reference = BenchmarkReference { clock.withLock { $0 } }
        let desktop = try BenchmarkDesktop(width: 1920, height: 1080, preparation: .init(), reference: reference)
        XCTAssertNotNil(desktop.latestVideo())
        clock.withLock { $0 = start + .milliseconds(517) } // tick 31, maximum horizontal phase
        let frame = try XCTUnwrap(desktop.latestVideo())
        XCTAssertEqual(reference.ticks, [0, 31])
        for y in 0..<64 {
            let expected: [UInt8] = (0..<384).map { x in
                ((x + 62) / 8 + y / 8).isMultiple(of: 2) ? 192 : 64
            }
            XCTAssertEqual(try row(frame, y + 24, 1423..<1809), [42] + expected + [42])
            if y.isMultiple(of: 2) {
                var pairs = [UInt8]()
                for x in stride(from: 0, to: 384, by: 2) {
                    let even = ((x + 62) / 32 + y / 32).isMultiple(of: 2)
                    pairs.append(contentsOf: even ? [160, 96] : [96, 160])
                }
                XCTAssertEqual(try row(frame, y / 2 + 12, 1422..<1810, plane: 1), [128, 128] + pairs + [128, 128])
            }
        }
        for y in [23, 88] {
            XCTAssertEqual(try row(frame, y, 600..<1808), [UInt8](repeating: 42, count: 1208))
            XCTAssertEqual(try row(frame, y / 2, 600..<1808, plane: 1), [UInt8](repeating: 128, count: 1208))
        }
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

    private func row(_ picture: CVPixelBuffer, _ y: Int, _ columns: Range<Int>, plane: Int = 0) throws -> [UInt8] {
        guard CVPixelBufferLockBaseAddress(picture, .readOnly) == kCVReturnSuccess else {
            throw HostVideoEncoder.Failure.invalidFrame
        }
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(picture, plane))
        let row = base + y * CVPixelBufferGetBytesPerRowOfPlane(picture, plane)
        return Array(UnsafeBufferPointer(start: (row + columns.lowerBound).assumingMemoryBound(to: UInt8.self),
                                         count: columns.count))
    }
}
