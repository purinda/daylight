import AppKit
import CoreMedia
import DaylightDiscovery
import DaylightHosts
import DaylightPairing
import VideoToolbox
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting

/// A Mac away from home opens a paired Mac's desktop end to end. A signed
/// request through a relay wakes the host, the Macs meet and authenticate,
/// the host admits the device with its saved access, and the host's encoder,
/// pacer and parity carry a moving synthetic desktop to the client's hardware
/// decoder. Everything runs on this Mac's loopback interface.
@MainActor
final class DirectDesktopTests: LoopbackTestCase {
    private struct Hosting {
        let host: EmbeddedHost
        let run: HostRun
        let input: RecordingInput
        let media: DirectMediaTaps
        let workspace: NotificationCenter
    }

    /// Plays a launched desktop into a hardware decoder and records its ending.
    private final class Playback: Sendable {
        let decoder = DirectMediaTestDecoder(record: false)
        private let state = OSAllocatedUnfairLock<DirectEndReason?>(initialState: nil)
        var ending: DirectEndReason? { state.withLock { $0 } }

        func start(_ session: DirectClientSession) throws {
            try session.play(video: decoder.submit) { [state] reason in
                state.withLock { $0 = $0 ?? reason }
            }
        }
    }

    private let keyA = Data([0, 0, 0, 10, 3, 0, 0, 0, 0, 0x41, 0x80, 0, 0, 0])

