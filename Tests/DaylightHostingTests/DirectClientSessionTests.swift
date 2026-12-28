import CoreMedia
import DaylightHosts
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightDiscovery
@testable import DaylightHosting
@testable import DaylightPairing

/// Records the client media pipeline's calls without decoding.
final class FakeClientMedia: DirectClientMedia, @unchecked Sendable {
    struct Calls: Equatable {
        var started = 0
        var cancelled = 0
        var controls: [Data] = []
    }
    let configuration: DirectMediaConfiguration
    let sendControl: @Sendable (Data) -> Void
    let failed: @Sendable (Error) -> Void
    private let state = OSAllocatedUnfairLock(initialState: Calls())
    private let suggestion = OSAllocatedUnfairLock(initialState: (current: -20, atCancel: Int?.none))
    var calls: Calls { state.withLock { $0 } }
    var bitrateAdjustmentPercent: Int { suggestion.withLock { $0.current } }

    init(_ configuration: DirectMediaConfiguration, sendControl: @escaping @Sendable (Data) -> Void,
         failed: @escaping @Sendable (Error) -> Void) {
        self.configuration = configuration
        self.sendControl = sendControl
        self.failed = failed
    }

    /// A report still being handled when the media ends settles the last suggestion.
    func settle(atCancel percent: Int) { suggestion.withLock { $0.atCancel = percent } }

    func start() { state.withLock { $0.started += 1 } }
    func receiveControl(_ message: Data) { state.withLock { $0.controls.append(message) } }

    func cancel() {
        suggestion.withLock { if let settled = $0.atCancel { $0.current = settled } }
        state.withLock { $0.cancelled += 1 }
    }

    /// None of its own callbacks ever runs, so nothing is left to wait for.
    func stop() { cancel() }
}

final class FakeClientMediaFactory: Sendable {
    private let made = OSAllocatedUnfairLock(initialState: [FakeClientMedia]())
    var media: [FakeClientMedia] { made.withLock { $0 } }

    var factory: DirectClientMediaFactory {
        { [made] configuration, _, _, sendControl, failed in
            let media = FakeClientMedia(configuration, sendControl: sendControl, failed: failed)
            made.withLock { $0.append(media) }
            return media
        }
    }
}

/// Client media with a picture on its way to the decoder as the desktop ends.
/// As a decode already under way would, the picture goes ahead once the media
/// is cancelled. Cancelling never waits for it. Stopping does, as the receiver
/// does, but never longer than `patience`, so a picture that waits for the
/// session fails a test rather than hanging it.
final class DecodingClientMedia: DirectClientMedia, @unchecked Sendable {
    static let patience = DispatchTimeInterval.seconds(2)
    private struct State {
        var percent = -20
        var cancelled = false
        var reentry: (@Sendable () -> Void)?
    }
    private let video: @Sendable (Data, CMVideoCodecType) -> Bool
    private let cancelling = DispatchSemaphore(value: 0)
    private let delivered = DispatchGroup()
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(video: @escaping @Sendable (Data, CMVideoCodecType) -> Bool) { self.video = video }

    var bitrateAdjustmentPercent: Int { state.withLock { $0.percent } }

    /// Runs inside the first cancel, on the caller's queue, once the picture
    /// has gone ahead.
    func reenter(_ body: @escaping @Sendable () -> Void) { state.withLock { $0.reentry = body } }

    func start() {
        delivered.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            // The picture reaches the decoder once the media is cancelled.
            _ = cancelling.wait(timeout: .now() + Self.patience)
            _ = video(Data([0, 0, 0, 1]), kCMVideoCodecType_H264)
            delivered.leave()
        }
    }

    func receiveControl(_ message: Data) {}

    func cancel() {
        // The picture's own report settles the last suggestion.
        let (first, reentry) = state.withLock { state -> (Bool, (@Sendable () -> Void)?) in
            guard !state.cancelled else { return (false, nil) }
            state.cancelled = true
            state.percent = -35
            return (true, state.reentry)
        }
        guard first else { return }
        cancelling.signal()
        reentry?()
    }

    func stop() {
        cancel()
        _ = delivered.wait(timeout: .now() + Self.patience)
    }
}

