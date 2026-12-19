import AppKit
import CMoonlight
import DaylightClipboard
import DaylightStream
import ScreenCaptureKit
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

/// Hold only the native capture start callback. Keep the real authenticated
/// client, transport, media timers, display adapter and sharing gate running.
private struct PendingDisplay: Sendable {
    struct State {
        weak var source: DisplayCapture?
        var completion: DisplayCaptureTests.Session.Completion?
        var stops = 0
        var inputDevices = 0
        var audioPackets = 0
        var pictures = 0
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    let input = RecordingInput()

    var desktop: HostDesktop {
        var desktop = HostDesktop(input: { _, _ in
            state.withLock { $0.inputDevices += 1 }
            return input
        }) { width, height, fps, failed in
            DisplayCapture(displayID: 42, width: width, height: height, fps: fps, systemAudio: true,
                           open: { _, _, capture in
                state.withLock { $0.source = capture }
                return DisplayCaptureTests.Session(begin: { completion in
                    state.withLock { $0.completion = completion }
                }, end: { state.withLock { $0.stops += 1 } })
            }, failed: failed)
        }
        let send = desktop.sendAudio
        desktop.sendAudio = { sockets, bytes in
            state.withLock { $0.audioPackets += 1 }
            send(sockets, bytes)
        }
        return desktop
    }
}

extension LoopbackStreamTests {
    func testControlSilenceExpiresFromTheLastRecordDuringSlowCaptureStartup() async throws {
        struct Control {
            var last: ContinuousClock.Instant?
            var withholding = false
            var dropped = 0
        }
        let control = OSAllocatedUnfairLock(initialState: Control())
        let display = PendingDisplay()
        var desktop = display.desktop
        let poll = desktop.pollControl
        desktop.pollControl = { sockets, buffer in
            // Keep servicing ENet and UDP probes. Withhold only the sealed
            // records after the controller's last known application traffic.
            let count = poll(sockets, buffer)
            guard count > 0 else { return count }
            return control.withLock {
                if $0.withholding {
                    $0.dropped += 1
                    return 0
                }
                $0.last = .now
                return count
            }
        }
        let (host, run, endpoint, client, der) = try await pairedHost(sharing: true)
        defer { host.stop() }
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        try run.authorize(der, desktop, all)
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let stream = LoopbackAudio.stream()
        let termination = LoopbackTermination()
        let decoder = VideoDecoder()
        defer { stream.stop(); decoder.shutdown() }
        try await stream.startLoopback(launch, termination: termination) { decoder.submit($0, codec: $1) }
        let limit = ContinuousClock.now + .seconds(3)
        while display.state.withLock({ $0.completion == nil }), ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        let capture = try XCTUnwrap(display.state.withLock { $0.source })
        let complete = try XCTUnwrap(display.state.withLock { $0.completion })
        capture.receive(try CaptureSamples.video(.complete, width: launch.width, height: launch.height), type: .screen)

        // Separate the authenticated start, last control record and first
        // picture so we can identify which one set the ten-second deadline.
        try await Task.sleep(for: .seconds(3))
        let sent = ContinuousClock.now
        XCTAssertTrue(RemoteEvent.key(RemoteKey(0x41), down: true, modifiers: 0).send())
        while control.withLock({ ($0.last ?? sent) <= sent }), ContinuousClock.now < sent + .seconds(1) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let last = try XCTUnwrap(control.withLock { $0.withholding = true; return $0.last })
        XCTAssertGreaterThan(last, sent)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(display.state.withLock { $0.inputDevices }, 0)
        complete(nil)
        let first = ContinuousClock.now + .seconds(2)
        while decoder.latest == nil, ContinuousClock.now < first {
            try await Task.sleep(for: .milliseconds(10))
        }
        let picture = try XCTUnwrap(decoder.latest?.number)
        let ticket = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
        let remote = try await SharingSession.connect(ticket, grants: all)
        defer { remote.stop() }
        let local = try XCTUnwrap(run.sharing())
        try await SharingPeer.exchangeTextAndFiles(local, remote)
        XCTAssertTrue(RemoteEvent.key(RemoteKey(0x42), down: true, modifiers: 0).send())
        while host.status == .inSession, ContinuousClock.now < last + .seconds(13) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let elapsed = last.duration(to: .now)
        XCTAssertGreaterThanOrEqual(elapsed, .seconds(9.5))
        XCTAssertLessThan(elapsed, .seconds(11))
        XCTAssertEqual(host.status, .available)
        try await termination.expect()
        XCTAssertGreaterThan(control.withLock { $0.dropped }, 0)
        XCTAssertGreaterThan(try XCTUnwrap(decoder.latest?.number), picture + 10)
        XCTAssertEqual(display.input.count, 0)
        XCTAssertEqual(display.input.releases, 1)
        XCTAssertTrue(local.permissions.isEmpty)
        XCTAssertNil(run.sharing())
        XCTAssertEqual(run.pairedCertificates(), [der])
    }

    func testClientDisconnectDuringCaptureStartRejectsLateSuccessOnNextStream() async throws {
        try await checkInterruptedStart(.disconnect)
    }

    func testFailedCaptureStartPurgesQueuedMediaAndRequiresFreshConsent() async throws {
        try await checkInterruptedStart(.failure)
    }

