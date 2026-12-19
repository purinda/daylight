import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

extension LoopbackStreamTests {
    func testOperatorCanCancelStopSharingAndEndWithoutUnpairing() async throws {
        let (host, run, endpoint, client, peer) = try await pairedHost(sharing: true)
        defer { host.stop() }
        let grants: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        try run.authorize(peer, .synthetic, grants)
        let first = await run.activity()
        let old = try XCTUnwrap(first?.session)
        guard case .approved = old.phase else { return XCTFail("Expected approval") }
        XCTAssertNil(old.address)
        run.endSession(old.id)
        let cancelled = await run.activity()
        XCTAssertNil(cancelled?.session)
        XCTAssertEqual(cancelled?.certificates, [peer])

        try run.authorize(peer, .synthetic, grants)
        run.endSession(old.id)
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let prepared = await run.activity()
        let current = try XCTUnwrap(prepared?.session)
        XCTAssertNotEqual(current.id, old.id)
        XCTAssertEqual(current.phase, .starting)
        XCTAssertEqual(current.peer, peer)
        XCTAssertEqual(current.address, "127.0.0.1")
        let termination = LoopbackTermination()
        try await receivePictures(launch, from: host, termination: termination) {
            let invitation = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            let remote = try await SharingSession.connect(invitation, grants: grants)
            defer { remote.stop() }
            run.stopSharing(old.id)
            run.endSession(old.id)
            let connected = await run.activity()
            XCTAssertEqual(connected?.session?.phase, .streaming(width: 1280, height: 720, fps: 60))
            let local = try XCTUnwrap(connected?.sharing)
            try await SharingPeer.exchangeTextAndFiles(local, remote)
            run.stopSharing(current.id)
            let videoOnly = await run.activity()
            XCTAssertNil(videoOnly?.sharing)
            XCTAssertTrue(local.permissions.isEmpty)
            XCTAssertEqual(videoOnly?.session, connected?.session)
            XCTAssertEqual(host.status, .inSession)
            run.endSession(current.id)
            try await termination.expect()
        }
        let ended = await run.activity()
        XCTAssertNil(ended?.session)
        XCTAssertEqual(ended?.certificates, [peer])
        XCTAssertEqual(host.status, .available)
        host.stop()
        let stopped = await run.activity()
        XCTAssertNil(stopped)
    }
}
