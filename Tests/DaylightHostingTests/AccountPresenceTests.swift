import DaylightDiscovery
import XCTest
@testable import DaylightHosting

@MainActor
final class AccountPresenceTests: LoopbackTestCase {
    func testUnavailableDirectoryDoesNotPreventLocalPairing() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        let directory = try AccountDiscovery(baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:47996")),
                                             token: String(repeating: "0", count: 64))
        model.configureDirectory(directory)
        model.start()
        try await fixture.wait { model.hosting }
        _ = try await fixture.pair(model)
        XCTAssertTrue(model.hosting)
        XCTAssertNotNil(model.selectedDevice)
        XCTAssertNil(model.issue)
    }

    #if DAYLIGHT_COORDINATOR_TESTS
    func testHostPublishesOnlyWhileRunningAndSignedIn() async throws {
        let device = try testDirectory("HOST")
        let viewer = try testDirectory("CLIENT")
        let unrelated = try testDirectory("OTHER")
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.configureDirectory(device)
        let initial = try await viewer.hosts()
        XCTAssertTrue(initial.isEmpty)
        model.start()
        try await fixture.wait { model.hosting }
        let id = try XCTUnwrap(model.hostedID)
        func expectName(_ name: String?) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while try await viewer.hosts().first(where: { $0.id == id })?.name != name {
                guard ContinuousClock.now < deadline else { return XCTFail("Host advertisement did not converge") }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        try await expectName(model.name)
        let hidden = try await unrelated.hosts()
        XCTAssertTrue(hidden.isEmpty)
        model.configureDirectory(nil)
        try await expectName(nil)
        XCTAssertTrue(model.hosting)

        // Reconfigure rapidly, including returning to a previously used
        // identity. An old withdrawal may not erase the new registration.
        model.configureDirectory(device)
        try await expectName(model.name)
        model.configureDirectory(unrelated)
        model.configureDirectory(device)
        try await Task.sleep(for: .milliseconds(100))
        try await expectName(model.name)
        let stillHidden = try await unrelated.hosts()
        XCTAssertTrue(stillHidden.isEmpty)
        model.stop()
        try await expectName(nil)
        XCTAssertNil(model.hostedID)
    }
    #endif
}

#if DAYLIGHT_COORDINATOR_TESTS
func testDirectory(_ role: String) throws -> AccountDiscovery {
    let env = ProcessInfo.processInfo.environment
    let port = try XCTUnwrap(env["DAYLIGHT_TEST_DISCOVERY_PORT"].flatMap(UInt16.init))
    let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
    return try AccountDiscovery(baseURL: url, token: XCTUnwrap(env["DAYLIGHT_TEST_\(role)_TOKEN"]))
}
#endif
