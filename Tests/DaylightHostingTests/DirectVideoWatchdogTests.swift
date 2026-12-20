import os
import XCTest
@testable import DaylightHosting

/// A direct receiver whose pictures stop decoding asks for keyframes a
/// bounded number of times, then ends the desktop, even while audio plays.
/// The receiver tests use a synthetic host and short limits, and wait only
/// for what the receiver does.
final class DirectVideoWatchdogTests: XCTestCase {
    private static let limits = DirectVideoWatchdog.Limits(stall: 200_000_000, first: 1_000_000_000,
                                                           later: 700_000_000)
    /// The failure for pictures that stopped decoding while media still arrives.
    private static let ended = DirectMediaError.timedOut

    // MARK: Decisions in virtual time

    private static let millisecond: UInt64 = 1_000_000

    /// Checks every 100 ms, as the receiver makes them, through `until`.
    /// Decodes and other requests take effect at their times, before that
    /// time's check. Returns the watchdog's own requests and when it gave up.
    private func simulate(_ limits: DirectVideoWatchdog.Limits = .init(), decodes: [UInt64] = [],
                          otherRequests: [UInt64] = [], until: UInt64) -> (requests: [UInt64], failed: UInt64?) {
        var watchdog = DirectVideoWatchdog(limits: limits, at: 0)
        var requests = [UInt64]()
        for time in stride(from: UInt64(0), through: until, by: Int(100 * Self.millisecond)) {
            if decodes.contains(time) { watchdog.decoded(at: time) }
            if otherRequests.contains(time) { watchdog.requested(at: time) }
            switch watchdog.check(at: time) {
            case .wait: break
            case .requestKeyframe:
                requests.append(time)
                watchdog.requested(at: time)
            case .fail: return (requests, time)
            }
        }
        return (requests, nil)
    }

    private func seconds(_ values: Double...) -> [UInt64] { values.map { UInt64($0 * 1000) * Self.millisecond } }

    func testWithoutAPictureItAsksEverySecondUntilTheFirstLimit() {
        let result = simulate(until: seconds(20)[0])
        XCTAssertEqual(result.requests, seconds(1, 2, 3, 4, 5, 6, 7, 8, 9))
        XCTAssertEqual(result.failed, seconds(10)[0])
    }

    func testOnceAPictureHasDecodedTheLaterLimitApplies() {
        let result = simulate(decodes: seconds(0.5, 2), until: seconds(20)[0])
        XCTAssertEqual(result.requests, seconds(1.5, 3, 4, 5, 6))
        XCTAssertEqual(result.failed, seconds(7)[0])
    }

    func testAnyOtherRequestPostponesItsOwn() {
        // Pictures that cannot be decoded prompt a request every 250 ms
        // while they arrive, here from 2 to 4 seconds. The checks see those
        // at 2.0, 2.3, 2.5, 2.8, 3.0, 3.3, 3.5, 3.8 and 4.0 seconds.
        let others = seconds(2, 2.3, 2.5, 2.8, 3, 3.3, 3.5, 3.8, 4)
        let result = simulate(decodes: seconds(1), otherRequests: others, until: seconds(20)[0])
        XCTAssertEqual(result.requests, seconds(5))
        XCTAssertEqual(result.failed, seconds(6)[0], "Requests never postpone giving up")
    }

    func testEachDecodedPictureEndsTheStall() {
        let result = simulate(decodes: seconds(0, 2.5, 7, 11.9), until: seconds(15)[0])
        XCTAssertEqual(result.requests, seconds(1, 2, 3.5, 4.5, 5.5, 6.5, 8, 9, 10, 11, 12.9, 13.9, 14.9))
        XCTAssertNil(result.failed)
    }