@MainActor
final class DirectClientSessionTests: LoopbackTestCase {
    private let request = DirectLaunchRequest(resume: false, width: 3840, height: 2160, fps: 60, hevc: true,
                                              audio: false, startBitrateKbps: 60_000, maximumBitrateKbps: 80_000,
                                              sharing: [])
    private let keyA = Data([0, 0, 0, 10, 3, 0, 0, 0, 0, 0x41, 0x80, 0, 0, 0])

    private struct Hosting {
        let host: EmbeddedHost
        let run: HostRun
        let media: FakeDirectMediaFactory
        let input: RecordingInput
    }

    private func startHosting(input allowed: Bool = true) async throws -> Hosting {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        let media = FakeDirectMediaFactory()
        let input = RecordingInput()
        let desktop: @Sendable (HostAccess) -> HostDesktop = { access in
            let factory: HostInputFactory?
            if access.input { factory = { _, _ in input } } else { factory = nil }
            return HostDesktop(input: factory, open: HostDesktop.synthetic.open)
        }
        let settings = HostRuntime.SavedHosting(inputReady: true, directMedia: media.factory, desktop: desktop)
        let run = try await host.start(name: "Studio", on: .loopback, streaming: true, sharing: true,
                                       savedHosting: settings)
        return Hosting(host: host, run: run, media: media, input: input)
    }

    /// Both ends of an authenticated loopback link, each bound to its own pairing lease.
    private func link(_ run: HostRun, _ client: SunshineSessionClient, _ peer: Data) async throws -> DirectSession {
        let (lease, _) = try run.directPeer(peer)
        let (host, device) = try await DirectLoopbackPeers().connect()
        try run.serveDirect(DirectSession.attach(lease, host), peer)
        return try await DirectSession.attach(client.beginDirectConnection(to: run.id), device)
    }

    private func wait(_ condition: @escaping () async -> Bool, file: StaticString = #filePath,
                      line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition not reached", file: file, line: line)
        throw CancellationError()
    }

    func testClientPlaysSendsInputExchangesMediaControlAndHearsTheHostEnding() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        let receivers = FakeClientMediaFactory()
        let session = try await DirectClientSession.launch(request, over: link(hosting.run, client, peer),
                                                           media: receivers.factory)
        XCTAssertEqual(session.reply.media.width, 3840)
        XCTAssertTrue(session.reply.inputAllowed)
        XCTAssertFalse(session.send(input: keyA), "Input waits for play")
        let host = try XCTUnwrap(hosting.media.media.first)
        XCTAssertEqual(host.calls.started, 0)

        let ended = OSAllocatedUnfairLock<[DirectEndReason]>(initialState: [])
        try session.play(video: { _, _ in true }, ended: { reason in ended.withLock { $0.append(reason) } })
        let receiver = try XCTUnwrap(receivers.media.first)
        XCTAssertEqual(receiver.calls.started, 1)
        XCTAssertEqual(receiver.configuration, session.reply.media)
        try await wait { host.calls.started == 1 }
        XCTAssertTrue(session.send(input: keyA))
        try await wait { hosting.input.count == 1 }
        XCTAssertFalse(session.send(input: Data(count: DirectControlFrame.maximumInput + 1)))
        host.sendControl(Data([7]))
        try await wait { receiver.calls.controls == [Data([7])] }
        receiver.sendControl(Data([8]))
        try await wait { host.calls.controls == [Data([8])] }
        XCTAssertEqual(session.bitrateAdjustmentPercent, -20)
        try await wait { session.estimatedRTT != nil }

