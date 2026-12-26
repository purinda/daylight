import CoreMedia
import os
import VideoToolbox
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting

/// The direct media sender and receiver end to end: hardware encoding, the
/// paced datagram train, reassembly, parity and the Mac decoder. Sources are
/// synthetic. The in-memory link loses, reorders and duplicates datagrams
/// repeatably. Loopback QUIC figures describe this Mac, never a network.
final class DirectMediaSessionTests: XCTestCase {
    /// The packetizer's frame number for a video datagram.
    static func frame(of datagram: DirectMediaDatagram) -> UInt32? {
        guard datagram.channel == .video else { return nil }
        return datagram.payload.withUnsafeBytes { DirectVideoSender.frame(of: $0) }
    }

    func testDirectHEVCAvoidsPeriodicKeyframeBurstsAndStillAnswersRecovery() async throws {
        let (host, client) = DirectMediaTestLink.pair()
        let config = DirectMediaConfiguration.test(width: 1920, height: 1080, codec: .hevc, start: 5_000)
        let session = try DirectMediaTestSession(config, host: host, client: client)
        defer { session.stop() }
        try await session.start()
        try await eventually { session.decoder.accepted >= 75 }
        let before = session.decoder.offered
        XCTAssertEqual(session.sender.statistics.keyframes, 1)
        session.sender.receiveControl(DirectMediaControl.keyframeRequest(newestFrame: nil).wire)
        try await eventually {
            session.decoder.offers.dropFirst(before).contains {
                $0.accepted && DirectMediaTestDecoder.isKeyframe($0.bytes, codec: .hevc)
            }
        }
        XCTAssertEqual(session.sender.statistics.forcedKeyframes, 1)
        session.assertNoFailures()
    }

    func testLostPicturesBringAKeyframeAndDecodingResumes() async throws {
        var path = DirectMediaTestLink.Path()
        path.drop = { DirectMediaSessionTests.frame(of: $0).map { (20...22).contains($0) } ?? false }
        let (host, client) = DirectMediaTestLink.pair(toClient: path)
        let session = try DirectMediaTestSession(.test(), host: host, client: client)
        defer { session.stop() }
        try await session.start()
        // Frame 19 is the last before the gap. Far more than that proves recovery.
        try await eventually { session.decoder.accepted >= 45 }
        let sent = session.sender.statistics, received = session.receiver.statistics
        guard case .keyframeRequest(let newest)? = session.toHost.keyframeRequests.first else {
            return XCTFail("No keyframe request")
        }
        // The gap is noticed once a picture arrives beyond the reorder window.
        XCTAssertGreaterThanOrEqual(newest ?? 0, 23)
        XCTAssertGreaterThanOrEqual(sent.forcedKeyframes, 1)
        XCTAssertGreaterThanOrEqual(sent.keyframes, 2)
        XCTAssertGreaterThanOrEqual(received.skippedPictures, 3)
        XCTAssertGreaterThanOrEqual(received.keyframeRequests, 1)
        XCTAssertEqual(received.refused, 0)
        XCTAssertEqual(received.invalid, 0)
        XCTAssertGreaterThanOrEqual(host.counters.dropped, 3)
        // Only a keyframe can follow the gap, so the decoder accepts everything it is offered.
        XCTAssertEqual(session.decoder.refused, 0)
        session.assertNoFailures()
    }

