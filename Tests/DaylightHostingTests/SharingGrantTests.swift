import AppKit
import CDaylightHost
import DaylightClipboard
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

extension HostNetworkTests {
    func testSharingWaitsForGrantWriteBeforeExposingTheSession() async throws {
        try await checkSharingGrant(.confirmed)
    }

    func testStalledSharingGrantExpiresWithoutStoppingDesktopOrRestoringApproval() async throws {
        try await checkSharingGrant(.timeout)
    }

    func testLateSharingGrantCannotReplaceAResumedSession() async throws {
        try await checkSharingGrant(.resume)
    }

    func testFailedSharingGrantLeavesOnlyTheDesktopActive() async throws {
        try await checkSharingGrant(.failure)
    }

    private enum GrantOutcome { case confirmed, timeout, resume, failure }

    private func checkSharingGrant(_ outcome: GrantOutcome) async throws {
        let replies = StreamReplies([outcome == .failure ? .fail : .delayCompletion], target: .sharingGrant)
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        let (run, client, endpoint, peer) = try await pair(runtime, replies: replies)
        let input = RecordingInput()
        let desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
        let grants: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        func launch(_ source: HostDesktop) async throws -> StreamLaunch {
            try run.authorize(peer, source, grants)
            return try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                  height: 720, fps: 60, bitrateKbps: 15_000)
        }
        func connect() async throws -> SharingSession {
            let ticket = try await client.sharingInvitation(id: run.id, endpoint: endpoint)
            return try await SharingSession.connect(ticket, grants: grants)
        }
        func expectSpent() async throws {
            do {
                _ = try await client.sharingInvitation(id: run.id, endpoint: endpoint)
                XCTFail("Reissued an invitation after binding the stream")
            } catch let error as SessionError { XCTAssertEqual(error, .unauthorized) }
        }
        let stream = try await play(launch(desktop))
        defer { stream.stop() }
        let started = ContinuousClock.now
        if outcome == .failure {
            do {
                let unexpected = try await connect()
                unexpected.stop()
                XCTFail("Established sharing after the grant write failed")
            } catch let error as SharingFailure { XCTAssertEqual(error, .denied) }
            XCTAssertNil(run.sharing())
            try await expectSpent()
            try await input.exercise()
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
            return
        }

        // The real client got the grant. Delay only the host's write
        // completion. Its pipe still has an outstanding send operation.
        let remote = try await connect()
        defer { remote.stop() }
        XCTAssertEqual(remote.permissions, grants)
        XCTAssertEqual(replies.pendingWrites, 1)
        XCTAssertNil(run.sharing())
        try await expectSpent()
        try await input.exercise()
        XCTAssertEqual(input.releases, 0)

        if outcome == .confirmed {
            // The client can already send a copy. It must arrive exactly
            // once after the host takes ownership of the write slot.
            let left = NSPasteboard.withUniqueName(), right = NSPasteboard.withUniqueName()
            defer { left.releaseGlobally(); right.releaseGlobally() }
            let sender = SharingPeer(session: remote, inbox: SharingInbox(remote), board: SharingPasteboard(right))
            let text = "First copy 🌅"
            _ = try sender.board.write(text, ifUnchanged: sender.board.changeCount)
            try remote.sendClipboard(from: sender.board)
            try replies.completeOldestWrite(delivered: true)
            let local = try XCTUnwrap(run.sharing())
            let receiver = SharingPeer(session: local, inbox: SharingInbox(local), board: SharingPasteboard(left))
            let copy = try await receiver.inbox.takeText(text)
            try local.applyClipboard(copy, to: receiver.board, ifUnchanged: receiver.board.changeCount)
            XCTAssertEqual(try receiver.board.read().1, text)
            _ = try await receiver.copy(to: sender, sequence: 2)
            _ = try await sender.copy(to: receiver, sequence: 3)
            try await sender.transfer(Data(repeating: 0x41, count: 524_289), to: receiver)
            try await receiver.transfer(Data(repeating: 0x52, count: 524_291), to: sender)
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
        } else if outcome == .resume {
            let replacement = try await launch(.synthetic)
            stream.stop()
            let fresh = try await play(replacement)
            defer { fresh.stop() }
            XCTAssertEqual(input.releases, 1)
            let current = try await connect()
            defer { current.stop() }
            let local = try XCTUnwrap(run.sharing())
            try replies.completeOldestWrite(delivered: true)
            XCTAssertTrue(run.sharing() === local)
            let deadline = ContinuousClock.now + .seconds(2)
            while !remote.permissions.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(remote.permissions.isEmpty)
            try await SharingPeer.exchangeTextAndFiles(local, current)
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
        } else {
            let deadline = started + .seconds(7)
            while !remote.permissions.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThanOrEqual(started.duration(to: .now), .seconds(4))
            XCTAssertTrue(remote.permissions.isEmpty)
            try replies.completeOldestWrite(delivered: true)
            XCTAssertNil(run.sharing())
            try await expectSpent()
            try await input.exercise()
            XCTAssertEqual(input.releases, 0)
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
        }
    }
}
