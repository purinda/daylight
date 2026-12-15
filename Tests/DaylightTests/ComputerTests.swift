import DaylightDiscovery
import DaylightHosts
import XCTest
@testable import Daylight

final class ComputerTests: XCTestCase {
    private func temporaryFile() -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appending(path: "Computers.json")
    }

    private let studio = DiscoveredComputer(
        id: "studio", name: "Studio", host: "studio.local", port: 48989)

    @MainActor
    func testExplicitAddUsesAdvertisedPortAndPersistsOnlyHostMetadata() async throws {
        let file = temporaryFile()
        let library = ComputerLibrary(file: file)
        XCTAssertNil(library.loadError)
        let expected = try HostEndpoint(host: studio.host, port: studio.port)
        let id = UUID()
        let model = AddComputerModel { endpoint in
            XCTAssertEqual(endpoint, expected)
            return ServerInfo(id: id.uuidString, name: " Studio Linux ")
        }
        model.select(studio)
        XCTAssertTrue(library.computers.isEmpty)
        XCTAssertNil(model.lookupTask)

        var completed = false
        model.add(to: library) { completed = true }
        await model.lookupTask?.value
        XCTAssertTrue(completed)
        XCTAssertEqual(library.selected?.id, id)
        XCTAssertEqual(library.selected?.endpoint, expected)
        XCTAssertEqual(library.selected?.name, "Studio Linux")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        let item = try XCTUnwrap((json as? [[String: Any]])?.first)
        XCTAssertEqual(Set(item.keys), ["id", "endpoint", "name"])
        let reloaded = ComputerLibrary(file: file)
        XCTAssertEqual(reloaded.computers, library.computers)
        try reloaded.forget(XCTUnwrap(reloaded.selected))
        XCTAssertNil(reloaded.selection)
        XCTAssertTrue(ComputerLibrary(file: file).computers.isEmpty)
    }

    @MainActor
    func testManualEntryReplacesSelectionAndEmptyNameUsesHost() async throws {
        let library = ComputerLibrary(file: temporaryFile())
        let address = try HostEndpoint(parsing: "192.0.2.8:47989")
        let model = AddComputerModel { endpoint in
            XCTAssertEqual(endpoint, address)
            return ServerInfo(id: UUID().uuidString, name: " ")
        }
        model.select(studio)
        model.editAddress(" 192.0.2.8:47989 ")
        XCTAssertNil(model.selected)
        model.discoveryChanged([])
        model.add(to: library) {}
        await model.lookupTask?.value
        XCTAssertEqual(library.selected?.name, address.host)
        XCTAssertEqual(library.selected?.endpoint, address)
        model.select(studio)
        XCTAssertTrue(model.address.isEmpty)
    }

    @MainActor
    func testInvalidAddressAndLookupFailureDoNotSave() async {
        let library = ComputerLibrary(file: temporaryFile())
        let model = AddComputerModel { endpoint in
            XCTAssertEqual(endpoint.host, "studio.local")
            throw URLError(.cannotConnectToHost)
        }
        XCTAssertFalse(model.canAdd)
        model.editAddress("bad host:99999")
        model.add(to: library) { XCTFail("Invalid address accepted") }
        XCTAssertNotNil(model.error)
        XCTAssertFalse(model.isChecking)
        model.select(studio)
        XCTAssertNil(model.error)
        model.add(to: library) { XCTFail("Failed lookup accepted") }
        await model.lookupTask?.value
        XCTAssertNotNil(model.error)
        XCTAssertTrue(model.canAdd)
        XCTAssertTrue(library.computers.isEmpty)
    }

    @MainActor
    func testReplacedAdvertisementCancelsStaleLookupEvenIfItReturns() async throws {
        let library = ComputerLibrary(file: temporaryFile())
        let pending = expectation(description: "First request started")
        let replacement = DiscoveredComputer(
            id: studio.id, name: studio.name, host: "new.local", port: studio.port)
        let model = AddComputerModel { endpoint in
            if endpoint.host == "studio.local" {
                pending.fulfill()
                // Model a transport that ignores cancellation and returns a late success.
                try? await Task.sleep(for: .seconds(5))
            }
            return ServerInfo(id: UUID().uuidString, name: endpoint.host)
        }
        model.select(studio)
        model.add(to: library) { XCTFail("Stale result saved") }
        let firstTask = try XCTUnwrap(model.lookupTask)
        await fulfillment(of: [pending], timeout: 2)
        XCTAssertFalse(model.canAdd)
        model.discoveryChanged([replacement])
        XCTAssertFalse(model.canAdd)
        XCTAssertNotNil(model.error)
        model.select(replacement)
        model.add(to: library) {}
        await model.lookupTask?.value
        await firstTask.value
        XCTAssertEqual(library.computers.map(\.name), ["new.local"])
        XCTAssertNil(model.error)
    }

    @MainActor
    func testDismissalBeforeLookupDoesNotContactHost() async throws {
        let library = ComputerLibrary(file: temporaryFile())
        let model = AddComputerModel { _ in
            XCTFail("Lookup should have been cancelled")
            throw CancellationError()
        }
        model.select(studio)
        model.add(to: library) { XCTFail("Dismissed sheet completed") }
        let task = try XCTUnwrap(model.lookupTask)
        model.cancel()
        await task.value
        XCTAssertTrue(library.computers.isEmpty)
        XCTAssertNil(model.error)
    }

    @MainActor
    func testIdentityAndAddressCollisionsPreserveSavedEntry() async throws {
        let library = ComputerLibrary(file: temporaryFile())
        let info = ServerInfo(id: UUID().uuidString, name: "Studio")
        let endpoint = try HostEndpoint(parsing: "studio.local")
        let other = try HostEndpoint(parsing: "other.local")
        try library.add(info, at: endpoint)
        let original = library.selected
        XCTAssertThrowsError(try library.add(info, at: endpoint))
        XCTAssertThrowsError(try library.add(info, at: other))
        XCTAssertThrowsError(try library.add(ServerInfo(id: UUID().uuidString, name: "Other"), at: endpoint))
        XCTAssertThrowsError(try library.add(ServerInfo(id: "bad id", name: "Unknown"), at: other))
        XCTAssertEqual(library.computers.count, 1)
        XCTAssertEqual(library.selected, original)
    }

    @MainActor
    func testUnreadableStoreIsNeverReplaced() async throws {
        let file = temporaryFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let invalid = Data("invalid".utf8)
        try invalid.write(to: file)
        let library = ComputerLibrary(file: file)
        XCTAssertNotNil(library.loadError)
        let info = ServerInfo(id: UUID().uuidString, name: "Studio")
        XCTAssertThrowsError(try library.add(info, at: HostEndpoint(parsing: "studio.local")))
        XCTAssertEqual(try Data(contentsOf: file), invalid)
        XCTAssertTrue(library.computers.isEmpty)
    }

    @MainActor
    func testFailedSaveLeavesSelectionAndContentsUnchanged() async throws {
        let file = temporaryFile()
        let library = ComputerLibrary(file: file)
        try library.add(
            ServerInfo(id: UUID().uuidString, name: "Studio"),
            at: HostEndpoint(parsing: "studio.local")
        )
        let saved = try XCTUnwrap(library.selected)
        // A directory at the destination makes the next atomic write fail.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertThrowsError(try library.forget(saved))
        XCTAssertEqual(library.selected, saved)
        XCTAssertEqual(library.computers, [saved])
    }
}
