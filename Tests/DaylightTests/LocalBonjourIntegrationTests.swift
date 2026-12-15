#if DAYLIGHT_LOCAL_DNSSD_TESTS
import Network
import XCTest
import dnssd
@testable import Daylight
@testable import DaylightDiscovery

final class LocalBonjourIntegrationTests: XCTestCase {
    /// Exercise both production modules without contacting a computer on the LAN.
    @MainActor
    func testDiscoverSelectAddReopenAndForget() async throws {
        let id = UUID()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let ready = expectation(description: "Loopback server listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        let queue = DispatchQueue(label: "DaylightTests.Loopback")
        let body = "<root status_code='200'><uniqueid>\(id)</uniqueid><hostname>Studio</hostname></root>"
        let response = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 2)
        let port = try XCTUnwrap(listener.port).rawValue

        let local = kDNSServiceInterfaceIndexLocalOnly
        let name = "Daylight-\(id)"
        var registration: DNSServiceRef?
        let result = DNSServiceRegister(
            &registration, 0, local, name, "_nvstream._tcp", "local.",
            "127.0.0.1.", port.bigEndian, 0, nil, nil, nil
        )
        XCTAssertEqual(result, 0)
        let ref = try XCTUnwrap(registration)
        defer { DNSServiceRefDeallocate(ref) }
        XCTAssertEqual(DNSServiceSetDispatchQueue(ref, .main), 0)

        let discovery = ComputerDiscovery(client: SunshineBonjour(interface: local))
        discovery.start()
        defer { discovery.stop() }
        func match() -> DiscoveredComputer? {
            discovery.computers.first { $0.name == name }
        }
        for _ in 0..<100 where match() == nil && discovery.message == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(discovery.message)
        let row = try XCTUnwrap(match())
        guard row.host == "127.0.0.1", row.port == Int(port) else {
            return XCTFail("Refusing to contact anything except our loopback server")
        }

        let directory = FileManager.default.temporaryDirectory.appending(path: id.uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Computers.json")
        let library = ComputerLibrary(file: file)
        let model = AddComputerModel()
        model.select(row)
        XCTAssertNil(model.lookupTask)
        XCTAssertTrue(library.computers.isEmpty)
        model.add(to: library) {}
        await model.lookupTask?.value
        XCTAssertNil(model.error)
        let reopened = ComputerLibrary(file: file)
        let saved = try XCTUnwrap(reopened.selected)
        XCTAssertEqual(saved.name, "Studio")
        XCTAssertEqual(saved.id, id)
        XCTAssertEqual(saved.endpoint.port, Int(port))
        try reopened.forget(saved)
        XCTAssertTrue(ComputerLibrary(file: file).computers.isEmpty)
    }
}
#endif
