import DaylightHosts
import XCTest
@testable import DaylightPairing

final class TransportTests: XCTestCase {
    func testRequestTimesOutEvenWhenServerKeepsConnectionOpen() async throws {
        let server = try LoopbackServer(queue: DispatchQueue(label: "test.timeout")) { _, _ in nil }
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: server.port)
        let http = SunshineHTTP(endpoint: endpoint, trust: nil)
        do {
            _ = try await http.request("/serverinfo", query: "", timeout: 0.2)
            XCTFail("Expected timeout")
        } catch {
            XCTAssertEqual(error as? SessionError, .timedOut)
        }
        withExtendedLifetime(server) {}
    }

    func testMTLSAndChangedPin() async throws {
        try await checkTLS(.TLSv12)
        try await checkTLS(.TLSv13)
    }

    private func checkTLS(_ version: tls_protocol_version_t) async throws {
        let server = try ClientCredentials.generate()
        let client = try ClientCredentials.generate()
        let pin = try ClientCredentials.certificateDER(server.certificate)
        let clientDER = try ClientCredentials.certificateDER(client.certificate)
        let host = try LoopbackServer(queue: DispatchQueue(label: "test.tls"), identity: server.identity(), maxTLS: version,
                                      verify: { $0 == clientDER }) { _, _ in "verified" }
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: host.port)
        let authenticated = try SunshineHTTP(endpoint: endpoint, trust: .init(
            port: host.port, identity: client.identity(), serverDER: pin))
        let body = try await authenticated.request("/serverinfo", query: "")
        XCTAssertEqual(body, Data("verified".utf8))

        let changed = try SunshineHTTP(endpoint: endpoint, trust: .init(
            port: host.port, identity: client.identity(), serverDER: clientDER))
        do {
            _ = try await changed.request("/serverinfo", query: "")
            XCTFail("Accepted a changed server certificate")
        } catch {
            XCTAssertEqual(error as? SessionError, .changedCertificate)
        }
        withExtendedLifetime(host) {}
    }
}
