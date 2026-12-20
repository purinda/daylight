import DaylightHosts
import Network
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

/// A device that reconnects gets a fresh desktop on its new link, and a launch
/// that waited behind other runtime work never revives a link that ended
/// meanwhile.
///
/// Each race holds one point the code already passes through: a desktop's
/// media stop, where the desktop's queue and any runtime call ending that
/// desktop wait, or the pairing save inside an access change, which holds the
/// runtime queue. A pong proves the host handled every frame sent before its
/// ping, so a launch is known to be waiting for the runtime before a hold opens.
@MainActor
final class DirectReconnectTests: LoopbackTestCase {
    private let request = DirectLaunchRequest(resume: false, width: 1280, height: 720, fps: 60, hevc: false,
                                              audio: false, startBitrateKbps: 10_000, maximumBitrateKbps: 10_000,
                                              sharing: [.sendText, .receiveText, .sendFiles])
    private let streaming = HostActivity.Session.Phase.streaming(width: 1280, height: 720, fps: 60)
    /// One key down for VK_A, exactly as the GameStream client encodes it.
    private let keyA = Data([0, 0, 0, 10, 3, 0, 0, 0, 0, 0x41, 0x80, 0, 0, 0])
    /// Saved only for the device whose launch must never reach the host core,
    /// so a desktop granted with it can only be that device's.
    private let viewOnly = HostAccess(connections: true)

    // MARK: Reconnect

    func testServingANewLinkEndsTheDevicesDesktopFirstAndItsLaunchIsFresh() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (_, peer) = try await pairDirectClient(hosting.run)
        let (oldLink, old) = try await connect(hosting.run, peer)
        defer { old.close() }
        try await play(old, on: hosting.run)
        old.send(.input(keyA))
        try await until { hosting.desktops.inputs.first?.count == 1 }
        let oldPipe = try await bindSharing(old, on: hosting.run)
        defer { oldPipe.stop() }
        let oldSharing = try XCTUnwrap(hosting.run.sharing())
        let oldMedia = try XCTUnwrap(hosting.media.media.first)
        let oldActivity = await hosting.run.activity()
        let oldID = try XCTUnwrap(oldActivity?.session?.id)

        let (newLink, new) = try await rendezvous(hosting.run, peer)
        defer { new.close() }
        try hosting.run.serveDirect(newLink, peer)
        // The device's desktop has ended once its new link is served.
        XCTAssertEqual(oldMedia.stopped, 1, "The old desktop's media was still running")
        XCTAssertEqual(hosting.desktops.inputs.first?.releases, 1, "The old desktop's input was still open")
        XCTAssertNil(hosting.run.sharing(), "The old desktop's sharing was still bound")
        do {
            let replaced = await hosting.run.activity()
            XCTAssertNil(replaced?.session, "The old desktop was still recorded")
        }
        // Its controller hears why, then the link closes once the reason has left.
        let ending = try await old.next()
        XCTAssertEqual(try? ending.get(), .end(.disconnected), "The old controller heard \(ending)")
        try await until(.seconds(2), "The old link stayed open") { oldLink.isRevoked }
        XCTAssertFalse(newLink.isRevoked)