    /// Noise keeps the encoder at its whole bitrate, as a busy desktop does.
    private func startHosting(again previous: Hosting? = nil) async throws -> Hosting {
        let workspace = previous?.workspace ?? NotificationCenter()
        let host: EmbeddedHost
        if let previous { host = previous.host } else {
            host = try XCTUnwrap(EmbeddedHost(workspace: workspace,
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        }
        let input = previous?.input ?? RecordingInput()
        let media = previous?.media ?? DirectMediaTaps()
        let desktop: @Sendable (HostAccess) -> HostDesktop = { access in
            let factory: HostInputFactory?
            if access.input { factory = { _, _ in input } } else { factory = nil }
            return HostDesktop(input: factory, open: { width, height, _, _ in
                try DirectMediaNoiseSource(width: width, height: height)
            })
        }
        let settings = HostRuntime.SavedHosting(inputReady: true, directMedia: media.host, desktop: desktop)
        let run = try await host.start(name: "Harbor", on: .loopback, streaming: true, sharing: true,
                                       allowHEVC: true, savedHosting: settings)
        return Hosting(host: host, run: run, input: input, media: media, workspace: workspace)
    }

    /// The host answers wake requests by meeting the client at `meeting`.
    private func answer(_ run: HostRun, _ relay: DirectTestRelay, _ meeting: DirectMeetingPoint) -> DirectWakeService {
        DirectWakeService(run: run, requests: relay.inbox()) { run, caller in
            let (lease, _) = try run.directPeer(caller.peer)
            do {
                return try await DirectSession.attach(lease, meeting.host())
            } catch {
                lease.revoke()
                throw error
            }
        }
    }

    private func connector(_ client: SunshineSessionClient, _ relay: DirectTestRelay,
                           _ meeting: DirectMeetingPoint, _ media: DirectMediaTaps) -> DirectConnector {
        DirectConnector(relay: relay, media: media.client) { host, exchange in
            let lease = try await client.beginDirectConnection(to: host)
            do {
                _ = try await exchange(.invitation(by: lease.identity, to: host))
                return try await DirectSession.attach(lease, meeting.client())
            } catch {
                lease.revoke()
                throw error
            }
        }
    }

    private func request(_ width: Int = 1280, _ height: Int = 720, bitrate: Int = 10_000, hevc: Bool = false,
                         audio: Bool = false, sharing: SharingPermissions = []) -> DirectLaunchRequest {
        DirectLaunchRequest(resume: false, width: width, height: height, fps: 60, hevc: hevc, audio: audio,
                            startBitrateKbps: bitrate, maximumBitrateKbps: bitrate, sharing: sharing)
    }

    private func assertFailure(_ expected: DirectConnectionFailure, file: StaticString = #filePath,
                               line: UInt = #line, _ open: () async throws -> DirectClientSession) async {
        do {
            let session = try await open()
            session.stop()
            XCTFail("Opened a desktop", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? DirectConnectionFailure, expected, "\(error)", file: file, line: line)
        }
    }

    /// Decoded pictures per second over `interval`, with what each end saw.
    private func measure(_ label: String, _ playback: Playback, _ media: DirectMediaTaps,
                         for interval: Duration, firstPicture: Duration? = nil) async throws -> Double {
        let begin = (time: ContinuousClock.now, decoded: playback.decoder.accepted,
                     sent: media.sender?.statistics)
        try await Task.sleep(for: interval)
        let end = (time: ContinuousClock.now, decoded: playback.decoder.accepted, sent: media.sender?.statistics)
        let seconds = (end.time - begin.time) / .seconds(1)
        let fps = Double(end.decoded - begin.decoded) / seconds
        let sent = end.sent ?? .init()
        let mbps = Double(sent.bytes - (begin.sent?.bytes ?? 0)) * 8 / seconds / 1_000_000
        let received = media.receiver?.statistics ?? .init()
        print("Direct desktop \(label) fps=\(String(format: "%.1f", fps)) " +
              "wireMbps=\(String(format: "%.1f", mbps)) " +
              (firstPicture.map { "firstPictureMS=\(String(format: "%.0f", $0 / .milliseconds(1))) " } ?? "") +
              "keyframes=\(sent.keyframes) forced=\(sent.forcedKeyframes) skippedTicks=\(sent.skippedTicks) " +
              "peakQueued=\(sent.peakQueuedDatagrams) sendErrors=\(sent.sendErrors) " +
              "recovered=\(received.recoveredPackets) skippedPictures=\(received.skippedPictures) " +
              "requests=\(received.keyframeRequests) discarded=\(received.discarded) " +
              "invalid=\(received.invalid) refused=\(received.refused)")
        return fps
    }

    func testAwayFromHomeAPairedMacPlaysAMovingDesktopAt1440pAnd4K() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, _) = try await pairDirectClient(hosting.run)
        let relay = DirectTestRelay()
        let meeting = DirectMeetingPoint()
        let service = answer(hosting.run, relay, meeting)
        defer { service.stop() }
        let connector = connector(client, relay, meeting, hosting.media)
        let hevc = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        for (width, height, bitrate, codec) in [(2560, 1440, 35_000, HostVideoCodec.h264),
                                                (3840, 2160, 60_000, hevc ? .hevc : .h264)] {
            let opened = ContinuousClock.now
            let session = try await connector.open(hosting.run.id, request: request(
                width, height, bitrate: bitrate, hevc: codec == .hevc, sharing: HostAccess.all.sharing))
            XCTAssertEqual(session.reply.media.codec, codec)
            XCTAssertTrue(session.reply.inputAllowed)
            let playback = Playback()
            try playback.start(session)
            try await until { playback.decoder.decoder.latest != nil }
            let firstPicture = ContinuousClock.now - opened
            XCTAssertEqual(playback.decoder.decoder.latest?.size, CGSize(width: width, height: height))
            let fps = try await measure("\(codec) \(width)x\(height) target=\(bitrate / 1000)Mbps", playback,
                                        hosting.media, for: .seconds(2), firstPicture: firstPicture)
            // A floor only a stalled pipeline misses. The encoder sets the real rate.
            XCTAssertGreaterThanOrEqual(fps, 25)
            XCTAssertEqual(hosting.media.sender?.statistics.sendErrors, 0)
            XCTAssertEqual(hosting.media.receiver?.statistics.invalid, 0)

            // Input and sharing share the link with the moving desktop.
            let typed = hosting.input.count
            XCTAssertTrue(session.send(input: keyA))
            try await until { hosting.input.count > typed }
            let remote = try await SharingSession.connect(direct: session, grants: HostAccess.all.sharing)
            try await until { hosting.run.sharing() != nil }
            let local = try XCTUnwrap(hosting.run.sharing())
            try await SharingPeer.exchangeTextAndFiles(local, remote)

            session.stop()
            try await until { await hosting.run.activity()?.session == nil }
            try await until { remote.permissions.isEmpty }
            XCTAssertEqual(playback.ending, .disconnected)
        }
        XCTAssertEqual(relay.record.withdrawn, [])
    }

