import CoreVideo
import XCTest
import os
@testable import DaylightHosting

extension HostVideoEncoderTests {
    /// Feed the same moving surfaces as the streaming tests, without
    /// packetisation, transport or a decoder competing for hardware.
    func testPaced4KEncoderOutputKeepsSourceTimestamps() async throws {
        let extended = ProcessInfo.processInfo.environment["DAYLIGHT_HOST_VIDEO_LOAD_TEST"] == "1"
        for codec in [HostVideoCodec.h264, .hevc] {
            try await measure(codec, duration: extended ? .seconds(10) : .milliseconds(600))
        }
    }

    private func measure(_ codec: HostVideoCodec, duration: Duration) async throws {
        struct Submission {
            let start: ContinuousClock.Instant
            let draw: Duration
            let submit: Duration
        }
        struct Output {
            let ticks: UInt32
            let time: ContinuousClock.Instant
            let keyframe: Bool
        }
        let source = try MotionFixture(width: 3840, height: 2160)
        let outputs = OSAllocatedUnfairLock(initialState: [Output]())
        let encoder = try HostVideoEncoder(width: 3840, height: 2160, fps: 60, bitrateKbps: 60_000,
                                           codec: codec) { _, keyframe, ticks in
            let output = Output(ticks: ticks, time: .now, keyframe: keyframe)
            outputs.withLock { $0.append(output) }
        }
        defer { encoder.stop() }

        let interval = Duration.nanoseconds(1_000_000_000 / 60)
        var submitted = [UInt32: Submission]()
        var next = 0, busy = 0, skipped = 0
        let start = ContinuousClock.now
        while interval * next < duration {
            try await Task.sleep(until: start + interval * next, tolerance: .microseconds(100), clock: .continuous)
            guard ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
            else { throw MotionFixture.Failure.thermal }
            // Never submit a backlog of old pictures after a late return.
            let drawing = ContinuousClock.now
            guard drawing - start < duration else { break }
            let index = max(next, Int((drawing - start) / interval))
            skipped += index - next
            next = index + 1
            let pixels = try XCTUnwrap(source.latestVideo())
            let ready = ContinuousClock.now
            do {
                try encoder.encode(pixels, frame: UInt64(index), forceKeyframe: false)
                submitted[UInt32(index * 1500)] = Submission(start: ready, draw: ready - drawing, submit: .now - ready)
            } catch HostVideoEncoder.Failure.backpressure {
                busy += 1
            }
        }

        // Hardware rate control may drop pictures. Bound the final drain
        // and match by timestamp, never by the position in the output list.
        let deadline = ContinuousClock.now + .milliseconds(500)
        while outputs.withLock({ $0.count }) < submitted.count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let delivered = outputs.withLock { $0 }
        guard delivered.count >= 10 else { throw MotionFixture.Failure.stalled }
        XCTAssertTrue(delivered[0].keyframe)
        var delays = [Duration]()
        for (index, output) in delivered.enumerated() {
            if index > 0 { XCTAssertGreaterThan(output.ticks, delivered[index - 1].ticks) }
            let sample = try XCTUnwrap(submitted[output.ticks])
            XCTAssertGreaterThanOrEqual(output.time, sample.start)
            delays.append(output.time - sample.start)
        }
        func percentiles(_ values: [Duration]) -> String {
            let sorted = values.sorted()
            return [50, 95].map { p in
                String(format: "%.2f", sorted[(sorted.count * p - 1) / 100] / .milliseconds(1))
            }.joined(separator: "/")
        }
        print("Encoder \(codec) 4K output=\(delivered.count) skippedTicks=\(skipped) busy=\(busy) " +
              "missing=\(submitted.count - delivered.count) drawMS=\(percentiles(submitted.values.map(\.draw))) " +
              "submitMS=\(percentiles(submitted.values.map(\.submit))) readyToOutputMS=\(percentiles(delays))")
    }
}