        new.send(.launch(request))
        let reply = try await new.next()
        guard reply.isLaunched else { return XCTFail("The new link's launch was \(reply)") }
        let freshActivity = await hosting.run.activity()
        let fresh = try XCTUnwrap(freshActivity?.session)
        XCTAssertNotEqual(fresh.id, oldID)
        XCTAssertEqual(fresh.peer, peer)
        new.send(.play)
        try await until { await hosting.run.activity()?.session?.phase == self.streaming }
        // Sharing binds again for the new desktop, on the new link.
        let newPipe = try await bindSharing(new, on: hosting.run)
        defer { newPipe.stop() }
        XCTAssertFalse(hosting.run.sharing() === oldSharing)
        XCTAssertEqual(oldMedia.stopped, 1)
    }

    func testTheNewLinksLaunchIsNeverBusyWhileTheDevicesOldDesktopStops() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (_, peer) = try await pairDirectClient(hosting.run)
        let (oldLink, old) = try await connect(hosting.run, peer)
        defer { old.close() }
        try await play(old, on: hosting.run)
        let oldMedia = try XCTUnwrap(hosting.media.media.first)
        let stopping = ReconnectGate()
        defer { stopping.open() }
        oldMedia.holdStop(stopping)

        let (newLink, new) = try await rendezvous(hosting.run, peer)
        defer { new.close() }
        // The launch waits on the new link until the host reads it.
        new.send(.launch(request))
        let run = hosting.run
        let serving = Task.detached { try run.serveDirect(newLink, peer) }
        try await until { stopping.arrivals == 1 }
        // The old desktop is now stopping, whichever way the host replaces the
        // link. Either the host is ending the desktop before it serves the new
        // link, and so waits here, or it has already closed the old link and
        // the desktop is ending on its own. Then the new link's launch is
        // decided while the old desktop still stops, so take its reply first.
        let reply: Result<DirectControlMessage, Error>
        if oldLink.isRevoked {
            try await serving.value
            reply = try await new.next()
            stopping.open()
        } else {
            stopping.open()
            try await serving.value
            reply = try await new.next()
        }
        XCTAssertTrue(reply.isLaunched, "The new link's launch was \(reply)")
        try await until { oldMedia.stopped == 1 }
        let activity = await hosting.run.activity()
        XCTAssertEqual(activity?.session?.peer, peer)
        XCTAssertEqual(hosting.desktops.granted.count, reply.isLaunched ? 2 : 1)
    }

    func testAResumeOnTheNewLinkIsAFreshLaunch() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (_, peer) = try await pairDirectClient(hosting.run)
        let (_, old) = try await connect(hosting.run, peer)
        defer { old.close() }
        try await play(old, on: hosting.run)
        old.send(.input(keyA))
        try await until { hosting.desktops.inputs.first?.count == 1 }
        let oldActivity = await hosting.run.activity()
        let oldID = try XCTUnwrap(oldActivity?.session?.id)

        let (newLink, new) = try await rendezvous(hosting.run, peer)
        defer { new.close() }
        try hosting.run.serveDirect(newLink, peer)
        var resume = request
        resume.resume = true
        resume.width = 1920
        resume.height = 1080
        new.send(.launch(resume))
        let reply = try await new.next()
        guard case .success(.launched(let launched)) = reply else { return XCTFail("The resume was \(reply)") }
        XCTAssertEqual(launched.media.width, 1920)
        XCTAssertEqual(launched.media.height, 1080)
        let freshActivity = await hosting.run.activity()
        let fresh = try XCTUnwrap(freshActivity?.session)
        XCTAssertNotEqual(fresh.id, oldID)
        XCTAssertEqual(fresh.phase, .starting)
        XCTAssertEqual(hosting.desktops.granted.count, 2)
        XCTAssertEqual(hosting.media.media.first?.stopped, 1)

        new.send(.play)
        try await until { await hosting.run.activity()?.session?.phase == .streaming(width: 1920, height: 1080, fps: 60) }
        // Input reaches only the new desktop's device. The old one was released.
        new.send(.input(keyA))
        try await until { hosting.desktops.inputs.count == 2 && hosting.desktops.inputs[1].count == 1 }
        XCTAssertEqual(hosting.desktops.inputs.first?.count, 1)
        XCTAssertEqual(hosting.desktops.inputs.first?.releases, 1)
    }

    func testAnotherDevicesDesktopStillMakesTheNewLinkBusy() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (_, owner) = try await pairDirectClient(hosting.run)
        let (_, peer) = try await pairDirectClient(hosting.run)
        let (_, working) = try await connect(hosting.run, owner)
        defer { working.close() }
        try await play(working, on: hosting.run)
        let workingMedia = try XCTUnwrap(hosting.media.media.first)
        // The device also has a link that has not launched yet.
        let (idleLink, idle) = try await connect(hosting.run, peer)
        defer { idle.close() }
        try await idle.settle()

        let (newLink, new) = try await rendezvous(hosting.run, peer)
        defer { new.close() }
        try hosting.run.serveDirect(newLink, peer)
        // The device's earlier link ends. The other device's desktop carries on.
        let ending = try await idle.next()
        XCTAssertEqual(try? ending.get(), .end(.disconnected), "The device's earlier link heard \(ending)")
        try await until(.seconds(2), "The device's earlier link stayed open") { idleLink.isRevoked }
        XCTAssertEqual(workingMedia.stopped, 0)
        try await working.settle()

        new.send(.launch(request))
        let reply = try await new.next()
        XCTAssertEqual(try? reply.get(), .refused(.busy))
        let activity = await hosting.run.activity()
        XCTAssertEqual(activity?.session?.peer, owner)
        XCTAssertEqual(activity?.session?.phase, streaming)
        working.send(.input(keyA))
        try await until { hosting.desktops.inputs.first?.count == 1 }
        XCTAssertEqual(hosting.desktops.granted.count, 1)
    }

    func testARendezvousThatNeverCompletesLeavesTheWorkingDesktopAlone() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (_, peer) = try await pairDirectClient(hosting.run)
        let (link, controller) = try await connect(hosting.run, peer)
        defer { controller.close() }
        try await play(controller, on: hosting.run)
        let media = try XCTUnwrap(hosting.media.media.first)

        // A repeated request starts an attempt, whose link is set up but never served.
        let (attempt, _) = try hosting.run.directPeer(peer)
        XCTAssertFalse(link.isRevoked)
        let (stranded, strandedClient) = try await DirectLoopbackPeers().connect()
        defer { strandedClient.stop() }
        let strandedLink = try DirectSession.attach(attempt, stranded)
        // A newer request replaces the attempt, so its link can no longer be served.
        let (newer, _) = try hosting.run.directPeer(peer)
        XCTAssertTrue(attempt.isRevoked)
        XCTAssertThrowsError(try hosting.run.serveDirect(strandedLink, peer))
        XCTAssertFalse(newer.isRevoked)

        // The working desktop carries on throughout.
        XCTAssertFalse(link.isRevoked)
        XCTAssertEqual(media.stopped, 0)
        try await controller.settle()
        let activity = await hosting.run.activity()
        XCTAssertEqual(activity?.session?.peer, peer)
        XCTAssertEqual(activity?.session?.phase, streaming)
        controller.send(.input(keyA))
        try await until { hosting.desktops.inputs.first?.count == 1 }
    }

    // MARK: Admission after an ending

    func testALaunchQueuedWhileItsAccessIsWithdrawnLeavesNoBlockedNotice() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let launches = try await launchWhileAccessChanges(on: hosting, to: .review)
        defer { launches.close() }
        try await assertEnds(launches.queued, with: .revoked)
        let reply = try await launches.next.next()
        XCTAssertTrue(reply.isLaunched, "The other device's launch was \(reply)")
        let activity = await hosting.run.activity()
        XCTAssertNil(activity?.blockedAttempt, "The ended link left a connection-blocked notice")
        XCTAssertEqual(activity?.session?.peer, launches.other)
        // Only the desktop the change ended and the other device's.
        XCTAssertEqual(hosting.desktops.granted, [.all, .all])
    }

    func testALaunchQueuedWhileItsAccessChangesNeverRevivesTheLink() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let launches = try await launchWhileAccessChanges(on: hosting, to: viewOnly)
        defer { launches.close() }
        try await assertEnds(launches.queued, with: .revoked)
        let reply = try await launches.next.next()
        XCTAssertTrue(reply.isLaunched, "The other device's launch was \(reply)")
        let activity = await hosting.run.activity()
        XCTAssertEqual(activity?.session?.peer, launches.other, "The ended link's desktop held the host")
        XCTAssertNil(activity?.blockedAttempt)
        XCTAssertFalse(hosting.desktops.granted.contains(viewOnly), "The host core launched the ended link's desktop")
    }

    func testALaunchQueuedBeforeASecondLaunchNeverRevivesTheLink() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let run = hosting.run
        let (_, peer) = try await pairDirectClient(run, access: viewOnly)
        let (_, other) = try await pairDirectClient(run)
        let (_, bystander) = try await pairDirectClient(run)
        let (_, queued) = try await connect(run, peer)
        defer { queued.close() }
        let (_, next) = try await connect(run, other)
        defer { next.close() }
        // An access change for a device with no link holds the runtime queue while it saves.
        let saving = ReconnectGate()
        defer { saving.open() }
        hosting.storage.holdSaves(saving)
        let change = try await changeAccess([bystander: .review], on: run)
        try await until { saving.arrivals == 1 }
        queued.send(.launch(request))
        try await queued.settle()
        next.send(.launch(request))
        try await next.settle()
        // A second launch on the same link is a protocol error, which ends the link.
        queued.send(.launch(request))
        let ending = try await queued.next()
        XCTAssertEqual(try? ending.get(), .end(.protocolError), "The link heard \(ending)")
        saving.open()
        _ = try await change.value

        let after = try await queued.next()
        XCTAssertNil(try? after.get(), "The ended link carried \(after)")
        let reply = try await next.next()
        XCTAssertTrue(reply.isLaunched, "The other device's launch was \(reply)")
        let activity = await run.activity()
        XCTAssertEqual(activity?.session?.peer, other, "The ended link's desktop held the host")
        XCTAssertNil(activity?.blockedAttempt)
        XCTAssertFalse(hosting.desktops.granted.contains(viewOnly), "The host core launched the ended link's desktop")
    }

    func testALaunchQueuedWhileHostingStopsGetsNothing() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let run = hosting.run
        let (_, peer) = try await pairDirectClient(run, access: viewOnly)
        let (_, bystander) = try await pairDirectClient(run)
        let (_, queued) = try await connect(run, peer)
        defer { queued.close() }
        // The save fails, so hosting stops rather than keep using settings it
        // could not save. The same shutdown ends every link when hosting stops.
        let saving = ReconnectGate()
        defer { saving.open() }
        hosting.storage.holdSaves(saving, failing: true)
        let change = try await changeAccess([bystander: .review], on: run)
        try await until { saving.arrivals == 1 }
        queued.send(.launch(request))
        try await queued.settle()
        saving.open()
        do {
            _ = try await change.value
            XCTFail("A failed save was accepted")
        } catch {}

        try await assertEnds(queued, with: .hostStopped)
        XCTAssertEqual(hosting.host.status, .stopped)
        XCTAssertTrue(hosting.desktops.granted.isEmpty, "The host core launched a desktop after hosting stopped")
        do {
            let stopped = await run.activity()
            XCTAssertNil(stopped)
        }

        // The next run serves another device at once.
        hosting.storage.holdSaves(nil)
        let restarted = try await hosting.host.start(name: "Studio", on: .loopback, streaming: true, sharing: true,
                                                     savedHosting: hosting.settings)
        let (_, next) = try await connect(restarted, bystander)
        defer { next.close() }
        next.send(.launch(request))
        let reply = try await next.next()
        XCTAssertTrue(reply.isLaunched, "The other device's launch was \(reply)")
        let activity = await restarted.activity()
        XCTAssertEqual(activity?.session?.peer, bystander)
        XCTAssertNil(activity?.blockedAttempt)
    }

    // MARK: Fixtures

    private struct Hosting {
        let host: EmbeddedHost
        let run: HostRun
        let settings: HostRuntime.SavedHosting
        let storage: HeldSaveStorage
        let media: HeldStopMediaFactory
        let desktops: GrantedDesktops
    }

    private func startHosting() async throws -> Hosting {
        let storage = HeldSaveStorage()
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(), store: HostIdentityStore(storage: storage)))
        let media = HeldStopMediaFactory()
        let desktops = GrantedDesktops()
        let settings = HostRuntime.SavedHosting(inputReady: true, directMedia: media.factory, desktop: desktops.desktop)
        let run = try await host.start(name: "Studio", on: .loopback, streaming: true, sharing: true,
                                       savedHosting: settings)
        return Hosting(host: host, run: run, settings: settings, storage: storage, media: media, desktops: desktops)
    }

    /// An authenticated loopback link for `peer`, as a completed rendezvous
    /// hands it to the host, with its client end. The host has not served it.
    private func rendezvous(_ run: HostRun, _ peer: Data) async throws -> (DirectSession, ReconnectController) {
        let (lease, _) = try run.directPeer(peer)
        let (host, client) = try await DirectLoopbackPeers().connect()
        return (try DirectSession.attach(lease, host), ReconnectController(client))
    }

    private func connect(_ run: HostRun, _ peer: Data) async throws -> (DirectSession, ReconnectController) {
        let (link, controller) = try await rendezvous(run, peer)
        try run.serveDirect(link, peer)
        return (link, controller)
    }

    /// Launch a desktop on a served link and play it, then wait until it streams.
    private func play(_ controller: ReconnectController, on run: HostRun,
                      file: StaticString = #filePath, line: UInt = #line) async throws {
        controller.send(.launch(request))
        let reply = try await controller.next(file: file, line: line)
        guard reply.isLaunched else {
            XCTFail("Not launched: \(reply)", file: file, line: line)
            throw CancellationError()
        }
        controller.send(.play)
        try await until(file: file, line: line) { await run.activity()?.session?.phase == self.streaming }
    }

    /// Bind sharing as a client does: open the link's one additional stream and
    /// exchange the extension hello. Returns once the host has bound it.
    private func bindSharing(_ controller: ReconnectController, on run: HostRun) async throws -> SharingPipe {
        let queue = DispatchQueue(label: "app.daylight.test.direct.sharing")
        let pipe = SharingPipe.established(try await controller.transport.openStream(on: queue), queue: queue)
        let hello = Data([1, HostAccess.all.sharing.rawValue])
        let reply: Data? = await withCheckedContinuation { done in
            pipe.send(hello) { sent in
                guard sent else { return done.resume(returning: nil) }
                pipe.receive { done.resume(returning: $0) }
            }
        }
        XCTAssertEqual(reply, hello)
        try await until { run.sharing() != nil }
        return pipe
    }

    /// Save new access for some devices from another thread, since a held save
    /// blocks the caller until the test opens it.
    private func changeAccess(_ changes: [Data: HostAccess],
                              on run: HostRun) async throws -> Task<HostAccessList, Error> {
        let activity = await run.activity()
        let devices = try XCTUnwrap(activity).devices
        let permissions = devices.permissions.merging(changes) { _, changed in changed }
        return Task.detached { try run.updateAccess(permissions, devices) }
    }

    /// The link ended with `reason` and carried nothing after it.
    private func assertEnds(_ controller: ReconnectController, with reason: DirectEndReason,
                            file: StaticString = #filePath, line: UInt = #line) async throws {
        let ending = try await controller.next(file: file, line: line)
        XCTAssertEqual(try? ending.get(), .end(reason), "The link heard \(ending)", file: file, line: line)
        let after = try await controller.next(file: file, line: line)
        XCTAssertNil(try? after.get(), "The ended link carried \(after)", file: file, line: line)
    }

    private struct QueuedLaunches {
        /// The device whose access changed, and its link's client end.
        let peer: Data
        let queued: ReconnectController
        /// Another device, whose launch reached the runtime right behind it.
        let other: Data
        let next: ReconnectController

        func close() {
            queued.close()
            next.close()
        }
    }

    /// One device's desktop runs. One access change ends it and gives P
    /// `access`. While the change holds the runtime queue ending that desktop,
    /// P's launch reaches the runtime, then another device's. The change then
    /// ends P's link before either launch is decided.
    private func launchWhileAccessChanges(on hosting: Hosting, to access: HostAccess) async throws -> QueuedLaunches {
        let run = hosting.run
        let (_, current) = try await pairDirectClient(run)
        let (_, peer) = try await pairDirectClient(run)
        let (_, other) = try await pairDirectClient(run)
        let (_, working) = try await connect(run, current)
        defer { working.close() }
        try await play(working, on: run)
        let (_, queued) = try await connect(run, peer)
        let (_, next) = try await connect(run, other)
        let launches = QueuedLaunches(peer: peer, queued: queued, other: other, next: next)
        let stopping = ReconnectGate()
        defer { stopping.open() }
        try XCTUnwrap(hosting.media.media.first).holdStop(stopping)
        let change = try await changeAccess([current: .review, peer: access], on: run)
        try await until { stopping.arrivals == 1 }
        queued.send(.launch(request))
        try await queued.settle()
        next.send(.launch(request))
        try await next.settle()
        stopping.open()
        _ = try await change.value
        return launches
    }
}

