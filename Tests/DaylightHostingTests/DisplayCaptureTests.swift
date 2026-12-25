import AVFAudio
import CoreMedia
import os
import ScreenCaptureKit
import XCTest
@testable import DaylightHosting

final class DisplayCaptureTests: XCTestCase {
    // Every test injects a synthetic session. Never enumerate displays,
    // preflight permissions or start ScreenCaptureKit in the test process.
    final class Session: DisplayCapture.Session {
        typealias Completion = @Sendable (Error?) -> Void
        let begin: @Sendable (@escaping Completion) -> Void
        let end: @Sendable () -> Void

        init(begin: @escaping @Sendable (@escaping Completion) -> Void = { $0(nil) },
             end: @escaping @Sendable () -> Void = {}) {
            self.begin = begin
            self.end = end
        }

        func start(_ completion: @escaping Completion) { begin(completion) }
        func stop() { end() }
    }

    private func makeCapture(audio: Bool = true, open: @escaping DisplayCapture.Open = { _, _, _ in Session() },
                             failed: @escaping @Sendable () -> Void = { XCTFail("Unexpected capture failure") })
        -> DisplayCapture {
        DisplayCapture(displayID: 42, width: 320, height: 180, fps: 60, systemAudio: audio,
                       open: open, failed: failed)
    }

