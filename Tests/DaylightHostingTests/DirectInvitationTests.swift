import Network
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

/// The two signed messages that devices swap through the account directory.
final class DirectInvitationTests: XCTestCase {
    private let hostID = UUID()
    private let now = Date(timeIntervalSince1970: 1_800_000_000.123)
    private let fingerprint = Data(1...32)

    private struct Pair {
        let host: DirectPeerIdentity
        let client: DirectPeerIdentity
        /// The host's check of its client, with the two certificates alone.
        let signer: DirectPeerVerifier

        init() throws {
            let server = try ClientCredentials.generate()
            let device = try ClientCredentials.generate()
            let hostDER = try ClientCredentials.certificateDER(server.certificate)
            let clientDER = try ClientCredentials.certificateDER(device.certificate)
            host = try DirectPeerIdentity(local: server, peerDER: clientDER, role: .host)
            client = try DirectPeerIdentity(local: device, peerDER: hostDER, role: .client)
            signer = try DirectPeerVerifier(localDER: hostDER, peerDER: clientDER, role: .host)
        }
    }

    private func endpoint(_ address: String = "8.8.4.4", _ port: UInt16 = 51_000) throws -> DirectEndpoint {
        try DirectEndpoint(XCTUnwrap(IPv4Address(address)), port)
    }

    func testEndpointsArePublicUnprivilegedAddresses() throws {
        for literal in ["127.0.0.2", "169.254.169.254", "10.0.0.1", "172.24.0.1", "192.168.0.2",
                        "0.0.0.0", "100.64.0.1", "224.0.0.1", "255.255.255.255", "203.0.113.9"] {
            XCTAssertThrowsError(try endpoint(literal), literal)
        }
        XCTAssertThrowsError(try endpoint("8.8.8.8", 443))
        let (here, there) = try (endpoint(), endpoint("8.8.8.8"))
        XCTAssertEqual(here.wire, Data([8, 8, 4, 4, 0xC7, 0x38]))
        XCTAssertEqual(try DirectEndpoint(wire: here.wire), here)
        XCTAssertThrowsError(try DirectEndpoint(wire: here.wire.dropLast()))
        XCTAssertThrowsError(try DirectEndpoint(wire: Data([192, 168, 1, 2, 0xC7, 0x38])))

        XCTAssertTrue(here.canMeet(there))
        XCTAssertTrue(here.canMeet(try endpoint("8.8.4.4", 51_001)), "Two devices behind one router")
        XCTAssertFalse(here.canMeet(here))
        let loopback = try DirectEndpoint(.loopback, 51_000)
        XCTAssertFalse(here.canMeet(loopback), "A peer on the internet can't point a device at itself")
        XCTAssertFalse(loopback.canMeet(here))
    }

    func testAnInvitationArrivesAsItWasSignedAndOnlyItsHostTakesIt() throws {
        let (pair, other) = try (Pair(), Pair())
        let invitation = try DirectInvitation(by: pair.client, to: hostID, at: endpoint(), fingerprint: fingerprint,
                                              now: now)
        XCTAssertEqual(invitation.wire.count, DirectInvitation.size)
        let received = try DirectInvitation(wire: invitation.wire)
        XCTAssertEqual(received, invitation)
        XCTAssertEqual(received.endpoint, try endpoint())
        XCTAssertEqual(received.fingerprint, fingerprint)
        XCTAssertEqual(received.issuedMilliseconds, 1_800_000_000_123)
        XCTAssertNoThrow(try received.verify(host: hostID, now: now.addingTimeInterval(59), signer: pair.signer))
        for (failure, host, date, signer) in [
            (DirectWakeRequest.Failure.otherHost, UUID(), now, pair.signer),
            (.expired, hostID, now.addingTimeInterval(61), pair.signer),
            (.expired, hostID, now.addingTimeInterval(-61), pair.signer),
            (.unknownPeer, hostID, now, other.signer)
        ] {
            XCTAssertThrowsError(try received.verify(host: host, now: date, signer: signer)) {
                XCTAssertEqual($0 as? DirectWakeRequest.Failure, failure)
            }
        }
        // Only a paired client can invite.
        XCTAssertThrowsError(try DirectInvitation(by: pair.host, to: hostID, at: endpoint(), fingerprint: fingerprint))
    }

    func testAChangedInvitationIsMalformedOrUntrusted() throws {
        let pair = try Pair()
        let wire = try DirectInvitation(by: pair.client, to: hostID, at: endpoint(), fingerprint: fingerprint,
                                        now: now).wire
        XCTAssertNoThrow(try DirectInvitation(wire: (Data([9]) + wire).dropFirst()))
        var reserved = wire
        reserved[66] = 1
        var renamed = wire
        renamed[0] ^= 1
        var local = wire
        local.replaceSubrange(60..<64, with: [192, 168, 1, 2])
        for bad in [Data(), wire.dropLast(), wire + Data([0]), reserved, renamed, local] {
            XCTAssertThrowsError(try DirectInvitation(wire: Data(bad))) {
                XCTAssertEqual($0 as? DirectWakeRequest.Failure, .malformed)
            }
        }
        // The time, address, port, certificate and signature are all signed.
        for index in [59, 63, 65, 68, 99, 100, 355] {
            var changed = wire
            changed[index] ^= 1
            let invitation = try DirectInvitation(wire: changed)
            XCTAssertThrowsError(try invitation.verify(host: hostID, now: now, signer: pair.signer), "Byte \(index)") {
                XCTAssertEqual($0 as? DirectWakeRequest.Failure, .untrusted)
            }
        }
    }

