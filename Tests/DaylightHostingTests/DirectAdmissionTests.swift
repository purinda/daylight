import DaylightHosts
import Network
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

/// Holds fake capture starts until the test lets them finish or fail.
final class DirectStartGate: Sendable {
    private struct State {
        var result: Result<Void, Error>?
        var waiting: [CheckedContinuation<Void, Error>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func wait() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result: Result<Void, Error>? = state.withLock { state in
                if state.result == nil { state.waiting.append(continuation) }
                return state.result
            }
            if let result { continuation.resume(with: result) }
        }
    }

    /// Finish every waiting and later start with `result`.
    func release(_ result: Result<Void, Error> = .success(())) {
        let waiting = state.withLock { state in
            state.result = result
            defer { state.waiting.removeAll() }
            return state.waiting
        }
        waiting.forEach { $0.resume(with: result) }
    }
}

/// Generated host records in memory. One armed write waits for the test, so
/// the runtime queue stays busy inside the change that made it.
final class HeldHostIdentityStorage: HostIdentityStorage, @unchecked Sendable {
    private let storage = MemoryHostIdentityStorage()
    private let state = OSAllocatedUnfairLock(initialState: (armed: false, holding: false))
    private let released = DispatchSemaphore(value: 0)

    /// The next write waits until `release`.
    func hold() { state.withLock { $0.armed = true } }
    var isHolding: Bool { state.withLock { $0.holding } }
    func release() { released.signal() }

    func read() throws -> Data? { try storage.read() }
    func create(_ data: Data) throws -> Bool { try storage.create(data) }

    func replace(_ data: Data) throws {
        let held = state.withLock { state in
            defer { state.armed = false }
            state.holding = state.armed
            return state.armed
        }
        if held {
            released.wait()
            state.withLock { $0.holding = false }
        }
        try storage.replace(data)
    }
}

/// Records the media pipeline's calls without capturing or encoding.
final class FakeDirectMedia: DirectHostMedia, @unchecked Sendable {
    struct Calls: Equatable {
        var started = 0
        var stopped = 0
        var controls: [Data] = []
    }
    let configuration: DirectMediaConfiguration
    let sendControl: @Sendable (Data) -> Void
    let failed: @Sendable (Error) -> Void
    private let gate: DirectStartGate?
    private let state = OSAllocatedUnfairLock(initialState: Calls())
    var calls: Calls { state.withLock { $0 } }

    /// With a gate, each start waits for it after counting.
    init(_ configuration: DirectMediaConfiguration, gate: DirectStartGate? = nil,
         sendControl: @escaping @Sendable (Data) -> Void, failed: @escaping @Sendable (Error) -> Void) {
        self.configuration = configuration
        self.gate = gate
        self.sendControl = sendControl
        self.failed = failed
    }

    func start() async throws {
        state.withLock { $0.started += 1 }
        try await gate?.wait()
    }
    func receiveControl(_ message: Data) { state.withLock { $0.controls.append(message) } }
    func stop() { state.withLock { $0.stopped += 1 } }
}

final class FakeDirectMediaFactory: Sendable {
    private let made = OSAllocatedUnfairLock(initialState: [FakeDirectMedia]())
    private let gate: DirectStartGate?
    var media: [FakeDirectMedia] { made.withLock { $0 } }

    init(gate: DirectStartGate? = nil) {
        self.gate = gate
    }

    var factory: DirectHostMediaFactory {
        { [made, gate] configuration, _, _, _, sendControl, failed in
            let media = FakeDirectMedia(configuration, gate: gate, sendControl: sendControl, failed: failed)
            made.withLock { $0.append(media) }
            return media
        }
    }
}

/// The client end of a direct control stream, speaking the protocol directly.
final class DirectTestController: Sendable {
    let transport: DirectTransport
    let channel: DirectControlChannel
    private let received = OSAllocatedUnfairLock(initialState: [Result<DirectControlMessage, Error>]())

    init(_ transport: DirectTransport) {
        self.transport = transport
        channel = DirectControlChannel(connection: transport.connection,
                                       queue: DispatchQueue(label: "app.daylight.test.direct.controller"))
        channel.start { [received] result in received.withLock { $0.append(result) } }
    }

