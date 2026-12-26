import CDaylightHost
import CoreImage
import os
import VideoToolbox
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting

final class HostVideoEncoderTests: XCTestCase {
    func testHardwareEncoderRoundTripsThroughDaylightDecoder() throws {
        try roundTrip(.h264)
    }

    func testHardwareHEVCWithForcedIDRThroughDaylightDecoder() throws {
        try roundTrip(.hevc, width: 2560, height: 1440, bitrate: 35_000)
        try roundTrip(.hevc, width: 3840, height: 2160, bitrate: 60_000)
    }

    func testBurstLimitedHEVCRecoveryStillDecodesAtFiveMbps() throws {
        try roundTrip(.hevc, width: 1920, height: 1080, bitrate: 5_000, limitVideoBursts: true)
    }

    func testOnlyOptedInHEVCSessionsConfigureBurstLimits() throws {
        for (codec, enabled) in [(HostVideoCodec.h264, true), (.hevc, false)] {
            let encoder = try HostVideoEncoder(width: 640, height: 360, fps: 60, bitrateKbps: 5_000,
                                               codec: codec, limitVideoBursts: enabled,
                                               setBurstLimit: { _, _ in
                                                   XCTFail("Unexpected burst limit")
                                                   return kVTPropertyNotSupportedErr
                                               }) { _, _, _ in }
            defer { encoder.stop() }
            try encoder.setBitrate(kbps: 1_000)
        }
    }

    func testHEVCBurstLimitFollowsTargetAndProtectsDetailDuringCongestion() throws {
        var limits = [[NSNumber]]()
        let encoder = try HostVideoEncoder(width: 1920, height: 1080, fps: 60, bitrateKbps: 10_000,
                                           codec: .hevc, limitVideoBursts: true,
                                           setBurstLimit: { _, limit in
                                               limits.append(limit)
                                               return noErr
                                           }) { _, _, _ in }
        defer { encoder.stop() }
        try encoder.setBitrate(kbps: 5_000)
        try encoder.setBitrate(kbps: 1_000)
        try encoder.setBitrate(kbps: 12_000)
        // Only the burst allowance has a floor. Do not reapply an unchanged
        // setting on every receiver report while the average is below it.
        XCTAssertEqual(limits, [[937_500, 0.5], [468_750, 0.5], [1_125_000, 0.5]])
    }

    func testUnsupportedHEVCLimitAtStartupOrRetargetKeepsVideoInOrder() throws {
        for failAt in [1, 2] {
            let pictures = OSAllocatedUnfairLock(initialState: [(UInt32, Bool)]())
            let received = DispatchSemaphore(value: 0)
            var attempts = 0
            let encoder = try HostVideoEncoder(width: 640, height: 360, fps: 60, bitrateKbps: 5_000,
                                               codec: .hevc, limitVideoBursts: true,
                                               setBurstLimit: { _, _ in
                                                   attempts += 1
                                                   return attempts == failAt ? kVTPropertyNotSupportedErr : noErr
                                               }) { _, keyframe, ticks in
                pictures.withLock { $0.append((ticks, keyframe)) }
                received.signal()
            }
            defer { encoder.stop() }
            let pattern = try HostVideoEncoder.testPattern(width: 640, height: 360)
            try encoder.encode(pattern, frame: 0, forceKeyframe: false)
            try encoder.setBitrate(kbps: 10_000)
            try encoder.encode(pattern, frame: 1, forceKeyframe: false)
            try encoder.setBitrate(kbps: 3_000)
            XCTAssertEqual(attempts, failAt)
            for _ in 0..<2 { XCTAssertEqual(received.wait(timeout: .now() + 3), .success) }
            let output = pictures.withLock { $0 }
            XCTAssertEqual(output.map(\.0), [0, 1500])
            if failAt == 2 {
                XCTAssertEqual(output.map(\.1), [true, true], "A replacement encoder must start with an IDR")
            }
        }
    }

    func testHEVCRejectsTruncatedForbiddenAndMultilayerHeaders() {
        let codec = HostVideoCodec.hevc
        XCTAssertEqual(codec.nalType(64, 1), 32)
        XCTAssertEqual(codec.nalType(38, 1), 19)
        XCTAssertNil(codec.nalType(64, nil))
        XCTAssertNil(codec.nalType(38, 0))
        XCTAssertNil(codec.nalType(38, 9))
        XCTAssertNil(codec.nalType(39, 1))
        XCTAssertNil(codec.nalType(0x80 | 38, 1))
    }

