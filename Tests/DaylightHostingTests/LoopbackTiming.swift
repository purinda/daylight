import CMoonlight
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightStream

/// Observe the original 90 kHz RTP clock at the real decoder callback.
/// The C core has one stream per process and supplies no callback context.
/// Keep just two samples and running counts. Always forward the same unit.
enum LoopbackVideoClock {
    struct Sample {
        let frame: Int32
        let ticks: UInt32
        let observed: ContinuousClock.Instant
    }

    struct Timing {
        var first: Sample?
        var last: Sample?
        var longestInterval: UInt32 = 0
        var frameGaps = 0
        var invalidTimestamps = 0
        var firstDiscontinuity: Int32?
        var firstSubmitMS: Double?
        var lastRefreshRequest: Int32?
        var recoveryFrame: Int32?

        mutating func record(_ sample: Sample, result: Int32, keyframe: Bool, completed: ContinuousClock.Instant) {
            if firstSubmitMS == nil { firstSubmitMS = (completed - sample.observed) / .milliseconds(1) }
            if result == DR_NEED_IDR {
                lastRefreshRequest = sample.frame
                recoveryFrame = nil
            } else if result == DR_OK, keyframe, lastRefreshRequest != nil, recoveryFrame == nil {
                recoveryFrame = sample.frame
            }
            if let last {
                let delta = sample.ticks &- last.ticks
                let gap = sample.frame != last.frame &+ 1
                let invalid = delta == 0 || delta > UInt32.max / 2
                if gap || invalid {
                    if gap { frameGaps += 1 }
                    if invalid { invalidTimestamps += 1 }
                    if firstDiscontinuity == nil { firstDiscontinuity = sample.frame }
                } else {
                    longestInterval = max(longestInterval, delta)
                }
            } else { first = sample }
            last = sample
        }

        var elapsedDifferenceMS: Double? {
            guard let first, let last else { return nil }
            let elapsed = last.observed - first.observed
            return Double(last.ticks &- first.ticks) / 90 - elapsed / .milliseconds(1)
        }
    }

    private struct State {
        let submit: DecoderRendererSubmitDecodeUnit?
        var timing = Timing()
    }

    private static let state = OSAllocatedUnfairLock(initialState: State(submit: nil))
    static var timing: Timing { state.withLock { $0.timing } }

    static func stream() -> StreamSession {
        var driver = StreamDriver()
        driver.start = { server, config, listener, video, audio, context, flags, audioContext, audioFlags in
            guard let video, let submit = video.pointee.submitDecodeUnit else { return -1 }
            state.withLock { $0 = State(submit: submit) }
            video.pointee.submitDecodeUnit = { unit in
                let sample = unit.map {
                    Sample(frame: $0.pointee.frameNumber, ticks: $0.pointee.rtpTimestamp, observed: .now)
                }
                let keyframe = unit?.pointee.frameType == FRAME_TYPE_IDR
                let original = LoopbackVideoClock.state.withLock { $0.submit }
                let result = original?(unit) ?? DR_NEED_IDR
                if let sample {
                    let completed = ContinuousClock.now
                    LoopbackVideoClock.state.withLock {
                        $0.timing.record(sample, result: result, keyframe: keyframe, completed: completed)
                    }
                }
                return result
            }
            return LoopbackAudio.driver().start(server, config, listener, video, audio,
                                                context, flags, audioContext, audioFlags)
        }
        return StreamSession(driver: driver)
    }
}

