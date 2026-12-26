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
        let openCapture: HostDesktop.Open
        /// Input devices the desktop opened.
        let opened: OSAllocatedUnfairLock<Int>
        let streamed: OSAllocatedUnfairLock<Int>
        let ended: OSAllocatedUnfairLock<[DirectEndReason]>
    }

    private func startSession(gate: DirectStartGate, timeouts: DirectHostSession.Timeouts,
                              cursor: HostCursorSource? = nil, inputAllowed: Bool = true,
                              pointer: HostDesktop.Pointer? = nil, local: Bool = false,
                              selection: HostDisplaySelection? = nil) async throws -> Started {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        let run = try await host.start(name: "Studio", on: .loopback, streaming: true, sharing: false,
                                       savedHosting: HostRuntime.SavedHosting(inputReady: true) { _ in .synthetic })
        let (_, peer) = try await pairDirectClient(run)
        let (lease, _) = try run.directPeer(peer)
        let (hostEnd, clientEnd) = try await DirectLoopbackPeers().connect()
        let link = try DirectSession.attach(lease, hostEnd, source: local ? .loopback : nil)
        let controller = DirectTestController(clientEnd)
        let media = FakeDirectMediaFactory(gate: gate)
        let input = RecordingInput()
        let opened = OSAllocatedUnfairLock(initialState: 0)
        var desktop = HostDesktop(input: { _, _ in
            opened.withLock { $0 += 1 }
            return input
        }, pointer: pointer, cursor: cursor, open: HostDesktop.synthetic.open)
        desktop.displays = selection
        let configuration = try XCTUnwrap(DirectMediaConfiguration(
            width: 1280, height: 720, fps: 60, codec: .h264, startBitrateKbps: 10_000,
            maximumBitrateKbps: 10_000, audio: false))
        let capture = OSAllocatedUnfairLock<HostDesktop.Open?>(initialState: nil)
        let admission = DirectAdmission(id: UUID(), reply: DirectLaunchReply(media: configuration, inputAllowed: inputAllowed,
                                                                             sharing: []),
                                        desktop: desktop, media: { config, source, transport, send, fail in
            XCTAssertEqual(config, configuration)
            capture.withLock { $0 = source.open }
            return try media.factory(config, source, transport, send, fail)
        })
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
                       input: input, openCapture: try XCTUnwrap(capture.withLock { $0 }),
                       opened: opened, streamed: streamed, ended: ended)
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

    func testHandoffWaitsForDecodedFrameAndNeverGrantsNewControl() async throws {
        for allowed in [true, false] {
            let first = HostDisplayChoice(id: 80, title: "A"), second = HostDisplayChoice(id: 90, title: "B")
            let screens = HostDisplays(choices: [first, second], first: first)
            let other = RecordingInput()
            let selection = HostDisplaySelection(screens: screens) { id in
                XCTAssertEqual(id, 90)
                return HostDesktop(input: { _, _ in other }, open: HostDesktop.synthetic.open)
            }
            let gate = DirectStartGate()
            let started = try await startSession(gate: gate, timeouts: .standard, inputAllowed: allowed,
                                                 selection: selection)
            defer { started.controller.close(); started.host.stop() }
            gate.release()
            let media = try await play(started)
            try await until { started.streamed.withLock { $0 } == 1 }
            let channel = started.controller.channel
            channel.send(.media(Data([1,10])))
            let list = try await started.controller.message()
            XCTAssertEqual(list, .media(Data([1,11,1,2,1,1,65,2,1,66])))
            channel.send(.media(Data([1,12,90,0,0,0,1])))
            let denied = try await started.controller.message()
            XCTAssertEqual(denied, .media(Data([1,13,90,0,0,0,1,0,0,0,0,0])))
            channel.send(.media(Data([1,12,2,0,0,0,2])))
            let reply = try await started.controller.message()
            XCTAssertEqual(reply, .media(Data([1,13,2,0,0,0,2,1,0,0,0,40])))
            XCTAssertEqual(started.input.releases, allowed ? 1 : 0)
            channel.send(.media(Data([1,14,2,0,0,0,1]))) // stale
            try await sendInputAndSettle(started, media, marker: 21)
            XCTAssertEqual(other.count, 0)
            channel.send(.media(Data([1,14,2,0,0,0,2])))
            try await sendInputAndSettle(started, media, marker: 22)
            XCTAssertEqual(other.count, allowed ? 1 : 0)
            XCTAssertEqual(started.input.count, 0)
            XCTAssertEqual(screens.active.display, second)
            XCTAssertTrue(screens.retain([second]))
            let revised = try await started.controller.message()
            XCTAssertEqual(revised, .media(Data([1,11,2,1,2,1,66])))
        }
    }

    func testBothRoutesLaunchWithTheNegotiatedMediaConfiguration() async throws {
        for local in [true, false] {
            let gate = DirectStartGate()
            let started = try await startSession(gate: gate, timeouts: .standard, local: local)
            defer { started.controller.close(); started.host.stop() }
            XCTAssertEqual(started.session.source, local ? .loopback : nil)
            gate.release()
            _ = try await play(started)
            try await until { started.streamed.withLock { $0 } == 1 }
        }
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

    func testIndependentCursorMatchesCaptureAndCountsInputEvenDuringStartup() async throws {
        let gate = DirectStartGate()
        let opened = OSAllocatedUnfairLock(initialState: false)
        let cursor = OSAllocatedUnfairLock(initialState: HostCursor(place: .shown(x: 0, y: .max),
            display: CGSize(width: 1920, height: 1080), appearance: .init(shape: .pointingHand)))
        let source = HostCursorSource(open: { width, height, rate, failed in
            opened.withLock { $0 = true }
            return try HostDesktop.synthetic.open(width, height, rate, failed)
        }, begin: {
            { _, _, _ in cursor.withLock { $0 } }
        })
        let started = try await startSession(gate: gate, timeouts: .standard, cursor: source)
        defer { started.controller.close(); started.host.stop() }
        let channel = started.controller.channel
        channel.send(.media(Data([1, 6])))
        let media = try await play(started)
        try started.openCapture(320, 180, 60, {}).stop()
        XCTAssertTrue(opened.withLock { $0 })
        try await sendInputAndSettle(started, media, marker: 1)
        XCTAssertEqual(started.input.count, 0)
        gate.release()
        let first = try await started.controller.message()
        XCTAssertEqual(first, .media(Data([1, 7, 3, 0, 0, 255, 255, 2, 0, 0, 0, 1, 7, 128, 4, 56])))
        // Stopping zoom following must not disable the only cursor.
        channel.send(.media(DirectMediaControl.pointerPlaces(wanted: false).wire))
        try await sendInputAndSettle(started, media, marker: 2)
        let second = try await started.controller.message()
        XCTAssertEqual(second, .media(cursor.withLock { $0.wire(acknowledging: 2) }))
        XCTAssertEqual(started.input.count, 1)
        // A shape-only change and an external movement require no input.
        cursor.withLock { $0.appearance.shape = .iBeam }
        let changed = try await started.controller.message()
        XCTAssertEqual(changed, .media(cursor.withLock { $0.wire(acknowledging: 2) }))
        cursor.withLock { $0 = HostCursor(place: .elsewhere, display: $0.display) }
        let gone = try await started.controller.message()
        XCTAssertEqual(gone, .media(Data([1, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 7, 128, 4, 56])))
    }

    func testReadOnlyLateAndUnsupportedCursorRequestsLeaveTheCursorInCapture() async throws {
        for (allowed, early, supported) in [(false, true, true), (true, false, true), (true, true, false)] {
            let gate = DirectStartGate()
            let source = HostCursorSource(open: { _, _, _, _ in
                XCTFail("Removed a cursor from capture without negotiating it")
                throw CancellationError()
            }, begin: {
                if supported { XCTFail("Started tracking a cursor without permission or before opt-in") }
                return nil
            })
            let started = try await startSession(gate: gate, timeouts: .standard, cursor: source,
                                                 inputAllowed: allowed)
            defer { started.controller.close(); started.host.stop() }
            let channel = started.controller.channel
            channel.send(.media(early ? HostCursor.request : Data([1, 6, 0])))
            let media = try await play(started)
            channel.send(.media(HostCursor.request))
            try await sendInputAndSettle(started, media, marker: 1)
            try started.openCapture(320, 180, 60, {}).stop()
            gate.release()
            try await until { started.streamed.withLock { $0 } == 1 }
            started.session.end(.endedByHost)
            let last = try await started.controller.message()
            XCTAssertEqual(last, .end(.endedByHost))
        }
    }

    func testThePointersPlaceGoesOnlyToADeviceThatAsksAndOnlyOnceCaptureRuns() async throws {
        let place = OSAllocatedUnfairLock(initialState: HostPointerPlace.shown(x: 1, y: 2))
        let sizes = OSAllocatedUnfairLock(initialState: Set<[Int]>())
        let gate = DirectStartGate()
        let started = try await startSession(gate: gate, timeouts: quickStart.with(start: .seconds(10))) { width, height in
            sizes.withLock { _ = $0.insert([width, height]) }
            return place.withLock { $0 }
        }
        defer { started.controller.close(); started.host.stop() }
        let channel = started.controller.channel
        let media = try await play(started)
        // Asked before the first picture: nothing yet.
        channel.send(.media(DirectMediaControl.pointerPlaces(wanted: true).wire))
        channel.send(.media(Data([7])))
        try await until { media.calls.controls.contains(Data([7])) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sizes.withLock { $0 }, [], "The pointer was read before the first picture had gone")

        gate.release()
        func next() async throws -> DirectMediaControl? {
            guard case .media(let message) = try await started.controller.message() else { return nil }
            return DirectMediaControl(wire: message)
        }
        do { let first = try await next(); XCTAssertEqual(first, .pointerPlace(.shown(x: 1, y: 2))) }
        XCTAssertEqual(sizes.withLock { $0 }, [[1280, 720]])
        // An unchanged place is not repeated, so the next message is the new one.
        try await Task.sleep(for: .milliseconds(100))
        place.withLock { $0 = .elsewhere }
        do { let moved = try await next(); XCTAssertEqual(moved, .pointerPlace(.elsewhere)) }
        // Asking again is answered, though nothing moved.
        channel.send(.media(DirectMediaControl.pointerPlaces(wanted: true).wire))
        do { let again = try await next(); XCTAssertEqual(again, .pointerPlace(.elsewhere)) }

        channel.send(.media(DirectMediaControl.pointerPlaces(wanted: false).wire))
        channel.send(.media(Data([8])))
        try await until { media.calls.controls.contains(Data([8])) }
        place.withLock { $0 = .shown(x: 3, y: 4) }
        try await Task.sleep(for: .milliseconds(100))
        started.session.end(.endedByHost)
        // Nothing came between the stop and the ending.
        do { let ending = try await started.controller.message(); XCTAssertEqual(ending, .end(.endedByHost)) }
        XCTAssertFalse(media.calls.controls.contains { $0.count > 1 }, "The media pipeline was given a request for places")
    }

    func testADesktopThatCannotSayWhereItsPointerIsGivesNoAnswer() async throws {
        let gate = DirectStartGate()
        let started = try await startSession(gate: gate, timeouts: quickStart.with(start: .seconds(10)))
        defer { started.controller.close(); started.host.stop() }
        let media = try await play(started)
        gate.release()
        try await until { started.streamed.withLock { $0 } == 1 }
        started.controller.channel.send(.media(DirectMediaControl.pointerPlaces(wanted: true).wire))
        started.controller.channel.send(.media(Data([7])))
        try await until { media.calls.controls.contains(Data([7])) }
        started.session.end(.endedByHost)
        do { let ending = try await started.controller.message(); XCTAssertEqual(ending, .end(.endedByHost)) }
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

extension FakeDirectMedia: DirectDisplayMedia {
    func switchDisplay(to open: @escaping HostDesktop.Open, completion: @escaping @Sendable (UInt32?) -> Void) {
        completion(40)
    }
}
