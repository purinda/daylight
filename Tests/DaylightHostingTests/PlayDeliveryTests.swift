import CDaylightHost
import CMoonlight
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing
@testable import DaylightStream

extension HostNetworkTests {
    func testFailedPlayReplyReleasesBeforeMediaTimeout() async throws {
        try await checkMissingPlayReply(.fail)
    }

    func testLostPlayReplyExpiresWithoutCaptureInputOrSharing() async throws {
        try await checkMissingPlayReply(.loseAfterWrite)
    }

    private func checkMissingPlayReply(_ action: StreamReplies.Action) async throws {
        let replies = StreamReplies([action], target: .rtsp(7))
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        let (run, client, endpoint, peer) = try await pair(runtime, replies: replies)
        func launch() async throws -> StreamLaunch {
            try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                           height: 720, fps: 60, bitrateKbps: 15_000)
        }
        let desktop = HostDesktop(input: { _, _ in
            XCTFail("Enabled input without authenticated media")
            return nil
        }) { _, _, _, _ in
            XCTFail("Opened capture without authenticated media")
            throw CancellationError()
        }
        try run.authorize(peer, desktop, [.sendText, .receiveText, .sendFiles, .receiveFiles])
        let interrupted = try await launch()
        let started = ContinuousClock.now
        let stream = StreamSession()
        defer { stream.stop() }
        do {
            try await stream.startLoopback(interrupted) { _, _ in
                XCTFail("Video arrived despite a missing PLAY reply")
                return false
            }
            XCTFail("Client started without receiving the PLAY reply")
        } catch StreamError.connection(let stage, _) {
            XCTAssertEqual(stage, Int32(STAGE_RTSP_HANDSHAKE))
        }
        let unknown = action == .loseAfterWrite
        if unknown { XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION)) }
        do {
            _ = try await client.sharingInvitation(for: XCTUnwrap(interrupted.sharingRequest))
            XCTFail("Issued sharing ticket before streaming")
        } catch { XCTAssertEqual(error as? SessionError, .unauthorized) }
        let deadline = started + .seconds(unknown ? 13 : 2)
        while runtime.status == DL_HOST_IN_SESSION, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if unknown { XCTAssertGreaterThanOrEqual(started.duration(to: .now), .seconds(9)) }
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_AVAILABLE))
        XCTAssertNil(run.sharing())
        do {
            _ = try await launch()
            XCTFail("Accepted a spent approval")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.step, .launch)
            XCTAssertEqual(error.cause, .rejected(403))
        }
        try run.authorize(peer, .synthetic, [.sendText])
        let next = try await launch()
        let fresh = try await play(next)
        defer { fresh.stop() }
        let ticket = try await client.sharingInvitation(for: XCTUnwrap(next.sharingRequest))
        let remote = try await SharingSession.connect(ticket, grants: [.receiveText])
        defer { remote.stop() }
        XCTAssertEqual(run.sharing()?.permissions, [.sendText])
    }

    func testLatePlayReplyFailureAfterMediaAuthenticationKeepsSession() async throws {
        let replies = StreamReplies([.delayCompletion], target: .rtsp(7))
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        let (run, client, endpoint, peer) = try await pair(runtime, replies: replies)
        let input = RecordingInput()
        let desktop = HostDesktop(input: { _, _ in input }) { width, height, fps, failed in
            // Authenticated control and both probes have arrived. The host
            // has not yet started the synthetic source or sent a picture.
            try replies.failOldestWrite()
            return try HostDesktop.synthetic.open(width, height, fps, failed)
        }
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        try run.authorize(peer, desktop, all)
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let stream = try await play(launch)
        defer { stream.stop() }
        XCTAssertEqual(replies.pendingWrites, 0)
        let ticket = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
        let remote = try await SharingSession.connect(ticket, grants: all)
        defer { remote.stop() }
        let local = try XCTUnwrap(run.sharing())
        try await input.exercise()
        try await SharingPeer.exchangeTextAndFiles(local, remote)
        XCTAssertEqual(input.releases, 0)
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
    }
}
