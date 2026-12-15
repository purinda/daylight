import Security
import XCTest
@testable import DaylightPairing

final class CredentialsTests: XCTestCase {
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