private extension Result where Success == DirectControlMessage {
    var isLaunched: Bool {
        if case .success(.launched) = self { return true }
        return false
    }
}

/// The client end of a direct control stream. Unlike DirectTestController it
/// shows the host's pongs. The host answers a ping only after handling every
/// frame sent before it, so a pong proves an earlier launch already waits for
/// the runtime.
private final class ReconnectController: @unchecked Sendable {
    let transport: DirectTransport
    private let received = OSAllocatedUnfairLock(initialState: [Result<DirectControlMessage, Error>]())

    init(_ transport: DirectTransport) {
        self.transport = transport
        readFrame()
    }

    func send(_ message: DirectControlMessage) {
        transport.connection.send(content: DirectControlFrame.encode(message), completion: .idempotent)
    }

    /// Returns once the host session has handled every frame sent before.
    func settle(file: StaticString = #filePath, line: UInt = #line) async throws {
        let nonce = UInt64.random(in: 1...UInt64.max)
        send(.ping(nonce))
        try await until(.seconds(3), "The host did not answer a ping", file: file, line: line) {
            received.withLock { deliveries in
                guard let index = deliveries.firstIndex(where: { (try? $0.get()) == .pong(nonce) }) else { return false }
                deliveries.remove(at: index)
                return true
            }
        }
    }