    /// A client and the host's real keyframe policy, 20 ms apart each way,
    /// in 1 ms steps. The host's pictures, six every 100 ms, decode as they
    /// arrive until 2 s. From then on the path loses every picture except
    /// the keyframes the host forces when the client asks: each is emitted
    /// 20 ms after the host decides, and its last datagram leaves `sending`
    /// after that. The path loses those too while `lost` holds for their
    /// order. Once one arrives, pictures flow again. Returns when the host
    /// emitted forced keyframes, when the client first decoded one and when
    /// it gave up.
    private func recover(losing lost: (Int) -> Bool, sending: UInt64 = 0,
                         until: UInt64) -> (forced: [UInt64], decoded: UInt64?, failed: UInt64?) {
        let ms = Self.millisecond, oneWay = 20 * ms, encode = 20 * ms
        var watchdog = DirectVideoWatchdog(at: 0)
        var policy = DirectKeyframePolicy()
        policy.emitted(keyframe: 0)
        policy.sent(keyframe: 0, at: 0)
        var newest: UInt32 = 0, frame: UInt32 = 0, flowing = true
        var requests = [UInt64: UInt32](), deferred: UInt64?, emissions = [UInt64]()
        var departures = [UInt64: UInt32](), arrivals = [UInt64: UInt32]()
        var forced = [UInt64](), decoded: UInt64?
        for time in stride(from: UInt64(0), through: until, by: Int(ms)) {
            // The host answers a request as it arrives, or when its rate limit lets it.
            if let asked = requests.removeValue(forKey: time) {
                switch policy.request(newestFrame: asked, now: time) {
                case .force: emissions.append(time + encode)
                case .ignore: break
                case .wait(let until): deferred = until
                }
            }
            if deferred == time {
                deferred = nil
                if policy.fire(now: time) { emissions.append(time + encode) }
            }
            if emissions.first == time {
                emissions.removeFirst()
                frame &+= 1
                policy.emitted(keyframe: frame)
                departures[time + sending] = frame
                if !lost(forced.count) { arrivals[time + sending + oneWay] = frame }
                forced.append(time)
            }
            if let keyframe = departures.removeValue(forKey: time) { policy.sent(keyframe: keyframe, at: time) }
            if let keyframe = arrivals.removeValue(forKey: time) {
                newest = keyframe
                watchdog.decoded(at: time)
                decoded = decoded ?? time
                flowing = true
            }
            guard time % (100 * ms) == 0 else { continue }
            frame &+= 6
            if flowing {
                newest = frame
                watchdog.decoded(at: time)
            }
            if time == 2_000 * ms { flowing = false }
            // The client checks every 100 ms, as the receiver does.
            switch watchdog.check(at: time) {
            case .wait: break
            case .requestKeyframe:
                watchdog.requested(at: time)
                requests[time + oneWay] = newest
            case .fail: return (forced, decoded, time)
            }
        }
        return (forced, decoded, nil)
    }

    func testATimeoutRetryBringsANewKeyframeWhenTheAnswerIsLost() {
        let ms = Self.millisecond, limit = 2_000 * ms + DirectVideoWatchdog.Limits().later
        // The first request, at 3 s, is answered by a keyframe the path
        // loses. Each later retry carries the same newest frame, and must
        // still bring another keyframe before the client gives up at 7 s.
        for losses in 1...3 {
            let result = recover(losing: { $0 < losses }, until: 10_000 * ms)
            XCTAssertNil(result.failed, "\(losses) keyframes lost")
            XCTAssertEqual(result.decoded, (3_060 + UInt64(losses) * 1_000) * ms, "\(losses) keyframes lost")
            XCTAssertEqual(result.forced.count, losses + 1, "One keyframe for each retry, \(losses) lost")
        }
        // Every keyframe lost: one for each retry, then the client gives up.
        let result = recover(losing: { _ in true }, until: 10_000 * ms)
        XCTAssertEqual(result.failed, limit)
        XCTAssertNil(result.decoded)
        XCTAssertEqual(result.forced, [3_040, 4_040, 5_040, 6_040].map { $0 * ms }, "No faster than the client retries")
    }

