import AppKit
import DaylightClipboard
import DaylightHosts
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

extension LoopbackStreamTests {
    func testUnsentResumeKeepsDesktopInputSharingAndPendingDecision() async throws {
        try await checkInterruptedResume(loseReply: false)
    }

    func testLostResumeReplyRetiresOldStreamAndExpiresWithoutPlayOrReplay() async throws {
        try await checkInterruptedResume(loseReply: true)
    }

    private func checkInterruptedResume(loseReply: Bool) async throws {
        let store = IsolatedPairings()
        let (host, run, endpoint, client, der) = try await pairedHost(sharing: true, store: store)
        defer { host.stop() }
        let conflict = OccupiedSourcePort(run.port, always: !loseReply)
        let resumes = OSAllocatedUnfairLock(initialState: 0)
        let interrupted = SunshineSessionClient(store: store) { http, path, query, timeout in
            guard path == "/resume" else {
                return try await http.reply(path, query: query, timeout: timeout)
            }
            resumes.withLock { $0 += 1 }
            let reply = try await http.reply(path, query: query, timeout: timeout, connector: conflict.connector)
            // Lose the response after the real host has accepted the request.
            // The caller must treat the outcome as unknown and never replay it.
            if loseReply {
                _ = try SunshineResponse(reply.body).sessionURL(resumed: true)
                throw SessionError.connectionLost
            }
            return reply
        }
        func launch(_ controller: SunshineSessionClient) async throws -> StreamLaunch {
            try await controller.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                               height: 720, fps: 60, bitrateKbps: 15_000)
        }
        func requireGrant(_ step: StartupFailure.Step) async throws {
            do {
                _ = try await launch(client)
                XCTFail("Consumed the same approval twice")
            } catch let error as StartupFailure {
                XCTAssertEqual(error.step, step)
                XCTAssertEqual(error.cause, .rejected(403))
            }
        }
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        let input = RecordingInput()
        try run.authorize(der, HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open), all)
        let initial = try await launch(client)
        let address = try XCTUnwrap(initial.daylightEndpoint)
        let decoder = VideoDecoder()
        let termination = LoopbackTermination()
        var replacement: StreamLaunch?
        try await receivePictures(initial, from: host, decoder: decoder, termination: termination) {
            let ticket = try await client.sharingInvitation(id: run.id, endpoint: address)
            let remote = try await SharingSession.connect(ticket, grants: all)
            defer { remote.stop() }
            let local = try XCTUnwrap(run.sharing())
            let origin = NSPasteboard.withUniqueName(), target = NSPasteboard.withUniqueName()
            defer { origin.releaseGlobally(); target.releaseGlobally() }
            let a = SharingPeer(session: local, inbox: SharingInbox(local), board: SharingPasteboard(origin))
            let b = SharingPeer(session: remote, inbox: SharingInbox(remote), board: SharingPasteboard(target))
            _ = try await a.copy(to: b, sequence: 1)
            try await input.exercise()
            try run.authorize(der, .synthetic, [.sendText])
            do {
                _ = try await launch(interrupted)
                XCTFail("Reported a successful interrupted resume")
            } catch let error as StartupFailure {
                XCTAssertEqual(error.step, .resume)
                XCTAssertEqual(error.attempt, 1)
                XCTAssertEqual(error.cause, loseReply ? .connectionLost : .network(.EADDRINUSE))
            }
            XCTAssertEqual(resumes.withLock { $0 }, 1)
            XCTAssertEqual(conflict.attempts, 2)
            if !loseReply {
                // A port conflict cannot consume the authorization or change
                // the existing session. Check both directions before retrying.
                XCTAssertFalse(termination.received)
                XCTAssertTrue(run.sharing() === local)
                XCTAssertEqual(input.releases, 0)
                let frame = try XCTUnwrap(decoder.latest?.number)
                _ = try await input.measureMove(74)
                _ = try await b.copy(to: a, sequence: 2)
                _ = try await a.copy(to: b, sequence: 3)
                try await a.transfer(Data(repeating: 0x7e, count: 65_537), to: b)
                try await b.transfer(Data(repeating: 0x39, count: 65_539), to: a)
                let limit = ContinuousClock.now + .seconds(2)
                while (decoder.latest?.number ?? 0) < frame + 3, ContinuousClock.now < limit {
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(decoder.latest?.number), frame + 3)
                replacement = try await launch(client)
            }
            try await termination.expect()
            XCTAssertEqual(input.releases, 1)
            XCTAssertNil(run.sharing())
            XCTAssertTrue(local.permissions.isEmpty)
            let deadline = ContinuousClock.now + .seconds(3)
            while !remote.permissions.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(remote.permissions.isEmpty)
            XCTAssertThrowsError(try remote.sendClipboard(from: b.board))
            do {
                _ = try await client.sharingInvitation(id: run.id, endpoint: address)
                XCTFail("Shared a desktop before PLAY")
            } catch let error as SessionError { XCTAssertEqual(error, .unauthorized) }
            try await requireGrant(.resume)
        }

        if loseReply {
            // The host believes the reply was delivered. With no RTSP PLAY,
            // its original 20-second lease must expire without client help.
            let deadline = ContinuousClock.now + .seconds(23)
            while host.status == .inSession, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(host.status, .available)
            try await requireGrant(.launch)
            try run.authorize(der, .synthetic, [.sendText])
            replacement = try await launch(client)
        }
        let fresh = try XCTUnwrap(replacement)
        try await receivePictures(fresh, from: host) {
            let invitation = try await client.sharingInvitation(id: run.id, endpoint: address)
            let remote = try await SharingSession.connect(invitation, grants: all)
            defer { remote.stop() }
            XCTAssertEqual(remote.permissions, [.receiveText])
            XCTAssertEqual(run.sharing()?.permissions, [.sendText])
        }
        try await expectDisconnect(host)
        XCTAssertEqual(input.releases, 1)
    }
}