    private func roundTrip(_ codec: HostVideoCodec, width: Int = 1280, height: Int = 720,
                           bitrate: Int = 15_000, limitVideoBursts: Bool = false) throws {
        typealias Picture = (bytes: Data, keyframe: Bool, ticks: UInt32)
        let result = OSAllocatedUnfairLock(initialState: Picture?.none)
        let received = DispatchSemaphore(value: 0)
        let encoder = try HostVideoEncoder(width: width, height: height, fps: 60, bitrateKbps: bitrate,
                                           codec: codec, limitVideoBursts: limitVideoBursts) { data, key, ticks in
            result.withLock { $0 = (data, key, ticks) }
            received.signal()
        }
        defer { encoder.stop() }
        let pattern = try HostVideoEncoder.testPattern(width: width, height: height)
        let decoder = VideoDecoder()
        let context = CIContext()
        defer { decoder.shutdown() }
        let format: UInt32 = codec == .hevc ? 1 : 0
        let packetizer = try XCTUnwrap(dl_video_create_fec_for_format(512, format, dl_fec_encode))
        defer { dl_video_destroy(packetizer) }
        for frame: UInt64 in 0...2 {
            try encoder.encode(pattern, frame: frame, forceKeyframe: frame == 2)
            XCTAssertEqual(received.wait(timeout: .now() + 3), .success)
            let picture = try XCTUnwrap(result.withLock { $0 })
            let unit = try VideoAccessUnit(annexB: picture.bytes, codec: codec.type)
            XCTAssertEqual(picture.ticks, UInt32(frame * 1500))
            XCTAssertEqual(picture.keyframe, frame != 1)
            XCTAssertEqual(picture.keyframe, unit.isRandomAccess)
            // Exercise the negotiated prefix and real parity encoder at the
            // smallest packet size with the bytes VideoToolbox produced.
            var count = 0
            let emitted = withUnsafeMutablePointer(to: &count) { counter in
                picture.bytes.withUnsafeBytes { bytes in
                    dl_video_packetize(packetizer, bytes.bindMemory(to: UInt8.self).baseAddress,
                                       bytes.count, picture.keyframe, picture.ticks, counter) {
                        context, packet, length, _ in
                        guard let context, packet != nil, (33...528).contains(length) else { return false }
                        context.assumingMemoryBound(to: Int.self).pointee += 1
                        return true
                    }
                }
            }
            XCTAssertTrue(emitted)
            XCTAssertGreaterThanOrEqual(count, 3)
            if picture.keyframe {
                XCTAssertEqual(unit.vps != nil, codec == .hevc)
                XCTAssertNotNil(unit.sps)
                XCTAssertNotNil(unit.pps)
                var cursor = 0
                let order: [Set<UInt8>] = codec == .hevc ? [[32], [33], [34], [19, 20]] : [[7], [8], [5]]
                for types in order {
                    let marker = try XCTUnwrap(picture.bytes.range(of: Data([0, 0, 0, 1]),
                                                                 in: cursor..<picture.bytes.endIndex))
                    cursor = marker.upperBound
                    XCTAssertLessThan(cursor, 480)
                    let byte = picture.bytes[cursor]
                    XCTAssertTrue(types.contains(codec == .hevc ? byte >> 1 : byte & 31))
                }
            }
            XCTAssertTrue(decoder.submit(picture.bytes, codec: codec.type))
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while decoder.latest?.number != frame + 1, ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            let decoded = try XCTUnwrap(decoder.latest)
            XCTAssertEqual(decoded.number, frame + 1)
            XCTAssertEqual(decoded.size, CGSize(width: width, height: height))
            checkBrightness(decoded.pixels, context: context)
        }
    }

    private func checkBrightness(_ pixels: CVPixelBuffer, context: CIContext) {
        // Hardware decode may return a compressed, GPU-only IOSurface.
        let image = CIImage(cvPixelBuffer: pixels)
        func sample(_ y: CGFloat) -> UInt8 {
            var rgba = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &rgba, rowBytes: 4, bounds: CGRect(x: 80, y: y, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return rgba[0]
        }
        XCTAssertGreaterThan(sample(image.extent.height - 100), 210)
        XCTAssertLessThan(sample(120), 40)
    }

    func testSlowConsumerBoundsOutstandingFrames() throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let encoder = try HostVideoEncoder(width: 640, height: 360, fps: 60, bitrateKbps: 5000) { _, _, ticks in
            if ticks == 0 {
                entered.signal()
                XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
            }
        }
        defer {
            release.signal()
            encoder.stop()
        }
        let buffer = try HostVideoEncoder.testPattern(width: 640, height: 360)
        try encoder.encode(buffer, frame: 0, forceKeyframe: false)
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
        try encoder.encode(buffer, frame: 1, forceKeyframe: false)
        try encoder.encode(buffer, frame: 2, forceKeyframe: false)
        XCTAssertThrowsError(try encoder.encode(buffer, frame: 3, forceKeyframe: true)) {
            XCTAssertEqual($0 as? HostVideoEncoder.Failure, .backpressure)
        }
    }