    func testAKeyframeStillBeingSentIsNotReplaced() {
        // A large keyframe on a slow link can take longer to leave than the
        // client waits between retries. The retry at 4 s, while it leaves,
        // brings no second keyframe, and the first decodes when it arrives.
        let ms = Self.millisecond
        let slow = recover(losing: { _ in false }, sending: 1_500 * ms, until: 10_000 * ms)
        XCTAssertNil(slow.failed)
        XCTAssertEqual(slow.forced, [3_040 * ms])
        XCTAssertEqual(slow.decoded, 4_560 * ms)
        // Lost once it has left, it is replaced by the first retry that
        // comes more than the answer window later: not the one that reaches
        // the host at 4.02 s, 380 ms after, but the next.
        let lost = recover(losing: { $0 == 0 }, sending: 600 * ms, until: 10_000 * ms)
        XCTAssertNil(lost.failed)
        XCTAssertEqual(lost.forced, [3_040 * ms, 5_040 * ms])
        XCTAssertEqual(lost.decoded, 5_660 * ms)
    }

    func testRequestsPerStallAreBoundedByTheLimits() {
        let limits = Self.limits
        for decodes in [[], seconds(0.3), seconds(0.3, 0.6, 1.2)] {
            let result = simulate(limits, decodes: decodes, until: seconds(10)[0])
            let last = decodes.last ?? 0, limit = decodes.isEmpty ? limits.first : limits.later
            XCTAssertEqual(result.failed, last + limit, "decodes \(decodes)")
            // A stall apart, from one stall after the last picture until the limit.
            let final = result.requests.filter { $0 > last }
            XCTAssertEqual(final.count, Int((limit - 1) / limits.stall), "decodes \(decodes)")
        }
    }

    // MARK: The receiver

    private struct Client {
        let receiver: DirectMediaReceiver
        let feed: DirectMediaTestFeed
        let toHost: DirectMediaTestControl
        let failures: DirectMediaTestFailures
        /// Pictures the decoder accepted and refused.
        let offers: OSAllocatedUnfairLock<(accepted: Int, refused: Int)>

        func stop() {
            feed.stop()
            receiver.stop()
        }

        /// Wait until the receiver has run `count` more checks, each 100 ms apart.
        func checks(_ count: Int) async throws {
            let target = receiver.statistics.reports + count
            try await eventually(timeout: .seconds(Double(count) / 5 + 2)) { receiver.statistics.reports >= target }
        }
    }

    /// `accept` decides each picture, numbered from one in the order offered.
    private func client(accept: @escaping @Sendable (Int) -> Bool = { _ in true }) throws -> Client {
        let (host, link) = DirectMediaTestLink.pair()
        let toHost = DirectMediaTestControl(), failures = DirectMediaTestFailures()
        let offers = OSAllocatedUnfairLock(initialState: (accepted: 0, refused: 0))
        let receiver = try DirectMediaReceiver(configuration: .test(audio: true), link: link, video: { _, _ in
            offers.withLock { offers in
                let accepted = accept(offers.accepted + offers.refused + 1)
                if accepted { offers.accepted += 1 } else { offers.refused += 1 }
                return accepted
            }
        }, sendControl: toHost.send, failed: failures.record, videoLimits: Self.limits)
        return Client(receiver: receiver, feed: try DirectMediaTestFeed(host), toHost: toHost, failures: failures,
                      offers: offers)
    }

    private func newestFrames(_ requests: [DirectMediaControl]) -> [UInt32?] {
        requests.compactMap { if case .keyframeRequest(let newest) = $0 { newest } else { nil } }
    }

    func testAudioWithoutAPictureAsksForKeyframesThenEndsTheDesktop() async throws {
        let client = try client()
        defer { client.stop() }
        client.receiver.start()
        client.feed.every(.milliseconds(5)) { try $0.audioPacket() }
        try await eventually(timeout: .seconds(3), "Audio kept a desktop without pictures open") {
            !client.failures.errors.isEmpty
        }
        let received = client.receiver.statistics
        XCTAssertEqual(client.failures.errors.map { $0 as? DirectMediaError }, [Self.ended])
        XCTAssertEqual(received.pictures, 0)
        // Audio arrived throughout: 5 ms packets for at least the first limit.
        XCTAssertGreaterThan(received.audioPackets, 100)
        // Requests come a stall apart from the first stall until the first limit.
        let newest = newestFrames(client.toHost.keyframeRequests)
        XCTAssertTrue((1...4).contains(newest.count), "\(newest)")
        XCTAssertEqual(newest, Array(repeating: nil, count: newest.count), "The client has seen no picture")
    }