        let activity = await hosting.run.activity()
        hosting.run.endSession(try XCTUnwrap(activity?.session?.id))
        try await wait { ended.withLock { $0 } == [.endedByHost] }
        XCTAssertEqual(receiver.calls.cancelled, 1)
        XCTAssertFalse(session.send(input: keyA))
        XCTAssertThrowsError(try session.play(video: { _, _ in true }, ended: { _ in })) {
            XCTAssertEqual($0 as? DirectClientSession.Failure, .ended(.endedByHost))
        }
    }

    func testMacAdvertisesDownloadsAfterPlayOnlyWhenReceivingFiles() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        for receive in [true, false] {
            var launch = request
            launch.sharing = receive ? [.sendFiles, .receiveFiles] : [.sendFiles]
            let session = try await DirectClientSession.launch(launch, over: link(hosting.run, client, peer),
                                                               media: FakeClientMediaFactory().factory)
            try session.play(video: { _, _ in true }, ended: { _ in })
            let remote = try await SharingSession.connect(direct: session, grants: launch.sharing)
            defer { remote.stop() }
            // Input travels on the same ordered stream as the hint.
            let before = hosting.input.count
            XCTAssertTrue(session.send(input: keyA))
            try await wait { hosting.input.count > before && hosting.run.sharing() != nil }
            let local = try XCTUnwrap(hosting.run.sharing())
            XCTAssertEqual(local.destination, receive ? .macDownloads : nil)
            XCTAssertEqual(remote.destination, .macDownloads)
            session.stop()
            try await wait { await hosting.run.activity()?.session == nil }
        }
    }

    func testAClosingLinkEndsWithTheHostsReasonRatherThanAMediaFailure() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        let receivers = FakeClientMediaFactory()
        let ended = OSAllocatedUnfairLock<[DirectEndReason]>(initialState: [])
        for hostEnds in [true, false] {
            let session = try await DirectClientSession.launch(request, over: link(hosting.run, client, peer),
                                                               media: receivers.factory)
            try session.play(video: { _, _ in true }, ended: { reason in ended.withLock { $0.append(reason) } })
            try await wait { hosting.media.media.last?.calls.started == 1 }
            // Media notices a closing link moments before the host's reason arrives.
            try XCTUnwrap(receivers.media.last).failed(DirectError.network)
            if hostEnds {
                let activity = await hosting.run.activity()
                hosting.run.endSession(try XCTUnwrap(activity?.session?.id))
                try await wait { ended.withLock { $0 } == [.endedByHost] }
            } else {
                // With no other reason, and a link that was not silent, media failed.
                try await wait { ended.withLock { $0 } == [.endedByHost, .mediaFailed] }
            }
            try await wait { await hosting.run.activity()?.session == nil }
        }
    }

    func testClientStopReleasesTheHostAndRefusalsOrSilenceCloseTheLink() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        let session = try await DirectClientSession.launch(request, over: link(hosting.run, client, peer),
                                                           media: FakeClientMediaFactory().factory)
        try session.play(video: { _, _ in true }, ended: { _ in })
        try await wait { hosting.media.media.first?.calls.started == 1 }
        session.stop()
        try await wait { await hosting.run.activity()?.session == nil }
        XCTAssertEqual(hosting.media.media.first?.calls.stopped, 1)

        var odd = request
        odd.height = 2161
        let refused = try await link(hosting.run, client, peer)
        do {
            _ = try await DirectClientSession.launch(odd, over: refused, media: FakeClientMediaFactory().factory)
            XCTFail("An invalid launch was accepted")
        } catch {
            XCTAssertEqual(error as? DirectClientSession.Failure, .refused(.invalidRequest))
        }
        XCTAssertTrue(refused.isRevoked)

        // A peer that never answers cannot hold the client.
        let (hostSide, device) = try await DirectLoopbackPeers().connect()
        defer { hostSide.stop() }
        let silent = try await DirectSession.attach(client.beginDirectConnection(to: hosting.run.id), device)
        do {
            _ = try await DirectClientSession.launch(request, over: silent, media: FakeClientMediaFactory().factory,
                                                     timeout: .milliseconds(200))
            XCTFail("A silent host launched")
        } catch {
            XCTAssertEqual(error as? DirectClientSession.Failure, .timedOut)
        }
        XCTAssertTrue(silent.isRevoked)
    }

    func testTheReceiversLastBitrateSuggestionOutlivesALocalOrRemoteEnding() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        for local in [true, false] {
            let receivers = FakeClientMediaFactory()
            let session = try await DirectClientSession.launch(request, over: link(hosting.run, client, peer),
                                                               media: receivers.factory)
            let endings = OSAllocatedUnfairLock<[(reason: DirectEndReason, percent: Int)]>(initialState: [])
            try session.play(video: { _, _ in true }, ended: { [unowned session] reason in
                // Whoever saves the next automatic rate reads it as the desktop ends.
                endings.withLock { $0.append((reason, session.bitrateAdjustmentPercent)) }
            })
            try await wait { hosting.media.media.last?.calls.started == 1 }
            let receiver = try XCTUnwrap(receivers.media.first)
            XCTAssertEqual(session.bitrateAdjustmentPercent, -20)
            receiver.settle(atCancel: -35)
            if local {
                session.stop()
            } else {
                let activity = await hosting.run.activity()
                hosting.run.endSession(try XCTUnwrap(activity?.session?.id))
            }
            try await wait { !endings.withLock { $0 }.isEmpty }
            let ending = try XCTUnwrap(endings.withLock { $0.first })
            XCTAssertEqual(ending.reason, local ? .disconnected : .endedByHost)
            XCTAssertEqual(ending.percent, -35, "The ending lost the receiver's last suggestion")
            XCTAssertEqual(session.bitrateAdjustmentPercent, -35, "Teardown lost the receiver's last suggestion")
            XCTAssertEqual(receiver.calls.cancelled, 1)
            try await wait { await hosting.run.activity()?.session == nil }
            XCTAssertEqual(endings.withLock { $0.count }, 1)
        }
    }

    func testTheBitrateSuggestionIsReadableFromAPictureWhileTheDesktopEnds() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        let made = OSAllocatedUnfairLock<DecodingClientMedia?>(initialState: nil)
        let session = try await DirectClientSession.launch(request, over: link(hosting.run, client, peer),
                                                           media: { _, _, video, _, _ in
            let media = DecodingClientMedia(video: video)
            made.withLock { $0 = media }
            return media
        })
        // Each read finishes before its result is recorded, so a read that waits
        // can only stall its own caller, never another callback.
        let reads = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])
        let pictureRead = DispatchSemaphore(value: 0)
        try session.play(video: { [unowned session] _, _ in
            // A decoder reports on its picture as the desktop ends.
            let percent = session.bitrateAdjustmentPercent
            reads.withLock { $0["picture"] = percent }
            pictureRead.signal()
            return true
        }, ended: { [unowned session] _ in
            let percent = session.bitrateAdjustmentPercent
            reads.withLock { $0["ended"] = percent }
        })
        let media = try XCTUnwrap(made.withLock { $0 })
        let answered = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        media.reenter { [unowned session] in
            // On the session's queue as it ends the desktop: a read from here,
            // then the queue stays busy until the picture has read too.
            let percent = session.bitrateAdjustmentPercent
            reads.withLock { $0["cancel"] = percent }
            let read = pictureRead.wait(timeout: .now() + DecodingClientMedia.patience) == .success
            answered.withLock { $0 = read }
        }
        XCTAssertEqual(session.bitrateAdjustmentPercent, -20)

        session.stop()
        try await wait { reads.withLock { $0.count } == 3 }
        XCTAssertEqual(answered.withLock { $0 }, true,
                       "A picture waited for the session's queue to read the suggestion")
        XCTAssertEqual(reads.withLock { $0 }, ["cancel": -35, "picture": -35, "ended": -35])
        XCTAssertEqual(session.bitrateAdjustmentPercent, -35, "Teardown lost the receiver's last suggestion")
        // The picture holds the session unowned, so it is over before the session goes.
        media.stop()
        withExtendedLifetime(session) {}
    }

    func testReleasingADesktopWithoutStoppingItEndsItsMediaLinkAndSharingOnBothDevices() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        var asking = request
        asking.sharing = HostAccess.all.sharing
        let receivers = FakeClientMediaFactory()
        let link = try await link(hosting.run, client, peer)
        let ended = OSAllocatedUnfairLock<[DirectEndReason]>(initialState: [])
        weak var released: DirectClientSession?
        let remote: SharingSession
        let local: SharingSession
        do {
            let session = try await DirectClientSession.launch(asking, over: link, media: receivers.factory)
            try session.play(video: { _, _ in true }, ended: { reason in ended.withLock { $0.append(reason) } })
            try await wait { hosting.media.media.first?.calls.started == 1 }
            remote = try await SharingSession.connect(direct: session, grants: asking.sharing)
            try await wait { hosting.run.sharing() != nil }
            local = try XCTUnwrap(hosting.run.sharing())
            released = session
            // Everything above needs the desktop playing. Only now may its owner let go.
            withExtendedLifetime(session) {}
        }
        defer { remote.stop() }

        // Its owner let go while it played, and nothing else holds it.
        try await wait { released == nil }
        let receiver = try XCTUnwrap(receivers.media.first)
        try await wait { receiver.calls.cancelled == 1 }
        // The control stream that carries keepalives closes with the link.
        try await wait { link.isRevoked && link.transport.connection.state == .cancelled }
        try await wait { await hosting.run.activity()?.session == nil }
        XCTAssertEqual(hosting.media.media.first?.calls.stopped, 1)
        try await wait { remote.permissions.isEmpty && local.permissions.isEmpty && hosting.run.sharing() == nil }
        // Nothing reaches an owner that let go, even from media reporting late.
        receiver.failed(DirectError.network)
        receiver.sendControl(Data([9]))
        XCTAssertEqual(ended.withLock { $0 }, [])

        // A desktop released before it plays ends on the host too.
        let unplayed = try await self.link(hosting.run, client, peer)
        weak var launched: DirectClientSession?
        do {
            let session = try await DirectClientSession.launch(request, over: unplayed, media: receivers.factory)
            launched = session
            let activity = await hosting.run.activity()
            XCTAssertNotNil(activity?.session)
            withExtendedLifetime(session) {}
        }
        try await wait { launched == nil }
        try await wait { unplayed.isRevoked }
        try await wait { await hosting.run.activity()?.session == nil }
        XCTAssertEqual(receivers.media.count, 1, "An unplayed desktop made media")
    }

    func testStopIsIdempotentAndEveryRacingEndingReportsOnce() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        typealias Playing = (session: DirectClientSession, link: DirectSession, receiver: FakeClientMedia,
                             ended: OSAllocatedUnfairLock<[DirectEndReason]>)
        let playing = { () async throws -> Playing in
            let receivers = FakeClientMediaFactory()
            let link = try await self.link(hosting.run, client, peer)
            let session = try await DirectClientSession.launch(self.request, over: link, media: receivers.factory)
            let ended = OSAllocatedUnfairLock<[DirectEndReason]>(initialState: [])
            try session.play(video: { _, _ in true }, ended: { reason in ended.withLock { $0.append(reason) } })
            try await self.wait { hosting.media.media.last?.calls.started == 1 }
            return (session, link, try XCTUnwrap(receivers.media.first), ended)
        }
        /// Play waits for the session's queue, so every ending queued before it has run.
        func settled(_ session: DirectClientSession) {
            XCTAssertThrowsError(try session.play(video: { _, _ in true }, ended: { _ in }))
        }

        // Stops from several threads end the desktop once, and later ones change nothing.
        do {
            let desktop = try await playing()
            DispatchQueue.concurrentPerform(iterations: 8) { _ in desktop.session.stop() }
            try await wait { await hosting.run.activity()?.session == nil }
            desktop.session.stop()
            settled(desktop.session)
            XCTAssertEqual(desktop.ended.withLock { $0 }, [.disconnected])
            XCTAssertEqual(desktop.receiver.calls.cancelled, 1)
        }

        // Media failing just before a stop, or the host ending just after one, adds no second ending.
        for hostEnds in [false, true] {
            let desktop = try await playing()
            let activity = await hosting.run.activity()
            let id = try XCTUnwrap(activity?.session?.id)
            if !hostEnds { desktop.receiver.failed(DirectError.network) }
            desktop.session.stop()
            if hostEnds { hosting.run.endSession(id) }
            try await wait { await hosting.run.activity()?.session == nil }
            // The link closes after the grace a media failure waits for the host's reason.
            try await wait { desktop.link.isRevoked }
            settled(desktop.session)
            XCTAssertEqual(desktop.ended.withLock { $0 }, [.disconnected])
            XCTAssertEqual(desktop.receiver.calls.cancelled, 1)
        }

        // An owner may let go of the desktop from its own ending callback.
        do {
            let owner = OSAllocatedUnfairLock<DirectClientSession?>(initialState: nil)
            weak var released: DirectClientSession?
            do {
                let session = try await DirectClientSession.launch(request, over: link(hosting.run, client, peer),
                                                                   media: FakeClientMediaFactory().factory)
                try session.play(video: { _, _ in true }, ended: { _ in owner.withLock { $0 = nil } })
                owner.withLock { $0 = session }
                released = session
            }
            try await wait { hosting.media.media.last?.calls.started == 1 }
            let activity = await hosting.run.activity()
            hosting.run.endSession(try XCTUnwrap(activity?.session?.id))
            try await wait { released == nil }
            XCTAssertNil(owner.withLock { $0 })
        }

        // An owner that lets go just as the host ends the desktop hears of it at most once.
        do {
            weak var released: DirectClientSession?
            let ended: OSAllocatedUnfairLock<[DirectEndReason]>
            do {
                let desktop = try await playing()
                ended = desktop.ended
                released = desktop.session
                let activity = await hosting.run.activity()
                hosting.run.endSession(try XCTUnwrap(activity?.session?.id))
                withExtendedLifetime(desktop.session) {}
            }
            try await wait { released == nil }
            try await wait { await hosting.run.activity()?.session == nil }
            XCTAssertTrue([[], [.endedByHost]].contains(ended.withLock { $0 }), "\(ended.withLock { $0 })")
        }
    }

    func testDirectInputArrivesExactlyAsItDoesThroughMoonlight() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        let session = try await DirectClientSession.launch(request, over: link(hosting.run, client, peer),
                                                           media: FakeClientMediaFactory().factory)
        defer { session.stop() }
        try session.play(video: { _, _ in true }, ended: { _ in })
        try await wait { hosting.media.media.first?.calls.started == 1 }
        // The same assertions the LAN input path passes, through the client's encoder.
        try await hosting.input.exercise { event in event.gameStreamPayload.map { session.send(input: $0) } ?? true }

        // The most text one input message carries.
        let typed = String(repeating: "é", count: 124)
        XCTAssertTrue(session.send(input: Data([0, 0, 0, 252, 0x17, 0, 0, 0]) + Data(typed.utf8)))
        try await wait { hosting.input.text == typed }
    }

    func testDirectDesktopSharesClipboardAndFilesOnItsOwnConnection() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        var asking = request
        asking.sharing = HostAccess.all.sharing
        let session = try await DirectClientSession.launch(asking, over: link(hosting.run, client, peer),
                                                           media: FakeClientMediaFactory().factory)
        XCTAssertEqual(session.reply.sharing, HostAccess.all.sharing)
        try session.play(video: { _, _ in true }, ended: { _ in })
        try await wait { hosting.media.media.first?.calls.started == 1 }
        let remote = try await SharingSession.connect(direct: session, grants: asking.sharing)
        defer { remote.stop() }
        XCTAssertEqual(remote.permissions, HostAccess.all.sharing)
        try await wait { hosting.run.sharing() != nil }
        let local = try XCTUnwrap(hosting.run.sharing())
        try await SharingPeer.exchangeTextAndFiles(local, remote)
        // The connection carries one sharing stream for its lifetime.
        do {
            _ = try await SharingSession.connect(direct: session, grants: asking.sharing)
            XCTFail("A second sharing stream bound")
        } catch { XCTAssertEqual(error as? SharingFailure, .unavailable) }
        XCTAssertTrue(hosting.run.sharing() === local)
        // Ending the desktop ends sharing on both devices.
        session.stop()
        try await wait { remote.permissions.isEmpty && local.permissions.isEmpty && hosting.run.sharing() == nil }
    }

    func testSharingNeedsBothTheRequestAndSavedAccess() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        var noSharing = HostAccess.all
        noSharing.sharing = []
        let (client, peer) = try await pairDirectClient(hosting.run, access: noSharing)
        var asking = request
        asking.sharing = HostAccess.all.sharing
        let refused = try await DirectClientSession.launch(asking, over: link(hosting.run, client, peer),
                                                           media: FakeClientMediaFactory().factory)
        XCTAssertEqual(refused.reply.sharing, [])
        try refused.play(video: { _, _ in true }, ended: { _ in })
        do {
            _ = try await SharingSession.connect(direct: refused, grants: asking.sharing)
            XCTFail("Shared without saved access")
        } catch { XCTAssertEqual(error as? SharingFailure, .denied) }
        refused.stop()
        try await wait { await hosting.run.activity()?.session == nil }

        let (other, otherPeer) = try await pairDirectClient(hosting.run)
        let unasked = try await DirectClientSession.launch(request, over: link(hosting.run, other, otherPeer),
                                                           media: FakeClientMediaFactory().factory)
        defer { unasked.stop() }
        XCTAssertEqual(unasked.reply.sharing, [])
        try unasked.play(video: { _, _ in true }, ended: { _ in })
        try await wait { hosting.media.media.last?.calls.started == 1 }
        XCTAssertNil(hosting.run.sharing())
    }

    func testClientWithoutControlAccessSendsNoInput() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        var viewOnly = HostAccess.all
        viewOnly.input = false
        let (client, peer) = try await pairDirectClient(hosting.run, access: viewOnly)
        let session = try await DirectClientSession.launch(request, over: link(hosting.run, client, peer),
                                                           media: FakeClientMediaFactory().factory)
        XCTAssertFalse(session.reply.inputAllowed)
        try session.play(video: { _, _ in true }, ended: { _ in })
        try await wait { hosting.media.media.first?.calls.started == 1 }
        XCTAssertFalse(session.send(input: keyA))
        session.stop()
    }

    func testWakeServiceServesOnlyVerifiedRequestsOnceAndStopsCleanly() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        let (requests, deliver) = AsyncStream<ConnectionRequest>.makeStream()
        let devices = OSAllocatedUnfairLock(initialState: [DirectTransport]())
        let connected = OSAllocatedUnfairLock(initialState: [Data]())
        let service = DirectWakeService(run: hosting.run, requests: requests) { run, caller in
            connected.withLock { $0.append(caller.peer) }
            let (lease, _) = try run.directPeer(caller.peer)
            let (host, device) = try await DirectLoopbackPeers().connect()
            devices.withLock { $0.append(device) }
            return try DirectSession.attach(lease, host)
        }
        defer { service.stop() }
        let lease = try await client.beginDirectConnection(to: hosting.run.id)
        let wake = try Data.invitation(by: lease.identity, to: hosting.run.id)
        deliver.yield(ConnectionRequest(id: UUID(), payload: Data(repeating: 1, count: 64)))
        // A request for the host's own network means nothing here.
        deliver.yield(ConnectionRequest(id: UUID(), payload: try DirectWakeRequest.make(by: lease.identity,
                                                                                         for: hosting.run.id)))
        deliver.yield(ConnectionRequest(id: UUID(), payload: wake))
        deliver.yield(ConnectionRequest(id: UUID(), payload: wake))
        try await wait { devices.withLock { $0.count } == 1 }
        XCTAssertEqual(connected.withLock { $0 }, [peer])

        // The served link carries a normal launch through saved access.
        let device = try XCTUnwrap(devices.withLock { $0.first })
        let session = try await DirectClientSession.launch(request, over: DirectSession.attach(lease, device),
                                                           media: FakeClientMediaFactory().factory)
        XCTAssertEqual(session.reply.media.height, 2160)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(connected.withLock { $0 }.count, 1, "A replayed request started another meeting")
        service.stop()
        deliver.yield(ConnectionRequest(id: UUID(), payload: try .invitation(by: lease.identity, to: hosting.run.id)))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(connected.withLock { $0 }.count, 1)
        session.stop()
    }
}