    func testStopFromOutputAndTimestampRollover() throws {
        let owner = OSAllocatedUnfairLock(initialState: HostVideoEncoder?.none)
        let stopped = DispatchSemaphore(value: 0)
        let rollover = 0x1_0000_0000 as UInt64
        let frame = rollover / 1500 + 1
        let encoder = try HostVideoEncoder(width: 640, height: 360, fps: 60, bitrateKbps: 5000) { _, _, ticks in
            XCTAssertEqual(ticks, UInt32(frame * 1500 - rollover))
            owner.withLock { $0 }?.stop()
            stopped.signal()
        }
        owner.withLock { $0 = encoder }
        defer { owner.withLock { $0 = nil } }
        let buffer = try HostVideoEncoder.testPattern(width: 640, height: 360)
        try encoder.encode(buffer, frame: frame, forceKeyframe: true)
        XCTAssertEqual(stopped.wait(timeout: .now() + 3), .success)
        XCTAssertThrowsError(try encoder.encode(buffer, frame: frame + 1, forceKeyframe: false)) {
            XCTAssertEqual($0 as? HostVideoEncoder.Failure, .stopped)
        }
        encoder.stop()
    }

    func testBitrateCanBeRetargetedWhileEncoding() throws {
        let delivered = DispatchSemaphore(value: 0)
        // Bytes by frame number. Rate control may drop a frame, which never arrives.
        let sizes = OSAllocatedUnfairLock(initialState: [UInt64: Int]())
        let encoder = try HostVideoEncoder(width: 640, height: 360, fps: 30, bitrateKbps: 4_000) { data, _, ticks in
            sizes.withLock { $0[UInt64(ticks) / 3_000] = data.count }
            delivered.signal()
        }
        defer { encoder.stop() }
        // Noise makes the encoder spend its whole budget.
        let noise = try DirectMediaNoiseSource(width: 640, height: 360)
        func encode(_ frames: Range<UInt64>) throws {
            for frame in frames {
                while true {
                    do {
                        try encoder.encode(XCTUnwrap(noise.latestVideo()), frame: frame, forceKeyframe: false)
                        break
                    } catch HostVideoEncoder.Failure.backpressure {
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                }
                _ = delivered.wait(timeout: .now() + 0.2)
            }
        }
        func kbps(_ frames: Range<UInt64>) -> Int {
            sizes.withLock { sizes in frames.reduce(0) { $0 + (sizes[$1] ?? 0) } } * 8 * 30 / frames.count / 1000
        }
        // A second for each rate to settle, then a second to measure.
        try encode(0..<60)
        try encoder.setBitrate(kbps: 1_000)
        try encode(60..<120)
        let before = kbps(30..<60), after = kbps(90..<120)
        print("Encoder retargeted before=\(before) after=\(after) kbps")
        XCTAssertGreaterThan(before, 2_500)
        XCTAssertLessThan(after, 1_500)
        XCTAssertGreaterThan(after, 300)

        for invalid in [0, 500_001] {
            XCTAssertThrowsError(try encoder.setBitrate(kbps: invalid)) {
                XCTAssertEqual($0 as? HostVideoEncoder.Failure, .configuration)
            }
        }
        encoder.stop()
        XCTAssertThrowsError(try encoder.setBitrate(kbps: 2_000)) {
            XCTAssertEqual($0 as? HostVideoEncoder.Failure, .stopped)
        }
    }

    func testTimestampsCountTheFrameNumberIn90kHzTicks() {
        XCTAssertEqual(HostVideoEncoder.timestamp(frame: 0, fps: 60), 0)
        XCTAssertEqual(HostVideoEncoder.timestamp(frame: 3, fps: 60), 4_500)
        XCTAssertEqual(HostVideoEncoder.timestamp(frame: 1, fps: 144), 625)
        // Like an RTP timestamp it wraps, after about 13 hours at 60 fps.
        XCTAssertEqual(HostVideoEncoder.timestamp(frame: 2_863_312, fps: 60), UInt32(truncatingIfNeeded: 4_294_968_000))
        XCTAssertNil(HostVideoEncoder.timestamp(frame: .max / 1_000, fps: 60))
        XCTAssertNil(HostVideoEncoder.timestamp(frame: 1, fps: 0))
    }

    func testRejectsInvalidSettingsAndFramesBeforeSubmitting() throws {
        XCTAssertThrowsError(try HostVideoEncoder.testPattern(width: 4097, height: 720))
        for (width, fps, bitrate) in [(641, 60, 5000), (640, 0, 5000), (640, 60, Int.max)] {
            XCTAssertThrowsError(try HostVideoEncoder(width: width, height: 360, fps: fps, bitrateKbps: bitrate) { _, _, _ in })
        }
        let encoder = try HostVideoEncoder(width: 640, height: 360, fps: 60, bitrateKbps: 5000) { _, _, _ in }
        defer { encoder.stop() }
        let wrongSize = try HostVideoEncoder.testPattern(width: 320, height: 180)
        let buffer = try HostVideoEncoder.testPattern(width: 640, height: 360)
        XCTAssertThrowsError(try encoder.encode(wrongSize, frame: 0, forceKeyframe: false))
        try encoder.encode(buffer, frame: 1, forceKeyframe: false)
        for frame: UInt64 in [1, 0, .max] {
            XCTAssertThrowsError(try encoder.encode(buffer, frame: frame, forceKeyframe: false)) {
                XCTAssertEqual($0 as? HostVideoEncoder.Failure, .invalidFrame)
            }
        }
    }
}