    /// The next delivery other than a pong, in order.
    func next(timeout: Duration = .seconds(3), file: StaticString = #filePath,
              line: UInt = #line) async throws -> Result<DirectControlMessage, Error> {
        var delivery: Result<DirectControlMessage, Error>?
        try await until(timeout, "No control message arrived", file: file, line: line) {
            delivery = received.withLock { deliveries in
                deliveries.removeAll { if case .success(.pong) = $0 { return true } else { return false } }
                return deliveries.isEmpty ? nil : deliveries.removeFirst()
            }
            return delivery != nil
        }
        guard let delivery else { throw CancellationError() }
        return delivery
    }

    /// Ends the connection, as a failed or closed client would.
    func close() { transport.stop() }

    private func readFrame() {
        let connection = transport.connection
        connection.receive(minimumIncompleteLength: DirectControlFrame.headerSize,
                           maximumLength: DirectControlFrame.headerSize) { [weak self] header, _, complete, error in
            guard let self else { return }
            guard error == nil, let header, header.count == DirectControlFrame.headerSize, !complete else {
                return self.deliver(.failure(error.map { $0 as Error } ?? DirectControlError.closed))
            }
            let kind: DirectControlFrame.Kind
            let length: Int
            do { (kind, length) = try DirectControlFrame.header(header) } catch {
                return self.deliver(.failure(error))
            }
            connection.receive(minimumIncompleteLength: length, maximumLength: length) {
                [weak self] payload, _, complete, error in
                guard let self else { return }
                guard error == nil, let payload, payload.count == length else {
                    return self.deliver(.failure(error.map { $0 as Error } ?? DirectControlError.closed))
                }
                do {
                    // Answer the host's keepalive as any client does.
                    switch try DirectControlFrame.decode(kind, payload) {
                    case .ping(let nonce): self.send(.pong(nonce))
                    case let message: self.deliver(.success(message))
                    }
                } catch { return self.deliver(.failure(error)) }
                // A stream's last bytes arrive together with its end.
                if complete { return self.deliver(.failure(DirectControlError.closed)) }
                self.readFrame()
            }
        }
    }

