import CMoonlight
import CoreMedia
@testable import DaylightStream
import XCTest

private let key = Data(0..<16)
private let iv = Data(16..<32)

private func begin(
    _ session: StreamSession,
    video: @escaping @Sendable (Data) -> Bool = { _ in true },
    terminated: @escaping @Sendable (Int32) -> Void = { _ in XCTFail("unexpected termination") }
) throws {
    try session.start(host: "fixture.invalid", appVersion: "7.1.431.-1", gfeVersion: nil,
                      codecSupport: UInt32(SCM_H264), sessionURL: "rtspenc://fixture.invalid:48010",
                      inputKey: key, inputIV: iv, width: 1920, height: 1080, fps: 60,
                      bitrateKbps: 20_000, video: { data, _ in video(data) }, terminated: terminated)
}

final class StreamTests: XCTestCase {
    func testLinkedCoreAndLaunchParameters() {
        XCTAssertEqual(String(cString: LiGetLaunchUrlQueryParameters()), "&corever=1")
        XCTAssertEqual(DL_AUDIO_STEREO, 0x302CA)
    }

    func testLinkedCoreRejectsObsoleteVersionBeforeOpeningSockets() {
        // This branch in Connection.c runs before platform init or name resolution.
        let session = StreamSession()
        XCTAssertThrowsError(try session.start(
            host: "fixture.invalid", appVersion: "1.0.0.0", gfeVersion: nil,
            codecSupport: UInt32(SCM_H264), sessionURL: nil, inputKey: key, inputIV: iv,
            width: 1280, height: 720, fps: 60, bitrateKbps: 10_000,
            video: { _, _ in false }, terminated: { _ in XCTFail("unexpected termination") }
        ))
        XCTAssertNil(session.estimatedRTT)
    }

    func testRejectsMismatchedKeyAndModeBeforeConnection() {
        for (k, v, w, h) in [(key.dropLast(), iv, 1920, 1080), (key, iv + Data([0]), 1920, 1080),
                              (key, iv, 1920, 1079), (key, iv, Int.max, 1080)] {
            XCTAssertThrowsError(try streamConfiguration(inputKey: k, inputIV: v,
                width: w, height: h, fps: 60, bitrateKbps: 20_000))
        }
    }

    func testCancelledBeforeWorkerBeginsDoesNotEnterCore() {
        var driver = StreamDriver()
        driver.start = { _, _, _, _, _, _, _, _, _ in XCTFail("entered core"); return -1 }
        driver.interrupt = { XCTFail("interrupted a different session") }
        let session = StreamSession(driver: driver)
        session.interrupt()
        XCTAssertThrowsError(try begin(session)) { error in
            guard case StreamError.cancelled = error else { return XCTFail("wrong error") }
        }
        XCTAssertNil(session.estimatedRTT)
    }

    func testFailureReportsOnlyStageAndUnwindsLease() throws {
        var driver = StreamDriver()
        driver.start = { _, _, listener, _, _, _, _, _, _ in
            listener?.pointee.stageStarting?(STAGE_RTSP_HANDSHAKE)
            return -23
        }
        driver.stop = { XCTFail("failed start already stopped") }
        for _ in 0..<2 {
            let session = StreamSession(driver: driver)
            XCTAssertThrowsError(try begin(session)) { error in
                XCTAssertTrue(error.localizedDescription.contains("RTSP handshake (error -23)"))
                XCTAssertTrue(error.localizedDescription.contains("Connect again"))
            }
            session.stop()
        }
    }

    func testTerminationAdviceDistinguishesTrafficFromCaptureFailure() {
        XCTAssertTrue(StreamSession.terminationMessage(for: ML_ERROR_NO_VIDEO_TRAFFIC).contains("UDP"))
        XCTAssertTrue(StreamSession.terminationMessage(for: ML_ERROR_NO_VIDEO_FRAME).contains("720p"))
        XCTAssertTrue(StreamSession.terminationMessage(for: ML_ERROR_UNEXPECTED_EARLY_TERMINATION).contains("encoder"))
        XCTAssertTrue(StreamSession.terminationMessage(for: -900).contains("Connection code -900"))
    }

