import CryptoKit
import DaylightPairing
import Network
import XCTest
@testable import DaylightHosting

final class DirectRendezvousTests: XCTestCase {
    private func identities() throws -> (DirectPeerIdentity, DirectPeerIdentity) {
        let host = try ClientCredentials.generate()
        let client = try ClientCredentials.generate()
        return try (DirectPeerIdentity(local: host, peerDER: ClientCredentials.certificateDER(client.certificate),
                                       role: .host),
                    DirectPeerIdentity(local: client, peerDER: ClientCredentials.certificateDER(host.certificate),
                                       role: .client))
    }

    func testRendezvousRequiresAnExplicitValidUDPAddress() throws {
        XCTAssertNil(DirectEndpoint.configured(in: [:]))
        for value in ["", "127.0.0.1", "127.0.0.1:0", "127.0.0.1:443", "127.0.0.1:65536",
                      "127.0.0.1:47990:", "127.0.0.1:+47990", "127.0.0.1%lo0:47990",
                      "host.local:47990", "https://8.8.8.8:47990", "192.168.1.2:47990"] {
            XCTAssertNil(DirectEndpoint.configured(in: ["DAYLIGHT_RENDEZVOUS": value]), value)
        }
        XCTAssertEqual(DirectEndpoint.configured(in: ["DAYLIGHT_RENDEZVOUS": "127.0.0.1:47990"]),
                       try DirectEndpoint(.loopback, 47990))
        XCTAssertEqual(DirectEndpoint.configured(in: ["DAYLIGHT_RENDEZVOUS": "8.8.8.8:47990"]),
                       try DirectEndpoint(XCTUnwrap(IPv4Address("8.8.8.8")), 47990))
    }

    func testEndpointRejectsPrivateRedirectsAndServicePorts() throws {
        let server = try DirectEndpoint(XCTUnwrap(IPv4Address("8.8.8.8")), 47990)
        for literal in ["127.0.0.2", "169.254.169.254", "10.0.0.1", "172.24.0.1", "192.168.0.2",
                        "0.0.0.0", "100.64.0.1", "224.0.0.1", "255.255.255.255"] {
            let ip = try XCTUnwrap(IPv4Address(literal))
            XCTAssertThrowsError(try DirectEndpoint(ip, 49000))
        }
        let local = try DirectEndpoint(.loopback, 50001)
        XCTAssertThrowsError(try DirectEndpoint(bytes: local.wire, coordinator: server))
        XCTAssertThrowsError(try DirectEndpoint(bytes: server.wire, coordinator: local))
        XCTAssertThrowsError(try DirectEndpoint(bytes: server.wire, coordinator: server))
        XCTAssertThrowsError(try DirectEndpoint(server.address, 443))
    }

    func testClaimChecksFreshnessAndAuthenticatesAddressAndTransportPin() throws {
        let (host, client) = try identities()
        let server = try DirectEndpoint(.loopback, 47990)
        let claim = try DirectClaim(endpoint: DirectEndpoint(.loopback, 51000), session: Data(1...16),
                                    fingerprint: Data(1...32))
        let data = try claim.signed(by: host, at: 100)
        XCTAssertEqual(data.count, 320)
        XCTAssertEqual(try DirectClaim.verified(data, by: client, coordinator: server, at: 130), claim)
        for seconds in [UInt64(69), 131, .max] {
            XCTAssertThrowsError(try DirectClaim.verified(data, by: client, coordinator: server, at: seconds))
        }
        for index in [0, 5, 7, 15, 20, 32, 63, 100, 319] {
            var tampered = data
            tampered[index] ^= 1
            XCTAssertThrowsError(try DirectClaim.verified(tampered, by: client, coordinator: server, at: 100))
        }
        XCTAssertThrowsError(try DirectClaim.verified(data.dropLast(), by: client, coordinator: server, at: 100))
    }

    func testIgnoreStaleDuplicatedAndUnsolicitedCoordinatorResponses() {
        var request = Data("DLR1".utf8) + Data([3, 1, 0, 0]) + Data(1...48) + Data(count: 352)
        request[72] = 45
        var waiting = request
        waiting[4] = 5
        waiting[72] = 0
        XCTAssertTrue(DirectRendezvous.response(waiting, to: request))
        for index in [0, 4, 5, 8, 23, 24, 56, 87, 88, 407] {
            var wrong = waiting
            wrong[index] ^= 4
            XCTAssertFalse(DirectRendezvous.response(wrong, to: request))
        }
        XCTAssertFalse(DirectRendezvous.response(waiting + Data([0]), to: request))
        XCTAssertFalse(DirectRendezvous.response(waiting.dropLast(), to: request))
    }

    func testMissingCoordinatorTimesOutAndWaitingCanBeCancelled() async throws {
        let identity = try identities().0
        let rendezvous = try DirectRendezvous(coordinator: DirectEndpoint(.loopback, 47994), identity: identity,
                                               fingerprint: Data(1...32), localAddress: .loopback)
        do {
            _ = try await rendezvous.match(timeout: .milliseconds(50))
            XCTFail("Unexpected peer")
        } catch { XCTAssertEqual(error as? DirectError, .timedOut) }
        let pending = Task { try await rendezvous.match(timeout: .seconds(15)) }
        try await Task.sleep(for: .milliseconds(30))
        pending.cancel()
        do { _ = try await pending.value; XCTFail("Cancelled attempt succeeded") }
        catch is CancellationError {}
    }

    #if DAYLIGHT_COORDINATOR_TESTS
    func testRealCoordinatorReportsAndPunchesTheTwoSignedEndpoints() async throws {
        let coordinator = try testCoordinator()
        let (host, client) = try identities()
        let first = DirectRendezvous(coordinator: coordinator, identity: host, fingerprint: Data(1...32),
                                     localAddress: .loopback)
        let second = DirectRendezvous(coordinator: coordinator, identity: client, fingerprint: Data(2...33),
                                      localAddress: .loopback)
        async let accepted = first.match(timeout: .seconds(5))
        async let connected = second.match(timeout: .seconds(5))
        let (a, b) = try await (accepted, connected)
        XCTAssertEqual(a.peer.fingerprint, second.fingerprint)
        XCTAssertEqual(b.peer.fingerprint, first.fingerprint)
        XCTAssertEqual(a.local, b.peer.endpoint.endpoint)
        XCTAssertEqual(b.local, a.peer.endpoint.endpoint)
    }
    #endif
}

#if DAYLIGHT_COORDINATOR_TESTS
func testCoordinator() throws -> DirectEndpoint {
    let port = ProcessInfo.processInfo.environment["DAYLIGHT_TEST_UDP_PORT"].flatMap(UInt16.init)
    return try DirectEndpoint(.loopback, XCTUnwrap(port))
}
#endif