    func testRevokingAccessEndsTheDesktopAndLaterRequestsAreIgnored() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        let relay = DirectTestRelay()
        let meeting = DirectMeetingPoint(wait: .seconds(1))
        let service = answer(hosting.run, relay, meeting)
        defer { service.stop() }
        let connector = connector(client, relay, meeting, hosting.media)
        let session = try await connector.open(hosting.run.id, request: request())
        let playback = Playback()
        try playback.start(session)
        try await until { playback.decoder.accepted > 10 }

        var blocked = HostAccess.all
        blocked.connections = false
        try await saveAccess(blocked, for: peer, on: hosting.run)
        try await until { playback.ending != nil }
        XCTAssertEqual(playback.ending, .revoked)
        let decoded = playback.decoder.accepted
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(playback.decoder.accepted, decoded, "A picture arrived after revocation")
        let activity = await hosting.run.activity()
        XCTAssertNil(activity?.session)

        // A device without connection access cannot make the host meet it.
        await assertFailure(.unreachable) { try await connector.open(hosting.run.id, request: request()) }
        try await until { relay.record.withdrawn == Array(relay.record.delivered.suffix(1)) }
    }

    func testHostSleepEndsTheDesktopAndItOpensAgainOnceHostingResumes() async throws {
        var hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, _) = try await pairDirectClient(hosting.run)
        let relay = DirectTestRelay()
        let meeting = DirectMeetingPoint()
        var service = answer(hosting.run, relay, meeting)
        defer { service.stop() }
        let connector = connector(client, relay, meeting, hosting.media)
        let session = try await connector.open(hosting.run.id, request: request())
        let playback = Playback()
        try playback.start(session)
        try await until { playback.decoder.accepted > 10 }

        hosting.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await until { playback.ending != nil }
        XCTAssertEqual(playback.ending, .hostStopped)
        service.stop()

        // After wake, hosting starts again with the same pairing and access.
        hosting.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        hosting = try await startHosting(again: hosting)
        service = answer(hosting.run, relay, meeting)
        let again = try await connector.open(hosting.run.id, request: request())
        let resumed = Playback()
        try resumed.start(again)
        try await until { resumed.decoder.accepted > 10 }
        again.stop()
        try await until { await hosting.run.activity()?.session == nil }
    }

    func testFailedOrCancelledOpensSayWhyAndLeaveTheHostFree() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, _) = try await pairDirectClient(hosting.run)
        let relay = DirectTestRelay()
        let meeting = DirectMeetingPoint(wait: .seconds(1))
        let service = answer(hosting.run, relay, meeting)
        defer { service.stop() }
        let connector = connector(client, relay, meeting, hosting.media)

        // The directory refuses, so nothing reaches the host.
        relay.refusing = true
        await assertFailure(.undelivered) { try await connector.open(hosting.run.id, request: request()) }
        XCTAssertEqual(relay.record.delivered, [])
        relay.refusing = false

        // The directory takes the request but the host never collects it.
        relay.holding = true
        await assertFailure(.unreachable) { try await connector.open(hosting.run.id, request: request()) }
        try await until { relay.record.withdrawn == relay.record.delivered }

        // Cancelling also withdraws the request.
        let pending = Task { try await connector.open(hosting.run.id, request: request()) }
        try await until { relay.record.delivered.count == 2 }
        pending.cancel()
        do {
            _ = try await pending.value
            XCTFail("A cancelled open returned a desktop")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        try await until { relay.record.withdrawn.count == 2 }
        let activity = await hosting.run.activity()
        XCTAssertNil(activity?.session)

        // A host that refuses the launch says why.
        relay.holding = false
        await assertFailure(.refused(.invalidRequest)) {
            try await connector.open(hosting.run.id, request: request(1280, 721))
        }
        let session = try await connector.open(hosting.run.id, request: request())
        session.stop()
        try await until { await hosting.run.activity()?.session == nil }
    }

    func testAStuckDecodeHoldsUpNothingWhenTheClientStops() async throws {
        try await stuckDecode(released: false)
    }

    func testAStuckDecodeHoldsUpNothingWhenTheOwnerLetsGo() async throws {
        try await stuckDecode(released: true)
    }

    /// Real media on both ends, with the session holding the only reference
    /// to its receiver, as in the app. The first picture's decode sticks while
    /// audio keeps playing, and every check of the ending runs while the
    /// decode is still stuck.
    private func stuckDecode(released: Bool) async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        let (lease, _) = try hosting.run.directPeer(peer)
        let (hostSide, device) = try await DirectLoopbackPeers().connect()
        try hosting.run.serveDirect(DirectSession.attach(lease, hostSide), peer)
        let link = try await DirectSession.attach(client.beginDirectConnection(to: hosting.run.id), device)
        let decoder = StuckDecoder()
        defer { decoder.release() }
        let speaker = SilentAudioOutput()
        let receiver = WeakReference<DirectMediaReceiver>()
        let endings = OSAllocatedUnfairLock<[(reason: DirectEndReason, percent: Int)]>(initialState: [])
        let kept: DirectClientSession?
        do {
            let session = try await DirectClientSession.launch(request(audio: true), over: link) {
                configuration, transport, video, sendControl, failed in
                let made = try DirectMediaReceiver(configuration: configuration, link: transport, video: video,
                                                   audio: { speaker }, sendControl: sendControl, failed: failed)
                receiver.object = made
                return made
            }
            try session.play(video: decoder.submit, ended: { [unowned session] reason in
                let percent = session.bitrateAdjustmentPercent
                endings.withLock { $0.append((reason, percent)) }
            })
            try await until { decoder.stuck && speaker.played > 0 }
            if released {
                kept = nil
            } else {
                kept = session
                session.stop()
            }
            withExtendedLifetime(session) {}
        }

        try await until(.seconds(2), "A stuck decode held the link") { link.isRevoked }
        try await until(.seconds(2), "A stuck decode held the host's desktop") {
            await hosting.run.activity()?.session == nil
        }
        try await until(.seconds(2), "A stuck decode kept audio playing") { speaker.stopped }
        try await until(.seconds(2), "A stuck decode kept its receiver") { receiver.object == nil }
        if let kept {
            try await until(.seconds(2), "A stuck decode held the ending") { !endings.withLock { $0 }.isEmpty }
            let ended = try XCTUnwrap(endings.withLock { $0.first })
            XCTAssertEqual(ended.reason, .disconnected)
            XCTAssertEqual(ended.percent, kept.bitrateAdjustmentPercent, "The ending and teardown disagree")
        }
        XCTAssertTrue(decoder.stuck, "The decode returned before the ending was checked")

        // Once it returns, nothing else reaches the decoder, the speaker or the owner.
        decoder.release()
        try await until { decoder.returned }
        XCTAssertEqual(decoder.pictures, 1)
        XCTAssertEqual(speaker.late, 0, "Audio played after its output stopped")
        XCTAssertEqual(endings.withLock { $0.count }, released ? 0 : 1,
                       "An ending was reported again, or to an owner that let go")
    }

    func testRandomLossKeepsTheDesktopMoving() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, _) = try await pairDirectClient(hosting.run)
        let relay = DirectTestRelay()
        let meeting = DirectMeetingPoint(lossy: true)
        let service = answer(hosting.run, relay, meeting)
        defer { service.stop() }
        let session = try await connector(client, relay, meeting, hosting.media)
            .open(hosting.run.id, request: request(2560, 1440, bitrate: 20_000))
        let playback = Playback()
        try playback.start(session)
        try await until { playback.decoder.accepted > 10 }
        let paths = await meeting.paths
        let path = try XCTUnwrap(paths.last)
        path.loss = 0.02
        let fps = try await measure("2% loss h264 2560x1440 target=20Mbps", playback, hosting.media, for: .seconds(3))
        let counters = path.counters
        print("Direct desktop lossy path forwarded=\(counters.forwarded) dropped=\(counters.dropped)")
        XCTAssertNil(playback.ending)
        XCTAssertGreaterThan(counters.dropped, 0)
        XCTAssertGreaterThanOrEqual(fps, 15)
        path.loss = 0
        session.stop()
        try await until { await hosting.run.activity()?.session == nil }
    }

    func testAShortSilenceRecoversWithoutEndingTheDesktop() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, _) = try await pairDirectClient(hosting.run)
        let relay = DirectTestRelay()
        let meeting = DirectMeetingPoint(lossy: true)
        let service = answer(hosting.run, relay, meeting)
        defer { service.stop() }
        let session = try await connector(client, relay, meeting, hosting.media).open(hosting.run.id, request: request())
        let playback = Playback()
        try playback.start(session)
        try await until { playback.decoder.accepted > 10 }
        let paths = await meeting.paths
        let path = try XCTUnwrap(paths.last)
        path.silent = true
        try await Task.sleep(for: .seconds(3))
        let stalled = playback.decoder.accepted
        path.silent = false
        let restored = ContinuousClock.now
        try await until(.seconds(5)) { playback.decoder.accepted > stalled + 30 }
        print("Direct desktop resumed \(String(format: "%.0f", (ContinuousClock.now - restored) / .milliseconds(1)))ms " +
              "after a 3 s silence, keyframe requests=\(hosting.media.receiver?.statistics.keyframeRequests ?? 0)")
        XCTAssertNil(playback.ending)
        session.stop()
        try await until { await hosting.run.activity()?.session == nil }
    }

    func testALostNetworkEndsBothSidesAndTheMacsOpenAgain() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, _) = try await pairDirectClient(hosting.run)
        let relay = DirectTestRelay()
        let meeting = DirectMeetingPoint(lossy: true)
        let service = answer(hosting.run, relay, meeting)
        defer { service.stop() }
        let connector = connector(client, relay, meeting, hosting.media)
        let session = try await connector.open(hosting.run.id, request: request())
        let playback = Playback()
        try playback.start(session)
        try await until { playback.decoder.accepted > 10 }
        let paths = await meeting.paths
        let path = try XCTUnwrap(paths.last)
        path.silent = true
        let lost = ContinuousClock.now
        try await until(.seconds(15)) { playback.ending != nil }
        XCTAssertEqual(playback.ending, .timedOut)
        let clientEnded = ContinuousClock.now - lost
        try await until(.seconds(15)) { await hosting.run.activity()?.session == nil }
        print("Direct desktop ended \(String(format: "%.1f", clientEnded / .seconds(1)))s on the client and " +
              "\(String(format: "%.1f", (ContinuousClock.now - lost) / .seconds(1)))s on the host " +
              "after the network went silent")

        // A new meeting on a working path opens the desktop again.
        let again = try await connector.open(hosting.run.id, request: request())
        let resumed = Playback()
        try resumed.start(again)
        try await until { resumed.decoder.accepted > 10 }
        again.stop()
        try await until { await hosting.run.activity()?.session == nil }
    }

    func testAClientThatLostTheNetworkResumesItsDesktopAndSharingBeforeTheHostGivesUp() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, _) = try await pairDirectClient(hosting.run)
        let relay = DirectTestRelay()
        let meeting = DirectMeetingPoint(lossy: true)
        let service = answer(hosting.run, relay, meeting)
        defer { service.stop() }
        let connector = connector(client, relay, meeting, hosting.media)
        let session = try await connector.open(hosting.run.id, request: request(sharing: HostAccess.all.sharing))
        let playback = Playback()
        try playback.start(session)
        try await until { playback.decoder.accepted > 10 }
        let lostSharing = try await SharingSession.connect(direct: session, grants: HostAccess.all.sharing)
        try await until { hosting.run.sharing() != nil }
        let lostHostSharing = try XCTUnwrap(hosting.run.sharing())
        let paths = await meeting.paths
        let path = try XCTUnwrap(paths.last)
        path.silent = true
        try await until(.seconds(10)) { playback.ending != nil }
        XCTAssertEqual(playback.ending, .timedOut)
        let noticed = ContinuousClock.now
        let stale = await hosting.run.activity()
        let held = try XCTUnwrap(stale?.session?.id, "The host should still hold the desktop")

        // The same device asks for its own desktop back on a new link.
        var resume = request(sharing: HostAccess.all.sharing)
        resume.resume = true
        let again = try await connector.open(hosting.run.id, request: resume)
        let resumed = Playback()
        try resumed.start(again)
        try await until { resumed.decoder.accepted > 10 }
        let back = ContinuousClock.now - noticed
        let current = await hosting.run.activity()
        XCTAssertNotNil(current?.session)
        XCTAssertNotEqual(current?.session?.id, held)
        print("Direct desktop back \(String(format: "%.0f", back / .milliseconds(1)))ms after the client " +
              "noticed the lost network")

        // Sharing binds again for the new desktop. The old one is gone.
        let remote = try await SharingSession.connect(direct: again, grants: HostAccess.all.sharing)
        try await until {
            guard let local = hosting.run.sharing() else { return false }
            return local !== lostHostSharing
        }
        try await SharingPeer.exchangeTextAndFiles(XCTUnwrap(hosting.run.sharing()), remote)
        XCTAssertTrue(lostSharing.permissions.isEmpty)
        again.stop()
        try await until { await hosting.run.activity()?.session == nil }
    }

    #if DAYLIGHT_COORDINATOR_TESTS
    func testThroughTheCoordinatorAPairedMacPlaysAMovingDesktop() async throws {
        let stun = try testStun()
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, _) = try await pairDirectClient(hosting.run)
        // Both signed messages go through the real account directory. Each
        // endpoint has its own device credential.
        let publisher = try testDirectory("HOST")
        let relay = try testDirectory("CLIENT")
        try await publisher.publish(id: hosting.run.id, name: "Harbor")
        let hosts = try await relay.hosts()
        XCTAssertTrue(hosts.contains { $0.id == hosting.run.id })
        let service = DirectWakeService(run: hosting.run, requests: publisher.connectionRequests(for: hosting.run.id),
                                        stun: stun) { [run = hosting.run.id] in
            try await publisher.answerConnectionRequest($0, for: run, payload: $1)
        }
        defer { service.stop() }
        let connector = DirectConnector(client: client, relay: relay, stun: stun,
                                        media: hosting.media.client)
        let opened = ContinuousClock.now
        let session = try await connector.open(hosting.run.id, request: request(2560, 1440, bitrate: 35_000))
        let playback = Playback()
        try playback.start(session)
        try await until { playback.decoder.decoder.latest != nil }
        let fps = try await measure("coordinator h264 2560x1440 target=35Mbps", playback, hosting.media,
                                    for: .seconds(2), firstPicture: ContinuousClock.now - opened)
        XCTAssertGreaterThanOrEqual(fps, 25)
        let typed = hosting.input.count
        XCTAssertTrue(session.send(input: keyA))
        try await until { hosting.input.count > typed }
        session.stop()
        try await until { await hosting.run.activity()?.session == nil }
        service.stop()
        try await publisher.withdraw(id: hosting.run.id)
    }
    #endif
}

