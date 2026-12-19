import DaylightHosts
import XCTest
@testable import DaylightPairing

/// Supply HTTP replies in memory. No sockets or saved pairings are involved.
final class SharingInvitationTests: XCTestCase {
    private let id = UUID()
    private let host = "192.168.12.90"

    private func client(verifiedIP: String) throws -> SunshineSessionClient {
        let endpoint = try HostEndpoint(parsing: host)
        let store = MemoryStore()
        let identity = try ClientCredentials.generate()
        let der = try ClientCredentials.certificateDER(identity.certificate)
        store.save(Pairing(client: identity, serverDER: der), for: id)
        return SunshineSessionClient(store: store) { [id, endpoint] http, path, _, _ in
            XCTAssertEqual(http.endpoint, endpoint)
            if path == "/serverinfo" {
                // The initial anonymous response is never a trusted destination.
                let ip = http.trust == nil ? "10.0.0.30" : verifiedIP
                let data = Data("""
                <root status_code="200"><DaylightHostVersion>1</DaylightHostVersion><uniqueid>\(id)</uniqueid><HttpsPort>47984</HttpsPort>
                <PairStatus>1</PairStatus><LocalIP>\(ip)</LocalIP></root>
                """.utf8)
                return SunshineHTTP.Reply(body: data, authenticatedPeer: http.trust == nil ? nil : DaylightIPv4(endpoint.host))
            }
            XCTAssertEqual(path, "/daylight-share")
            XCTAssertNotNil(http.trust)
            XCTAssertEqual(verifiedIP, endpoint.host)
            let ticket = Data(repeating: 7, count: 32).base64EncodedString()
            let data = Data("""
            <root status_code="200"><version>1</version><port>49000</port>
            <binding>\(ticket)</binding><host>10.0.0.33</host></root>
            """.utf8)
            return SunshineHTTP.Reply(body: data, authenticatedPeer: DaylightIPv4(endpoint.host))
        }
    }

    func testTicketUsesTheNumericControlPeerAndIgnoresRedirects() async throws {
        let endpoint = try HostEndpoint(parsing: host)
        let client = try client(verifiedIP: endpoint.host)
        let invitation = try await client.sharingInvitation(id: id, endpoint: endpoint)
        XCTAssertEqual(invitation.address.literal, endpoint.host)
        XCTAssertEqual(invitation.port, 49000)
    }

    func testMismatchedControlPeerCannotIssueAnInvitation() async throws {
        let endpoint = try HostEndpoint(parsing: host)
        let client = try client(verifiedIP: "192.168.12.91")
        do {
            _ = try await client.sharingInvitation(id: id, endpoint: endpoint)
            XCTFail("The authenticated host disagreed with the selected destination")
        } catch { XCTAssertEqual(error as? SessionError, .invalidResponse) }
    }

    func testRejectsNamesAndPublicAddressesBeforeLookup() async throws {
        let client = SunshineSessionClient(store: MemoryStore()) { _, _, _, _ in
            XCTFail("Unexpected request")
            throw SessionError.invalidResponse
        }
        for name in ["desktop.local", "192.0.2.10", "::1"] {
            let other = try HostEndpoint(parsing: name)
            do {
                _ = try await client.sharingInvitation(id: id, endpoint: other)
                XCTFail("Unexpected sharing invitation")
            } catch { XCTAssertEqual(error as? SessionError, .invalidResponse) }
        }
    }
}