    func testCaptureStartExpiresDespiteAuthenticatedControl() async throws {
        try await checkInterruptedStart(.timeout)
    }

    private enum InterruptionAtStart { case disconnect, failure, timeout }

    private func checkInterruptedStart(_ ending: InterruptionAtStart) async throws {
        let (host, run, endpoint, client, der) = try await pairedHost(sharing: true)
        defer { host.stop() }
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        let display = PendingDisplay()
        try run.authorize(der, display.desktop, all)
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let request = try XCTUnwrap(launch.sharingRequest)
        let started = ContinuousClock.now
        let stream = LoopbackAudio.stream()
        defer { stream.stop() }
        let termination = LoopbackTermination()
        try await stream.startLoopback(launch, termination: termination) { _, _ in
            display.state.withLock { $0.pictures += 1 }
            return true
        }
        let startLimit = ContinuousClock.now + .seconds(3)
        while display.state.withLock({ $0.completion == nil }), ContinuousClock.now < startLimit {
            try await Task.sleep(for: .milliseconds(5))
        }
        let capture = try XCTUnwrap(display.state.withLock { $0.source })
        let complete = try XCTUnwrap(display.state.withLock { $0.completion })
        // Even valid surfaces may arrive before startCapture completes.
        let sample = try CaptureSamples.video(.complete, width: launch.width, height: launch.height)
        capture.receive(sample, type: .screen)
        capture.receive(try CaptureSamples.pcm([0.5, -0.5], planar: true), type: .audio)
        XCTAssertNotNil(capture.latestVideo())
        XCTAssertTrue(RemoteEvent.key(RemoteKey(0x41), down: true, modifiers: 0).send())
        do {
            _ = try await client.sharingInvitation(for: request)
            XCTFail("Issued a ticket before the first picture")
        } catch { XCTAssertEqual(error as? SessionError, .unauthorized) }
        XCTAssertEqual(host.status, .inSession)
        XCTAssertNil(run.sharing())
        switch ending {
        case .disconnect: stream.stop()
        case .failure: complete(DisplayCapture.Failure.permissionDenied)
        case .timeout:
            let limit = ContinuousClock.now + .seconds(12)
            while host.status == .inSession, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertGreaterThanOrEqual(started.duration(to: .now), .seconds(9))
            XCTAssertEqual(host.status, .available)
        }
        try await expectDisconnect(host)
        if ending == .failure { try await termination.expect(ML_ERROR_UNEXPECTED_EARLY_TERMINATION) }
        if ending == .disconnect { XCTAssertFalse(termination.received) }
        stream.stop()
        let stopLimit = ContinuousClock.now + .seconds(2)
        while display.state.withLock({ $0.stops == 0 }), ContinuousClock.now < stopLimit {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(display.state.withLock { $0.stops }, 1)
        XCTAssertEqual(display.state.withLock { $0.pictures }, 0)
        XCTAssertEqual(display.state.withLock { $0.audioPackets }, 0)
        XCTAssertEqual(display.state.withLock { $0.inputDevices }, 0)
        XCTAssertNil(capture.latestVideo())
        var audio = [Float](repeating: .nan, count: 4)
        audio.withUnsafeMutableBufferPointer { capture.drainStereo(into: $0) }
        XCTAssertEqual(audio, [0, 0, 0, 0])
        XCTAssertTrue(run.pairedCertificates().contains(der))
        do {
            _ = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                               height: 720, fps: 60, bitrateKbps: 15_000)
            XCTFail("Reused the interrupted session's authorization")
        } catch let failure as StartupFailure {
            guard failure.cause == .rejected(403) else { throw failure }
        }

        try run.authorize(der, .synthetic, all)
        let next = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                  height: 720, fps: 60, bitrateKbps: 15_000)
        XCTAssertFalse(launch.inputKey == next.inputKey)
        try await receivePictures(next, from: host) {
            let ticket = try await client.sharingInvitation(for: XCTUnwrap(next.sharingRequest))
            let remote = try await SharingSession.connect(ticket, grants: all)
            defer { remote.stop() }
            let local = try XCTUnwrap(run.sharing())
            if ending != .failure { complete(nil) }
            capture.receive(sample, type: .screen)
            capture.receive(try CaptureSamples.video(.blank), type: .screen)
            XCTAssertNil(capture.latestVideo())
            let left = NSPasteboard.withUniqueName(), right = NSPasteboard.withUniqueName()
            defer { left.releaseGlobally(); right.releaseGlobally() }
            let a = SharingPeer(session: local, inbox: SharingInbox(local), board: SharingPasteboard(left))
            let b = SharingPeer(session: remote, inbox: SharingInbox(remote), board: SharingPasteboard(right))
            _ = try await a.copy(to: b, sequence: 1)
            _ = try await b.copy(to: a, sequence: 2)
            try await a.transfer(Data("fresh host".utf8), to: b)
            try await b.transfer(Data("fresh client".utf8), to: a)
            XCTAssertEqual(host.status, .inSession)
            XCTAssertEqual(display.input.count, 0)
            XCTAssertEqual(display.state.withLock { $0.stops }, 1)
        }
        try await expectDisconnect(host)
    }
}
