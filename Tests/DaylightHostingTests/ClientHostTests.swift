import AppKit
import DaylightHosts
import Foundation
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

/// Runs the production Daylight client, including the Moonlight pairing
/// library and certificate pinning, against the in-process host.
@MainActor
final class ClientHostTests: LoopbackTestCase {
    func testDiscoveryPairLaunchResumeCancelAndRevocation() async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter()))
        let run = try await host.startLoopback(name: "Studio & Lab", streaming: true)
        let streamPort = try XCTUnwrap(run.streamPort)
        defer { host.stop() }
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        let advertised = try await SunshineClient().serverInfo(at: endpoint)
        XCTAssertEqual(UUID(uuidString: advertised.id), run.id)
        XCTAssertEqual(advertised.name, "Studio & Lab")
        let anonymous = SunshineHTTP(endpoint: endpoint, trust: nil)
        let denied = try await anonymous.request("/applist", query: "uniqueid=anything")
        XCTAssertThrowsError(try SunshineResponse(denied)) { error in
            XCTAssertEqual(error as? SessionError, .unauthorized)
        }
        let store = IsolatedPairings()
        let client = SunshineSessionClient(store: store)
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local PIN approval failed") }
        }
        let paired = try XCTUnwrap(store.load(run.id))
        let der = try ClientCredentials.certificateDER(paired.client.certificate)
        let authenticated = SunshineHTTP(endpoint: endpoint, trust: try .init(
            port: Int(run.securePort), identity: paired.client.identity(), serverDER: paired.serverDER))
        func launch() async throws -> StreamLaunch {
            try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280, height: 720,
                                           fps: 60, bitrateKbps: 15_000)
        }
        XCTAssertThrowsError(try run.authorize(der, .synthetic, [.sendText]))
        try run.authorize(der, .synthetic, [])
        let first = try await launch()
        XCTAssertEqual(host.status, .inSession)
        XCTAssertEqual(first.sessionURL, "rtspenc://127.0.0.1:\(streamPort)")
        XCTAssertEqual(first.codecSupport, 1)
        do {
            _ = try await launch()
            XCTFail("Reused an authorization on resume")
        } catch let failure as StartupFailure {
            XCTAssertEqual(failure.cause, .rejected(403))
        }
        XCTAssertEqual(host.status, .inSession)
        try run.authorize(der, .synthetic, [])
        let resumed = try await launch()
        XCTAssertEqual(resumed.sessionURL, first.sessionURL)
        XCTAssertFalse(first.inputKey == resumed.inputKey)
        let cancel = try await authenticated.request("/cancel", query: "uniqueid=" + paired.client.uniqueID)
        XCTAssertEqual(try SunshineResponse(cancel).fields["cancel"], "1")
        XCTAssertEqual(host.status, .available)
        try run.authorize(der, .synthetic, [])
        _ = try await launch()
        try run.revoke(der)
        XCTAssertThrowsError(try run.authorize(der, .synthetic, []))
        XCTAssertEqual(host.status, .available)
        do {
            _ = try await launch()
            XCTFail("Revoked client could launch")
        } catch {
            XCTAssertEqual(host.status, .available)
        }
    }

    func testWrongPINDoesNotGrantAccessAndMissingMediaFailsClosed() async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter()))
        let run = try await host.startLoopback(name: "Mac")
        defer { host.stop() }
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        let store = IsolatedPairings()
        let client = SunshineSessionClient(store: store)
        do {
            try await client.pair(id: run.id, endpoint: endpoint) { pin in
                do { try run.approve(pin == "0000" ? "0001" : "0000") }
                catch { XCTFail("PIN setup failed") }
            }
            XCTFail("An incorrect PIN paired")
        } catch {
            XCTAssertEqual(error as? SessionError, .wrongPIN)
            XCTAssertNil(store.load(run.id))
        }
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local PIN approval failed") }
        }
        do {
            _ = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280, height: 720,
                                               fps: 60, bitrateKbps: 15_000)
            XCTFail("Launch succeeded without a media adapter")
        } catch let failure as StartupFailure {
            XCTAssertEqual(failure.step, .launch)
            XCTAssertEqual(failure.cause, .rejected(503))
        }
        XCTAssertEqual(host.status, .available)
    }

    func testSleepAndStartFailureLeaveNoLiveServerOrApproval() async throws {
        let workspace = NotificationCenter()
        let host = try XCTUnwrap(EmbeddedHost(workspace: workspace))
        do {
            _ = try await host.startLoopback(name: "invalid\nname")
            XCTFail("Accepted invalid name")
        } catch {
            XCTAssertEqual(host.status, .stopped)
        }
        let old = try await host.startLoopback(name: "Mac")
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(host.status, .stopped)
        XCTAssertThrowsError(try old.approve("0000"))
        let current = try await host.startLoopback(name: "Mac")
        defer { host.stop() }
        XCTAssertThrowsError(try old.approve("0000"))
        XCTAssertNotEqual(current.id, old.id)
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(current.port))
        let info = try await SunshineClient().serverInfo(at: endpoint)
        XCTAssertEqual(UUID(uuidString: info.id), current.id)
    }
}

