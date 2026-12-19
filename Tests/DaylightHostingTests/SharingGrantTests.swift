import AppKit
import CDaylightHost
import DaylightClipboard
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

extension HostNetworkTests {
    func testClientCancellationBeforeAndAfterSharingTicketSubmission() async throws {
        let replies = StreamReplies([.stall], target: .sharingGrant)
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        let (run, client, endpoint, peer) = try await pair(runtime, replies: replies)
        let input = RecordingInput()
        let desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
        try run.authorize(peer, desktop, [.sendText, .receiveFiles])
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let stream = try await play(launch)
        defer { stream.stop() }
        let ticket = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
        func attempt() -> Task<SharingSession, Error> {
            Task { @MainActor in
                try await SharingSession.connect(ticket, grants: [.receiveText, .sendFiles])
            }
        }
        func expectCancellation(_ task: Task<SharingSession, Error>) async throws {
            do {
                let unexpected = try await task.value
                unexpected.stop()
                XCTFail("Returned a cancelled sharing session")
            } catch is CancellationError {}
        }
        // Cancel synchronously on the main actor, before the first attempt
        // can open a socket. The same invitation must remain usable.
        let unused = attempt()
        unused.cancel()
        try await expectCancellation(unused)
        XCTAssertEqual(replies.remainingActions, 1)
        let pending = attempt()
        defer { pending.cancel() }
        let deadline = ContinuousClock.now + .seconds(2)
        while replies.remainingActions > 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(replies.remainingActions, 0)
        let started = ContinuousClock.now
        pending.cancel()
        try await expectCancellation(pending)
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
        XCTAssertNil(run.sharing())
        do {
            _ = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            XCTFail("Cancellation restored a spent sharing decision")
        } catch let error as SessionError { XCTAssertEqual(error, .unauthorized) }
        try await input.exercise()
        XCTAssertEqual(input.releases, 0)
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
    }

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
        func connect(_ launch: StreamLaunch) async throws -> SharingSession {
            let ticket = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            return try await SharingSession.connect(ticket, grants: grants)
        }
        func expectSpent(_ launch: StreamLaunch) async throws {
            do {
                _ = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
                XCTFail("Reissued an invitation after binding the stream")
            } catch let error as SessionError { XCTAssertEqual(error, .unauthorized) }
        }
        let initial = try await launch(desktop)
        let stream = try await play(initial)
        defer { stream.stop() }
        let started = ContinuousClock.now
        if outcome == .failure {
            do {
                let unexpected = try await connect(initial)
                unexpected.stop()
                XCTFail("Established sharing after the grant write failed")
            } catch let error as SharingFailure { XCTAssertEqual(error, .denied) }
            XCTAssertNil(run.sharing())
            try await expectSpent(initial)
            try await input.exercise()
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
            return
        }

        // The real client got the grant. Delay only the host's write
        // completion. Its pipe still has an outstanding send operation.
        let remote = try await connect(initial)
        defer { remote.stop() }
        XCTAssertEqual(remote.permissions, grants)
        XCTAssertEqual(replies.pendingWrites, 1)
        XCTAssertNil(run.sharing())
        try await expectSpent(initial)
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
            let current = try await connect(replacement)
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
            try await expectSpent(initial)
            try await input.exercise()
            XCTAssertEqual(input.releases, 0)
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
        }
    }
}
