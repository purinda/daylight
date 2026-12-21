import XCTest
@testable import DaylightDiscovery

final class AccountDiscoveryTests: XCTestCase {
    private let token = String(repeating: "0123456789abcdef", count: 4)
    private let hostID = "cf6dd78d-5022-4a67-87c6-1ec5a0614c5c"
    private let reserved = ["00000000-0000-0000-0000-000000000000", "ffffffff-ffff-ffff-ffff-ffffffffffff"]

    func testRequiresAnHTTPSOriginOrExplicitLoopbackPort() throws {
        for value in ["https://example.org", "https://example.org:8443/", "http://127.0.0.1:54123"] {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertNoThrow(try AccountDiscovery(baseURL: url, token: token))
        }
        for value in [
            "http://example.org:54123", "http://localhost:54123", "http://127.0.0.1",
            "http://127.0.0.1:80", "http://127.0.0.1:54123@example.org",
            "http://127.0.0.1.example.org:54123", "http://127.0.0.2:54123",
            "https://user:pass@example.org", "https://example.org:0", "https://example.org/v1",
            "https://example.org/?q", "https://example.org/#fragment", "file:///v1/hosts"
        ] {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertThrowsError(try AccountDiscovery(baseURL: url, token: token), value) {
                XCTAssertEqual($0 as? AccountDiscovery.Failure, .invalidOrigin)
            }
        }
    }

    func testOnlyAccepts64LowercaseHexDigits() throws {
        let url = try XCTUnwrap(URL(string: "https://example.org"))
        for value in ["", String(token.dropLast()), token + "0", token.uppercased(),
                      "g" + token.dropFirst(), "\n" + token.dropFirst(), String(repeating: "é", count: 32)] {
            XCTAssertThrowsError(try AccountDiscovery(baseURL: url, token: value)) {
                XCTAssertEqual($0 as? AccountDiscovery.Failure, .invalidCredential)
            }
        }
    }

    func testEmptyAndFullDirectoryWithUnicodeAndRepeatedDisplayNames() throws {
        XCTAssertEqual(try decode([]), [])
        let name = String(repeating: "é", count: 64)
        let rows = (0..<32).map { _ in ["id": UUID().uuidString.lowercased(), "name": name] }
        let hosts = try decode(rows)
        XCTAssertEqual(hosts.map { $0.id.uuidString.lowercased() }, rows.compactMap { $0["id"] })
        XCTAssertTrue(hosts.allSatisfy { $0.name == name })
        XCTAssertThrowsError(try decode(rows + [["id": UUID().uuidString, "name": "Extra"]]))
    }

    func testRejectsMalformedAndAmbiguousDirectoriesAsAWhole() throws {
        let valid = ["id": hostID, "name": "Studio"]
        for row in [
            ["id": hostID.uppercased(), "name": "Duplicate"],
            ["id": "not-a-uuid", "name": "Studio"], ["name": "Studio"], ["id": hostID]
        ] {
            XCTAssertThrowsError(try decode([valid, row]))
        }
        for value in ["{}", "[]", "{\"hosts\":null}", "{\"hosts\":[1]}", "{"] {
            XCTAssertThrowsError(try AccountDiscovery.decodeHosts(Data(value.utf8)))
        }
        XCTAssertThrowsError(try AccountDiscovery.decodeHosts(Data(repeating: 32, count: 16 * 1024 + 1))) {
            XCTAssertEqual($0 as? AccountDiscovery.Failure, .responseTooLarge)
        }
    }

    func testRejectsReservedIDsAndUnsafeNamesInBothDirections() async throws {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:54123"))
        let device = try AccountDiscovery(baseURL: url, token: token)
        for value in reserved {
            XCTAssertThrowsError(try decode([["id": value, "name": "Studio"]]))
            let id = try XCTUnwrap(UUID(uuidString: value))
            try await expect(.invalidHost) { try await device.publish(id: id, name: "Studio") }
            try await expect(.invalidHost) { try await device.withdraw(id: id) }
        }
        for name in ["", " Studio", "Studio\u{a0}", "Mac\nPro", "Mac\u{7f}", "A\u{2028}B",
                     "A\u{202e}B", "A\u{2066}B", String(repeating: "é", count: 65)] {
            XCTAssertThrowsError(try decode([["id": hostID, "name": name]]))
            try await expect(.invalidHost) { try await device.publish(id: UUID(), name: name) }
        }
    }

