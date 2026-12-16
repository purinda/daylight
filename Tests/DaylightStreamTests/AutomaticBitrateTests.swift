import CMoonlight
@testable import DaylightStream
import XCTest

private func rate(_ width: Int, _ height: Int, fps: Int = 60, percent: Int = 100) -> Int {
    AutomaticBitrate.recommendedKbps(width: width, height: height, fps: fps, adjustmentPercent: percent)
}

final class AutomaticBitrateTests: XCTestCase {
    func testNominalPresetsAndCustomPixelCounts() {
        XCTAssertEqual(rate(1280, 720), 10_000)
        XCTAssertEqual(rate(1920, 1080), 20_000)
        XCTAssertEqual(rate(2560, 1440), 40_000)
        XCTAssertEqual(rate(3840, 2160), 80_000)
        XCTAssertEqual(rate(1920, 1200), 22_900)
        XCTAssertEqual(rate(3440, 1440), 51_000)
        XCTAssertEqual(rate(1440, 3440), rate(3440, 1440))
        XCTAssertEqual(rate(1920, 1080, fps: 30), 10_000)
        XCTAssertEqual(rate(1920, 1080, fps: 120), 40_000)
    }

    func testAdjustmentAndRateBounds() {
        XCTAssertEqual(rate(1920, 1080, percent: .min), 8_000)
        XCTAssertEqual(rate(1280, 720, percent: 105), 10_500)
        XCTAssertEqual(rate(2560, 1440, percent: .max), 50_000)
        XCTAssertEqual(rate(3840, 2160, percent: 125), 100_000)
        XCTAssertEqual(rate(2, 2, fps: 1), 1_000)
        XCTAssertEqual(rate(4096, 4096, fps: 240), 100_000)
        XCTAssertEqual(rate(4096, 4096, fps: 240, percent: 80), 80_000)
        XCTAssertEqual(rate(.min, .min, fps: .min), 1_000)
        XCTAssertEqual(rate(.max, .max, fps: .max), 100_000)
    }

    func testSustainedPoorTrafficCanBackOffWellBelowRequested4KRate() {
        var stream = SampleStream(target: 80_000, poor: true)
        stream.run(seconds: 3, kbps: 10_000)
        XCTAssertEqual(stream.delta, 0)
        stream.run(seconds: 3, kbps: 15_000)
        XCTAssertEqual(stream.delta, -20)
        stream.run(seconds: 30, kbps: 10_000)
        XCTAssertEqual(stream.delta, -20)

        var quiet = SampleStream(target: 80_000)
        quiet.run(seconds: 60, kbps: 15_000)
        XCTAssertEqual(quiet.delta, 0)
    }

    func testStaticSparseOrInterruptedTrafficIsNotLossOrExtraCapacity() {
        for poor in [true, false] {
            var idle = SampleStream(poor: poor)
            idle.run(seconds: 60, kbps: 450)
            XCTAssertEqual(idle.delta, 0)
            var sparse = SampleStream(poor: poor)
            sparse.run(seconds: 60, kbps: 15_000, fps: 1)
            XCTAssertEqual(sparse.delta, 0)
            var intermittent = SampleStream(poor: poor)
            for _ in 0..<12 {
                intermittent.run(seconds: 3, kbps: 15_000)
                intermittent.advance(2_000_000, kbps: 0)
            }
            XCTAssertEqual(intermittent.delta, 0)
        }
    }

    func testDecoderRejectionAndBacklogBreakTheLossStreak() {
        var stream = SampleStream(poor: true)
        for _ in 0..<5 {
            stream.run(seconds: 4, kbps: 12_000)
            stream.advance(100_000, kbps: 12_000, accepted: false)
            stream.run(seconds: 4, kbps: 12_000)
            stream.advance(100_000, kbps: 12_000, delay: 150_000)
        }
        XCTAssertEqual(stream.delta, 0)
    }

    func testHealthyTrafficMustBeSustainedAndCanSpanCounterWrap() {
        // The core normally sends no OKAY callback on a healthy connection.
        var stream = SampleStream(initialBytes: .max - 1000)
        stream.run(seconds: 29, kbps: 10_000)
        XCTAssertEqual(stream.delta, 0)
        stream.run(seconds: 1, kbps: 10_000)
        XCTAssertEqual(stream.delta, 5)
        stream.run(seconds: 60, kbps: 10_000)
        XCTAssertEqual(stream.delta, 5)
        stream.status(CONN_STATUS_POOR)
        XCTAssertEqual(stream.delta, 0)
        stream.run(seconds: 3, kbps: 12_000)
        stream.status(CONN_STATUS_OKAY)
        XCTAssertEqual(stream.delta, 0)
    }

    func testFailedAudioBlocksVetoAnIncreaseButDoNotCauseACut() {
        var stream = SampleStream()
        stream.run(seconds: 30, kbps: 18_000)
        XCTAssertEqual(stream.delta, 5)
        for _ in 0..<30 {
            stream.failedAudioBlocks += 1
            stream.run(seconds: 3, kbps: 18_000)
        }
        XCTAssertEqual(stream.delta, 0)
    }