    /// The next delivery, in order. Fails the test after the timeout.
    func next(timeout: Duration = .seconds(3), file: StaticString = #filePath,
              line: UInt = #line) async throws -> Result<DirectControlMessage, Error> {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let first = received.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return first }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("No control message arrived", file: file, line: line)
        throw CancellationError()
    }

    func message(file: StaticString = #filePath, line: UInt = #line) async throws -> DirectControlMessage {
        try await next(file: file, line: line).get()
    }

    /// Ends delivery and the connection, as a failed or closed peer would.
    func close() {
        channel.close()
        transport.stop()
    }
}

@MainActor
final class DirectAdmissionTests: LoopbackTestCase {
    private let request = DirectLaunchRequest(resume: false, width: 2560, height: 1440, fps: 60, hevc: true,
                                              audio: true, startBitrateKbps: 30_000, maximumBitrateKbps: 40_000,
                                              sharing: [.sendText, .receiveText, .sendFiles])
    /// One key down for VK_A, exactly as the GameStream client encodes it.
    private let keyA = Data([0, 0, 0, 10, 3, 0, 0, 0, 0, 0x41, 0x80, 0, 0, 0])

    private struct Hosting {
        let host: EmbeddedHost
        let run: HostRun
        let media: FakeDirectMediaFactory
        let input: RecordingInput
        let granted: OSAllocatedUnfairLock<[HostAccess]>
        /// Input devices the desktop opened.
        let opened: OSAllocatedUnfairLock<Int>
    }

