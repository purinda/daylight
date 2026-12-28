import DaylightHosts
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

extension LoopbackStreamTests {
    func testFileDestinationBelongsOnlyToTheTicketUsedForSharing() async throws {
        let store = IsolatedPairings()
        let (host, run, endpoint, client, peer) = try await pairedHost(sharing: true, store: store)
        defer { host.stop() }
        for field in [nil, "unknown", "macDownloads"] as [String?] {
            let controller = SunshineSessionClient(store: store) { http, path, query, timeout in
                guard path == "/daylight-share" else {
                    return try await http.reply(path, query: query, timeout: timeout)
                }
                let suffix = field.map { "&destination=\($0)" } ?? ""
                let changed = query.replacingOccurrences(of: "&destination=macDownloads", with: suffix)
                return try await http.reply(path, query: changed, timeout: timeout)
            }
            try run.authorize(peer, .synthetic, [.sendFiles])
            let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                        height: 720, fps: 60, bitrateKbps: 15_000)
            try await receivePictures(launch, from: host) {
                let request = try XCTUnwrap(launch.sharingRequest)
                // Retiring a ticket also retires its destination.
                _ = try await client.sharingInvitation(for: request)
                let ticket = try await controller.sharingInvitation(for: request)
                let remote = try await SharingSession.connect(ticket, grants: [.receiveFiles])
                defer { remote.stop() }
                let local = try XCTUnwrap(run.sharing())
                XCTAssertEqual(local.permissions, [.sendFiles])
                XCTAssertEqual(local.destination, field == "macDownloads" ? .macDownloads : nil)
                XCTAssertNil(remote.destination, "The client cannot send files")
            }
            try await expectDisconnect(host)
        }
    }

    func testDesktopStillStreamsWithoutAUsableLaunchIdentifier() async throws {
        let store = IsolatedPairings()
        let (host, run, endpoint, _, peer) = try await pairedHost(sharing: true, store: store)
        defer { host.stop() }
        let pairing = try XCTUnwrap(store.load(run.id))
        let http = SunshineHTTP(endpoint: endpoint, trust: try .init(
            port: Int(run.securePort), identity: pairing.client.identity(), serverDER: pairing.serverDER))
        // Simulate a controller that does not provide Daylight's request
        // correlation. Use its same value on the ticket request as well.
        for value in ["", "1234", String(repeating: "X", count: 32)] {
            let controller = SunshineSessionClient(store: store) { http, path, query, timeout in
                guard path == "/launch" else {
                    return try await http.reply(path, query: query, timeout: timeout)
                }
                let fields = query.split(separator: "&").filter { !$0.hasPrefix("uuid=") }
                let forwarded = fields.joined(separator: "&") + (value.isEmpty ? "" : "&uuid=\(value)")
                return try await http.reply(path, query: forwarded, timeout: timeout)
            }
            let input = RecordingInput()
            let desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
            try run.authorize(peer, desktop, [.sendText, .receiveFiles])
            let launch = try await controller.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                            height: 720, fps: 60, bitrateKbps: 15_000)
            try await receivePictures(launch, from: host) {
                let query = "version=1" + (value.isEmpty ? "" : "&launch=\(value)")
                let body = try await http.request("/daylight-share", query: query)
                XCTAssertThrowsError(try SunshineResponse(body)) {
                    XCTAssertEqual($0 as? SessionError, .unauthorized)
                }
                XCTAssertNil(run.sharing())
                try await input.exercise()
            }
            try await expectDisconnect(host)
            XCTAssertEqual(input.releases, 1)
        }
    }

    func testDelayedSharingRequestCannotCrossResume() async throws {
        try await checkDelayedSharingRequest(resume: true)
    }

    func testDelayedSharingRequestCannotCrossReconnect() async throws {
        try await checkDelayedSharingRequest(resume: false)
    }

    private func checkDelayedSharingRequest(resume: Bool) async throws {
        let store = IsolatedPairings()
        let (host, run, endpoint, client, peer) = try await pairedHost(sharing: true, store: store)
        defer { host.stop() }

        // Pause the old controller after verifying the host but before
        // sending the ticket request. Both streams use the same pairing.
        let verified = expectation(description: "First desktop verified for sharing")
        let (wait, release) = AsyncStream<Void>.makeStream()
        let delayed = SunshineSessionClient(store: store) { http, path, query, timeout in
            if path == "/daylight-share" {
                verified.fulfill()
                for await _ in wait {}
                try Task.checkCancellation()
            }
            return try await http.reply(path, query: query, timeout: timeout)
        }
        func launch() async throws -> StreamLaunch {
            try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                           height: 720, fps: 60, bitrateKbps: 15_000)
        }
        let input = RecordingInput()
        func replace() async throws -> StreamLaunch {
            let desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
            try run.authorize(peer, desktop, [.sendText, .receiveText, .sendFiles, .receiveFiles])
            return try await launch()
        }
        try run.authorize(peer, .synthetic, [.sendText])
        let first = try await launch()
        let termination = LoopbackTermination()
        var pending: Task<SharingInvitation, Error>?
        var replacement: StreamLaunch?
        defer { release.finish(); pending?.cancel() }
        try await receivePictures(first, from: host, termination: termination) {
            let original = try XCTUnwrap(first.sharingRequest)
            pending = Task { try await delayed.sharingInvitation(for: original) }
            await fulfillment(of: [verified], timeout: 3)
            if resume {
                replacement = try await replace()
                try await termination.expect()
            }
        }
        if !resume {
            try await expectDisconnect(host)
            replacement = try await replace()
        }

        let current = try XCTUnwrap(replacement)
        let stale = try XCTUnwrap(pending)
        try await receivePictures(current, from: host) {
            let invitation = try await client.sharingInvitation(for: XCTUnwrap(current.sharingRequest))
            release.finish()
            do {
                _ = try await stale.value
                XCTFail("An old sharing request received a ticket for the replacement desktop")
            } catch let error as SessionError {
                XCTAssertEqual(error, .unauthorized)
            }
            // The refusal must leave the replacement's listener, ticket and
            // local decision intact. Do not request another invitation.
            XCTAssertNil(run.sharing())
            let flags: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
            let remote = try await SharingSession.connect(invitation, grants: flags)
            defer { remote.stop() }
            let local = try XCTUnwrap(run.sharing())
            XCTAssertEqual(local.permissions, flags)
            try await input.exercise()
            try await SharingPeer.exchangeTextAndFiles(local, remote)
            XCTAssertEqual(input.releases, 0)
        }
        try await expectDisconnect(host)
        XCTAssertEqual(input.releases, 1)
    }
}