    func testVideoLostMidSessionAsksForKeyframesThenEndsTheDesktopWhileAudioPlays() async throws {
        let client = try client()
        defer { client.stop() }
        client.receiver.start()
        client.feed.every(.milliseconds(5)) { try $0.audioPacket() }
        try client.feed.picture(keyframe: true)
        var last: UInt32 = 0
        for _ in 0..<5 { last = try client.feed.picture(keyframe: false) }
        try await eventually { client.offers.withLock { $0.accepted } == 6 }
        let audioWhenVideoStopped = client.receiver.statistics.audioPackets
        try await eventually(timeout: .seconds(3), "Audio kept a desktop without pictures open") {
            !client.failures.errors.isEmpty
        }
        XCTAssertEqual(client.failures.errors.map { $0 as? DirectMediaError }, [Self.ended])
        XCTAssertGreaterThan(client.receiver.statistics.audioPackets, audioWhenVideoStopped + 50)
        let newest = newestFrames(client.toHost.keyframeRequests)
        XCTAssertTrue((1...3).contains(newest.count), "\(newest)")
        XCTAssertEqual(newest, Array(repeating: last, count: newest.count))
    }

    func testADecoderThatRefusesEveryPictureEndsTheDesktop() async throws {
        // The first picture decodes. Every keyframe the host sends in answer is refused.
        let client = try client { $0 == 1 }
        defer { client.stop() }
        client.receiver.start()
        try client.feed.picture(keyframe: true)
        try await eventually { client.offers.withLock { $0.accepted } == 1 }
        client.feed.every(.milliseconds(30)) { try $0.picture(keyframe: true) }
        try await eventually(timeout: .seconds(3), "A decoder that refuses everything kept the desktop open") {
            !client.failures.errors.isEmpty
        }
        XCTAssertEqual(client.failures.errors.map { $0 as? DirectMediaError }, [Self.ended])
        XCTAssertGreaterThanOrEqual(client.offers.withLock { $0.refused }, 3)
        // At most one request every 250 ms from the first refusal to the later limit.
        let requests = client.toHost.keyframeRequests.count
        XCTAssertTrue((1...4).contains(requests), "\(requests) requests")
    }

    func testABlackoutIsLeftToTheSilenceTimeout() async throws {
        let client = try client()
        defer { client.stop() }
        client.receiver.start()
        try client.feed.picture(keyframe: true)
        try await eventually { client.offers.withLock { $0.accepted } == 1 }
        // Nothing at all arrives after the picture: the link went quiet,
        // which the receiver reports as silence once the media timeout passes.
        try await client.checks(10)
        XCTAssertTrue(client.failures.errors.isEmpty, "\(client.failures.errors)")
        XCTAssertFalse(client.toHost.keyframeRequests.isEmpty, "The stall still asks for a keyframe")
    }

    func testAKeyframeThatDecodesEndsTheStall() async throws {
        let client = try client()
        defer { client.stop() }
        client.receiver.start()
        client.feed.every(.milliseconds(5)) { try $0.audioPacket() }
        try client.feed.picture(keyframe: true)
        try await eventually { client.offers.withLock { $0.accepted } == 1 }
        // No picture arrives to prompt a request, so the stall does.
        try await eventually(timeout: .seconds(2), "No keyframe request for a stall") {
            !client.toHost.keyframeRequests.isEmpty
        }
        try client.feed.picture(keyframe: true)
        client.feed.every(.milliseconds(16)) { try $0.picture(keyframe: false) }
        try await eventually { client.offers.withLock { $0.accepted } >= 10 }
        let requests = client.toHost.keyframeRequests.count
        // Well past the later limit, measured from the stall.
        try await client.checks(10)
        XCTAssertTrue(client.failures.errors.isEmpty, "\(client.failures.errors)")
        XCTAssertEqual(client.toHost.keyframeRequests.count, requests, "Decoding pictures need no keyframe")
        XCTAssertEqual(client.offers.withLock { $0.refused }, 0)
    }
}