    private func deliver(_ result: Result<DirectControlMessage, Error>) {
        received.withLock { $0.append(result) }
    }
}

/// Blocks every thread that reaches it until the test opens it. Threads that
/// arrive after that pass at once. Open it in a defer, so a failing test never
/// leaves a queue blocked.
private final class ReconnectGate: @unchecked Sendable {
    private struct State {
        var isOpen = false
        var arrivals = 0
        var waiting = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let released = DispatchSemaphore(value: 0)

    var arrivals: Int { state.withLock { $0.arrivals } }

    func pass() {
        let waits = state.withLock { state -> Bool in
            state.arrivals += 1
            guard !state.isOpen else { return false }
            state.waiting += 1
            return true
        }
        if waits { released.wait() }
    }

    func open() {
        let waiting = state.withLock { state -> Int in
            state.isOpen = true
            defer { state.waiting = 0 }
            return state.waiting
        }
        for _ in 0..<waiting { released.signal() }
    }
}

/// Direct host media whose stop the test can hold, as a slow capture teardown
/// would. The desktop's queue waits inside it, and so does any runtime call
/// that ends the desktop.
private final class HeldStopMedia: DirectHostMedia, @unchecked Sendable {
    private struct State {
        var stopped = 0
        var hold: ReconnectGate?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Stops that have returned.
    var stopped: Int { state.withLock { $0.stopped } }

