import CryptoKit
import Security
import XCTest
@testable import DaylightPairing

final class DirectPeerIdentityTests: XCTestCase {
    private let payload = Data(0..<64)

    func testPeersAgreeOnWireIdentityAndVerifyBothDirections() throws {
        let server = try ClientCredentials.generate()
        let device = try ClientCredentials.generate()
        let serverDER = try ClientCredentials.certificateDER(server.certificate)
        let deviceDER = try ClientCredentials.certificateDER(device.certificate)
        let host = try DirectPeerIdentity(local: server, peerDER: deviceDER, role: .host)
        let client = try DirectPeerIdentity(local: device, peerDER: serverDER, role: .client)
        let pair = Data("Daylight/Direct/Pair/v1\0".utf8)
            + Data(SHA256.hash(data: serverDER)) + Data(SHA256.hash(data: deviceDER))
        XCTAssertEqual(host.pairID, Data(SHA256.hash(data: pair)))
        XCTAssertEqual(client.pairID, host.pairID)
        XCTAssertEqual(host.role.rawValue, 1)
        XCTAssertEqual(client.role.rawValue, 2)

        let signature = try host.sign(payload, for: .invitation)
        XCTAssertEqual(signature.count, 256)
        try client.verify(payload, signature: signature, for: .invitation)
        try host.verify(payload, signature: client.sign(payload, for: .invitation), for: .invitation)

        // Check the exact signed bytes independently, including purpose and
        // direction.
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, serverDER as CFData))
        let key = try XCTUnwrap(SecCertificateCopyKey(cert))
        for (purpose, name) in [(DirectPeerIdentity.Purpose.invitation, "Invitation"), (.acceptance, "Acceptance"),
                                (.wake, "Wake"), (.answer, "Answer")] {
            let signature = try host.sign(payload, for: purpose)
            for sender in [UInt8(1), UInt8(2)] {
                let message = Data("Daylight/Direct/\(name)/v1\0".utf8) + host.pairID + Data([sender]) + payload
                XCTAssertEqual(SecKeyVerifySignature(key, .rsaSignatureMessagePSSSHA256,
                                                     message as CFData, signature as CFData, nil), sender == 1, name)
            }
        }
    }

    func testClaimsAreBoundToOnePairAndCannotBeReflectedOrModified() throws {
        let server = try ClientCredentials.generate()
        let device = try ClientCredentials.generate()
        let other = try ClientCredentials.generate()
        let serverDER = try ClientCredentials.certificateDER(server.certificate)
        let deviceDER = try ClientCredentials.certificateDER(device.certificate)
        let host = try DirectPeerIdentity(local: server, peerDER: deviceDER, role: .host)
        let client = try DirectPeerIdentity(local: device, peerDER: serverDER, role: .client)
        let otherClient = try DirectPeerIdentity(local: other, peerDER: serverDER, role: .client)
        let otherHost = try DirectPeerIdentity(local: other, peerDER: deviceDER, role: .host)
        let signature = try host.sign(payload, for: .invitation)
        XCTAssertNotEqual(client.pairID, otherClient.pairID)
        XCTAssertThrowsError(try host.verify(payload, signature: signature, for: .invitation))
        XCTAssertThrowsError(try otherClient.verify(payload, signature: signature, for: .invitation))
        XCTAssertThrowsError(try client.verify(payload, signature: otherHost.sign(payload, for: .invitation),
                                               for: .invitation))
        // No message can be presented as one with another purpose.
        let purposes: [DirectPeerIdentity.Purpose] = [.invitation, .acceptance, .wake, .answer]
        for signed in purposes {
            let signature = try host.sign(payload, for: signed)
            for claimed in purposes where claimed != signed {
                XCTAssertThrowsError(try client.verify(payload, signature: signature, for: claimed))
            }
        }
        XCTAssertThrowsError(try client.verify(payload, signature: signature, for: .wake))
        try client.verify(payload, signature: host.sign(payload, for: .wake), for: .wake)
        XCTAssertThrowsError(try client.verify(payload, signature: host.sign(payload, for: .wake), for: .invitation))

        var modified = payload
        modified[0] ^= 1
        XCTAssertThrowsError(try client.verify(modified, signature: signature, for: .invitation))
        var invalid = signature
        invalid[255] ^= 1
        XCTAssertThrowsError(try client.verify(payload, signature: invalid, for: .invitation))
        for length in [0, 63, 65] {
            XCTAssertThrowsError(try host.sign(Data(count: length), for: .invitation))
            XCTAssertThrowsError(try client.verify(Data(count: length), signature: signature, for: .invitation))
        }
        for length in [0, 255, 257] {
            XCTAssertThrowsError(try client.verify(payload, signature: Data(count: length), for: .invitation))
        }
    }

    func testCertificatesAloneCheckThePeerExactlyAsItsIdentityDoes() throws {
        let server = try ClientCredentials.generate()
        let device = try ClientCredentials.generate()
        let other = try ClientCredentials.generate()
        let serverDER = try ClientCredentials.certificateDER(server.certificate)
        let deviceDER = try ClientCredentials.certificateDER(device.certificate)
        let host = try DirectPeerIdentity(local: server, peerDER: deviceDER, role: .host)
        let client = try DirectPeerIdentity(local: device, peerDER: serverDER, role: .client)
        let otherClient = try DirectPeerIdentity(local: other, peerDER: serverDER, role: .client)
        // No private key is involved on the checking side.
        let verifier = try DirectPeerVerifier(localDER: serverDER, peerDER: deviceDER, role: .host)
        XCTAssertEqual(verifier.pairID, host.pairID)
        XCTAssertEqual(DirectPeerVerifier.pairID(host: serverDER, client: deviceDER), client.pairID)
        try verifier.verify(payload, signature: client.sign(payload, for: .wake), for: .wake)

        // Not the host's own signature, another purpose or another pairing.
        XCTAssertThrowsError(try verifier.verify(payload, signature: host.sign(payload, for: .wake), for: .wake))
        XCTAssertThrowsError(try verifier.verify(payload, signature: client.sign(payload, for: .invitation), for: .wake))
        XCTAssertThrowsError(try verifier.verify(payload, signature: otherClient.sign(payload, for: .wake),
                                                 for: .wake))
        for der in [Data(), Data(count: 8193), serverDER, Data(deviceDER.dropLast())] {
            XCTAssertThrowsError(try DirectPeerVerifier(localDER: serverDER, peerDER: der, role: .host))
        }
    }

    func testRejectsSelfMalformedCertificatesAndMismatchedLocalKey() throws {
        let server = try ClientCredentials.generate()
        let device = try ClientCredentials.generate()
        let serverDER = try ClientCredentials.certificateDER(server.certificate)
        let deviceDER = try ClientCredentials.certificateDER(device.certificate)
        for der in [Data(), Data(count: 8193), serverDER, Data(deviceDER.dropLast())] {
            XCTAssertThrowsError(try DirectPeerIdentity(local: server, peerDER: der, role: .host))
        }
        let mismatched = ClientCredentials(id: device.id, certificate: device.certificate, privateKey: server.privateKey)
        XCTAssertThrowsError(try DirectPeerIdentity(local: mismatched, peerDER: serverDER, role: .client))
    }

    func testOnlySavedDaylightPairingsCanObtainAnIdentityAndForgetRevokesAccess() async throws {
        let server = try ClientCredentials.generate()
        let device = try ClientCredentials.generate()
        let serverDER = try ClientCredentials.certificateDER(server.certificate)
        let deviceDER = try ClientCredentials.certificateDER(device.certificate)
        let store = MemoryStore()
        let client = SunshineSessionClient(store: store)
        for marker: Bool? in [nil, false] {
            store.save(Pairing(client: device, serverDER: serverDER, daylight: marker), for: server.id)
            do {
                _ = try await client.directPeerIdentity(for: server.id)
                XCTFail("Enabled direct connections for a legacy or Sunshine host")
            } catch { XCTAssertEqual(error as? SessionError, .missingPairing) }
        }
        store.save(Pairing(client: device, serverDER: serverDER, daylight: true), for: server.id)
        let identity = try await client.directPeerIdentity(for: server.id)
        let host = try DirectPeerIdentity(local: server, peerDER: deviceDER, role: .host)
        try host.verify(payload, signature: identity.sign(payload, for: .invitation), for: .invitation)
        try await client.forget(id: server.id)
        do {
            _ = try await client.directPeerIdentity(for: server.id)
            XCTFail("Issued a new identity after forgetting the computer")
        } catch { XCTAssertEqual(error as? SessionError, .missingPairing) }
    }
}
