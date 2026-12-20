import DaylightHosts
import Foundation
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class PersistentPairingTests: LoopbackTestCase {
    private func makeHost(_ storage: MemoryHostIdentityStorage) throws -> EmbeddedHost {
        try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(), store: HostIdentityStore(storage: storage)))
    }

    private func endpoint(_ run: HostRun) throws -> HostEndpoint {
        try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
    }

    private func pair(_ client: SunshineSessionClient, with run: HostRun) async throws {
        try await client.pair(id: run.id, endpoint: endpoint(run)) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
    }

    private func launch(_ client: SunshineSessionClient, on run: HostRun) async throws {
        _ = try await client.launchDesktop(id: run.id, endpoint: endpoint(run), width: 1280,
                                           height: 720, fps: 60, bitrateKbps: 15_000)
    }

    func testRePairingTheSameCertificateCannotResetItsSavedRestrictions() async throws {
        let storage = MemoryHostIdentityStorage()
        let manager = HostIdentityStore(storage: storage)
        var initial = try manager.loadOrCreate()
        let client = try ClientCredentials.generate()
        let der = try ClientCredentials.certificateDER(client.certificate)
        initial.trusted = [der]
        initial.permissions = [der: HostAccess(input: true, sharing: [.receiveText])]
        try manager.save(initial)

        let host = try makeHost(storage)
        defer { host.stop() }
        let run = try await host.startLoopback(name: "Studio", streaming: true)
        // Exercise a controller that reuses its original key and certificate.
        // The high-level Daylight client normally generates a new pair.
        let handshake = try PairingHandshake(client: client, appVersion: "7.1.431.-1")
        _ = try await handshake.run(at: endpoint(run), port: Int(run.securePort)) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
        XCTAssertEqual(try manager.accessList(), initial.accessList)
        XCTAssertEqual(run.pairedCertificates(), [der])
    }

    func testSameComputerWithANewCertificateRequiresExplicitPairing() async throws {
        let peers = IsolatedPairings()
        let client = SunshineSessionClient(store: peers)
        let firstHost = try makeHost(MemoryHostIdentityStorage())
        defer { firstHost.stop() }
        let first = try await firstHost.startLoopback(name: "Studio", streaming: true)
        try await pair(client, with: first)
        let original = try XCTUnwrap(peers.load(first.id))
        let controller = try ClientCredentials.certificateDER(original.client.certificate)
        firstHost.stop()

        // A replacement installation announces the original UUID and
        // trusts the original controller, but has a different TLS identity.
        struct Replacement: Encodable {
            let version = 1
            let credentials: ClientCredentials
            let trusted: [Data]
        }
        let generated = try ClientCredentials.generate()
        let identity = ClientCredentials(id: first.id, certificate: generated.certificate,
                                         privateKey: generated.privateKey)
        let bytes = try PropertyListEncoder().encode(Replacement(credentials: identity, trusted: [controller]))
        let host = try makeHost(MemoryHostIdentityStorage(item: bytes))
        defer { host.stop() }
        let run = try await host.startLoopback(name: "Studio", streaming: true, sharing: true)
        XCTAssertEqual(run.id, first.id)
        try run.authorize(controller, .synthetic, [.sendText])
        do {
            try await launch(client, on: run)
            XCTFail("Accepted a replacement host certificate")
        } catch { XCTAssertEqual(error as? SessionError, .changedCertificate) }
        do {
            let request = try SharingRequest(hostID: run.id, endpoint: endpoint(run), launchID: UUID())
            _ = try await client.sharingInvitation(for: request)
            XCTFail("Requested sharing with an unverified host")
        } catch { XCTAssertEqual(error as? SessionError, .changedCertificate) }
        XCTAssertEqual(host.status, .available)
        XCTAssertNil(run.sharing())
        XCTAssertTrue(peers.load(run.id)?.serverDER == original.serverDER)

        try await pair(client, with: run)
        let paired = try XCTUnwrap(peers.load(run.id))
        XCTAssertTrue(paired.serverDER == (try ClientCredentials.certificateDER(identity.certificate)))
        let replacement = try ClientCredentials.certificateDER(paired.client.certificate)
        XCTAssertFalse(replacement == controller)
        do {
            try await launch(client, on: run)
            XCTFail("A new client identity inherited the previous grant")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.cause, .rejected(403))
        }
        try run.authorize(replacement, .synthetic, [])
        try await launch(client, on: run)
        XCTAssertEqual(host.status, .inSession)
    }

    func testRestartRetainsTrustButNeverRetainsAnUnusedGrant() async throws {
        let storage = MemoryHostIdentityStorage()
        let firstHost = try makeHost(storage)
        defer { firstHost.stop() }
        let first = try await firstHost.startLoopback(name: "Studio", streaming: true)
        let peers = IsolatedPairings()
        let client = SunshineSessionClient(store: peers)
        try await pair(client, with: first)
        let der = try ClientCredentials.certificateDER(XCTUnwrap(peers.load(first.id)).client.certificate)
        try first.authorize(der, .synthetic, [])
        firstHost.stop()

        // New runtime and new ports. The original client must still verify
        // the certificate without pairing or accepting a replacement.
        let secondHost = try makeHost(storage)
        defer { secondHost.stop() }
        let second = try await secondHost.startLoopback(name: "Renamed", streaming: true)
        XCTAssertEqual(first.id, second.id)
        XCTAssertThrowsError(try first.revoke(der))
        do {
            try await launch(client, on: second)
            XCTFail("Unused grant survived a restart")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.cause, .rejected(403))
        }
        try second.authorize(der, .synthetic, [])
        try await launch(client, on: second)
        XCTAssertEqual(secondHost.status, .inSession)
        try second.revoke(der)
        XCTAssertEqual(secondHost.status, .available)
        secondHost.stop()

        let thirdHost = try makeHost(storage)
        defer { thirdHost.stop() }
        let third = try await thirdHost.startLoopback(name: "Studio", streaming: true)
        XCTAssertEqual(first.id, third.id)
        XCTAssertThrowsError(try third.authorize(der, .synthetic, []))
        do {
            try await launch(client, on: third)
            XCTFail("Revoked certificate authenticated after restart")
        } catch { XCTAssertEqual(thirdHost.status, .available) }
    }

    func testWriteFailureCannotConfirmPairingOrLeaveAnUnrevokedLiveHost() async throws {
        let storage = MemoryHostIdentityStorage()
        let host = try makeHost(storage)
        defer { host.stop() }
        let run = try await host.startLoopback(name: "Studio", streaming: true)
        let peers = IsolatedPairings()
        let client = SunshineSessionClient(store: peers)
        storage.fail(.replace)
        do {
            try await pair(client, with: run)
            XCTFail("Confirmed a pairing that could not be saved")
        } catch {
            XCTAssertNil(peers.load(run.id))
            XCTAssertTrue(try HostIdentityStore(storage: storage).loadOrCreate().trusted.isEmpty)
        }
        storage.fail(nil)
        try await pair(client, with: run)
        let der = try ClientCredentials.certificateDER(XCTUnwrap(peers.load(run.id)).client.certificate)
        try run.authorize(der, .synthetic, [])
        try await launch(client, on: run)
        storage.fail(.replace)
        XCTAssertThrowsError(try run.revoke(der))
        XCTAssertEqual(host.status, .stopped)
        do {
            _ = try await host.startLoopback(name: "Studio", streaming: true)
            XCTFail("Opened a listener with a pending revocation")
        } catch { XCTAssertEqual(host.status, .stopped) }
        storage.fail(nil)
        let next = try await host.startLoopback(name: "Studio", streaming: true)
        XCTAssertThrowsError(try next.authorize(der, .synthetic, []))
        XCTAssertTrue(try HostIdentityStore(storage: storage).loadOrCreate().trusted.isEmpty)
    }

    func testLockedOrInvalidStorageStopsBeforeOpeningListeners() async throws {
        for storage in [MemoryHostIdentityStorage(), MemoryHostIdentityStorage(item: Data([0]))] {
            if try storage.read() == nil { storage.fail(.read) }
            let host = try makeHost(storage)
            defer { host.stop() }
            do {
                _ = try await host.startLoopback(name: "Studio", streaming: true)
                XCTFail("Fell back to a new identity")
            } catch { XCTAssertEqual(host.status, .stopped) }
        }
    }
}