    /// The messages have the same size and layout, so only the purpose each
    /// was signed for tells them apart.
    func testAnInvitationAndALocalWakeAreNeverMistakenForEachOther() throws {
        let pair = try Pair()
        let invitation = try DirectInvitation(by: pair.client, to: hostID, at: endpoint(), fingerprint: fingerprint,
                                              now: now)
        let wake = try DirectWakeRequest.make(by: pair.client, for: hostID, at: now)
        XCTAssertThrowsError(try DirectWakeRequest(wire: invitation.wire))
        XCTAssertThrowsError(try DirectInvitation(wire: wake))
        XCTAssertThrowsError(try pair.signer.verify(invitation.body, signature: invitation.signature, for: .wake))
        XCTAssertNoThrow(try pair.signer.verify(invitation.body, signature: invitation.signature, for: .invitation))
    }

    func testAnInvitationIsRememberedLikeAnyOtherRequest() throws {
        let pair = try Pair()
        var replay = DirectWakeReplay()
        let first = try DirectInvitation(by: pair.client, to: hostID, at: endpoint(), fingerprint: fingerprint, now: now)
        let second = try DirectInvitation(by: pair.client, to: hostID, at: endpoint(), fingerprint: Data(2...33), now: now)
        try replay.admit(first, now: now)
        XCTAssertTrue(replay.contains(first, now: now))
        XCTAssertFalse(replay.contains(second, now: now))
        XCTAssertThrowsError(try replay.admit(first, now: now)) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .replayed)
        }
        XCTAssertNoThrow(try replay.admit(second, now: now))
    }

    func testAnAcceptanceAnswersOneInvitationFromThePairedHost() throws {
        let (pair, other) = try (Pair(), Pair())
        let invitation = try DirectInvitation(by: pair.client, to: hostID, at: endpoint(), fingerprint: fingerprint)
        let acceptance = try DirectAcceptance(of: invitation, by: pair.host, at: endpoint("8.8.8.8", 52_000),
                                              fingerprint: Data(2...33))
        XCTAssertEqual(acceptance.wire.count, DirectAcceptance.size)
        let received = try DirectAcceptance(wire: acceptance.wire, to: invitation, for: pair.client)
        XCTAssertEqual(received, acceptance)
        XCTAssertEqual(received.endpoint, try endpoint("8.8.8.8", 52_000))
        XCTAssertEqual(received.fingerprint, Data(2...33))
        XCTAssertEqual(received.meeting.count, 32)

        func refuse(_ wire: Data, to invitation: DirectInvitation, for identity: DirectPeerIdentity,
                    as error: DirectError, _ name: String, line: UInt = #line) {
            XCTAssertThrowsError(try DirectAcceptance(wire: wire, to: invitation, for: identity), name, line: line) {
                XCTAssertEqual($0 as? DirectError, error, name, line: line)
            }
        }
        let again = try DirectInvitation(by: pair.client, to: hostID, at: endpoint(), fingerprint: Data(3...34))
        refuse(acceptance.wire, to: again, for: pair.client, as: .untrustedPeer, "Another invitation")
        refuse(acceptance.wire, to: invitation, for: other.client, as: .untrustedPeer, "Another pairing")
        refuse(acceptance.wire.dropLast(), to: invitation, for: pair.client, as: .invalidResponse, "Cut short")
        refuse(acceptance.wire + Data([0]), to: invitation, for: pair.client, as: .invalidResponse, "Too long")
        for index in [0, 34, 35] {
            var changed = acceptance.wire
            changed[index] ^= 1
            refuse(changed, to: invitation, for: pair.client, as: .invalidResponse, "Byte \(index)")
        }
        for index in [4, 27, 31, 33, 36, 67, 68, 323] {
            var changed = acceptance.wire
            changed[index] ^= 1
            refuse(changed, to: invitation, for: pair.client, as: .untrustedPeer, "Byte \(index)")
        }
    }

    func testAHostAcceptsOnlyItsOwnClientsInvitationWithACertificateOfItsOwn() throws {
        let (pair, other) = try (Pair(), Pair())
        let invitation = try DirectInvitation(by: pair.client, to: hostID, at: endpoint(), fingerprint: fingerprint)
        for (identity, certificate) in [(pair.client, Data(2...33)), (other.host, Data(2...33)),
                                        (pair.host, fingerprint), (pair.host, Data(1...31))] {
            XCTAssertThrowsError(try DirectAcceptance(of: invitation, by: identity, at: endpoint("8.8.8.8"),
                                                      fingerprint: certificate)) {
                XCTAssertEqual($0 as? DirectError, .untrustedPeer)
            }
        }
    }
}
