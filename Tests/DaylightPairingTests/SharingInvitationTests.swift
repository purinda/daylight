import DaylightHosts
import XCTest
@testable import DaylightPairing

/// Supply HTTP replies in memory. No sockets or saved pairings are involved.
final class SharingInvitationTests: XCTestCase {
    private let id = UUID()
    private let launchID = UUID()
    private let host = "192.168.12.90"

    private func client(verifiedIP: String, echo: Bool = true, substitute: UUID? = nil) throws -> SunshineSessionClient {
        let endpoint = try HostEndpoint(parsing: host)
        let launch = launchID.uuidString.replacingOccurrences(of: "-", with: "")
        let returned = substitute?.uuidString.replacingOccurrences(of: "-", with: "") ?? launch
        let store = MemoryStore()
        let identity = try ClientCredentials.generate()
        let der = try ClientCredentials.certificateDER(identity.certificate)
        store.save(Pairing(client: identity, serverDER: der), for: id)
        return SunshineSessionClient(store: store) { [id, endpoint] http, path, query, _ in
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
            XCTAssertEqual(query, "version=1&launch=\(launch)&destination=macDownloads")
            XCTAssertNotNil(http.trust)
            XCTAssertEqual(verifiedIP, endpoint.host)
            let ticket = Data(repeating: 7, count: 32).base64EncodedString()
            let data = Data("""
            <root status_code="200"><version>1</version><port>49000</port>
            \(echo ? "<launch>\(returned)</launch>" : "")
            <binding>\(ticket)</binding><host>10.0.0.33</host></root>
            """.utf8)
            return SunshineHTTP.Reply(body: data, authenticatedPeer: DaylightIPv4(endpoint.host))
        }
    }

    func testTicketUsesTheNumericControlPeerAndIgnoresRedirects() async throws {
        let endpoint = try HostEndpoint(parsing: host)
        let client = try client(verifiedIP: endpoint.host)
        let request = SharingRequest(hostID: id, endpoint: endpoint, launchID: launchID)
        let invitation = try await client.sharingInvitation(for: request)
        XCTAssertEqual(invitation.address.literal, endpoint.host)
        XCTAssertEqual(invitation.port, 49000)
    }

    func testTicketMustIdentifyTheRequestedLaunch() async throws {
        let endpoint = try HostEndpoint(parsing: host)
        let request = SharingRequest(hostID: id, endpoint: endpoint, launchID: launchID)
        for client in try [client(verifiedIP: host, echo: false), client(verifiedIP: host, substitute: UUID())] {
            do {
                _ = try await client.sharingInvitation(for: request)
                XCTFail("Accepted a ticket without a matching launch")
            } catch let error as SessionError { XCTAssertEqual(error, .invalidResponse) }
        }
    }

    func testMismatchedControlPeerCannotIssueAnInvitation() async throws {
        let endpoint = try HostEndpoint(parsing: host)
        let client = try client(verifiedIP: "192.168.12.91")
        do {
            let request = SharingRequest(hostID: id, endpoint: endpoint, launchID: launchID)
            _ = try await client.sharingInvitation(for: request)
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
                let request = SharingRequest(hostID: id, endpoint: other, launchID: launchID)
                _ = try await client.sharingInvitation(for: request)
                XCTFail("Unexpected sharing invitation")
            } catch { XCTAssertEqual(error as? SessionError, .invalidResponse) }
        }
    }
}
