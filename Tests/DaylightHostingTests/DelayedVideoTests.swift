import CoreVideo
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

/// Hold one read after playback starts. Even after stop, the outstanding
/// read returns its old surface to exercise the late completion path.
private final class DelayedVideo: HostMediaSource, Sendable {
    private struct State {
        var holdNext = false
        var waiting = false
        var stopped = false
        var reads = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let resume = DispatchSemaphore(value: 0)
    private let pattern: HostMediaSource

    init() throws { pattern = try HostDesktop.synthetic.open(1280, 720, 60, {}) }

    var waiting: Bool { state.withLock { $0.waiting } }
    var reads: Int { state.withLock { $0.reads } }
    var hasVideo: Bool { state.withLock { !$0.stopped } }

    func start() async throws { try await pattern.start() }
    func hold() { state.withLock { $0.holdNext = true } }
    func release() { resume.signal() }
    func stop() { state.withLock { $0.stopped = true } }

    func latestVideo() -> CVPixelBuffer? {
        let image = pattern.latestVideo()
        let hold = state.withLock { state in
            state.reads += 1
            guard state.holdNext else { return false }
            state.holdNext = false
            state.waiting = true
            return true
        }
        if hold {
            XCTAssertEqual(resume.wait(timeout: .now() + .seconds(4)), .success)
            state.withLock { $0.waiting = false }
        }
        return image
    }

    func drainStereo(into buffer: UnsafeMutableBufferPointer<Float>) { buffer.update(repeating: 0) }
}

extension LoopbackStreamTests {
    func testBlockedVideoPreparationKeepsAudioAndInputLiveAndAllowsRevocation() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost()
        defer { host.stop() }
        for revoke in [false, true] {
            let source = try DelayedVideo()
            let input = RecordingInput()
            let desktop = HostDesktop(input: { _, _ in input }, open: { _, _, _, _ in source })
            try run.authorize(der, desktop, [])
            let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                        height: 720, fps: 60, bitrateKbps: 15_000)
            let decoder = VideoDecoder()
            let termination = LoopbackTermination()
            try await receivePictures(launch, from: host, stream: LoopbackVideoClock.stream(),
                                      decoder: decoder, termination: termination) {
                try await LoopbackAudio.beginMeasurement()
                source.hold()
                defer { if source.waiting { source.release() } }
                let begin = ContinuousClock.now + .seconds(2)
                while !source.waiting, ContinuousClock.now < begin {
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertTrue(source.waiting)
                let reads = source.reads
                let before = LoopbackAudio.timing.blocks
                let latency = try await input.measureMove(120)
                XCTAssertLessThan(latency, .milliseconds(250))
                try await Task.sleep(for: .milliseconds(170))
                XCTAssertGreaterThanOrEqual(LoopbackAudio.timing.blocks, before + 10)
                XCTAssertEqual(source.reads, reads)
                XCTAssertTrue(source.waiting)
                XCTAssertEqual(input.releases, 0)

                if revoke {
                    try run.revoke(der)
                    try await termination.expect()
                    XCTAssertEqual(host.status, .available)
                    XCTAssertFalse(source.hasVideo)
                    XCTAssertEqual(input.releases, 1)
                    XCTAssertTrue(source.waiting)
                }
                let frame = try XCTUnwrap(decoder.latest?.number)
                source.release()
                let limit = ContinuousClock.now + .seconds(3)
                while source.waiting, ContinuousClock.now < limit {
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertFalse(source.waiting)
                if revoke {
                    try await Task.sleep(for: .milliseconds(60))
                    XCTAssertEqual(decoder.latest?.number, frame)
                    XCTAssertEqual(source.reads, reads)
                } else {
                    while (decoder.latest?.number ?? 0) < frame + 10, ContinuousClock.now < limit {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    XCTAssertGreaterThanOrEqual(try XCTUnwrap(decoder.latest?.number), frame + 10)
                    XCTAssertGreaterThanOrEqual(LoopbackVideoClock.timing.longestInterval, 8 * 1500)
                    XCTAssertFalse(termination.received)
                }
            }
            try await expectDisconnect(host)
            XCTAssertEqual(input.releases, 1)
        }
    }
}
