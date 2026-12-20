#if DAYLIGHT_COORDINATOR_TESTS
import Darwin
import DaylightDiscovery
import DaylightHosts
import XCTest
@testable import Daylight
@testable import DaylightHosting
@testable import DaylightPairing

/// The two native models, two device credentials and the Rust coordinator.
/// No physical display, user input, audio output or shared pasteboard.
@MainActor
final class DirectRetryJourneyTests: LoopbackTestCase {
    func testLocalFailureRequiresConsentBeforeThePairedDesktopOpens() async throws {
        let coordinator = try testCoordinator()
        let fixture = try HostPanelFixture()
        let host = await fixture.makeModel()
        host.configureDirectory(try testDirectory("HOST"), coordinator: coordinator)
        host.start()
        defer { host.stop() }
        try await fixture.wait { host.hosting }
        let id = try XCTUnwrap(host.hostedID)
        let (client, _) = try await fixture.pair(host, access: HostAccess(connections: true))
        let directory = try testDirectory("CLIENT")
        let hosts = AccountHostList()
        hosts.configure(discovery: directory)
        hosts.start()
        defer { hosts.stop() }
        try await until(.seconds(13)) { hosts.host(id: id) != nil }

        // Keep a local TCP port bound but not listening. The LAN lookup
        // fails without contacting a service on the developer's machine.
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard socket >= 0 else { throw POSIXError(.EIO) }
        defer { close(socket) }
        let endpoint = try unreachableAddress(socket)
        let saved = try SavedComputer(info: ServerInfo(id: id.uuidString, name: "Harbor"), endpoint: endpoint)
        let session = SessionModel(client: client)
        session.internet = AccountInternetRoute(hosts: hosts, desktops: DirectDesktopConnector(
            client: client, directory: directory, coordinator: coordinator
        ))
        defer { session.disconnect() }
        await session.refreshPairing(for: saved)
        XCTAssertEqual(session.pairing[id], .daylight)

        session.connect(saved)
        await session.operation?.value
        let first = try XCTUnwrap(session.failure)
        XCTAssertEqual(first.offer?.label, "Try Over the Internet")
        XCTAssertFalse(session.busy)
        session.declineInternet(first.id)
        session.connectOverInternet(first.id)
        XCTAssertFalse(session.busy)
        XCTAssertNil(fixture.granted)

        session.connect(saved)
        await session.operation?.value
        let prompt = try XCTUnwrap(session.failure)
        XCTAssertNotEqual(first.id, prompt.id)
        session.connectOverInternet(prompt.id)
        XCTAssertTrue(session.overInternet)
        await session.operation?.value
        XCTAssertNil(session.failure, session.failure?.message ?? "")
        XCTAssertEqual(session.phase, .playing)
        XCTAssertFalse(session.inputAllowed)
        XCTAssertFalse(session.captured)
        try await fixture.wait { host.connected && (session.surface?.frameSize.width ?? 0) > 0 }
        XCTAssertEqual(host.sessionAddress, "Direct internet connection")
        XCTAssertEqual(session.host?.endpoint, endpoint)
        session.disconnect()
        await session.operation?.value
        try await fixture.wait { host.session == nil }
        XCTAssertFalse(session.overInternet)
        XCTAssertTrue(host.hosting)
    }

    private func unreachableAddress(_ socket: Int32) throws -> HostEndpoint {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(address.sin_len)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, length) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        return try HostEndpoint(host: "127.0.0.1", port: Int(UInt16(bigEndian: address.sin_port)))
    }
}
#endif
