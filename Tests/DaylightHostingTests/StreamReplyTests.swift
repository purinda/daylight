import AppKit
import CDaylightHost
import DaylightClipboard
import DaylightHosts
import DaylightStream
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

/// Exercise a real request through the Rust session change. Intercept only
/// successful launch and resume responses at the host's final socket write.
private struct StreamReplies: Sendable {
    enum Action { case deliver, fail, stall, delayCompletion }
    private let actions: OSAllocatedUnfairLock<[Action]>
    private let delayed = OSAllocatedUnfairLock(initialState: [@Sendable (Bool) -> Void]())

    init(_ actions: [Action]) { self.actions = .init(initialState: actions) }

    var write: HostNetwork.Write {
        { connection, data, complete in
            guard data.range(of: Data("<sessionUrl0>".utf8)) != nil else {
                return HostNetwork.write(connection, data, complete)
            }
            switch actions.withLock({ $0.isEmpty ? .deliver : $0.removeFirst() }) {
            case .deliver:
                HostNetwork.write(connection, data, complete)
            case .fail:
                complete(false)
            case .stall:
                break
            case .delayCompletion:
                guard let queue = connection.queue else { return XCTFail("Missing control queue") }
                delayed.withLock { $0.append { delivered in queue.async { complete(delivered) } } }
                HostNetwork.write(connection, data) { success in XCTAssertTrue(success) }
            }
        }
    }

    func failOldestWrite() throws {
        let completion = try XCTUnwrap(delayed.withLock { $0.isEmpty ? nil : $0.removeFirst() })
        completion(false)
    }
}

extension HostNetworkTests {
    private func pair(_ runtime: HostRuntime, replies: StreamReplies) async throws
        -> (HostRun, SunshineSessionClient, HostEndpoint, Data) {
        let run = try await runtime.listen(name: "Studio", streaming: true, sharing: true, write: replies.write)
        let client = SunshineSessionClient(store: IsolatedPairings())
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
        let peer = try XCTUnwrap(run.pairedCertificates().first)
        return (run, client, endpoint, peer)
    }

    func testFailedLaunchReplyReleasesReservation() async throws {
        try await checkReplyFailure(resume: false)
    }

    func testFailedResumeReplyReleasesReservationAndPreviousGrants() async throws {
        try await checkReplyFailure(resume: true)
    }

    func testStalledLaunchReplyReleasesReservationAtRequestDeadline() async throws {
        try await checkReplyFailure(resume: false, stall: true)
    }

    func testLateWriteErrorsCannotRetireAReplacementOrPlayingSession() async throws {
        let replies = StreamReplies([.delayCompletion, .delayCompletion])
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        let (run, client, endpoint, peer) = try await pair(runtime, replies: replies)
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        try run.authorize(peer, .synthetic, [])
        _ = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                           height: 720, fps: 60, bitrateKbps: 15_000)
        let input = RecordingInput()
        try run.authorize(peer, HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open), all)
        let replacement = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                         height: 720, fps: 60, bitrateKbps: 15_000)
        // While the replacement is still waiting for PLAY, report failure
        // of the launch that it superseded. Status reads drain the queue.
        try replies.failOldestWrite()
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
        let active = try await play(replacement)
        defer { active.stop() }
        let ticket = try await client.sharingInvitation(id: run.id, endpoint: endpoint)
        let remote = try await SharingSession.connect(ticket, grants: all)
        defer { remote.stop() }
        let local = try XCTUnwrap(run.sharing())
        try replies.failOldestWrite()
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
        XCTAssertTrue(run.sharing() === local)
        try await input.exercise()
        let origin = NSPasteboard.withUniqueName(), target = NSPasteboard.withUniqueName()
        defer { origin.releaseGlobally(); target.releaseGlobally() }
        let a = SharingPeer(session: local, inbox: SharingInbox(local), board: SharingPasteboard(origin))
        let b = SharingPeer(session: remote, inbox: SharingInbox(remote), board: SharingPasteboard(target))
        _ = try await a.copy(to: b, sequence: 1)
        _ = try await b.copy(to: a, sequence: 2)
        try await a.transfer(Data(repeating: 0x5a, count: 65_537), to: b)
        try await b.transfer(Data(repeating: 0xc3, count: 65_539), to: a)
        XCTAssertEqual(input.releases, 0)
    }

    private func checkReplyFailure(resume: Bool, stall: Bool = false) async throws {
        let failure: StreamReplies.Action = stall ? .stall : .fail
        let replies = StreamReplies(resume ? [.deliver, failure] : [failure])
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        let (run, client, endpoint, peer) = try await pair(runtime, replies: replies)
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        func launch() async throws -> StreamLaunch {
            try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                           height: 720, fps: 60, bitrateKbps: 15_000)
        }
        func connect() async throws -> SharingSession {
            let ticket = try await client.sharingInvitation(id: run.id, endpoint: endpoint)
            return try await SharingSession.connect(ticket, grants: all)
        }
        var stream: StreamSession?
        var previous: SharingSession?
        let input = RecordingInput()
        defer { previous?.stop(); stream?.stop() }
        if resume {
            try run.authorize(peer, HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open), all)
            stream = try await play(launch())
            previous = try await connect()
            XCTAssertEqual(previous?.permissions, all)
            try await input.exercise()
        }
        try run.authorize(peer, .synthetic, all)
        let started = ContinuousClock.now
        do {
            _ = try await launch()
            XCTFail("Received an undeliverable stream reply")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.step, resume ? .resume : .launch)
            XCTAssertEqual(error.attempt, 1)
            XCTAssertTrue(error.cause == .connectionLost || (stall && error.cause == .timedOut), "\(error.cause)")
        }
        let limit = started + .seconds(stall ? 8 : 2)
        while runtime.status == DL_HOST_IN_SESSION, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        if stall { XCTAssertGreaterThanOrEqual(started.duration(to: .now), .seconds(4)) }
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_AVAILABLE))
        XCTAssertNil(run.sharing())
        XCTAssertEqual(input.releases, resume ? 1 : 0)
        if let previous {
            while !previous.permissions.isEmpty, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(previous.permissions.isEmpty)
        }
        stream?.stop()
        stream = nil
        do {
            _ = try await launch()
            XCTFail("Reused approval after failed delivery")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.step, .launch)
            XCTAssertEqual(error.cause, .rejected(403))
        }
        try run.authorize(peer, .synthetic, [.receiveText])
        let fresh = try await play(launch())
        defer { fresh.stop() }
        let current = try await connect()
        defer { current.stop() }
        XCTAssertEqual(current.permissions, [.sendText])
        XCTAssertEqual(run.sharing()?.permissions, [.receiveText])
    }
}
