import DaylightHosts
import Network
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

/// The start of a direct desktop, between PLAY and its first keyframe
/// leaving. As on LAN, input reaches the desktop only once that keyframe has
/// left, and a start that stalls ends the desktop rather than holding it.
@MainActor
final class DirectHostStartupTests: LoopbackTestCase {
    private let request = DirectLaunchRequest(resume: false, width: 1280, height: 720, fps: 60, hevc: false,
                                              audio: false, startBitrateKbps: 10_000, maximumBitrateKbps: 10_000,
                                              sharing: [])
    private let keyA = Data([0, 0, 0, 10, 3, 0, 0, 0, 0, 0x41, 0x80, 0, 0, 0])
    private let quickStart = DirectHostSession.Timeouts(start: .milliseconds(300))

    /// One session driven directly, without the runtime's admission.
    private struct Started {
        let host: EmbeddedHost
        let session: DirectHostSession
        let link: DirectSession
        let controller: DirectTestController
        let media: FakeDirectMediaFactory
        let input: RecordingInput
        /// Input devices the desktop opened.
        let opened: OSAllocatedUnfairLock<Int>
        let streamed: OSAllocatedUnfairLock<Int>
        let ended: OSAllocatedUnfairLock<[DirectEndReason]>
    }

    private func startSession(gate: DirectStartGate, timeouts: DirectHostSession.Timeouts) async throws -> Started {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        let run = try await host.start(name: "Studio", on: .loopback, streaming: true, sharing: false,
                                       savedHosting: HostRuntime.SavedHosting(inputReady: true) { _ in .synthetic })
        let (_, peer) = try await pairDirectClient(run)
        let (lease, _) = try run.directPeer(peer)
        let (hostEnd, clientEnd) = try await DirectLoopbackPeers().connect()
        let link = try DirectSession.attach(lease, hostEnd)
        let controller = DirectTestController(clientEnd)
        let media = FakeDirectMediaFactory(gate: gate)
        let input = RecordingInput()
        let opened = OSAllocatedUnfairLock(initialState: 0)
        let desktop = HostDesktop(input: { _, _ in
            opened.withLock { $0 += 1 }
            return input
        }, open: HostDesktop.synthetic.open)
        let configuration = try XCTUnwrap(DirectMediaConfiguration(
            width: 1280, height: 720, fps: 60, codec: .h264, startBitrateKbps: 10_000,
            maximumBitrateKbps: 10_000, audio: false))
        let admission = DirectAdmission(id: UUID(), reply: DirectLaunchReply(media: configuration, inputAllowed: true,
                                                                             sharing: []),
                                        desktop: desktop, media: media.factory)
        let session = DirectHostSession(link: link, peer: peer, timeouts: timeouts)
        let streamed = OSAllocatedUnfairLock(initialState: 0)
        let ended = OSAllocatedUnfairLock(initialState: [DirectEndReason]())
        session.start(admit: { _, _, decide in decide(.success(admission)) },
                      streaming: { _, _, _ in streamed.withLock { $0 += 1 } },
                      ended: { _, reason in ended.withLock { $0.append(reason) } })
        controller.channel.send(.launch(request))
        guard case .launched = try await controller.message() else {
            XCTFail("Not launched")
            throw CancellationError()
        }
        return Started(host: host, session: session, link: link, controller: controller, media: media,
                       input: input, opened: opened, streamed: streamed, ended: ended)
    }

    /// Play, then wait until capture has begun to start.
    private func play(_ started: Started) async throws -> FakeDirectMedia {
        started.controller.channel.send(.play)
        try await until { started.media.media.first?.calls.started == 1 }
        return try XCTUnwrap(started.media.media.first)
    }

    /// Send input, then a media message after it. The stream is ordered, so
    /// once the media message arrives the input has been handled.
    private func sendInputAndSettle(_ started: Started, _ media: FakeDirectMedia, marker: UInt8) async throws {
        started.controller.channel.send(.input(keyA))
        started.controller.channel.send(.media(Data([marker])))
        try await until { media.calls.controls.contains(Data([marker])) }
    }

    func testADelayedStartKeepsInputAwayUntilCaptureRuns() async throws {
        let gate = DirectStartGate()
        let started = try await startSession(gate: gate, timeouts: quickStart.with(start: .seconds(10)))
        defer { started.controller.close(); started.host.stop() }
        let media = try await play(started)
        try await sendInputAndSettle(started, media, marker: 1)
        XCTAssertEqual(started.input.count, 0, "Input reached the desktop before capture ran")
        XCTAssertEqual(started.opened.withLock { $0 }, 0, "The input device opened before capture ran")
        XCTAssertEqual(started.streamed.withLock { $0 }, 0)

        gate.release()
        try await until { started.streamed.withLock { $0 } == 1 }
        XCTAssertEqual(started.opened.withLock { $0 }, 1)
        XCTAssertEqual(started.input.count, 0, "Input from before capture ran was replayed")
        started.controller.channel.send(.input(keyA))
        try await until { started.input.count == 1 }
        XCTAssertEqual(started.ended.withLock { $0 }, [])
    }