    func testCancellationRacingCoreResetAndSuccessfulStart() {
        var driver = StreamDriver()
        let entered = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let stopped = expectation(description: "worker returned")
        var interrupts = 0
        var stops = 0
        driver.start = { _, _, listener, _, _, _, _, _, _ in
            entered.signal()
            XCTAssertEqual(proceed.wait(timeout: .now() + 3), .success)
            listener?.pointee.stageStarting?(STAGE_PLATFORM_INIT)
            return 0
        }
        driver.interrupt = { interrupts += 1 }
        driver.stop = { stops += 1 }
        let session = StreamSession(driver: driver)
        DispatchQueue.global().async {
            do {
                try begin(session)
                XCTFail("cancelled connection succeeded")
            } catch StreamError.cancelled {
            } catch {
                XCTFail("wrong error")
            }
            stopped.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
        session.interrupt()
        proceed.signal()
        wait(for: [stopped], timeout: 4)
        session.stop()
        XCTAssertEqual(interrupts, 2)
        XCTAssertEqual(stops, 1)
    }

    func testServerAndClientMustOfferHEVCAndSetupChoosesActualBitstream() throws {
        let h264 = VIDEO_FORMAT_H264
        let both = h264 | VIDEO_FORMAT_H265
        let cases: [(Int32, Bool, Int32, Int32, CMVideoCodecType)] = [
            (SCM_H264, true, h264, h264, kCMVideoCodecType_H264),
            (SCM_H264 | SCM_HEVC_MAIN10, true, h264, h264, kCMVideoCodecType_H264),
            (SCM_H264 | SCM_HEVC, false, h264, h264, kCMVideoCodecType_H264),
            (SCM_H264 | SCM_HEVC, true, both, h264, kCMVideoCodecType_H264),
            (SCM_H264 | SCM_HEVC, true, both, VIDEO_FORMAT_H265, kCMVideoCodecType_HEVC)
        ]
        for (capability, allow, offered, chosen, expected) in cases {
            var driver = StreamDriver()
            let capture = FrameCapture()
            driver.start = { _, config, _, renderer, _, _, _, _, _ in
                XCTAssertEqual(config?.pointee.supportedVideoFormats, offered)
                let setup = renderer?.pointee.setup
                XCTAssertEqual(setup?(VIDEO_FORMAT_H265_MAIN10, 1280, 720, 60, nil, 0), -1)
                if offered == h264 {
                    XCTAssertEqual(setup?(VIDEO_FORMAT_H265, 1280, 720, 60, nil, 0), -1)
                }
                XCTAssertEqual(setup?(chosen, 1280, 720, 60, nil, 0), 0)
                var byte: CChar = 42
                withUnsafeMutablePointer(to: &byte) { data in
                    var fragment = LENTRY(next: nil, data: data, length: 1, bufferType: BUFFER_TYPE_PICDATA)
                    withUnsafeMutablePointer(to: &fragment) { list in
                        var unit = DECODE_UNIT()
                        unit.bufferList = list
                        unit.fullLength = 1
                        XCTAssertEqual(renderer?.pointee.submitDecodeUnit?(&unit), DR_OK)
                    }
                }
                return 0
            }
            driver.stop = {}
            let session = StreamSession(driver: driver)
            defer { session.stop() }
            try session.start(host: "fixture.invalid", appVersion: "7.1.431.-1", gfeVersion: nil,
                              codecSupport: UInt32(capability), sessionURL: nil, inputKey: key, inputIV: iv,
                              width: 1280, height: 720, fps: 60, bitrateKbps: 10_000, allowHEVC: allow,
                              video: { bytes, format in
                                  XCTAssertEqual(format, expected)
                                  capture.store(bytes)
                                  return true
                              }, terminated: { _ in XCTFail("unexpected termination") })
            XCTAssertEqual(capture.data, Data([42]))
        }
    }

    func testH264StereoAndLifetime() throws {
        var driver = StreamDriver()
        var stops = 0
        var end: ConnListenerConnectionTerminated?
        driver.start = { server, stream, listener, renderer, audio, _, _, _, _ in
            guard let server = server?.pointee, var cfg = stream?.pointee else { return -1 }
            XCTAssertEqual(String(cString: server.address), "fixture.invalid")
            XCTAssertEqual(String(cString: server.serverInfoAppVersion), "7.1.431.-1")
            XCTAssertEqual(String(cString: server.rtspSessionUrl), "rtspenc://fixture.invalid:48010")
            XCTAssertNil(server.serverInfoGfeVersion)
            XCTAssertEqual(server.serverCodecModeSupport, SCM_H264)
            XCTAssertEqual([cfg.width, cfg.height, cfg.fps, cfg.bitrate], [1920, 1080, 60, 20_000])
            XCTAssertEqual(cfg.supportedVideoFormats, VIDEO_FORMAT_H264)
            XCTAssertEqual(cfg.audioConfiguration, DL_AUDIO_STEREO)
            XCTAssertEqual(cfg.encryptionFlags, Int32(bitPattern: ENCFLG_ALL))
            XCTAssertEqual(cfg.colorSpace, COLORSPACE_REC_709)
            XCTAssertEqual(cfg.colorRange, COLOR_RANGE_LIMITED)
            XCTAssertEqual(withUnsafeBytes(of: &cfg.remoteInputAesKey) { Data($0) }, key)
            XCTAssertEqual(withUnsafeBytes(of: &cfg.remoteInputAesIv) { Data($0) }, iv)
            XCTAssertNotNil(audio?.pointee.decodeAndPlaySample)
            XCTAssertNotNil(renderer?.pointee.submitDecodeUnit)
            end = listener?.pointee.connectionTerminated
            return 0
        }
        driver.rtt = { value, _ in value?.pointee = 9; return true }
        driver.stop = { stops += 1 }
        let session = StreamSession(driver: driver)
        defer { session.stop() }
        let ended = expectation(description: "termination delivered")
        ended.assertForOverFulfill = true
        try begin(session, terminated: { code in
            XCTAssertEqual(code, -10)
            ended.fulfill()
        })
        XCTAssertThrowsError(try begin(StreamSession(driver: driver)))
        XCTAssertEqual(session.estimatedRTT, 9)
        end?(-10)
        end?(-11)
        wait(for: [ended], timeout: 2)
        XCTAssertNil(session.estimatedRTT)
        session.stop()
        session.stop()
        end?(-12)
        XCTAssertEqual(stops, 1)
        let next = StreamSession(driver: driver)
        let previousEnd = end
        try begin(next)
        previousEnd?(-13)
        XCTAssertEqual(next.estimatedRTT, 9)
        next.stop()
        XCTAssertEqual(stops, 2)
    }

    func testAnnexBChainOwnsBytesAndRequestsKeyframeOnRejection() throws {
        var driver = StreamDriver()
        var submit: DecoderRendererSubmitDecodeUnit?
        driver.start = { _, _, _, renderer, _, _, _, _, _ in
            XCTAssertEqual(renderer?.pointee.setup?(VIDEO_FORMAT_H264, 1920, 1080, 60, nil, 0), 0)
            submit = renderer?.pointee.submitDecodeUnit
            return 0
        }
        driver.stop = {}
        let session = StreamSession(driver: driver)
        defer { session.stop() }
        let expected = Data([0, 0, 1, 0x67, 0, 0, 1, 0x68, 0, 0, 1, 0x65])
        let captured = FrameCapture()
        try begin(session, video: { captured.store($0); return false })
        var bytes = expected.map { CChar(bitPattern: $0) }
        bytes.withUnsafeMutableBufferPointer { buffer in
            let fragments = UnsafeMutablePointer<LENTRY>.allocate(capacity: 3)
            defer { fragments.deallocate() }
            for i in 0..<3 {
                fragments[i] = LENTRY(next: i < 2 ? fragments + i + 1 : nil,
                                      data: buffer.baseAddress! + i * 4, length: 4,
                                      bufferType: [BUFFER_TYPE_SPS, BUFFER_TYPE_PPS, BUFFER_TYPE_PICDATA][i])
            }
            var unit = DECODE_UNIT()
            unit.fullLength = 12
            unit.bufferList = fragments
            XCTAssertEqual(submit?(&unit), DR_NEED_IDR)
            unit.fullLength = 11
            XCTAssertNil(copyAccessUnit(unit))
            unit.fullLength = 13
            XCTAssertNil(copyAccessUnit(unit))
            buffer[0] = 42
        }
        XCTAssertEqual(captured.data, expected)
    }
}

private final class FrameCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?
    var data: Data? { lock.withLock { bytes } }
    func store(_ data: Data) { lock.withLock { bytes = data } }
}