extension LoopbackStreamTests {
    func testShortVideoDelaysDoNotAccumulateMissingAudio() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost()
        defer { host.stop() }
        let delayed = OSAllocatedUnfairLock<Set<UInt32>?>(initialState: nil)
        var desktop = HostDesktop.synthetic
        let send = desktop.sendVideo
        desktop.sendVideo = { sockets, bytes, frame in
            // Briefly hold the media queue once per fourth picture.
            if frame.isMultiple(of: 4), delayed.withLock({ frames in
                guard let count = frames?.count, count < 24 else { return false }
                return frames?.insert(frame).inserted == true
            }) {
                Thread.sleep(forTimeInterval: 0.017)
            }
            return send(sockets, bytes, frame)
        }
        try run.authorize(der, desktop, [])
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let decoder = VideoDecoder()
        try await receivePictures(launch, from: host, stream: LoopbackAudio.stream(), decoder: decoder) {
            try await LoopbackAudio.beginMeasurement()
            let target = try XCTUnwrap(decoder.latest?.number) + 120
            delayed.withLock { $0 = [] }
            let deadline = ContinuousClock.now + .seconds(5)
            while (decoder.latest?.number ?? 0) < target, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(decoder.latest?.number), target)
            XCTAssertEqual(delayed.withLock { $0?.count }, 24)
            let timing = LoopbackAudio.timing
            XCTAssertGreaterThan(timing.blocks, 100)
            XCTAssertLessThan(abs(try XCTUnwrap(timing.shortfallMS)), 50)
            XCTAssertEqual(host.status, .inSession)
        }
        try await expectDisconnect(host)
    }

    func testClientDecoderCanRequestAFreshKeyframeAndResumePlayback() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost()
        defer { host.stop() }
        try run.authorize(der, .synthetic, [])
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let stream = LoopbackVideoClock.stream()
        let decoder = VideoDecoder()
        defer { decoder.shutdown() }
        let rejected = OSAllocatedUnfairLock(initialState: false)
        try await stream.startLoopback(launch) { data, codec in
            if (decoder.latest?.number ?? 0) >= 10, rejected.withLock({ old in
                defer { old = true }
                return !old
            }) { return false }
            return decoder.submit(data, codec: codec)
        }
        defer { stream.stop() }
        let deadline = ContinuousClock.now + .seconds(4)
        while (decoder.latest?.number ?? 0) < 24, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(rejected.withLock { $0 })
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(decoder.latest?.number), 24)
        let timing = LoopbackVideoClock.timing
        let request = try XCTUnwrap(timing.lastRefreshRequest)
        let recovery = try XCTUnwrap(timing.recoveryFrame)
        XCTAssertGreaterThan(request, 10)
        XCTAssertGreaterThan(recovery, request)
        XCTAssertGreaterThan(try XCTUnwrap(timing.last?.frame), recovery)
        XCTAssertEqual(timing.invalidTimestamps, 0)
        XCTAssertEqual(host.status, .inSession)
    }

    func testVideoClockIncludesMissedTimerTicksWithoutBurstingOrSkippingFrameNumbers() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost()
        defer { host.stop() }
        let delayed = OSAllocatedUnfairLock(initialState: false)
        var desktop = HostDesktop.synthetic
        let send = desktop.sendVideo
        desktop.sendVideo = { sockets, packet, number in
            if number == 12, delayed.withLock({ old in
                defer { old = true }
                return !old
            }) {
                // Simulate a blocked media queue for fifteen nominal frames.
                Thread.sleep(forTimeInterval: 0.25)
            }
            return send(sockets, packet, number)
        }
        try run.authorize(der, desktop, [])
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let decoder = VideoDecoder()
        try await receivePictures(launch, from: host, stream: LoopbackVideoClock.stream(), decoder: decoder) {
            let deadline = ContinuousClock.now + .seconds(3)
            while (decoder.latest?.number ?? 0) < 30, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(decoder.latest?.number), 30)
            XCTAssertTrue(delayed.withLock { $0 })
            let timing = LoopbackVideoClock.timing
            XCTAssertEqual(timing.frameGaps, 0)
            XCTAssertEqual(timing.invalidTimestamps, 0)
            XCTAssertGreaterThanOrEqual(timing.longestInterval, 12 * 1500)
            XCTAssertLessThan(abs(try XCTUnwrap(timing.elapsedDifferenceMS)), 100)
        }
        try await expectDisconnect(host)
    }
}