    func testRecoveryAndNextSessionMoveGradually() {
        var stream = SampleStream(poor: true)
        stream.run(seconds: 9, kbps: 12_000)
        XCTAssertEqual(stream.delta, -20)
        let next = 100 + stream.delta
        XCTAssertEqual(rate(1920, 1080, percent: next), 16_000)
        stream.status(CONN_STATUS_OKAY)
        stream.run(seconds: 30, kbps: 14_000)
        XCTAssertEqual(stream.delta, 0)

        var recovered = SampleStream(target: 16_000)
        recovered.run(seconds: 30, kbps: 14_000)
        XCTAssertEqual(recovered.delta, 5)
        XCTAssertEqual(rate(1920, 1080, percent: next + recovered.delta), 17_000)
    }

    func testHighResolutionRatesReachCoreAndStatusBelongsToOneSession() throws {
        for (width, height, budget) in [(2560, 1440, 40_000), (3840, 2160, 80_000)] {
            var driver = StreamDriver()
            var submit: DecoderRendererSubmitDecodeUnit?
            var status: ConnListenerConnectionStatusUpdate?
            var now: UInt64 = 1_000_000
            driver.microseconds = { now }
            driver.traffic = {
                // 1,250,000 bytes per second is 10,000 kbps, including FEC.
                StreamTraffic(videoBytes: UInt32(now * 5 / 4), failedAudioBlocks: 0)
            }
            driver.start = { _, settings, listener, renderer, _, _, _, _, _ in
                guard let config = settings?.pointee else { return -1 }
                XCTAssertEqual(Int(config.width), width)
                XCTAssertEqual(Int(config.height), height)
                XCTAssertEqual(Int(config.fps), 60)
                XCTAssertEqual(Int(config.bitrate), budget)
                status = listener?.pointee.connectionStatusUpdate
                submit = renderer?.pointee.submitDecodeUnit
                return renderer?.pointee.setup?(VIDEO_FORMAT_H264, config.width, config.height, 60, nil, 0) ?? -1
            }
            driver.stop = {}
            let session = StreamSession(driver: driver)
            XCTAssertEqual(session.bitrateAdjustmentPercent, 0)
            try session.start(host: "fixture.invalid", appVersion: "7.1.431.-1", gfeVersion: nil,
                              codecSupport: UInt32(SCM_H264), sessionURL: nil,
                              inputKey: Data(count: 16), inputIV: Data(count: 16),
                              width: width, height: height, fps: 60, bitrateKbps: rate(width, height),
                              video: { _, _ in true }, terminated: { _ in XCTFail("unexpected termination") })
            defer { session.stop() }
            XCTAssertNotNil(status)
            status?(CONN_STATUS_POOR)
            var byte: CChar = 42
            withUnsafeMutablePointer(to: &byte) { bytes in
                var fragment = LENTRY(next: nil, data: bytes, length: 1, bufferType: BUFFER_TYPE_PICDATA)
                withUnsafeMutablePointer(to: &fragment) { list in
                    var unit = DECODE_UNIT()
                    unit.bufferList = list
                    unit.fullLength = 1
                    for _ in 0...60 {
                        unit.enqueueTimeUs = now
                        XCTAssertEqual(submit?(&unit), DR_OK)
                        now += 100_000
                    }
                }
            }
            XCTAssertEqual(session.bitrateAdjustmentPercent, -20)
            session.stop()
            status?(CONN_STATUS_OKAY)
            XCTAssertEqual(session.bitrateAdjustmentPercent, -20)
        }
    }
}

/// Drive the real policy with a synthetic microsecond clock and wrapping RTP counters.
private struct SampleStream {
    private var evidence: BitrateEvidence
    private var now: UInt64 = 1_000_000
    private var bytes: UInt32
    var failedAudioBlocks: UInt32 = 0
    var delta: Int { evidence.adjustment }

    init(target: Int = 20_000, poor: Bool = false, initialBytes: UInt32 = 0) {
        evidence = BitrateEvidence(bitrateKbps: target)
        bytes = initialBytes
        status(poor ? CONN_STATUS_POOR : CONN_STATUS_OKAY)
    }

    mutating func status(_ value: Int32) {
        evidence.updateStatus(value)
        advance(0, kbps: 0)
    }

    mutating func run(seconds: Int, kbps: Int, fps: Int = 10) {
        for _ in 0..<(seconds * fps) {
            advance(1_000_000 / fps, kbps: kbps)
        }
    }

    mutating func advance(_ us: Int, kbps: Int, accepted: Bool = true, delay: UInt64 = 0) {
        now += UInt64(us)
        bytes &+= UInt32(kbps * us / 8_000)
        let sample = StreamTraffic(videoBytes: bytes, failedAudioBlocks: failedAudioBlocks)
        evidence.submitted(accepted: accepted, enqueuedUs: now - delay, nowUs: now) { sample }
    }
}
