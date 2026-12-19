import CDaylightHost
import CMoonlight
import DaylightHosts
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing
@testable import DaylightStream

/// Exercise a real request through the Rust session change. Intercept only
/// successful stream announcements, one encrypted RTSP step or the initial
/// sharing grant. Regular sharing data always uses the real transport.
struct StreamReplies: Sendable {
    enum Action { case deliver, fail, stall, delayCompletion, loseAfterWrite }
    enum Target { case announcement, rtsp(UInt8), sharingGrant }
    private let actions: OSAllocatedUnfairLock<[Action]>
    private let delayed = OSAllocatedUnfairLock(initialState: [@Sendable (Bool) -> Void]())

    private let target: Target
    private let failHTTPAt: UInt8?

    init(_ actions: [Action], target: Target = .announcement, failHTTPAt: UInt8? = nil) {
        self.actions = .init(initialState: actions)
        self.target = target
        self.failHTTPAt = failHTTPAt
    }

    var pendingWrites: Int { delayed.withLock { $0.count } }
    var remainingActions: Int { actions.withLock { $0.count } }

    private func isRTSP(_ data: Data, step: UInt8) -> Bool {
        data.first == 0x80 && data.dropFirst(4).prefix(4) == Data([0, 0, 0, step])
    }

    private func matches(_ data: Data) -> Bool {
        switch target {
        case .rtsp(let step): isRTSP(data, step: step)
        case .sharingGrant: data.count == 6 && data.starts(with: [0, 0, 0, 2, 1])
        case .announcement: data.range(of: Data("<sessionUrl0>".utf8)) != nil
        }
    }

    var write: HostNetwork.Write {
        { connection, data, complete in
            if let failHTTPAt, isRTSP(data, step: failHTTPAt) {
                // The host authenticated this step. Queue the earlier HTTP
                // failure before delivering this reply to the real client.
                do { try failOldestWrite() }
                catch { XCTFail("Missing launch completion") }
            }
            guard matches(data) else {
                return HostNetwork.write(connection, data, complete)
            }
            switch actions.withLock({ $0.isEmpty ? .deliver : $0.removeFirst() }) {
            case .deliver:
                HostNetwork.write(connection, data, complete)
            case .fail:
                complete(false)
            case .stall:
                break
            case .loseAfterWrite:
                // The sender sees success but the client receives no bytes.
                complete(true)
            case .delayCompletion:
                guard let queue = connection.queue else { return XCTFail("Missing control queue") }
                delayed.withLock { $0.append { delivered in queue.async { complete(delivered) } } }
                HostNetwork.write(connection, data) { success in
                    XCTAssertTrue(success)
                    // Moonlight reads RTSP until EOF on each connection.
                    if case .rtsp = target { connection.cancel() }
                }
            }
        }
    }

    func failOldestWrite() throws {
        try completeOldestWrite(delivered: false)
    }

    func completeOldestWrite(delivered: Bool) throws {
        let completion = try XCTUnwrap(delayed.withLock { $0.isEmpty ? nil : $0.removeFirst() })
        completion(delivered)
    }
}

extension HostNetworkTests {
    func pair(_ runtime: HostRuntime, replies: StreamReplies) async throws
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