    func testLostFirstKeyframeIsReplacedAfterTheStartupGrace() async throws {
        var path = DirectMediaTestLink.Path()
        path.drop = { DirectMediaSessionTests.frame(of: $0) == 1 }
        let (host, client) = DirectMediaTestLink.pair(toClient: path)
        let session = try DirectMediaTestSession(.test(), host: host, client: client)
        defer { session.stop() }
        let started = ContinuousClock.now
        try await session.start()
        try await eventually { session.decoder.accepted >= 1 }
        let elapsed = ContinuousClock.now - started
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(300))
        XCTAssertLessThan(elapsed, .seconds(2))
        let first = try XCTUnwrap(session.decoder.offers.first)
        XCTAssertTrue(first.accepted)
        XCTAssertTrue(DirectMediaTestDecoder.isKeyframe(first.bytes, codec: .h264))
        guard case .keyframeRequest(let newest)? = session.toHost.keyframeRequests.first else {
            return XCTFail("No keyframe request")
        }
        XCTAssertGreaterThanOrEqual(newest ?? 0, 2)
        XCTAssertGreaterThanOrEqual(session.sender.statistics.forcedKeyframes, 1)
        session.assertNoFailures()
    }

    func testAKeyframeLostWhileVideoStallsIsReplacedOnTheNextRetry() async throws {
        // After frame 60 the path loses every picture until the host has
        // forced a second keyframe. The client sees nothing newer than frame
        // 60, so each request it makes names that frame, and the keyframe
        // the host forces for the first is lost with the rest. Once that
        // keyframe has left and had time to arrive, the client's next retry
        // must bring another, before the client gives up.
        let sender = OSAllocatedUnfairLock<DirectMediaSender?>(initialState: nil)
        var path = DirectMediaTestLink.Path()
        path.drop = { datagram in
            guard let frame = DirectMediaSessionTests.frame(of: datagram), frame > 60 else { return false }
            return (sender.withLock { $0 }?.statistics.forcedKeyframes ?? 0) < 2
        }
        let (host, client) = DirectMediaTestLink.pair(toClient: path)
        let session = try DirectMediaTestSession(.test(), host: host, client: client)
        sender.withLock { $0 = session.sender }
        defer {
            sender.withLock { $0 = nil }
            session.stop()
        }
        try await session.start()
        try await eventually { session.decoder.accepted >= 60 }
        try await eventually(timeout: .milliseconds(4_500), "No picture decoded after the lost keyframe") {
            session.decoder.accepted > 60
        }
        let newest = session.toHost.keyframeRequests.map { request -> UInt32? in
            guard case .keyframeRequest(let newest) = request else { return nil }
            return newest
        }
        XCTAssertEqual(Array(newest.prefix(2)), [60, 60], "Each request named the same frame")
        XCTAssertEqual(session.sender.statistics.forcedKeyframes, 2)
        let offered = try XCTUnwrap(session.decoder.offers.dropFirst(60).first)
        XCTAssertTrue(offered.accepted)
        XCTAssertTrue(DirectMediaTestDecoder.isKeyframe(offered.bytes, codec: .h264))
        session.assertNoFailures()
    }

    func testDecoderRefusalDiscardsDependentPicturesUntilAKeyframe() async throws {
        // Pictures already on their way when the decoder refuses one depend on it.
        var path = DirectMediaTestLink.Path()
        path.delay = .milliseconds(60)
        let (host, client) = DirectMediaTestLink.pair(toClient: path)
        let session = try DirectMediaTestSession(.test(), host: host, client: client)
        defer { session.stop() }
        try await session.start()
        try await eventually { session.decoder.accepted >= 10 }
        session.decoder.refuseNext.withLock { $0 = 1 }
        try await eventually { session.decoder.refused == 1 }
        let resumed = session.decoder.accepted + 20
        try await eventually { session.decoder.accepted >= resumed }
        let received = session.receiver.statistics
        XCTAssertEqual(received.refused, 1)
        XCTAssertGreaterThanOrEqual(received.discarded, 1)
        XCTAssertGreaterThanOrEqual(session.sender.statistics.forcedKeyframes, 1)
        // Dependent pictures never reach the decoder: a keyframe comes next.
        let offers = session.decoder.offers
        let refusal = try XCTUnwrap(offers.firstIndex { !$0.accepted })
        let next = try XCTUnwrap(offers.dropFirst(refusal + 1).first)
        XCTAssertTrue(next.accepted)
        XCTAssertTrue(DirectMediaTestDecoder.isKeyframe(next.bytes, codec: .h264))
        session.assertNoFailures()
    }

    func testMotionSurvivesRandomLossBurstsReorderingAndDuplicates() async throws {
        var path = DirectMediaTestLink.Path()
        path.loss = 0.01
        path.burst = 0.002
        path.reorder = 0.02
        path.duplicate = 0.02
        let (host, client) = DirectMediaTestLink.pair(toClient: path)
        let source = try MotionFixture(width: 1280, height: 720)
        let session = try DirectMediaTestSession(.test(), desktop: HostDesktop { _, _, _, _ in source },
                                                 host: host, client: client)
        defer { session.stop() }
        try await session.start()
        try await eventually { session.decoder.accepted >= 1 }
        try await Task.sleep(for: .seconds(2))
        let sent = session.sender.statistics, received = session.receiver.statistics, link = host.counters
        print("Direct impaired 1280x720 sent=\(sent.datagrams) dropped=\(link.dropped) " +
              "reordered=\(link.reordered) duplicated=\(link.duplicated) recovered=\(received.recoveredPackets) " +
              "skippedPictures=\(received.skippedPictures) requests=\(received.keyframeRequests) " +
              "forced=\(sent.forcedKeyframes) decoded=\(session.decoder.accepted)")
        XCTAssertGreaterThan(link.dropped, 0)
        XCTAssertGreaterThan(link.reordered, 0)
        XCTAssertGreaterThan(link.duplicated, 0)
        XCTAssertGreaterThan(received.recoveredPackets, 0)
        XCTAssertEqual(received.invalid, 0)
        XCTAssertEqual(session.decoder.refused, 0)
        // Two seconds at 60 frames per second, less what the losses cost.
        XCTAssertGreaterThanOrEqual(session.decoder.accepted, 60)
        // Requests are limited to four a second.
        XCTAssertLessThanOrEqual(sent.forcedKeyframes, 4 * 3)
        session.assertNoFailures()
    }

    func testStopIsIdempotentAndNoCallbackFollowsIt() async throws {
        let (host, client) = DirectMediaTestLink.pair()
        let session = try DirectMediaTestSession(.test(), host: host, client: client)
        try await session.start()
        try await eventually { session.decoder.accepted >= 5 }
        session.stop()
        session.stop()
        let offered = session.decoder.offered
        let messages = session.toHost.messages.count + session.toClient.messages.count
        let submitted = host.counters.submitted
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(session.decoder.offered, offered)
        XCTAssertEqual(session.toHost.messages.count + session.toClient.messages.count, messages)
        XCTAssertEqual(host.counters.submitted, submitted)
        do {
            try await session.sender.start()
            XCTFail("A stopped sender started again")
        } catch is CancellationError {}
        session.receiver.start()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(session.decoder.offered, offered)
        session.assertNoFailures()
    }

    func testStopFromInsideCallbacksReturnsAndSilencesTheEndpoint() async throws {
        let (host, client) = DirectMediaTestLink.pair()
        let decoded = OSAllocatedUnfairLock(initialState: 0)
        let current = OSAllocatedUnfairLock<DirectMediaReceiver?>(initialState: nil)
        let receiver = try DirectMediaReceiver(configuration: .test(), link: client, video: { _, _ in
            decoded.withLock { $0 += 1 }
            current.withLock { $0 }?.stop()
            return true
        }, sendControl: { _ in }, failed: { _ in XCTFail("The receiver failed") })
        current.withLock { $0 = receiver }
        defer { current.withLock { $0 = nil } }
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let sender = OSAllocatedUnfairLock<DirectMediaSender?>(initialState: nil)
        sender.withLock {
            $0 = try? DirectMediaSender(configuration: .test(), desktop: .synthetic, link: host,
                                        sendControl: { _ in }) { _ in
                failures.withLock { $0 += 1 }
                sender.withLock { $0 }?.stop()
            }
        }
        defer { sender.withLock { $0 = nil } }
        receiver.start()
        try await XCTUnwrap(sender.withLock { $0 }).start()
        try await eventually { decoded.withLock { $0 } == 1 }
        // Closing the host's link makes every send fail. The failure stops the sender from inside.
        host.close()
        try await eventually { failures.withLock { $0 } == 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(decoded.withLock { $0 }, 1)
        XCTAssertEqual(failures.withLock { $0 }, 1)
    }

    func testCancellingOrStoppingStartReleasesTheSourceWithoutAFailure() async throws {
        for cancel in [true, false] {
            let probe = HostStreamActivityProbe()
            let source = DirectMediaStalledSource()
            let (host, client) = DirectMediaTestLink.pair()
            let desktop = probe.observing(HostDesktop { _, _, _, _ in source })
            let session = try DirectMediaTestSession(.test(), desktop: desktop,
                                                     host: host, client: client)
            let start = Task { try await session.sender.start() }
            try await eventually { source.starts == 1 }
            if cancel { start.cancel() } else { session.sender.stop() }
            do {
                try await start.value
                XCTFail("Start returned after \(cancel ? "cancellation" : "stop")")
            } catch is CancellationError {}
            XCTAssertGreaterThanOrEqual(source.stops, 1)
            XCTAssertEqual(probe.starts, 0)
            XCTAssertEqual(host.counters.submitted, 0)
            session.stop()
            session.assertNoFailures()
        }
    }

    func testStartReturnsOnlyOnceTheFirstKeyframeHasGoneToTheLink() async throws {
        // Input reaches the desktop once start returns, as a LAN stream's
        // does after its first keyframe. The client must have that picture.
        let source = DirectMediaGatedSource(try DirectMediaNoiseSource(width: 640, height: 360))
        let (host, client) = DirectMediaTestLink.pair()
        let tap = DirectMediaTapLink(host)
        let configuration = DirectMediaConfiguration.test(width: 640, height: 360, fps: 30, start: 4_000)
        let session = try DirectMediaTestSession(configuration, desktop: HostDesktop { _, _, _, _ in source },
                                                 host: tap, client: client)
        defer { session.stop() }
        session.receiver.start()
        let returned = OSAllocatedUnfairLock(initialState: ContinuousClock.Instant?.none)
        let start = Task {
            try await session.sender.start()
            returned.withLock { $0 = .now }
        }
        // Capture runs but no picture has come, so start keeps waiting for
        // as long as that lasts. The host's own deadline ends it.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(returned.withLock { $0 })
        XCTAssertFalse(tap.handed.contains { $0.channel == .video })

        source.open()
        try await start.value
        let end = try XCTUnwrap(returned.withLock { $0 })
        try await eventually { session.decoder.accepted >= 5 }
        let video = tap.handed.filter { $0.channel == .video }
        let first = try XCTUnwrap(video.first?.payload.withUnsafeBytes { DirectVideoSender.frame(of: $0) })
        // Every datagram of the first picture, parity included, went first.
        let keyframe = video.filter { $0.payload.withUnsafeBytes { DirectVideoSender.frame(of: $0) } == first }
        XCTAssertTrue(keyframe.allSatisfy { $0.time <= end }, "Part of the first keyframe left after start returned")
        let reassembler = DirectVideoReceiver(codec: .h264)
        let pictures = try video.filter { $0.time <= end }.compactMap { try reassembler.receive($0.payload) }
        XCTAssertEqual(pictures.first?.frame, first)
        XCTAssertEqual(pictures.first?.keyframe, true, "The datagrams sent before start returned hold a keyframe")
        session.assertNoFailures()
    }

    func testStoppingStartWhileItAwaitsTheFirstPictureThrowsCancellation() async throws {
        for cancel in [true, false] {
            let probe = HostStreamActivityProbe()
            let source = DirectMediaGatedSource(try DirectMediaNoiseSource(width: 640, height: 360))
            let (host, client) = DirectMediaTestLink.pair()
            let session = try DirectMediaTestSession(.test(width: 640, height: 360, fps: 30),
                                                     desktop: probe.observing(HostDesktop { _, _, _, _ in source }),
                                                     host: host, client: client)
            let start = Task { try await session.sender.start() }
            try await eventually { probe.active }
            if cancel { start.cancel() } else { session.sender.stop() }
            do {
                try await start.value
                XCTFail("Start returned after \(cancel ? "cancellation" : "stop")")
            } catch is CancellationError {}
            XCTAssertFalse(probe.active)
            source.open()
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(session.sender.statistics.pictures, 0)
            XCTAssertEqual(host.counters.submitted, 0)
            session.stop()
            session.assertNoFailures()
        }
    }

    func testClosedLinksFailEachEndpointOnce() async throws {
        let (host, client) = DirectMediaTestLink.pair()
        let probe = HostStreamActivityProbe()
        let session = try DirectMediaTestSession(.test(), desktop: probe.observing(.synthetic),
                                                 host: host, client: client)
        defer { session.stop() }
        try await session.start()
        XCTAssertTrue(probe.active)
        try await eventually { session.decoder.accepted >= 2 }
        client.close()
        try await eventually { !session.clientFailures.errors.isEmpty }
        host.close()
        try await eventually { !session.hostFailures.errors.isEmpty }
        XCTAssertFalse(probe.active)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(session.clientFailures.errors.map { $0 as? DirectMediaError }, [.link])
        XCTAssertEqual(session.hostFailures.errors.map { $0 as? DirectMediaError }, [.link])
    }

    func testPersistentlyMalformedDatagramsEndTheReceiver() async throws {
        let (host, client) = DirectMediaTestLink.pair()
        let failures = DirectMediaTestFailures()
        let receiver = try DirectMediaReceiver(configuration: .test(), link: client, video: { _, _ in true },
                                               sendControl: { _ in }, failed: failures.record)
        defer { receiver.stop() }
        receiver.start()
        // A valid envelope around a payload that is not a video packet, and an unknown version.
        let unusable = DirectMediaDatagram.unsent(.video, Data(repeating: 7, count: 40))
        let unknown = Data(repeating: 9, count: 11)
        for index in 0..<300 {
            host.sendDatagram(index.isMultiple(of: 2) ? unusable : unknown) { _ in }
        }
        try await eventually { !failures.errors.isEmpty }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(failures.errors.map { $0 as? DirectMediaError }, [.malformed])
        XCTAssertEqual(receiver.statistics.invalid, 256)
    }

    // MARK: Bitrate

    func testBitrateFollowsABottleneckWithinASecondAndRecoversGraduallyWhenItClears() async throws {
        // Noise makes the encoder spend its whole target.
        let source = try DirectMediaNoiseSource(width: 640, height: 360)
        let (host, client) = DirectMediaTestLink.pair()
        let configuration = DirectMediaConfiguration.test(width: 640, height: 360, fps: 30, start: 4_000)
        let session = try DirectMediaTestSession(configuration, desktop: HostDesktop { _, _, _, _ in source },
                                                 host: host, client: client)
        defer { session.stop() }
        var trace = [(milliseconds: Int, kbps: Int, queue: Int, loss: Int)]()
        let opened = ContinuousClock.now
        func sample(for duration: Duration) async throws {
            let end = ContinuousClock.now + duration
            while ContinuousClock.now < end {
                let sent = session.sender.statistics
                trace.append((Int((ContinuousClock.now - opened) / .milliseconds(1)), sent.bitrateKbps,
                              sent.queueDelayMilliseconds, sent.lossPercent))
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await session.start()
        try await eventually { session.decoder.accepted >= 10 }
        try await sample(for: .milliseconds(1_500))
        XCTAssertEqual(session.toClient.bitrates, [], "A clean path at the ceiling keeps it")
        let clean = session.sender.statistics
        XCTAssertGreaterThanOrEqual(clean.reports, 10)
        XCTAssertEqual(clean.lossPercent, 0)

        // 2 Mbps cannot carry the encoder's 4 Mbps and parity.
        host.update { $0.bottleneckKbps = 2_000 }
        let constrained = ContinuousClock.now
        try await eventually(timeout: .seconds(2)) { !session.toClient.bitrates.isEmpty }
        let reaction = Int((ContinuousClock.now - constrained) / .milliseconds(1))
        try await sample(for: .milliseconds(1_000))
        let settling = (host.counters, session.sender.statistics)
        try await sample(for: .milliseconds(2_000))
        let settled = (host.counters, session.sender.statistics)
        let lost = Double(settled.0.dropped - settling.0.dropped) / Double(settled.0.submitted - settling.0.submitted)
        let wireKbps = Double(settled.1.bytes - settling.1.bytes) * 8 / 2 / 1000
        XCTAssertLessThan(reaction, 1_000, "The first cut comes within a second")
        XCTAssertLessThanOrEqual(settled.1.bitrateKbps, 1_800)
        XCTAssertGreaterThanOrEqual(settled.1.bitrateKbps, 1_000, "Never below the floor")
        XCTAssertLessThan(lost, 0.03, "Once settled the path loses little")
        let decodedBefore = session.decoder.accepted

        host.update { $0.bottleneckKbps = nil }
        let notices = session.toClient.bitrates.count
        try await sample(for: .milliseconds(3_500))
        let recovered = session.sender.statistics
        let increases = Array(session.toClient.bitrates[(notices - 1)...])
        print("Direct in-memory bottleneck (loopback, not a network): first cut after \(reaction) ms, " +
              "settled at \(settled.1.bitrateKbps) kbps with \(Int(wireKbps)) kbps on the wire and " +
              "\(String(format: "%.1f", lost * 100))% loss, \(recovered.bitrateKbps) kbps 3.5 s after it cleared. " +
              "Trace of kbps/queue ms/loss %: " +
              trace.filter { $0.milliseconds % 250 < 50 }.map { "\($0.kbps)/\($0.queue)/\($0.loss)" }
                .joined(separator: " ") + " keyframes=\(recovered.keyframes) forced=\(recovered.forcedKeyframes)")
        XCTAssertGreaterThan(recovered.bitrateKbps, settled.1.bitrateKbps)
        XCTAssertLessThanOrEqual(trace.map(\.kbps).max() ?? .max, 4_000, "Never above the ceiling")
        XCTAssertTrue(zip(increases.dropFirst(), increases).allSatisfy { Double($0) <= Double($1) * 1.03 },
                      "Recovery is gradual: \(increases)")
        XCTAssertGreaterThanOrEqual(session.decoder.accepted - decodedBefore, 60, "Pictures keep decoding")
        XCTAssertEqual(recovered.rateChangeFailures, 0)
        // The client hears of every target.
        try await eventually { session.receiver.statistics.bitrateKbps == session.sender.statistics.bitrateKbps }
        session.assertNoFailures()
    }

    // MARK: Pictures without parity

    /// The user's highest bitrate at 4K, where busy pictures outgrow the
    /// 848 data packets the packetizer gives parity.
    private func busy4K(toClient path: DirectMediaTestLink.Path) throws -> DirectMediaTestSession {
        let source = try DirectMediaNoiseSource(width: 3840, height: 2160)
        let (host, client) = DirectMediaTestLink.pair(toClient: path)
        return try DirectMediaTestSession(.test(width: 3840, height: 2160, start: 150_000),
                                          desktop: HostDesktop { _, _, _, _ in source }, host: host,
                                          client: client, decoder: DirectMediaTestDecoder(record: false))
    }

    func testACleanPathKeepsTheUsersBitrateThoughPicturesGoWithoutParity() async throws {
        let session = try busy4K(toClient: DirectMediaTestLink.Path())
        defer { session.stop() }
        try await session.start()
        try await eventually { session.decoder.accepted >= 30 }
        try await Task.sleep(for: .seconds(1))
        let sent = session.sender.statistics
        print("Direct clean 4K at 150 Mbps (in memory, not a network): pictures=\(sent.pictures) " +
              "withoutParity=\(sent.unprotectedPictures) keyframes=\(sent.keyframes) " +
              "decoded=\(session.decoder.accepted)")
        XCTAssertGreaterThan(sent.unprotectedPictures, 0, "The first keyframe alone outgrows parity")
        XCTAssertEqual(sent.lostUnprotectedPictures, 0)
        XCTAssertEqual(sent.parityCeilingKbps, 0)
        XCTAssertEqual(sent.bitrateKbps, 150_000)
        XCTAssertEqual(session.toClient.bitrates, [], "Nothing lost, so nothing to protect")
        session.assertNoFailures()
    }

    func testLossOnPicturesWithoutParityLowersTheTargetUntilTheyKeepIt() async throws {
        var path = DirectMediaTestLink.Path()
        path.loss = 0.01
        let session = try busy4K(toClient: path)
        defer { session.stop() }
        try await session.start()
        // The first keyframe, about 1,700 packets without parity, is lost.
        try await eventually(timeout: .seconds(5)) { session.decoder.accepted >= 60 }
        try await Task.sleep(for: .seconds(1))
        let settling = (sent: session.sender.statistics, decoded: session.decoder.accepted)
        try await Task.sleep(for: .seconds(2))
        let settled = (sent: session.sender.statistics, decoded: session.decoder.accepted)
        let received = session.receiver.statistics
        print("Direct 4K at 150 Mbps with 1% loss (in memory, not a network): targets=\(session.toClient.bitrates) " +
              "ceiling=\(settled.sent.parityCeilingKbps) lostWithoutParity=\(settled.sent.lostUnprotectedPictures) " +
              "withoutParity=\(settled.sent.unprotectedPictures) of \(settled.sent.pictures) " +
              "keyframes=\(settled.sent.keyframes) requests=\(received.keyframeRequests) " +
              "recovered=\(received.recoveredPackets) decodedInLast2s=\(settled.decoded - settling.decoded)")
        XCTAssertGreaterThanOrEqual(settled.sent.lostUnprotectedPictures, 1)
        XCTAssertGreaterThan(settled.sent.parityCeilingKbps, 0)
        XCTAssertLessThanOrEqual(settled.sent.bitrateKbps, settled.sent.parityCeilingKbps)
        XCTAssertGreaterThanOrEqual(settled.sent.bitrateKbps, 7_500, "Never below the floor")
        XCTAssertEqual(settled.sent.unprotectedPictures, settling.sent.unprotectedPictures,
                       "Once settled every picture keeps parity")
        XCTAssertEqual(settled.sent.lostUnprotectedPictures, settling.sent.lostUnprotectedPictures)
        XCTAssertGreaterThan(received.recoveredPackets, 0, "Parity rebuilds what the loss takes")
        XCTAssertGreaterThanOrEqual(settled.decoded - settling.decoded, 100, "Pictures keep decoding")
        XCTAssertEqual(session.decoder.refused, 0)
        session.assertNoFailures()
    }

    // MARK: Loopback QUIC

    func testLoopbackQUICCarriesFullBitrateH264At1440pAnd4K() async throws {
        for (width, height, bitrate) in Self.modes {
            try await measureLoopback(.h264, width: width, height: height, bitrateKbps: bitrate)
        }
    }

    func testLoopbackQUICCarriesFullBitrateHEVCAt1440pAnd4K() async throws {
        try XCTSkipUnless(VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC), "No hardware HEVC decoder")
        for (width, height, bitrate) in Self.modes {
            try await measureLoopback(.hevc, width: width, height: height, bitrateKbps: bitrate)
        }
    }

    /// The same picture sizes and bitrates as the LAN motion measurements.
    private static let modes = [(2560, 1440, 35_000), (3840, 2160, 60_000)]

    /// Noise makes the encoder use its whole bitrate, so the pacer, parity
    /// and QUIC datagrams carry a busy desktop's load rather than a trickle.
    private func measureLoopback(_ codec: HostVideoCodec, width: Int, height: Int, bitrateKbps: Int) async throws {
        let extended = ProcessInfo.processInfo.environment["DAYLIGHT_HOST_VIDEO_LOAD_TEST"] == "1"
        let peers = try DirectLoopbackPeers()
        let (host, client) = try await peers.connect()
        defer {
            host.stop()
            client.stop()
        }
        let source = try DirectMediaNoiseSource(width: width, height: height)
        let configuration = DirectMediaConfiguration.test(width: width, height: height, codec: codec,
                                                          start: bitrateKbps)
        let session = try DirectMediaTestSession(configuration, desktop: HostDesktop { _, _, _, _ in source },
                                                 host: host, client: client,
                                                 decoder: DirectMediaTestDecoder(record: false))
        defer { session.stop() }
        let opened = ContinuousClock.now
        try await session.start()
        try await eventually(timeout: .seconds(5)) { session.decoder.decoder.latest != nil }
        let firstPicture = (ContinuousClock.now - opened) / .milliseconds(1)
        XCTAssertEqual(session.decoder.decoder.latest?.size, CGSize(width: width, height: height))
        let begin = (time: ContinuousClock.now, decoded: session.decoder.accepted, sent: session.sender.statistics)
        try await Task.sleep(for: extended ? .seconds(30) : .seconds(1))
        let end = (time: ContinuousClock.now, decoded: session.decoder.accepted, sent: session.sender.statistics)
        let received = session.receiver.statistics
        let seconds = (end.time - begin.time) / .seconds(1)
        let decoded = end.decoded - begin.decoded, encoded = end.sent.pictures - begin.sent.pictures
        let mbps = Double(end.sent.bytes - begin.sent.bytes) * 8 / seconds / 1_000_000
        print("Direct loopback QUIC \(codec) \(width)x\(height) target=\(bitrateKbps / 1000)Mbps " +
              "fps=\(String(format: "%.1f", Double(decoded) / seconds)) " +
              "encodedFps=\(String(format: "%.1f", Double(encoded) / seconds)) " +
              "wireMbps=\(String(format: "%.1f", mbps)) firstPictureMS=\(String(format: "%.0f", firstPicture)) " +
              "keyframes=\(end.sent.keyframes) forced=\(end.sent.forcedKeyframes) " +
              "skippedTicks=\(end.sent.skippedTicks) peakQueued=\(end.sent.peakQueuedDatagrams) " +
              "recovered=\(received.recoveredPackets) skippedPictures=\(received.skippedPictures) " +
              "requests=\(received.keyframeRequests) discarded=\(received.discarded) " +
              "sendErrors=\(end.sent.sendErrors)")
        XCTAssertEqual(end.sent.sendErrors, 0)
        XCTAssertEqual(received.invalid, 0)
        XCTAssertEqual(received.refused, 0)
        // Loopback loses nothing: every encoded picture decodes, give or take those in flight.
        XCTAssertGreaterThanOrEqual(decoded, encoded - 3)
        // A floor that only a stalled pipeline misses. The encoder sets the real rate.
        XCTAssertGreaterThanOrEqual(Double(decoded) / seconds, 25)
        session.assertNoFailures()
    }
}