extension StreamTests {
    func testTextQueueIsBoundToAStartedNonterminatedSession() throws {
        var driver = StreamDriver()
        var terminate: ConnListenerConnectionTerminated?
        driver.start = { _, _, listener, _, _, _, _, _, _ in
            XCTAssertEqual(DLCurrentTextSession(), 0)
            terminate = listener?.pointee.connectionTerminated
            return 0
        }
        driver.stop = { XCTAssertEqual(DLCurrentTextSession(), 0) }
        driver.sendText = { bytes, length in
            guard let bytes, length == 32768 else { return -1 }
            let data = Data(bytes: bytes, count: Int(length))
            return data == Data(String(repeating: "🧩", count: 8192).utf8) ? 0 : -1
        }
        func queue(_ session: UInt64, _ text: String) -> Bool {
            text.withCString { DLQueueText(session, $0, UInt32(text.utf8.count)) }
        }

        let first = StreamSession(driver: driver)
        let fixture = String(repeating: "🧩", count: 8192)
        XCTAssertFalse(queue(0, fixture))
        try begin(first, terminated: { _ in })
        defer { first.stop() }
        let token = DLCurrentTextSession()
        XCTAssertNotEqual(token, 0)
        XCTAssertTrue(queue(token, fixture))
        XCTAssertFalse(queue(token, "rejected by queue"))
        XCTAssertFalse(queue(token, fixture + "a"))
        terminate?(-4)
        XCTAssertEqual(DLCurrentTextSession(), 0)
        XCTAssertFalse(queue(token, fixture))
        first.stop()

        let second = StreamSession(driver: driver)
        try begin(second)
        defer { second.stop() }
        let next = DLCurrentTextSession()
        XCTAssertNotEqual(next, token)
        XCTAssertFalse(queue(token, fixture))
        XCTAssertTrue(queue(next, fixture))
        second.stop()
        XCTAssertFalse(queue(next, fixture))
    }

    func testTerminationDuringStartNeverEnablesTextInput() throws {
        var driver = StreamDriver()
        driver.start = { _, _, listener, _, _, _, _, _, _ in
            listener?.pointee.connectionTerminated?(-4)
            return 0
        }
        driver.stop = {}
        let session = StreamSession(driver: driver)
        try begin(session, terminated: { _ in })
        defer { session.stop() }
        XCTAssertEqual(DLCurrentTextSession(), 0)
    }
}