    func testFailedRTSPRepliesBeforePlayReleaseTheDesktopForFreshApproval() async throws {
        // OPTIONS and ANNOUNCE bound the pre-PLAY part of the handshake.
        for step: UInt8 in [1, 6] {
            let replies = StreamReplies([.fail], target: .rtsp(step))
            let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
            defer { runtime.stop() }
            let (run, client, endpoint, peer) = try await pair(runtime, replies: replies)
            func launch() async throws -> StreamLaunch {
                try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                               height: 720, fps: 60, bitrateKbps: 15_000)
            }
            try run.authorize(peer, .synthetic, [.sendText, .sendFiles])
            let interrupted = try await launch()
            let stream = StreamSession()
            defer { stream.stop() }
            do {
                try await stream.startLoopback(interrupted) { _, _ in
                    XCTFail("Delivered pictures without PLAY")
                    return false
                }
                XCTFail("Started after an incomplete handshake")
            } catch StreamError.connection(let stage, _) {
                XCTAssertEqual(stage, Int32(STAGE_RTSP_HANDSHAKE))
            }
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_AVAILABLE))
            XCTAssertNil(run.sharing())
            do {
                _ = try await launch()
                XCTFail("Reused approval after RTSP failure")
            } catch let error as StartupFailure {
                XCTAssertEqual(error.step, .launch)
                XCTAssertEqual(error.cause, .rejected(403))
            }
            try run.authorize(peer, .synthetic, [.receiveText])
            let next = try await launch()
            let fresh = try await play(next)
            defer { fresh.stop() }
            let ticket = try await client.sharingInvitation(for: XCTUnwrap(next.sharingRequest))
            let remote = try await SharingSession.connect(ticket, grants: [.sendText])
            defer { remote.stop() }
            XCTAssertEqual(run.sharing()?.permissions, [.receiveText])
        }
    }

    func testLateWriteErrorsCannotRetireAReplacementOrPlayingSession() async throws {
        try await checkLateHTTPFailure(resume: true, duringSetup: nil)
    }

    func testLateLaunchErrorAfterOptionsKeepsNegotiating() async throws {
        try await checkLateHTTPFailure(resume: false, duringSetup: 1)
    }

    func testLateResumeErrorAfterAnnounceKeepsNegotiating() async throws {
        try await checkLateHTTPFailure(resume: true, duringSetup: 6)
    }

    private func checkLateHTTPFailure(resume: Bool, duringSetup step: UInt8?) async throws {
        let replies = StreamReplies(resume ? [.delayCompletion, .delayCompletion] : [.delayCompletion],
                                    failHTTPAt: step)
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        let (run, client, endpoint, peer) = try await pair(runtime, replies: replies)
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        if resume {
            try run.authorize(peer, .synthetic, [])
            _ = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                               height: 720, fps: 60, bitrateKbps: 15_000)
        }
        let input = RecordingInput()
        try run.authorize(peer, HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open), all)
        let replacement = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                         height: 720, fps: 60, bitrateKbps: 15_000)
        // While the replacement is still waiting for PLAY, report failure
        // of the launch that it superseded. Status reads drain the queue.
        if resume { try replies.failOldestWrite() }
        XCTAssertEqual(replies.pendingWrites, 1)
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
        let active = try await play(replacement)
        defer { active.stop() }
        let ticket = try await client.sharingInvitation(for: XCTUnwrap(replacement.sharingRequest))
        let remote = try await SharingSession.connect(ticket, grants: all)
        defer { remote.stop() }
        let local = try XCTUnwrap(run.sharing())
        if step == nil { try replies.failOldestWrite() }
        XCTAssertEqual(replies.pendingWrites, 0)
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
        XCTAssertTrue(run.sharing() === local)
        try await input.exercise()
        try await SharingPeer.exchangeTextAndFiles(local, remote)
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
        func connect(_ launch: StreamLaunch) async throws -> SharingSession {
            let ticket = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            return try await SharingSession.connect(ticket, grants: all)
        }
        var stream: StreamSession?
        var previous: SharingSession?
        let input = RecordingInput()
        defer { previous?.stop(); stream?.stop() }
        if resume {
            try run.authorize(peer, HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open), all)
            let initial = try await launch()
            stream = try await play(initial)
            previous = try await connect(initial)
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
        let next = try await launch()
        let fresh = try await play(next)
        defer { fresh.stop() }
        let current = try await connect(next)
        defer { current.stop() }
        XCTAssertEqual(current.permissions, [.sendText])
        XCTAssertEqual(run.sharing()?.permissions, [.receiveText])
    }
}
