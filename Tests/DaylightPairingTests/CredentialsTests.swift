import Security
import XCTest
@testable import DaylightPairing

final class CredentialsTests: XCTestCase {
    func testPairingLabelSurvivesReloadAndIsRemovedOnForget() async throws {
        let id = UUID()
        let credentials = try ClientCredentials.generate()
        let der = try ClientCredentials.certificateDER(credentials.certificate)
        let store = MemoryStore()
        let client = SunshineSessionClient(store: store)
        for (marker, status): (Bool?, PairingStatus) in [(nil, .paired), (false, .paired), (true, .daylight)] {
            // A nil marker encodes the previous two-field Keychain record.
            let pairing = Pairing(client: credentials, serverDER: der, daylight: marker)
            let data = try PropertyListEncoder().encode(pairing)
            store.save(try PropertyListDecoder().decode(Pairing.self, from: data), for: id)
            let actual = await client.pairingStatus(id: id)
            XCTAssertEqual(actual, status)
            let local = await client.localPairing(id: id)
            XCTAssertEqual(local?.clientID, credentials.id)
        }
        try await client.forget(id: id)
        let forgotten = await client.pairingStatus(id: id)
        XCTAssertEqual(forgotten, .unpaired)
        let removed = await client.localPairing(id: id)
        XCTAssertNil(removed)
    }

    func testGeneratedIdentityRoundTripsWithoutKeychain() throws {
        let credentials = try ClientCredentials.generate()
        let certificate = try ClientCredentials.certificateDER(credentials.certificate)
        let pairing = Pairing(client: credentials, serverDER: certificate)
        let data = try PropertyListEncoder().encode(pairing)
        let restored = try PropertyListDecoder().decode(Pairing.self, from: data)
        let identity = try restored.client.identity()
        var cert: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(identity, &cert), errSecSuccess)
        XCTAssertEqual(SecCertificateCopyData(try XCTUnwrap(cert)) as Data, certificate)
        XCTAssertEqual(restored.client.uniqueID, credentials.uniqueID)
        XCTAssertNotEqual(try ClientCredentials.generate().uniqueID, credentials.uniqueID)
    }

    func testRejectsMultipleCertificatesInPin() throws {
        let pem = try ClientCredentials.generate().certificate
        XCTAssertThrowsError(try ClientCredentials.certificateDER(pem + pem))
    }
}