    func testOnlyCredentialRefusalsInvalidateTheCurrentDeviceSession() async throws {
        let route = StubDirectory.route([.status(403), .status(503), .failure(.timedOut),
                                         .status(401), .status(401)], in: self)
        let rejections = Recorder<Bool>()
        let device = try AccountDiscovery(baseURL: XCTUnwrap(URL(string: "https://\(route.host)")), token: token,
                                          protocols: [StubDirectory.self], pause: { _ in }, random: { 1 },
                                          onUnauthorized: { rejections.append(true) })
        for failure in [AccountDiscovery.Failure.httpStatus(403), .httpStatus(503), .transport(.timedOut)] {
            try await expect(failure) { _ = try await device.hosts() }
        }
        XCTAssertTrue(rejections.values.isEmpty)
        try await expect(.httpStatus(401)) { _ = try await device.hosts() }
        XCTAssertEqual(rejections.values.count, 1)
        try await expect(.httpStatus(401)) {
            _ = try await device.connectionRequests(for: UUID(), after: nil, wait: .seconds(25))
        }
        XCTAssertEqual(rejections.values.count, 2)
    }

    private func decode(_ rows: [[String: String]]) throws -> [AccountHost] {
        try AccountDiscovery.decodeHosts(JSONEncoder().encode(["hosts": rows]))
    }

    private func expect(_ failure: AccountDiscovery.Failure, file: StaticString = #filePath,
                        line: UInt = #line, _ operation: () async throws -> Void) async throws {
        do {
            try await operation()
            XCTFail("Unexpected success", file: file, line: line)
        } catch let error as AccountDiscovery.Failure {
            XCTAssertEqual(error, failure, file: file, line: line)
        }
    }

    #if DAYLIGHT_COORDINATOR_TESTS
    private func directory(_ role: String? = nil) throws -> AccountDiscovery {
        let environment = ProcessInfo.processInfo.environment
        let port = try XCTUnwrap(environment["DAYLIGHT_TEST_DISCOVERY_PORT"].flatMap(UInt16.init))
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        if let role {
            return try AccountDiscovery(baseURL: url, token: XCTUnwrap(environment["DAYLIGHT_TEST_\(role)_TOKEN"]))
        }
        let unknown = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        return try AccountDiscovery(baseURL: url, token: unknown)
    }

    func testRealCoordinatorDeliversAndWithdrawsOnlyWithinTheAccount() async throws {
        let host = try directory("HOST")
        let client = try directory("CLIENT")
        let other = try directory("OTHER")
        let id = UUID()
        let payload = Data(repeating: 0xff, count: 512)
        try await host.publish(id: id, name: "Harbor")
        try await expect(.httpStatus(404)) { _ = try await other.requestConnection(to: id, payload: payload) }
        let receipt = try await client.requestConnection(to: id, payload: payload)
        let retry = try await client.requestConnection(to: id, payload: payload)
        XCTAssertEqual(retry.id, receipt.id)
        try await expect(.httpStatus(404)) {
            _ = try await other.connectionRequests(for: id, after: nil, wait: .zero)
        }
        try await expect(.httpStatus(403)) {
            _ = try await client.connectionRequests(for: id, after: nil, wait: .zero)
        }
        try await other.cancelConnectionRequest(receipt.id, to: id)
        let first = try await host.connectionRequests(for: id, after: nil, wait: .zero)
        XCTAssertEqual(first.requests, [ConnectionRequest(id: receipt.id, payload: payload)])
        let repeated = try await host.connectionRequests(for: id, after: nil, wait: .zero)
        XCTAssertEqual(repeated.requests, first.requests)
        let acknowledged = try await host.connectionRequests(for: id, after: repeated.cursor, wait: .zero)
        XCTAssertTrue(acknowledged.requests.isEmpty)
        let next = try await client.requestConnection(to: id, payload: Data([0, 1]))
        try await client.cancelConnectionRequest(next.id, to: id)
        let withdrawn = try await host.connectionRequests(for: id, after: acknowledged.cursor, wait: .zero)
        XCTAssertTrue(withdrawn.requests.isEmpty)
        try await host.withdraw(id: id)
    }

    func testRealCoordinatorScopesListingsAndOwnershipByCredential() async throws {
        let host = try directory("HOST")
        let client = try directory("CLIENT")
        let other = try directory("OTHER")
        let denied = try directory()
        let id = UUID()

        try await expect(.httpStatus(401)) { _ = try await denied.hosts() }
        try await host.publish(id: id, name: "Mac Studio")
        let visible = try await client.hosts()
        XCTAssertEqual(visible.first { $0.id == id }?.name, "Mac Studio")
        let unrelated = try await other.hosts()
        XCTAssertFalse(unrelated.contains { $0.id == id })
        try await expect(.httpStatus(403)) { try await client.publish(id: id, name: "New name") }
        try await expect(.httpStatus(403)) { try await client.withdraw(id: id) }

        try await host.publish(id: id, name: "Studio — Office")
        let renewed = try await client.hosts()
        XCTAssertEqual(renewed.first { $0.id == id }?.name, "Studio — Office")
        try await host.withdraw(id: id)
        try await host.withdraw(id: id)
        let remaining = try await client.hosts()
        XCTAssertFalse(remaining.contains { $0.id == id })
    }
    #endif
}
