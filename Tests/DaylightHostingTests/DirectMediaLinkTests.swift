import XCTest
@testable import DaylightHosting

final class DirectMediaLinkTests: XCTestCase {
    func testEnvelopeRoundTripsAndFitsTheLargestVideoPacket() throws {
        XCTAssertEqual(DirectMediaDatagram.videoStride, 1136)
        XCTAssertLessThanOrEqual(DirectMediaDatagram.headerSize + DirectMediaDatagram.videoStride,
                                 DirectTransport.maximumDatagramSize)
        let payload = Data((0..<DirectMediaDatagram.videoStride).map { UInt8(truncatingIfNeeded: $0) })
        var datagram = DirectMediaDatagram.unsent(.video, payload)
        DirectMediaDatagram.stamp(&datagram, sequence: 0xfedc_ba98, sent: 0x0123_4567)
        XCTAssertEqual(Array(datagram.prefix(10)), [1, 1, 0xfe, 0xdc, 0xba, 0x98, 0x01, 0x23, 0x45, 0x67])
        // A slice keeps its original indices, as Network.framework may deliver.
        let parsed = try DirectMediaDatagram((Data([0xff]) + datagram).dropFirst())
        XCTAssertEqual(parsed.channel, .video)
        XCTAssertEqual(parsed.sequence, 0xfedc_ba98)
        XCTAssertEqual(parsed.sent, 0x0123_4567)
        XCTAssertEqual(parsed.payload, payload)
        XCTAssertEqual(try DirectMediaDatagram(DirectMediaDatagram.unsent(.audio, Data([7]))).channel, .audio)
    }

    func testEnvelopeRejectsOtherVersionsChannelsAndEmptyPayloads() {
        let valid = DirectMediaDatagram.unsent(.audio, Data([1, 2, 3]))
        for invalid in [Data(), Data(valid.prefix(10)), Data([2]) + valid.dropFirst(),
                        Data([1, 0]) + valid.dropFirst(2), Data([1, 3]) + valid.dropFirst(2)] {
            XCTAssertThrowsError(try DirectMediaDatagram(invalid))
        }
    }

    func testControlMessagesRoundTripAndStaySmall() throws {
        let report = DirectReceiverReport(highestSequence: .max, receivedDatagrams: 7, receivedBytes: 1 << 31,
                                          queueDelayMilliseconds: 70_000, intervalMilliseconds: 250,
                                          skippedPictures: 3, recoveredPackets: 9, concealedAudio: 11)
        let messages: [DirectMediaControl] = [.keyframeRequest(newestFrame: 0x8000_0001),
                                              .keyframeRequest(newestFrame: nil), .report(report),
                                              .bitrate(kbps: 37_500), .pointerPlaces(wanted: true),
                                              .pointerPlaces(wanted: false),
                                              .pointerPlace(.shown(x: 0x1234, y: 0xfedc)), .pointerPlace(.elsewhere)]
        for message in messages {
            let wire = message.wire
            XCTAssertLessThanOrEqual(wire.count, 64)
            XCTAssertEqual(wire.prefix(1), Data([DirectMediaProtocol.version]))
            var expected = message
            if case .report(var clamped) = message {
                clamped.queueDelayMilliseconds = Int(UInt16.max)
                expected = .report(clamped)
            }
            XCTAssertEqual(DirectMediaControl(wire: wire), expected)
            // Later versions may append fields. Slices keep their indices.
            XCTAssertEqual(DirectMediaControl(wire: (Data([9]) + wire + Data([1, 2])).dropFirst()), expected)
        }
    }

    func testControlIgnoresUnknownVersionsKindsAndTruncation() {
        let request = DirectMediaControl.keyframeRequest(newestFrame: 5).wire
        XCTAssertNil(DirectMediaControl(wire: Data()))
        XCTAssertNil(DirectMediaControl(wire: Data([2]) + request.dropFirst()))
        XCTAssertNil(DirectMediaControl(wire: Data([1, 0x7f, 0, 0, 0, 0, 0])))
        XCTAssertNil(DirectMediaControl(wire: Data(request.dropLast())))
        XCTAssertNil(DirectMediaControl(wire: Data([1, 1, 2, 0, 0, 0, 0])))
        XCTAssertNil(DirectMediaControl(wire: Data(DirectMediaControl.bitrate(kbps: 1).wire.dropLast())))
        let report = DirectMediaControl.report(DirectReceiverReport(
            highestSequence: 1, receivedDatagrams: 1, receivedBytes: 1, queueDelayMilliseconds: 0,
            intervalMilliseconds: 0, skippedPictures: 0, recoveredPackets: 0, concealedAudio: 0)).wire
        XCTAssertNil(DirectMediaControl(wire: Data(report.dropLast())))
    }

    #if DAYLIGHT_HOST_METRICS
    func testRecoveryRetryUsesSequenceProgressAcrossWrapAndIgnoresOldFrames() {
        var policy = DirectKeyframePolicy()
        policy.waitForProgress = true
        policy.emitted(keyframe: 12)
        policy.sent(keyframe: 12, at: 1, finalSequence: .max)
        policy.reported(through: UInt32.max - 1)
        XCTAssertEqual(policy.request(newestFrame: 11, now: 600_000_000), .ignore)
        policy.reported(through: 0)
        XCTAssertEqual(policy.request(newestFrame: 11, now: 600_000_001), .force)
        policy.emitted(keyframe: 14)
        policy.sent(keyframe: 14, at: 700_000_000, finalSequence: 9)
        policy.sent(keyframe: 12, at: 800_000_000, finalSequence: 2)
        policy.reported(through: 2)
        XCTAssertEqual(policy.request(newestFrame: 14, now: 900_000_000), .ignore)
        policy.reported(through: 9)
        XCTAssertEqual(policy.request(newestFrame: 14, now: 900_000_001), .force)
    }

