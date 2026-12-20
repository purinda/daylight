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

        let signature = try host.sign(payload)
        XCTAssertEqual(signature.count, 256)
        try client.verify(payload, signature: signature)
        try host.verify(payload, signature: client.sign(payload))

        // Check the exact signed bytes independently, including direction.
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, serverDER as CFData))
        let key = try XCTUnwrap(SecCertificateCopyKey(cert))
        let prefix = Data("Daylight/Direct/Claim/v1\0".utf8) + host.pairID
        for sender in [UInt8(1), UInt8(2)] {
            let message = prefix + Data([sender]) + payload
            XCTAssertEqual(SecKeyVerifySignature(key, .rsaSignatureMessagePSSSHA256,
                                                 message as CFData, signature as CFData, nil), sender == 1)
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
        let signature = try host.sign(payload)
        XCTAssertNotEqual(client.pairID, otherClient.pairID)
        XCTAssertThrowsError(try host.verify(payload, signature: signature))
        XCTAssertThrowsError(try otherClient.verify(payload, signature: signature))
        XCTAssertThrowsError(try client.verify(payload, signature: otherHost.sign(payload)))

        var modified = payload
        modified[0] ^= 1
        XCTAssertThrowsError(try client.verify(modified, signature: signature))
        var invalid = signature
        invalid[255] ^= 1
        XCTAssertThrowsError(try client.verify(payload, signature: invalid))
        for length in [0, 63, 65] {
            XCTAssertThrowsError(try host.sign(Data(count: length)))
            XCTAssertThrowsError(try client.verify(Data(count: length), signature: signature))
        }
        for length in [0, 255, 257] {
            XCTAssertThrowsError(try client.verify(payload, signature: Data(count: length)))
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
                XCTFail("Enabled rendezvous for a legacy or Sunshine host")
            } catch { XCTAssertEqual(error as? SessionError, .missingPairing) }
        }
        store.save(Pairing(client: device, serverDER: serverDER, daylight: true), for: server.id)
        let identity = try await client.directPeerIdentity(for: server.id)
        let host = try DirectPeerIdentity(local: server, peerDER: deviceDER, role: .host)
        try host.verify(payload, signature: identity.sign(payload))
        try await client.forget(id: server.id)
        do {
            _ = try await client.directPeerIdentity(for: server.id)
            XCTFail("Issued a new identity after forgetting the computer")
        } catch { XCTAssertEqual(error as? SessionError, .missingPairing) }
    }
}