    func holdStop(_ gate: ReconnectGate) { state.withLock { $0.hold = gate } }

    func start() async throws {}
    func receiveControl(_ message: Data) {}

    func stop() {
        state.withLock { $0.hold }?.pass()
        state.withLock { $0.stopped += 1 }
    }
}

private final class HeldStopMediaFactory: Sendable {
    private let made = OSAllocatedUnfairLock(initialState: [HeldStopMedia]())
    /// In launch order.
    var media: [HeldStopMedia] { made.withLock { $0 } }

    var factory: DirectHostMediaFactory {
        { [made] _, _, _, _, _ in
            let media = HeldStopMedia()
            made.withLock { $0.append(media) }
            return media
        }
    }
}

/// Records each desktop the runtime grants. The runtime grants one only once
/// the host core has accepted the launch, so this also records host core
/// launches. Each desktop opens its own input device once capture runs.
private final class GrantedDesktops: Sendable {
    private struct State {
        var granted: [HostAccess] = []
        var inputs: [RecordingInput] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var granted: [HostAccess] { state.withLock { $0.granted } }
    var inputs: [RecordingInput] { state.withLock { $0.inputs } }

    var desktop: @Sendable (HostAccess) -> HostDesktop {
        { [state] access in
            state.withLock { $0.granted.append(access) }
            guard access.input else { return HostDesktop(input: nil, open: HostDesktop.synthetic.open) }
            return HostDesktop(input: { _, _ in
                let input = RecordingInput()
                state.withLock { $0.inputs.append(input) }
                return input
            }, open: HostDesktop.synthetic.open)
        }
    }
}

/// Generated pairing records in memory, with saves the test can hold or fail.
/// This storage has no connection to the user's Keychain. A held save keeps
/// the runtime queue inside an access change, after the change has ended the
/// links it affects. A failed save stops hosting.
private final class HeldSaveStorage: HostIdentityStorage, @unchecked Sendable {
    private enum Failure: Error { case unavailable }
    private struct State {
        var item: Data?
        var hold: ReconnectGate?
        var failing = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func holdSaves(_ gate: ReconnectGate?, failing: Bool = false) {
        state.withLock { state in
            state.hold = gate
            state.failing = failing
        }
    }

    func read() throws -> Data? { state.withLock { $0.item } }

    func create(_ data: Data) throws -> Bool {
        state.withLock { state in
            guard state.item == nil else { return false }
            state.item = data
            return true
        }
    }

    func replace(_ data: Data) throws {
        let (hold, failing) = state.withLock { ($0.hold, $0.failing) }
        hold?.pass()
        if failing { throw Failure.unavailable }
        try state.withLock { state in
            guard state.item != nil else { throw Failure.unavailable }
            state.item = data
        }
    }
}