/// A decoder whose first picture sticks until released, as a hung hardware
/// decode would. Later pictures decode at once.
private final class StuckDecoder: Sendable {
    private struct State {
        var pictures = 0
        var stuck = false
        var returned = false
    }
    private let gate = DispatchSemaphore(value: 0)
    private let state = OSAllocatedUnfairLock(initialState: State())

    var pictures: Int { state.withLock { $0.pictures } }
    var stuck: Bool { state.withLock { $0.stuck } }
    var returned: Bool { state.withLock { $0.returned } }

    var submit: @Sendable (Data, CMVideoCodecType) -> Bool {
        { [state, gate] _, _ in
            let first = state.withLock { state -> Bool in
                state.pictures += 1
                state.stuck = state.pictures == 1
                return state.stuck
            }
            guard first else { return true }
            _ = gate.wait(timeout: .now() + .seconds(30))
            state.withLock {
                $0.stuck = false
                $0.returned = true
            }
            return true
        }
    }

    func release() { gate.signal() }
}

/// An audio output that plays nothing, so a test touches no real device. It
/// reads as a device that takes 512 frames at a time and has always played
/// what it was given.
private final class SilentAudioOutput: DirectAudioOutput, @unchecked Sendable {
    private struct State {
        var played = 0
        var stopped = false
        /// Packets or concealment handed over once stopped.
        var late = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var played: Int { state.withLock { $0.played } }
    var stopped: Bool { state.withLock { $0.stopped } }
    var late: Int { state.withLock { $0.late } }

    var queuedFrames: Int { 0 }
    var quantumFrames: Int { 512 }

    func play(_ opus: Data) {
        state.withLock { state in
            state.played += 1
            if state.stopped { state.late += 1 }
        }
    }

    func conceal() { state.withLock { if $0.stopped { $0.late += 1 } } }
    func stop() { state.withLock { $0.stopped = true } }
}

/// Observes an object without keeping it.
private final class WeakReference<Object: AnyObject>: @unchecked Sendable {
    private struct Box { weak var object: Object? }
    private let box = OSAllocatedUnfairLock(uncheckedState: Box())

    var object: Object? {
        get { box.withLockUnchecked { $0.object } }
        set { box.withLockUnchecked { $0.object = newValue } }
    }
}
