import Foundation
import Network
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightHosts
@testable import DaylightPairing

/// Fragment and EOF tests need control of the raw socket after setup.
/// Resolve setup errors before queuing their deliberately partial writes.
func openLoopbackPeer(port: NWEndpoint.Port, queue: DispatchQueue,
                      connector: TCPConnector = .system) async throws -> NWConnection {
    do {
        return try await connector.open(timeout: 2) { deadline, make in
            let peer = NWConnection(host: .ipv4(.loopback), port: port, using: make(nil))
            let (states, updates) = AsyncStream<NWConnection.State>.makeStream()
            var ready = false
            defer {
                updates.finish()
                if !ready { peer.forceCancel() }
            }
            peer.stateUpdateHandler = { updates.yield($0) }
            peer.start(queue: queue)
            queue.asyncAfter(deadline: deadline) { updates.finish() }
            var waiting: NWError?
            for await state in states {
                if let conflict = TCPConnector.SourcePortConflict(state) { throw conflict }
                switch state {
                case .ready:
                    try Task.checkCancellation()
                    ready = true
                    return peer
                case .waiting(let error): waiting = error
                case .failed(let error): throw error
                case .cancelled: throw CancellationError()
                default: break
                }
            }
            try Task.checkCancellation()
            throw waiting ?? NWError.posix(.ETIMEDOUT)
        }
    } catch is TCPConnector.SourcePortConflict {
        throw NWError.posix(.EADDRINUSE)
    }
}

/// Use a different, already listening loopback port as the client's
/// source. Keep that bind isolated from paths warmed during pairing.
final class OccupiedSourcePort: Sendable {
    private let port: NWEndpoint.Port
    private let always: Bool
    private let count = OSAllocatedUnfairLock(initialState: 0)
    private let context = NWParameters.PrivacyContext(description: "test.daylight.port-conflict")

    init(_ port: UInt16, always: Bool = false) {
        self.port = NWEndpoint.Port(rawValue: port)!
        self.always = always
    }

    var attempts: Int { count.withLock { $0 } }

    var connector: TCPConnector {
        TCPConnector { [self] tls in
            let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
            parameters.setPrivacyContext(context)
            let attempt = count.withLock { $0 += 1; return $0 }
            if always || attempt == 1 {
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
            }
            return parameters
        }
    }
}

extension LiveSharingTests {
    func connectAfterPortConflict(_ invitation: SharingInvitation, on run: HostRun,
                                  grants: SharingPermissions) async throws -> SharingSession {
        let blocked = OccupiedSourcePort(run.port, always: true)
        do {
            let unexpected = try await SharingSession.connect(invitation, grants: grants, connector: blocked.connector)
            unexpected.stop()
            XCTFail("Bound a port already in use")
        } catch let error as SharingTransportError {
            XCTAssertEqual(error, .network(.EADDRINUSE))
        }
        XCTAssertEqual(blocked.attempts, 2)
        XCTAssertNil(run.sharing())

        // Neither failed socket sent the single-use ticket. The same
        // invitation must still work after a transient conflict.
        let transient = OccupiedSourcePort(run.port)
        let session = try await SharingSession.connect(invitation, grants: grants, connector: transient.connector)
        XCTAssertEqual(transient.attempts, 2)
        return session
    }
}

extension LoopbackStreamTests {
    func testSourcePortConflictsBeforeLookupAndAuthenticatedLaunch() async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter()))
        defer { host.stop() }
        let run = try await host.startLoopback(name: "Mac", streaming: true)
        let endpoint = try HostEndpoint(host: run.address.literal, port: Int(run.port))
        let store = IsolatedPairings()
        try await SunshineSessionClient(store: store).pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Approval failed") }
        }
        let der = try ClientCredentials.certificateDER(XCTUnwrap(store.load(run.id)).client.certificate)
        let lookup = OccupiedSourcePort(run.securePort)
        let launch = OccupiedSourcePort(run.port)
        let client = SunshineSessionClient(store: store) { http, path, query, timeout in
            let connector: TCPConnector
            if http.trust == nil { connector = lookup.connector }
            else if path == "/launch" { connector = launch.connector }
            else { connector = .system }
            return try await http.reply(path, query: query, timeout: timeout, connector: connector)
        }
        try run.authorize(der, .synthetic, [])
        let desktop = try await client.launchDesktop(id: run.id, endpoint: endpoint,
                                                     width: 1280, height: 720, fps: 60, bitrateKbps: 15_000)
        XCTAssertEqual(lookup.attempts, 2)
        XCTAssertEqual(launch.attempts, 2)
        try await receivePictures(desktop, from: host)
        try await expectDisconnect(host)
    }

    func testPersistentSourcePortConflictKeepsTheOriginalErrorAndStops() async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter()))
        defer { host.stop() }
        let run = try await host.startLoopback(name: "Mac", streaming: true)
        let endpoint = try HostEndpoint(host: run.address.literal, port: Int(run.port))
        let conflict = OccupiedSourcePort(run.securePort, always: true)
        let http = SunshineHTTP(endpoint: endpoint, trust: nil)
        do {
            _ = try await http.reply("/serverinfo", query: "", timeout: 1, connector: conflict.connector)
            XCTFail("Bound a port already in use")
        } catch let error as SessionError {
            XCTAssertEqual(error, .network(.EADDRINUSE))
        }
        XCTAssertEqual(conflict.attempts, 2)
        XCTAssertEqual(host.status, .available)
    }

    func testReplacementSocketRejectsAnUnexpectedHostCertificate() async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter()))
        defer { host.stop() }
        let run = try await host.startLoopback(name: "Mac")
        let endpoint = try HostEndpoint(host: run.address.literal, port: Int(run.port))
        let credentials = try ClientCredentials.generate()
        let wrongPin = try ClientCredentials.certificateDER(credentials.certificate)
        let http = SunshineHTTP(endpoint: endpoint, trust: try .init(
            port: Int(run.securePort), identity: credentials.identity(), serverDER: wrongPin))
        let conflict = OccupiedSourcePort(run.port)
        do {
            _ = try await http.reply("/serverinfo", query: "", timeout: 5, connector: conflict.connector)
            XCTFail("Accepted a different host on the replacement socket")
        } catch let error as SessionError {
            XCTAssertEqual(error, .changedCertificate)
        }
        XCTAssertEqual(conflict.attempts, 2)
        XCTAssertTrue(run.pairedCertificates().isEmpty)
    }
}