    private func startHosting(directMedia: Bool = true, gate: DirectStartGate? = nil,
                              storage: HostIdentityStorage = MemoryHostIdentityStorage()) async throws -> Hosting {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: storage)))
        let media = FakeDirectMediaFactory(gate: gate)
        let input = RecordingInput()
        let granted = OSAllocatedUnfairLock(initialState: [HostAccess]())
        let opened = OSAllocatedUnfairLock(initialState: 0)
        let pipeline: DirectHostMediaFactory? = directMedia ? media.factory : nil
        let desktop: @Sendable (HostAccess) -> HostDesktop = { access in
            granted.withLock { $0.append(access) }
            let factory: HostInputFactory?
            if access.input {
                factory = { _, _ in
                    opened.withLock { $0 += 1 }
                    return input
                }
            } else { factory = nil }
            return HostDesktop(input: factory, open: HostDesktop.synthetic.open)
        }
        let settings = HostRuntime.SavedHosting(inputReady: true, directMedia: pipeline, desktop: desktop)
        let run = try await host.start(name: "Studio", on: .loopback, streaming: true, sharing: true,
                                       savedHosting: settings)
        return Hosting(host: host, run: run, media: media, input: input, granted: granted, opened: opened)
    }

    private func pair(_ run: HostRun) async throws -> (SunshineSessionClient, Data) {
        let store = IsolatedPairings()
        let client = SunshineSessionClient(store: store)
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
        let der = try ClientCredentials.certificateDER(XCTUnwrap(store.load(run.id)).client.certificate)
        return (client, der)
    }

    /// Serve a fresh authenticated loopback link exactly as a rendezvous would.
    private func connect(_ run: HostRun, _ peer: Data) async throws -> (DirectSession, DirectTestController) {
        let (lease, _) = try run.directPeer(peer)
        let (host, client) = try await DirectLoopbackPeers().connect()
        let link = try DirectSession.attach(lease, host)
        try run.serveDirect(link, peer)
        return (link, DirectTestController(client))
    }

    private func session(_ run: HostRun) async -> HostActivity.Session? {
        await run.activity()?.session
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

    func testSavedAccessAdmitsOneDirectDesktopAndInputStartsOnlyWithCapture() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (lanClient, peer) = try await pair(hosting.run)
        let (link, controller) = try await connect(hosting.run, peer)
        defer { controller.close() }
        XCTAssertNil(hosting.granted.withLock { $0.first }, "An authenticated link alone must not open a desktop")

        controller.channel.send(.launch(request))
        guard case .launched(let reply) = try await controller.message() else { return XCTFail("Not launched") }
        // No hardware probe ran for this run, so the host keeps H.264.
        XCTAssertEqual(reply.media, DirectMediaConfiguration(width: 2560, height: 1440, fps: 60, codec: .h264,
                                                             startBitrateKbps: 30_000, maximumBitrateKbps: 40_000,
                                                             audio: true))
        XCTAssertTrue(reply.inputAllowed)
        // The host offers its saved grants. The sharing stream binds only
        // the directions both devices allow.
        XCTAssertEqual(reply.sharing, HostAccess.all.sharing)
        let admittedActivity = await session(hosting.run)
        let admitted = try XCTUnwrap(admittedActivity)
        XCTAssertEqual(admitted.peer, peer)
        XCTAssertEqual(admitted.phase, .starting)
        XCTAssertNil(admitted.address, "A direct desktop has no LAN source")
        XCTAssertEqual(hosting.granted.withLock { $0 }, [.all])
        let media = try XCTUnwrap(hosting.media.media.first)
        XCTAssertEqual(media.calls.started, 0, "Capture waits for the client to play")

        // Input sent before play never reaches the desktop.
        controller.channel.send(.input(keyA))
        controller.channel.send(.play)
        try await wait { await self.session(hosting.run)?.phase == .streaming(width: 2560, height: 1440, fps: 60) }
        XCTAssertEqual(media.calls.started, 1)
        XCTAssertEqual(hosting.input.count, 0)
        controller.channel.send(.input(keyA))
        try await wait { hosting.input.count == 1 }
        controller.channel.send(.media(Data([1, 2, 3])))
        try await wait { media.calls.controls == [Data([1, 2, 3])] }
        media.sendControl(Data([9]))
        guard case .media(let feedback) = try await controller.message() else { return XCTFail("No media control") }
        XCTAssertEqual(feedback, Data([9]))

        // The single-controller rule holds across LAN and direct launches.
        do {
            _ = try await lanClient.launchDesktop(id: hosting.run.id,
                                                  endpoint: HostEndpoint(host: "127.0.0.1", port: Int(hosting.run.port)),
                                                  width: 1280, height: 720, fps: 60, bitrateKbps: 15_000)
            XCTFail("A LAN launch displaced the direct desktop")
        } catch is StartupFailure {}
        do { let still = await session(hosting.run); XCTAssertEqual(still?.id, admitted.id) }

        // The client's ending releases the desktop for the next controller.
        controller.channel.finish(.end(.disconnected))
        try await wait { await self.session(hosting.run) == nil }
        XCTAssertEqual(media.calls.stopped, 1)
        XCTAssertEqual(hosting.input.releases, 1)
        try await wait { link.isRevoked }
        _ = try await lanClient.launchDesktop(id: hosting.run.id,
                                              endpoint: HostEndpoint(host: "127.0.0.1", port: Int(hosting.run.port)),
                                              width: 1280, height: 720, fps: 60, bitrateKbps: 15_000)
    }

    func testInputDuringACaptureStartNeverReachesTheDesktop() async throws {
        let gate = DirectStartGate()
        let hosting = try await startHosting(gate: gate)
        defer { hosting.host.stop() }
        let (_, peer) = try await pair(hosting.run)
        let (_, controller) = try await connect(hosting.run, peer)
        defer { controller.close() }
        controller.channel.send(.launch(request))
        guard case .launched = try await controller.message() else { return XCTFail("Not launched") }
        let media = try XCTUnwrap(hosting.media.media.first)
        controller.channel.send(.play)
        try await wait { media.calls.started == 1 }

        // Capture is still starting. The stream is ordered, so once the
        // media message after the input arrives, the input has been handled.
        controller.channel.send(.input(keyA))
        controller.channel.send(.media(Data([5])))
        try await wait { media.calls.controls == [Data([5])] }
        XCTAssertEqual(hosting.input.count, 0, "Input reached the desktop before capture ran")
        XCTAssertEqual(hosting.opened.withLock { $0 }, 0, "The input device opened before capture ran")
        let starting = await session(hosting.run)
        XCTAssertEqual(starting?.phase, .starting)

        gate.release()
        try await wait { await self.session(hosting.run)?.phase == .streaming(width: 2560, height: 1440, fps: 60) }
        XCTAssertEqual(hosting.input.count, 0, "Input from before capture ran was replayed")
        controller.channel.send(.input(keyA))
        try await wait { hosting.input.count == 1 }
        XCTAssertEqual(hosting.opened.withLock { $0 }, 1)
    }

    func testANewLinkEndsTheDevicesOwnDesktopAtOnceAndItsLaunchStartsAfresh() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (_, peer) = try await pair(hosting.run)
        let (first, controller) = try await connect(hosting.run, peer)
        defer { controller.close() }
        controller.channel.send(.launch(request))
        _ = try await controller.message()
        controller.channel.send(.play)
        try await wait { await self.session(hosting.run)?.phase != .starting }
        let initialActivity = await session(hosting.run)
        let initial = try XCTUnwrap(initialActivity)
        let media = try XCTUnwrap(hosting.media.media.first)

        // A rendezvous attempt alone, such as one a repeated request started,
        // never interrupts the working link.
        let (attempt, _) = try hosting.run.directPeer(peer)
        XCTAssertFalse(first.isRevoked)
        // A newer attempt replaces it. Serving its link ends the device's own
        // desktop before the call returns, so nothing about the old desktop
        // is left for the new link's launch to race.
        let (second, reconnected) = try await connect(hosting.run, peer)
        defer { reconnected.close() }
        XCTAssertTrue(attempt.isRevoked)
        XCTAssertEqual(media.calls.stopped, 1)
        XCTAssertEqual(hosting.input.releases, 1)
        let between = await session(hosting.run)
        XCTAssertNil(between)
        // The old link hears why, then closes within the ending grace.
        do { let reply = try await controller.message(); XCTAssertEqual(reply, .end(.disconnected)) }
        try await wait { first.isRevoked }

        // Without asking to resume, the launch is admitted, not refused as busy.
        var again = request
        again.width = 3840
        again.height = 2160
        // Bitrates are clamped preferences, unlike the picture size.
        again.startBitrateKbps = 500
        again.maximumBitrateKbps = 900_000
        reconnected.channel.send(.launch(again))
        guard case .launched(let reply) = try await reconnected.message() else { return XCTFail("Not launched") }
        XCTAssertEqual(reply.media.width, 3840)
        XCTAssertEqual(reply.media.startBitrateKbps, 1_000)
        XCTAssertEqual(reply.media.maximumBitrateKbps, 150_000)
        let launchedActivity = await session(hosting.run)
        let launched = try XCTUnwrap(launchedActivity)
        XCTAssertNotEqual(launched.id, initial.id)
        XCTAssertEqual(launched.peer, peer)
        XCTAssertFalse(second.isRevoked)
    }

    func testInvalidVersionedOrUnsupportedLaunchesAreRefusedWithoutReservingTheDesktop() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (_, peer) = try await pair(hosting.run)

        var odd = request
        odd.width = 2561
        let (_, first) = try await connect(hosting.run, peer)
        first.channel.send(.launch(odd))
        do { let reply = try await first.message(); XCTAssertEqual(reply, .refused(.invalidRequest)) }

        // A future version is refused explicitly, before any field is read.
        let (_, second) = try await connect(hosting.run, peer)
        var future = DirectControlFrame.encode(.launch(request))
        future[DirectControlFrame.headerSize] = 2
        second.transport.connection.send(content: future, completion: .idempotent)
        do { let reply = try await second.message(); XCTAssertEqual(reply, .refused(.unsupportedVersion)) }

        // Anything but a launch first is a protocol error.
        let (_, third) = try await connect(hosting.run, peer)
        third.channel.send(.input(keyA))
        do { let reply = try await third.message(); XCTAssertEqual(reply, .end(.protocolError)) }
        do { let ended = await session(hosting.run); XCTAssertNil(ended) }
        XCTAssertTrue(hosting.media.media.isEmpty)
        XCTAssertTrue(hosting.granted.withLock { $0 }.isEmpty)

        // Without a media pipeline the host refuses rather than half-starting.
        let unequipped = try await startHosting(directMedia: false)
        defer { unequipped.host.stop() }
        let (_, other) = try await pair(unequipped.run)
        let (_, fourth) = try await connect(unequipped.run, other)
        fourth.channel.send(.launch(request))
        do { let reply = try await fourth.message(); XCTAssertEqual(reply, .refused(.unavailable)) }
        do { let ended = await session(unequipped.run); XCTAssertNil(ended) }
    }

    func testOnlyALinkThisRunIssuedForThePeerCanBeServed() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (_, peer) = try await pair(hosting.run)
        let (_, other) = try await pair(hosting.run)
        let (lease, _) = try hosting.run.directPeer(peer)
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { client.stop() }
        let link = try DirectSession.attach(lease, host)
        XCTAssertThrowsError(try hosting.run.serveDirect(link, other))
        XCTAssertTrue(link.isRevoked, "A refused link is closed")
        let (stale, _) = try hosting.run.directPeer(peer)
        _ = try hosting.run.directPeer(peer)
        let (replacedHost, replacedClient) = try await DirectLoopbackPeers().connect()
        defer { replacedClient.stop() }
        XCTAssertThrowsError(try DirectSession.attach(stale, replacedHost))

        // A link attached before the device's newer rendezvous is refused too.
        // It neither takes the newer attempt's place nor stops it being served.
        let (earlier, _) = try hosting.run.directPeer(peer)
        let (earlierHost, earlierClient) = try await DirectLoopbackPeers().connect()
        defer { earlierClient.stop() }
        let superseded = try DirectSession.attach(earlier, earlierHost)
        let (latest, _) = try hosting.run.directPeer(peer)
        XCTAssertThrowsError(try hosting.run.serveDirect(superseded, peer))
        XCTAssertTrue(superseded.isRevoked, "A superseded link is closed")
        XCTAssertFalse(latest.isRevoked, "Refusing the superseded link ended the newer rendezvous")
        let (latestHost, latestClient) = try await DirectLoopbackPeers().connect()
        defer { latestClient.stop() }
        XCTAssertNoThrow(try hosting.run.serveDirect(DirectSession.attach(latest, latestHost), peer))
    }

    /// A device asks a host to listen from the same network with a wake
    /// request, and to meet it from another with an invitation.
    private struct Ask {
        let make: (_ device: DirectPeerIdentity, _ host: UUID, _ at: Date) throws -> Data
        let accept: (_ run: HostRun, _ wire: Data) throws -> Data

        static let wake = Ask(make: { try DirectWakeRequest.make(by: $0, for: $1, at: $2) },
                              accept: { try $0.acceptWake($1) })
        static let invitation = Ask(make: { try .invitation(by: $0, to: $1, at: $2) },
                                    accept: { try $0.acceptInvitation($1).peer })
    }

    func testAWakeIdentifiesOnlyAnAllowedPairedClientOnce() async throws {
        try await identifiesOnlyAnAllowedPairedClientOnce(.wake)
    }

    func testAnInvitationIdentifiesOnlyAnAllowedPairedClientOnce() async throws {
        try await identifiesOnlyAnAllowedPairedClientOnce(.invitation)
    }

    private func identifiesOnlyAnAllowedPairedClientOnce(_ ask: Ask) async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pair(hosting.run)
        let (other, _) = try await pair(hosting.run)
        let lease = try await client.beginDirectConnection(to: hosting.run.id)
        let wire = try ask.make(lease.identity, hosting.run.id, Date())
        XCTAssertEqual(try ask.accept(hosting.run, wire), peer)
        XCTAssertThrowsError(try ask.accept(hosting.run, wire)) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .replayed)
        }
        XCTAssertThrowsError(try ask.accept(hosting.run, ask.make(lease.identity, UUID(), Date()))) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .otherHost)
        }
        // A request signed for another host's pairing is unknown here.
        let elsewhere = try await startHosting()
        defer { elsewhere.host.stop() }
        _ = try await other.pair(id: elsewhere.run.id,
                                 endpoint: HostEndpoint(host: "127.0.0.1", port: Int(elsewhere.run.port))) { pin in
            try? elsewhere.run.approve(pin)
        }
        let foreign = try await other.beginDirectConnection(to: elsewhere.run.id)
        XCTAssertThrowsError(try ask.accept(hosting.run, ask.make(foreign.identity, hosting.run.id, Date()))) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .unknownPeer)
        }
        // Withdrawing connection access makes the same client unknown at once.
        let activity = await hosting.run.activity()
        let devices = try XCTUnwrap(activity).devices
        var permissions = devices.permissions
        permissions[peer] = .review
        _ = try hosting.run.updateAccess(permissions, devices)
        XCTAssertThrowsError(try ask.accept(hosting.run, ask.make(lease.identity, hosting.run.id, Date()))) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .unknownPeer)
        }
    }

    func testAWakeIsRefusedOnItsOwnBytesBeforeItsPairingIsLookedUp() async throws {
        try await isRefusedOnItsOwnBytesBeforeItsPairingIsLookedUp(.wake)
    }

    func testAnInvitationIsRefusedOnItsOwnBytesBeforeItsPairingIsLookedUp() async throws {
        try await isRefusedOnItsOwnBytesBeforeItsPairingIsLookedUp(.invitation)
    }

    private func isRefusedOnItsOwnBytesBeforeItsPairingIsLookedUp(_ ask: Ask) async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pair(hosting.run)
        let lease = try await client.beginDirectConnection(to: hosting.run.id)
        let wire = try ask.make(lease.identity, hosting.run.id, Date())
        XCTAssertEqual(try ask.accept(hosting.run, wire), peer)
        // Without connection access the pairing lookup fails, so these
        // reasons show that the checks needing no pairing came first.
        let activity = await hosting.run.activity()
        let devices = try XCTUnwrap(activity).devices
        var permissions = devices.permissions
        permissions[peer] = .review
        _ = try hosting.run.updateAccess(permissions, devices)
        XCTAssertThrowsError(try ask.accept(hosting.run, wire)) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .replayed)
        }
        XCTAssertThrowsError(try ask.accept(hosting.run, ask.make(lease.identity, UUID(), Date()))) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .otherHost)
        }
        let stale = try ask.make(lease.identity, hosting.run.id, Date().addingTimeInterval(-2 * DirectWakeRequest.window))
        XCTAssertThrowsError(try ask.accept(hosting.run, stale)) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .expired)
        }
    }

    /// Neither route takes what was signed for the other, which stays unspent.
    func testAWakeIsNoInvitationAndAnInvitationIsNoWake() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pair(hosting.run)
        let lease = try await client.beginDirectConnection(to: hosting.run.id)
        for (ask, other) in [(Ask.wake, Ask.invitation), (.invitation, .wake)] {
            let wire = try ask.make(lease.identity, hosting.run.id, Date())
            XCTAssertThrowsError(try other.accept(hosting.run, wire)) {
                XCTAssertEqual($0 as? DirectWakeRequest.Failure, .malformed)
            }
            XCTAssertEqual(try ask.accept(hosting.run, wire), peer)
        }
    }

    func testAccessChangeRevocationEndsTheDesktopBeforeTheSettingIsSaved() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (_, peer) = try await pair(hosting.run)
        let (link, controller) = try await connect(hosting.run, peer)
        defer { controller.close() }
        controller.channel.send(.launch(request))
        _ = try await controller.message()
        controller.channel.send(.play)
        try await wait { await self.session(hosting.run)?.phase != .starting }
        controller.channel.send(.input(keyA))
        try await wait { hosting.input.count == 1 }
        let devicesActivity = await hosting.run.activity()
        let devices = try XCTUnwrap(devicesActivity).devices
        let media = try XCTUnwrap(hosting.media.media.first)

        _ = try hosting.run.updateAccess([peer: .review], devices)
        // Synchronous: the desktop has stopped once the change returns.
        XCTAssertEqual(media.calls.stopped, 1)
        XCTAssertEqual(hosting.input.releases, 1)
        do { let ended = await session(hosting.run); XCTAssertNil(ended) }
        XCTAssertThrowsError(try hosting.run.directPeer(peer))
        // The link carries only the reason, then closes.
        controller.channel.send(.input(keyA))
        do { let reply = try await controller.message(); XCTAssertEqual(reply, .end(.revoked)) }
        try await wait { link.isRevoked }
        XCTAssertEqual(hosting.input.count, 1)
    }

    func testALaunchQueuedBehindTheRuntimeGainsNothingOnceItsLinkHasEnded() async throws {
        let storage = HeldHostIdentityStorage()
        let hosting = try await startHosting(storage: storage)
        defer { hosting.host.stop() }
        let (_, peer) = try await pair(hosting.run)
        let (_, other) = try await pair(hosting.run)
        let (link, controller) = try await connect(hosting.run, peer)
        defer { controller.close() }
        let devicesActivity = await hosting.run.activity()
        let devices = try XCTUnwrap(devicesActivity).devices

        // Saving another device's access keeps the runtime queue busy.
        var permissions = devices.permissions
        permissions[other] = .review
        storage.hold()
        let saving = Task.detached { [run = hosting.run] in try run.updateAccess(permissions, devices) }
        try await wait { storage.isHolding }

        // The launch waits behind the save. The same link then breaks the
        // protocol, so its desktop ends before the launch is decided.
        controller.channel.send(.launch(request))
        controller.channel.send(.launch(request))
        do { let reply = try await controller.message(); XCTAssertEqual(reply, .end(.protocolError)) }
        XCTAssertFalse(link.isRevoked, "The link closed before the waiting launch was decided")
        storage.release()
        _ = try await saving.value

        // Reading activity queues behind the waiting launch.
        let after = await hosting.run.activity()
        XCTAssertNil(after?.session)
        XCTAssertEqual(hosting.granted.withLock { $0 }, [], "The ended link was admitted to the desktop")
        XCTAssertTrue(hosting.media.media.isEmpty)
    }

    func testOperatorEndingAndHostStopEndTheDesktopWithTheirReasons() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (_, peer) = try await pair(hosting.run)
        let (_, controller) = try await connect(hosting.run, peer)
        defer { controller.close() }
        controller.channel.send(.launch(request))
        _ = try await controller.message()
        let idActivity = await session(hosting.run)
        let id = try XCTUnwrap(idActivity?.id)
        hosting.run.endSession(id)
        XCTAssertEqual(hosting.media.media.first?.calls.stopped, 1)
        do { let reply = try await controller.message(); XCTAssertEqual(reply, .end(.endedByHost)) }
        do { let ended = await session(hosting.run); XCTAssertNil(ended) }

        let (_, next) = try await connect(hosting.run, peer)
        defer { next.close() }
        next.channel.send(.launch(request))
        _ = try await next.message()
        next.channel.send(.play)
        try await wait { await self.session(hosting.run)?.phase != .starting }
        hosting.host.stop()
        XCTAssertEqual(hosting.media.media.last?.calls.stopped, 1)
        // Each link closes once its reason has left.
        do { let reply = try await next.message(); XCTAssertEqual(reply, .end(.hostStopped)) }
    }

    func testDirectLinksExpireWithoutALaunchOrPlay() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (_, peer) = try await pair(hosting.run)
        let (lease, _) = try hosting.run.directPeer(peer)
        let (host, client) = try await DirectLoopbackPeers().connect()
        let link = try DirectSession.attach(lease, host)
        let controller = DirectTestController(client)
        defer { controller.close() }
        let session = DirectHostSession(link: link, peer: peer,
                                        timeouts: .init(launch: .milliseconds(200), play: .milliseconds(200)))
        let ended = OSAllocatedUnfairLock<DirectEndReason?>(initialState: nil)
        session.start(admit: { _, _, decide in decide(.failure(.busy)) }, streaming: { _, _, _ in },
                      ended: { _, reason in ended.withLock { $0 = reason } })
        do { let reply = try await controller.message(); XCTAssertEqual(reply, .end(.protocolError)) }
        XCTAssertEqual(ended.withLock { $0 }, .protocolError)
        try await wait { link.isRevoked }
    }
}