    func testProgressWaitExpiresAndDoesNotHideNewerLoss() {
        var policy = DirectKeyframePolicy()
        policy.waitForProgress = true
        policy.emitted(keyframe: 10)
        policy.sent(keyframe: 10, at: 1, finalSequence: 20)
        var newer = policy
        XCTAssertEqual(newer.request(newestFrame: 11, now: 2), .force)
        XCTAssertEqual(policy.request(newestFrame: 10, now: DirectKeyframePolicy.progressLimit), .ignore)
        XCTAssertEqual(policy.request(newestFrame: 10, now: DirectKeyframePolicy.progressLimit + 1), .force)
    }
    #endif

    func testKeyframePolicyAnswersEachLossOnceAndLimitsTheRate() {
        var policy = DirectKeyframePolicy()
        let ms: UInt64 = 1_000_000
        // Nothing sent yet: honour the request.
        XCTAssertEqual(policy.request(newestFrame: nil, now: 0), .force)
        // The forced picture has not reached the packetizer.
        XCTAssertEqual(policy.request(newestFrame: 4, now: 10 * ms), .ignore)
        policy.emitted(keyframe: 6)
        // The client has not seen frame 6 yet: it is still on its way.
        XCTAssertEqual(policy.request(newestFrame: 5, now: 20 * ms), .ignore)
        XCTAssertEqual(policy.request(newestFrame: 6, now: 20 * ms), .ignore)
        // Frame 7 arrived without a decodable 6. Wait for the minimum interval.
        XCTAssertEqual(policy.request(newestFrame: 7, now: 30 * ms), .wait(until: 250 * ms))
        XCTAssertEqual(policy.request(newestFrame: 9, now: 40 * ms), .wait(until: 250 * ms))
        XCTAssertFalse(policy.fire(now: 249 * ms))
        XCTAssertTrue(policy.fire(now: 250 * ms))
        XCTAssertFalse(policy.fire(now: 400 * ms))
        // An unrelated keyframe can answer a deferred request.
        policy.emitted(keyframe: 12)
        XCTAssertEqual(policy.request(newestFrame: 13, now: 300 * ms), .wait(until: 500 * ms))
        policy.emitted(keyframe: 14)
        XCTAssertFalse(policy.fire(now: 500 * ms))
        // A forced picture the encoder never produced stops blocking after a second.
        XCTAssertEqual(policy.request(newestFrame: 15, now: 600 * ms), .force)
        XCTAssertEqual(policy.request(newestFrame: 16, now: 1_599 * ms), .ignore)
        XCTAssertEqual(policy.request(newestFrame: 16, now: 1_600 * ms), .force)
        // Frame numbers wrap.
        var wrapped = DirectKeyframePolicy()
        wrapped.emitted(keyframe: 2)
        XCTAssertEqual(wrapped.request(newestFrame: .max, now: 0), .ignore)
        XCTAssertEqual(wrapped.request(newestFrame: 3, now: 0), .force)
    }

    func testTheNewestKeyframeAnswersRequestsFromBehindItOnlyUntilItCouldHaveArrived() {
        var policy = DirectKeyframePolicy()
        let ms: UInt64 = 1_000_000
        XCTAssertEqual(policy.request(newestFrame: 20, now: 0), .force)
        policy.emitted(keyframe: 21)
        // While its datagrams are still leaving, however long that takes,
        // it is on its way. The client may already have seen some of it.
        XCTAssertEqual(policy.request(newestFrame: 20, now: 900 * ms), .ignore)
        XCTAssertEqual(policy.request(newestFrame: 21, now: 1_000 * ms), .ignore)
        policy.sent(keyframe: 21, at: 1_000 * ms)
        // Then it has the answer window to arrive, and a request that comes
        // inside it is still taken as sent before it arrived.
        XCTAssertEqual(DirectKeyframePolicy.answerWindow, 500 * ms)
        XCTAssertEqual(policy.request(newestFrame: 20, now: 1_250 * ms), .ignore)
        XCTAssertEqual(policy.request(newestFrame: 21, now: 1_499 * ms), .ignore)
        // A request still behind it after that means it was lost.
        XCTAssertEqual(policy.request(newestFrame: 20, now: 1_500 * ms), .force)
        XCTAssertEqual(policy.request(newestFrame: 20, now: 1_510 * ms), .ignore, "Its replacement is coming")
        // The replacement answers the same request again, for its own window.
        policy.emitted(keyframe: 23)
        // An older keyframe finishing late changes nothing.
        policy.sent(keyframe: 21, at: 1_515 * ms)
        XCTAssertEqual(policy.request(newestFrame: 22, now: 3_000 * ms), .ignore)
        policy.sent(keyframe: 23, at: 3_000 * ms)
        XCTAssertEqual(policy.request(newestFrame: 20, now: 3_499 * ms), .ignore)
        XCTAssertEqual(policy.request(newestFrame: 23, now: 3_500 * ms), .force)
        // A request from beyond the newest keyframe keeps the rate limit.
        policy.emitted(keyframe: 25)
        policy.sent(keyframe: 25, at: 3_510 * ms)
        XCTAssertEqual(policy.request(newestFrame: 26, now: 3_600 * ms), .wait(until: 3_750 * ms))
        XCTAssertTrue(policy.fire(now: 3_750 * ms))
        // The client's retries are further apart than the window.
        XCTAssertLessThan(DirectKeyframePolicy.answerWindow, DirectVideoWatchdog.Limits().stall)
    }
}