extension LoopbackStreamTests {
    func testRejectedCancelPreservesApprovalAndLiveDesktop() async throws {
        let store = IsolatedPairings(), otherStore = IsolatedPairings()
        let (host, run, endpoint, client, der) = try await pairedHost(sharing: true, store: store)
        defer { host.stop() }
        let other = SunshineSessionClient(store: otherStore)
        try await other.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
        let owner = try XCTUnwrap(store.load(run.id))
        let visitor = try XCTUnwrap(otherStore.load(run.id))
        XCTAssertEqual(run.pairedCertificates().count, 2)
        func cancel(_ pairing: Pairing?) async throws -> Data {
            let trust = try pairing.map {
                SunshineHTTP.Trust(port: Int(run.securePort), identity: try $0.client.identity(),
                                  serverDER: $0.serverDER)
            }
            // A matching query parameter cannot stand in for the owner's certificate.
            return try await SunshineHTTP(endpoint: endpoint, trust: trust)
                .request("/cancel", query: "uniqueid=" + owner.client.uniqueID)
        }
        func launch() async throws -> StreamLaunch {
            try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                           height: 720, fps: 60, bitrateKbps: 15_000)
        }
        let grants: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        let input = RecordingInput()
        let desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
        try run.authorize(der, desktop, grants)
        let anonymous = try await cancel(nil)
        XCTAssertThrowsError(try SunshineResponse(anonymous)) { XCTAssertEqual($0 as? SessionError, .unauthorized) }
        let idle = try await cancel(visitor)
        XCTAssertThrowsError(try SunshineResponse(idle)) { XCTAssertEqual($0 as? SessionError, .pairingBusy) }
        let initial = try await launch()
        let termination = LoopbackTermination()
        try await receivePictures(initial, from: host, termination: termination) {
            let address = try XCTUnwrap(initial.daylightEndpoint)
            let ticket = try await client.sharingInvitation(id: run.id, endpoint: address)
            let remote = try await SharingSession.connect(ticket, grants: grants)
            defer { remote.stop() }
            let local = try XCTUnwrap(run.sharing())
            let denied = try await cancel(visitor)
            XCTAssertThrowsError(try SunshineResponse(denied)) { XCTAssertEqual($0 as? SessionError, .unauthorized) }
            XCTAssertTrue(run.sharing() === local)
            try await input.exercise()
            try await SharingPeer.exchangeTextAndFiles(local, remote)
            XCTAssertFalse(termination.received)

            // A real cancellation must also invalidate an unused resume decision.
            try run.authorize(der, .synthetic, grants)
            let accepted = try await cancel(owner)
            XCTAssertEqual(try SunshineResponse(accepted).fields["cancel"], "1")
            try await termination.expect()
            XCTAssertEqual(input.releases, 1)
            XCTAssertTrue(local.permissions.isEmpty)
            XCTAssertNil(run.sharing())
        }
        XCTAssertEqual(host.status, .available)
        do {
            _ = try await launch()
            XCTFail("Reused approval after the owner cancelled")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.step, .launch)
            XCTAssertEqual(error.cause, .rejected(403))
        }
    }
}

final class IsolatedPairings: PairingStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items = [UUID: Pairing]()
    func load(_ id: UUID) -> Pairing? { lock.withLock { items[id] } }
    func save(_ pairing: Pairing, for id: UUID) { lock.withLock { items[id] = pairing } }
    func remove(_ id: UUID) { lock.withLock { items[id] = nil } }
}