    func testAStalledStartEndsAsAMediaFailureAndALateStartChangesNothing() async throws {
        let gate = DirectStartGate()
        let started = try await startSession(gate: gate, timeouts: quickStart)
        defer { started.controller.close(); started.host.stop() }
        let media = try await play(started)

        // The link stays healthy, but the start deadline still ends the desktop.
        do { let reply = try await started.controller.message(); XCTAssertEqual(reply, .end(.mediaFailed)) }
        XCTAssertEqual(started.ended.withLock { $0 }, [.mediaFailed])
        XCTAssertEqual(media.calls.stopped, 1)
        try await until { started.link.isRevoked }

        // Capture that finally starts afterwards opens nothing.
        gate.release()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(started.streamed.withLock { $0 }, 0)
        XCTAssertEqual(started.opened.withLock { $0 }, 0)
        XCTAssertEqual(started.input.count, 0)
        XCTAssertEqual(media.calls.stopped, 1)
    }

    func testEndingDuringTheStartStopsMediaAndALateStartChangesNothing() async throws {
        for runtimeEnds in [false, true] {
            let gate = DirectStartGate()
            let started = try await startSession(gate: gate, timeouts: quickStart.with(start: .seconds(10)))
            defer { started.controller.close(); started.host.stop() }
            let media = try await play(started)
            if runtimeEnds {
                // Media and input have stopped when the runtime's call returns.
                started.session.end(.revoked)
                XCTAssertEqual(media.calls.stopped, 1)
                do { let reply = try await started.controller.message(); XCTAssertEqual(reply, .end(.revoked)) }
                XCTAssertEqual(started.ended.withLock { $0 }, [.revoked])
            } else {
                started.controller.channel.finish(.end(.disconnected))
                try await until { started.ended.withLock { $0 } == [.disconnected] }
                XCTAssertEqual(media.calls.stopped, 1)
            }
            try await until { started.link.isRevoked }

            gate.release()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(started.streamed.withLock { $0 }, 0, "A late start revived the desktop")
            XCTAssertEqual(started.opened.withLock { $0 }, 0)
            XCTAssertEqual(media.calls.stopped, 1)
        }
    }

    func testAFailedStartEndsAsAMediaFailure() async throws {
        let gate = DirectStartGate()
        let started = try await startSession(gate: gate, timeouts: quickStart.with(start: .seconds(10)))
        defer { started.controller.close(); started.host.stop() }
        let media = try await play(started)
        gate.release(.failure(DirectError.unavailable))
        do { let reply = try await started.controller.message(); XCTAssertEqual(reply, .end(.mediaFailed)) }
        XCTAssertEqual(started.ended.withLock { $0 }, [.mediaFailed])
        XCTAssertEqual(media.calls.stopped, 1)
        XCTAssertEqual(started.opened.withLock { $0 }, 0)
    }

    func testTheRuntimeReleasesADesktopWhoseCaptureNeverStarts() async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage()),
                                              directTimeouts: quickStart))
        defer { host.stop() }
        let gate = DirectStartGate()
        let media = FakeDirectMediaFactory(gate: gate)
        let run = try await host.start(name: "Studio", on: .loopback, streaming: true, sharing: false,
                                       savedHosting: HostRuntime.SavedHosting(inputReady: true,
                                                                              directMedia: media.factory) { _ in
                                           .synthetic
                                       })
        let (_, peer) = try await pairDirectClient(run)
        let controller = try await serve(run, peer)
        defer { controller.close() }
        controller.channel.send(.launch(request))
        guard case .launched = try await controller.message() else { return XCTFail("Not launched") }
        controller.channel.send(.play)
        do { let reply = try await controller.message(); XCTAssertEqual(reply, .end(.mediaFailed)) }
        try await until { await run.activity()?.session == nil }
        XCTAssertEqual(media.media.first?.calls.stopped, 1)

        // Another device can launch at once, so both the runtime and the host
        // core released the desktop.
        let (_, other) = try await pairDirectClient(run)
        let next = try await serve(run, other)
        defer { next.close() }
        next.channel.send(.launch(request))
        guard case .launched = try await next.message() else { return XCTFail("The desktop stayed reserved") }
        gate.release()
    }

    /// Serve a fresh authenticated loopback link exactly as a rendezvous would.
    private func serve(_ run: HostRun, _ peer: Data) async throws -> DirectTestController {
        let (lease, _) = try run.directPeer(peer)
        let (hostEnd, clientEnd) = try await DirectLoopbackPeers().connect()
        try run.serveDirect(DirectSession.attach(lease, hostEnd), peer)
        return DirectTestController(clientEnd)
    }
}

private extension DirectHostSession.Timeouts {
    func with(start: DispatchTimeInterval) -> Self {
        var timeouts = self
        timeouts.start = start
        return timeouts
    }
}