    func testSelectedDisplayConfigurationAndIndependentAudioGrant() async throws {
        for enabled in [false, true] {
            let capture = makeCapture(audio: enabled, open: { id, config, _ in
                XCTAssertEqual(id, 42)
                XCTAssertEqual(config.width, 320)
                XCTAssertEqual(config.height, 180)
                XCTAssertEqual(config.minimumFrameInterval, CMTime(value: 1, timescale: 60))
                XCTAssertEqual(config.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
                XCTAssertEqual(config.colorMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
                XCTAssertEqual(config.colorSpaceName, CGColorSpace.itur_709)
                XCTAssertTrue(config.preservesAspectRatio)
                XCTAssertTrue(config.showsCursor)
                XCTAssertEqual(config.queueDepth, 5)
                XCTAssertEqual(config.capturesAudio, enabled)
                XCTAssertTrue(config.excludesCurrentProcessAudio)
                XCTAssertEqual(config.channelCount, 2)
                XCTAssertEqual(config.sampleRate, 48_000)
                if #available(macOS 15, *) { XCTAssertFalse(config.captureMicrophone) }
                return Session()
            })
            try await capture.start()
            capture.receive(try CaptureSamples.pcm([0.5], planar: true), type: .audio)
            XCTAssertEqual(drain(capture, frames: 1), enabled ? [0.5, -0.5] : [0, 0])
            capture.stop()
        }
    }

    func testCursorFreeCaptureMustBeRequestedExplicitly() async throws {
        let capture = DisplayCapture(displayID: 42, width: 320, height: 180, fps: 60, systemAudio: false,
                                     showsCursor: false, open: { _, config, _ in
            XCTAssertFalse(config.showsCursor)
            return Session()
        }, failed: { XCTFail("Unexpected capture failure") })
        try await capture.start()
        capture.stop()
    }

    func testOnlyHighRateCaptureIsBoundedByAKnownDisplayRefresh() {
        XCTAssertEqual(DisplayCapture.captureRate(requested: 120, refresh: 59.94), 60)
        XCTAssertEqual(DisplayCapture.captureRate(requested: 120, refresh: 90), 90)
        XCTAssertEqual(DisplayCapture.captureRate(requested: 120, refresh: 144), 120)
        XCTAssertEqual(DisplayCapture.captureRate(requested: 120, refresh: 0), 120)
        XCTAssertEqual(DisplayCapture.captureRate(requested: 120, refresh: .nan), 120)
        XCTAssertEqual(DisplayCapture.captureRate(requested: 60, refresh: 50), 60)
    }

    func testNewestSurfaceSurvivesIdleAndIsClearedOnStop() async throws {
        let capture = makeCapture()
        let first = try CaptureSamples.video(.started)
        let second = try CaptureSamples.video(.complete)
        capture.receive(first, type: .screen)
        XCTAssertNil(capture.latestVideo())
        try await capture.start()
        capture.receive(try CaptureSamples.attach(.started, to: CaptureSamples.pcm([0], planar: true)), type: .screen)
        XCTAssertNil(capture.latestVideo())
        XCTAssertEqual(capture.videoGeneration, 0)
        capture.receive(first, type: .screen)
        XCTAssertTrue(capture.latestVideo() === first.imageBuffer)
        XCTAssertEqual(capture.videoGeneration, 1)
        capture.receive(second, type: .screen)
        capture.receive(try CaptureSamples.video(.idle), type: .screen)
        XCTAssertTrue(capture.latestVideo() === second.imageBuffer)
        XCTAssertEqual(capture.videoGeneration, 2)
        capture.stop()
        capture.receive(second, type: .screen)
        XCTAssertNil(capture.latestVideo())
        XCTAssertEqual(capture.videoGeneration, 2)
    }

    func testDirectIdleDisplayRefinesThenKeepsDecoderAliveAndAnswersRecovery() async throws {
        let capture = makeCapture(audio: false, open: { _, _, capture in
            Session(begin: { [weak capture] started in
                do {
                    capture?.receive(try CaptureSamples.video(.complete), type: .screen)
                    started(nil)
                } catch { started(error) }
            })
        })
        let desktop = HostDesktop { _, _, _, _ in capture }
        let (host, client) = DirectMediaTestLink.pair()
        let session = try DirectMediaTestSession(.test(width: 320, height: 180), desktop: desktop,
                                                 host: host, client: client)
        defer { session.stop() }
        try await session.start()
        try await eventually { session.decoder.accepted > 0 }
        capture.receive(try CaptureSamples.video(.idle), type: .screen)
        try await Task.sleep(for: .milliseconds(1_300))
        XCTAssertTrue((5...11).contains(session.decoder.accepted), "\(session.decoder.accepted) pictures")
        XCTAssertGreaterThan(session.sender.statistics.idleTicks, 40)
        XCTAssertEqual(session.sender.statistics.keyframeRequests, 0)
        session.sender.receiveControl(DirectMediaControl.keyframeRequest(newestFrame: nil).wire)
        try await eventually { session.sender.statistics.keyframes >= 2 }
        XCTAssertEqual(session.sender.statistics.forcedKeyframes, 1)
        session.assertNoFailures()
    }

    func testTerminalVideoStatusOrInvalidSizeEndsCaptureAndPurgesBothQueues() async throws {
        for terminal in try [CaptureSamples.video(.blank), CaptureSamples.video(.suspended), CaptureSamples.video(.stopped), CaptureSamples.video(.complete, width: 640)] {
            let failures = OSAllocatedUnfairLock(initialState: 0)
            let capture = makeCapture(failed: { failures.withLock { $0 += 1 } })
            try await capture.start()
            capture.receive(try CaptureSamples.video(.complete), type: .screen)
            capture.receive(try CaptureSamples.pcm([0.5], planar: false), type: .audio)
            XCTAssertNotNil(capture.latestVideo())
            capture.receive(terminal, type: .screen)
            capture.receive(terminal, type: .screen)
            capture.receive(try CaptureSamples.pcm([0.75], planar: true), type: .audio)
            XCTAssertEqual(failures.withLock { $0 }, 1)
            XCTAssertNil(capture.latestVideo())
            XCTAssertEqual(drain(capture, frames: 1), [0, 0])
        }
    }

    func testStereoPreservesChannelOrderAcrossChunksAndPadsUnderflow() async throws {
        let capture = makeCapture()
        try await capture.start()
        defer { capture.stop() }
        capture.receive(try CaptureSamples.pcm([0.25, 0.5, 0.75], planar: true), type: .audio)
        XCTAssertEqual(drain(capture, frames: 1), [0.25, -0.25])
        capture.receive(try CaptureSamples.pcm([1, 0.25], planar: false), type: .audio)
        XCTAssertEqual(drain(capture, frames: 5), [0.5, -0.5, 0.75, -0.75, 1, -1, 0.25, -0.25, 0, 0])
        XCTAssertEqual(drain(capture, frames: 1), [0, 0])
    }

    func testStereoOverflowRetainsOnlyNewestSixtyMilliseconds() async throws {
        let capture = makeCapture()
        try await capture.start()
        defer { capture.stop() }
        let values = (0..<3000).map { Float($0) / 4096 }
        capture.receive(try CaptureSamples.pcm(values, planar: true), type: .audio)
        capture.receive(try CaptureSamples.pcm([0.25, 0.5], planar: false), type: .audio)
        let samples = drain(capture, frames: 2881)
        XCTAssertEqual(Array(samples.prefix(2)), [values[122], -values[122]])
        XCTAssertEqual(Array(samples.suffix(8)), [values[2999], -values[2999], 0.25, -0.25, 0.5, -0.5, 0, 0])
    }

    func testUnexpectedAudioFormatFailsClosed() async throws {
        let failed = OSAllocatedUnfairLock(initialState: false)
        let capture = makeCapture(failed: { failed.withLock { $0 = true } })
        try await capture.start()
        capture.receive(try CaptureSamples.pcm([0.25], planar: true, sampleRate: 44_100), type: .audio)
        XCTAssertTrue(failed.withLock { $0 })
        XCTAssertEqual(drain(capture, frames: 1), [0, 0])
    }

    func testDeniedPermissionOrMissingDisplayDoesNotTryAnotherSource() async {
        for error in [DisplayCapture.Failure.permissionDenied, .displayUnavailable] {
            let capture = makeCapture(open: { _, _, _ in throw error })
            do {
                try await capture.start()
                XCTFail("Started without a permitted display")
            } catch let failure as DisplayCapture.Failure {
                XCTAssertEqual(failure, error)
            } catch { XCTFail("Wrong error") }
            XCTAssertNil(capture.latestVideo())
        }
    }

    func testStopDuringStartupRejectsLateSuccessAndStopsOnce() async throws {
        let starting = expectation(description: "start requested")
        let stopped = expectation(description: "stop requested")
        let delayed = OSAllocatedUnfairLock(initialState: Session.Completion?.none)
        let session = Session(begin: { callback in
            delayed.withLock { $0 = callback }
            starting.fulfill()
        }, end: { stopped.fulfill() })
        let capture = makeCapture(open: { _, _, _ in session })
        let launch = Task { try await capture.start() }
        await fulfillment(of: [starting], timeout: 2)
        capture.stop()
        capture.stop()
        await fulfillment(of: [stopped], timeout: 2)
        try XCTUnwrap(delayed.withLock { $0 })(nil)
        do {
            try await launch.value
            XCTFail("A stopped session resumed after a late start callback")
        } catch is CancellationError {}
        capture.receive(try CaptureSamples.video(.complete), type: .screen)
        XCTAssertNil(capture.latestVideo())
    }

    private func drain(_ capture: DisplayCapture, frames: Int) -> [Float] {
        var buffer = [Float](repeating: .nan, count: frames * 2)
        buffer.withUnsafeMutableBufferPointer { capture.drainStereo(into: $0) }
        return buffer
    }
}

enum CaptureSamples {
    static func video(_ status: SCFrameStatus, width: Int = 320, height: Int = 180) throws -> CMSampleBuffer {
        let pixels = try HostVideoEncoder.testPattern(width: width, height: height)
        let format = try CMVideoFormatDescription(imageBuffer: pixels)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(imageBuffer: pixels, formatDescription: format, sampleTiming: timing)
        return try attach(status, to: sample)
    }

    static func attach(_ status: SCFrameStatus, to sample: CMSampleBuffer) throws -> CMSampleBuffer {
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true))
        let info = try XCTUnwrap((attachments as NSArray).firstObject as? NSMutableDictionary)
        info[SCStreamFrameInfo.status.rawValue] = status.rawValue
        return sample
    }

    static func pcm(_ left: [Float], right: [Float]? = nil, planar: Bool,
                    sampleRate: Double = 48_000) throws -> CMSampleBuffer {
        precondition(right == nil || right?.count == left.count)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                                 channels: 2, interleaved: !planar))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(left.count)))
        audio.frameLength = audio.frameCapacity
        let channels = try XCTUnwrap(audio.floatChannelData)
        for frame in left.indices {
            channels[0][frame * audio.stride] = left[frame]
            let other = right?[frame] ?? -left[frame]
            if planar { channels[1][frame] = other }
            else { channels[0][frame * 2 + 1] = other }
        }
        let description = try CMAudioFormatDescription(audioStreamBasicDescription: format.streamDescription.pointee)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(sampleRate)),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(dataBuffer: nil, dataReady: false, formatDescription: description,
                                        numSamples: left.count, sampleTimings: [timing],
                                        sampleSizes: [Int(format.streamDescription.pointee.mBytesPerFrame)]) { _ in noErr }
        try sample.setDataBuffer(fromAudioBufferList: audio.audioBufferList)
        XCTAssertEqual(CMSampleBufferSetDataReady(sample), noErr)
        return sample
    }
}
