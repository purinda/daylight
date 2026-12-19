import AppKit
import DaylightHosts
import Foundation
import Network
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

/// Runs the production Daylight client, including the Moonlight pairing
/// library and certificate pinning, against the in-process host.
@MainActor
final class ClientHostTests: XCTestCase {
    func testDiscoveryPairLaunchResumeCancelAndRevocation() async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter()))
        // Reserve the following transport's loopback endpoint. This test
        // verifies the handoff only, without simulating RTSP responses.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let rtsp = try NWListener(using: parameters)
        let ready = expectation(description: "RTSP endpoint bound")
        rtsp.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        rtsp.newConnectionHandler = { $0.cancel() }
        rtsp.start(queue: .global())
        defer { rtsp.cancel() }
        await fulfillment(of: [ready], timeout: 3)
        let streamPort = try XCTUnwrap(rtsp.port?.rawValue)
        let run = try await host.startLoopback(name: "Studio & Lab", streamPort: streamPort)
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
        let first = try await launch()
        XCTAssertEqual(host.status, .inSession)
        XCTAssertEqual(first.sessionURL, "rtspenc://127.0.0.1:\(streamPort)")
        XCTAssertEqual(first.codecSupport, 1)
        let resumed = try await launch()
        XCTAssertEqual(resumed.sessionURL, first.sessionURL)
        XCTAssertFalse(first.inputKey == resumed.inputKey)
        let cancel = try await authenticated.request("/cancel", query: "uniqueid=" + paired.client.uniqueID)
        XCTAssertEqual(try SunshineResponse(cancel).fields["cancel"], "1")
        XCTAssertEqual(host.status, .available)
        _ = try await launch()
        run.revoke(der)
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

final class IsolatedPairings: PairingStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items = [UUID: Pairing]()
    func load(_ id: UUID) -> Pairing? { lock.withLock { items[id] } }
    func save(_ pairing: Pairing, for id: UUID) { lock.withLock { items[id] = pairing } }
    func remove(_ id: UUID) { lock.withLock { items[id] = nil } }
}
