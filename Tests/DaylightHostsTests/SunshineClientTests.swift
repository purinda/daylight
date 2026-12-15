import Foundation
import Network
import XCTest
@testable import DaylightHosts

final class SunshineClientTests: XCTestCase {
    private let body = "<root status_code='200'><uniqueid>pc-1</uniqueid><hostname>Linux</hostname></root>"

    func testFetchesOnlyPublicMetadataOnSelectedPort() async throws {
        let endpoint = try await serve("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + body) { request in
            XCTAssertTrue(request.hasPrefix("GET /serverinfo HTTP/1.1\r\n"))
            XCTAssertFalse(request.lowercased().contains("authorization:"))
            XCTAssertFalse(request.lowercased().contains("cookie:"))
        }
        let info = try await SunshineClient().serverInfo(at: endpoint)
        XCTAssertEqual(info, ServerInfo(id: "pc-1", name: "Linux"))
    }

    func testRefusesRedirectAndUnsuccessfulHTTPStatus() async throws {
        let destination = try await serve("HTTP/1.1 200 OK\r\n\r\n" + body) { _ in
            XCTFail("Followed a redirect")
        }
        for header in [
            "302 Found\r\nLocation: http://127.0.0.1:\(destination.port)/serverinfo",
            "401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"Test\"",
            "500 Internal Server Error"
        ] {
            try await expectFailure("HTTP/1.1 \(header)\r\n\r\n" + body, .invalidResponse)
        }
    }

    func testBoundsDeclaredAndStreamedLengths() async throws {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\nContent-Length: 99999999\r\n\r\n"
        try await expectFailure(header + body, .responseTooLarge, holdOpen: true)
        let data = String(repeating: "x", count: 65537)
        try await expectFailure("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + data, .responseTooLarge)
    }

    func testCancellationDuringResponse() async throws {
        let started = expectation(description: "Partial response sent")
        let partial = "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\nContent-Length: 1000\r\n\r\n<root"
        let endpoint = try await serve(partial, holdOpen: true, sent: started)
        let task = Task { try await SunshineClient().serverInfo(at: endpoint) }
        await fulfillment(of: [started], timeout: 2)
        let before = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled fetch returned a host")
        } catch is CancellationError {
            XCTAssertLessThan(before.duration(to: .now), .seconds(2))
        }
    }

    private func expectFailure(_ response: String, _ expected: HostError, holdOpen: Bool = false,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let endpoint = try await serve(response, holdOpen: holdOpen)
        do {
            _ = try await SunshineClient().serverInfo(at: endpoint)
            XCTFail("Unexpected success", file: file, line: line)
        } catch let error as HostError {
            XCTAssertEqual(error, expected, file: file, line: line)
        }
    }

    /// A real HTTP exchange on an ephemeral port bound only to IPv4 loopback.
    private func serve(_ response: String, holdOpen: Bool = false, sent: XCTestExpectation? = nil,
                       inspect: @escaping @Sendable (String) -> Void = { _ in }) async throws -> HostEndpoint {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        addTeardownBlock { listener.cancel() }
        let ready = expectation(description: "Loopback listener ready")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        let queue = DispatchQueue(label: "DaylightHostsTests.HTTP")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                inspect(String(decoding: data ?? Data(), as: UTF8.self))
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    sent?.fulfill()
                    if holdOpen {
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                            connection.cancel()
                        }
                    } else {
                        connection.cancel()
                    }
                })
            }
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 2)
        let port = try XCTUnwrap(listener.port)
        return try HostEndpoint(host: "127.0.0.1", port: Int(port.rawValue))
    }
}
