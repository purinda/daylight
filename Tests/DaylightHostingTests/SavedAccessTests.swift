import DaylightHosts
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class SavedAccessTests: LoopbackTestCase {
    private let settings = HostRuntime.SavedHosting(inputReady: true) { _ in .synthetic }

    private func start(_ host: EmbeddedHost) async throws -> HostRun {
        try await host.start(name: "Studio", on: .loopback, streaming: true, sharing: true, savedHosting: settings)
    }

    private func pair(_ run: HostRun) async throws -> (SunshineSessionClient, Data) {
        let store = IsolatedPairings()
        let client = SunshineSessionClient(store: store)
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
        let der = try ClientCredentials.certificateDER(XCTUnwrap(store.load(run.id)).client.certificate)
        return (client, der)
    }

    private func launch(_ client: SunshineSessionClient, _ run: HostRun) async throws {
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        _ = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                           height: 720, fps: 60, bitrateKbps: 15_000)
    }

    private func activity(_ run: HostRun) async throws -> HostActivity {
        let response = await run.activity()
        return try XCTUnwrap(response)
    }

    func testSameIPDifferentClientsReconnectAfterRestartOnlyWithTheirOwnSavedRights() async throws {
        let storage = MemoryHostIdentityStorage()
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(), store: HostIdentityStore(storage: storage)))
        defer { host.stop() }
        let run = try await start(host)
        let (first, a) = try await pair(run)
        let (second, b) = try await pair(run)
        let paired = try await activity(run)
        XCTAssertEqual(paired.devices.permissions, [a: .all, b: .all])
        XCTAssertThrowsError(try run.authorize(b, .synthetic, []))
        try await launch(first, run)
        let connected = try await activity(run)
        let initial = try XCTUnwrap(connected.session)
        XCTAssertEqual(initial.peer, a)
        do {
            try await launch(second, run)
            XCTFail("A second paired controller displaced the current stream")
        } catch is StartupFailure {}
        let limited = try run.updateAccess([a: .all, b: .review], paired.devices)
        let stillConnected = try await activity(run)
        XCTAssertEqual(stillConnected.session, initial)
        XCTAssertThrowsError(try run.updateAccess([a: .all, b: .all], paired.devices))
        run.endSession(initial.id)
        try await launch(first, run)
        let resumed = try await activity(run)
        XCTAssertNotEqual(resumed.session?.id, initial.id)
        run.endSession(initial.id)
        XCTAssertEqual(host.status, .inSession)
        host.stop()

        let next = try await start(host)
        XCTAssertEqual(next.id, run.id)
        XCTAssertThrowsError(try run.updateAccess([a: .all, b: .all], limited))
        do {
            try await launch(second, next)
            XCTFail("A blocked, paired controller streamed after restart")
        } catch is StartupFailure {}
        let blocked = try await activity(next)
        XCTAssertNil(blocked.session)
        XCTAssertNotNil(blocked.blockedAttempt)
        try await launch(first, next)
        let changed = try next.updateAccess([a: .review, b: .all], limited)
        XCTAssertEqual(host.status, .available)
        try await launch(second, next)
        let other = try await activity(next)
        XCTAssertEqual(other.session?.peer, b)
        try next.revoke(b)
        XCTAssertEqual(host.status, .available)
        XCTAssertThrowsError(try next.updateAccess([a: .all, b: .all], changed))
        let final = try await activity(next)
        XCTAssertEqual(final.devices.permissions, [a: .review])
    }

    func testFailedSaveStopsLiveAccessAndCannotClaimPersistence() async throws {
        let storage = MemoryHostIdentityStorage()
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(), store: HostIdentityStore(storage: storage)))
        defer { host.stop() }
        let run = try await start(host)
        let (client, peer) = try await pair(run)
        try await launch(client, run)
        let state = try await activity(run)
        storage.fail(.replace)
        XCTAssertThrowsError(try run.updateAccess([peer: .review], state.devices))
        XCTAssertEqual(host.status, .stopped)
        storage.fail(nil)
        XCTAssertEqual(try HostIdentityStore(storage: storage).accessList(), state.devices)
    }

    func testLaunchAndResumeTellTheClientWhenToLeaveInputOnThisMac() async throws {
        let storage = MemoryHostIdentityStorage()
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(), store: HostIdentityStore(storage: storage)))
        defer { host.stop() }
        let run = try await start(host)
        let store = IsolatedPairings()
        let client = SunshineSessionClient(store: store)
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
        let peer = try XCTUnwrap(run.pairedCertificates().first)
        for enabled in [true, false] {
            let status = try await activity(run)
            var access = HostAccess.all
            access.input = enabled
            _ = try run.updateAccess([peer: access], status.devices)
            for command in ["/launch", "/resume"] {
                let controller = SunshineSessionClient(store: store) { http, path, query, timeout in
                    let reply = try await http.reply(path, query: query, timeout: timeout)
                    if path == "/launch" || path == "/resume" {
                        XCTAssertEqual(path, command)
                        let fields = try SunshineResponse(reply.body).fields
                        XCTAssertEqual(fields["DaylightInput"], enabled ? "1" : "0")
                    }
                    return reply
                }
                try await launch(controller, run)
            }
        }
    }
}
