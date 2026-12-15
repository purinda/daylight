import Combine
import XCTest
import dnssd
@testable import DaylightDiscovery

// Retain callbacks even after cancellation to simulate replies already enqueued.
private final class Probe<Value> {
    let receive: BonjourReply<Value>
    var cancelled = false

    init(_ receive: @escaping BonjourReply<Value>) {
        self.receive = receive
    }

    @MainActor func send(_ value: Value) { receive(.success(value)) }

    @MainActor func fail(_ code: Int) {
        receive(.failure(BonjourFailure(code: Int32(code))))
    }

    var token: AnyCancellable { AnyCancellable { self.cancelled = true } }
}

@MainActor
private final class FakeBonjour: BonjourClient {
    var browsers: [Probe<ServiceChange>] = []
    var lookups: [Probe<Target>] = []
    var requests: [Service] = []

    func browse(_ receive: @escaping BonjourReply<ServiceChange>) -> AnyCancellable {
        let probe = Probe(receive)
        browsers.append(probe)
        return probe.token
    }

    func resolve(_ service: Service, _ receive: @escaping BonjourReply<Target>) -> AnyCancellable {
        let probe = Probe(receive)
        requests.append(service)
        lookups.append(probe)
        return probe.token
    }
}

private func service(_ name: String, on interface: UInt32 = 1) -> Service {
    Service(name: name, type: "_nvstream._tcp.", domain: "local.", interface: interface)
}

final class ComputerDiscoveryTests: XCTestCase {
    @MainActor
    func testSlowResolutionAndTargetChanges() throws {
        let client = FakeBonjour()
        let discovery = ComputerDiscovery(client: client)
        discovery.start()
        let slow = service("  Zeta\t \nDesk\u{202E} ")
        let fast = service("apple")
        client.browsers[0].send(.added(slow))
        client.browsers[0].send(.added(fast))
        XCTAssertTrue(discovery.computers.isEmpty)
        XCTAssertNil(discovery.message)
        XCTAssertEqual(client.requests, [slow, fast])

        client.lookups[1].send(Target(host: "Other.local.", port: 47989))
        XCTAssertEqual(discovery.computers.map(\.name), ["apple"])
        client.lookups[0].send(Target(host: "Workstation-3.LOCAL.", port: 52123))
        XCTAssertEqual(discovery.computers.map(\.name), ["apple", "Zeta Desk"])
        let row = try XCTUnwrap(discovery.computers.last)
        XCTAssertEqual(row.host, "workstation-3.local")
        XCTAssertEqual(row.port, 52123)

        client.lookups[0].send(Target(host: "new.local.", port: 50001))
        XCTAssertEqual(discovery.computers.last, DiscoveredComputer(
            id: row.id, name: row.name, host: "new.local", port: 50001
        ))
    }

    @MainActor
    func testDuplicateAdvertisementsAndInterfaceFallback() {
        let client = FakeBonjour()
        let discovery = ComputerDiscovery(client: client)
        discovery.start()
        let browser = client.browsers[0]
        let wifi = service("Desk", on: 8)
        let ethernet = service("Desk", on: 2)
        browser.send(.added(wifi))
        browser.send(.added(service("DESK", on: 8)))
        browser.send(.added(wifi))
        browser.send(.added(ethernet))
        XCTAssertEqual(client.requests, [wifi, ethernet])

        client.lookups[1].send(Target(host: "192.0.2.2", port: 51000))
        client.lookups[0].send(Target(host: "[2001:db8::8]", port: 51000))
        XCTAssertEqual(discovery.computers.map(\.host), ["192.0.2.2"])
        let id = discovery.computers.first?.id
        browser.send(.removed(ethernet))
        XCTAssertTrue(client.lookups[1].cancelled)
        XCTAssertEqual(discovery.computers.map(\.host), ["2001:db8::8"])
        XCTAssertEqual(discovery.computers.first?.id, id)
        browser.send(.removed(service("desk", on: 8)))
        XCTAssertTrue(discovery.computers.isEmpty)
    }

    @MainActor
    func testAliasesCollapseOnlyAtTheSameHostAndPort() {
        let client = FakeBonjour()
        let discovery = ComputerDiscovery(client: client)
        discovery.start()
        let browser = client.browsers[0]
        for name in ["Zed", "Alpha", "beta"] { browser.send(.added(service(name))) }
        client.lookups[0].send(Target(host: "BOX.local.", port: 50000))
        client.lookups[1].send(Target(host: "box.local", port: 50000))
        client.lookups[2].send(Target(host: "box.local.", port: 50001))
        XCTAssertEqual(discovery.computers.map(\.name), ["Alpha", "beta"])
        browser.send(.removed(service("Alpha")))
        XCTAssertEqual(discovery.computers.map(\.name), ["beta", "Zed"])
    }

    @MainActor
    func testRemovalBeforeReplyAndImmediateReappearance() {
        let client = FakeBonjour()
        let discovery = ComputerDiscovery(client: client)
        discovery.start()
        let browser = client.browsers[0]
        let desk = service("Desk")
        browser.send(.added(desk))
        browser.send(.removed(desk))
        XCTAssertTrue(client.lookups[0].cancelled)
        browser.send(.added(desk))
        client.lookups[0].send(Target(host: "old.local.", port: 50000))
        client.lookups[0].fail(kDNSServiceErr_PolicyDenied)
        XCTAssertTrue(discovery.computers.isEmpty)
        XCTAssertNil(discovery.message)
        client.lookups[1].send(Target(host: "new.local.", port: 50001))
        XCTAssertEqual(discovery.computers.map(\.host), ["new.local"])
    }

    @MainActor
    func testStopAndRestartIgnoreOldBrowserAndResolvers() {
        let client = FakeBonjour()
        let discovery = ComputerDiscovery(client: client)
        discovery.start()
        discovery.start()
        XCTAssertEqual(client.browsers.count, 1)
        let desk = service("Desk")
        client.browsers[0].send(.added(desk))
        client.lookups[0].send(Target(host: "old.local", port: 55000))
        discovery.stop()
        XCTAssertTrue(discovery.computers.isEmpty)
        XCTAssertTrue(client.browsers[0].cancelled)
        XCTAssertTrue(client.lookups[0].cancelled)

        discovery.start()
        client.browsers[1].send(.added(desk))
        client.lookups[1].send(Target(host: "new.local", port: 55001))
        client.browsers[0].send(.added(service("Ghost")))
        client.browsers[0].send(.removed(desk))
        client.browsers[0].fail(kDNSServiceErr_PolicyDenied)
        client.lookups[0].send(Target(host: "old.local", port: 55000))
        XCTAssertEqual(client.lookups.count, 2)
        XCTAssertEqual(discovery.computers.map(\.host), ["new.local"])
        XCTAssertNil(discovery.message)
    }

    @MainActor
    func testInvalidEndpointsAndBlankDisplayName() {
        let client = FakeBonjour()
        let discovery = ComputerDiscovery(client: client)
        discovery.start()
        client.browsers[0].send(.added(service("\u{1}\n \u{202E}")))
        let lookup = client.lookups[0]
        lookup.send(Target(host: "box.local.", port: 0))
        XCTAssertTrue(discovery.computers.isEmpty)
        for host in ["", ".", "bad..local.", "box.local:80", "user@box.local", "box.local/path", "[bad]"] {
            lookup.send(Target(host: host, port: 50000))
            XCTAssertTrue(discovery.computers.isEmpty)
        }
        lookup.send(Target(host: "box.local.", port: 65535))
        XCTAssertEqual(discovery.computers.map(\.name), ["box.local"])
        lookup.send(Target(host: ".", port: 0))
        XCTAssertTrue(discovery.computers.isEmpty)
    }

    @MainActor
    func testResolutionFailureIsIsolatedAndCanRetry() {
        let client = FakeBonjour()
        let discovery = ComputerDiscovery(client: client)
        discovery.start()
        let desk = service("Desk")
        client.browsers[0].send(.added(desk))
        client.lookups[0].fail(kDNSServiceErr_Timeout)
        XCTAssertNotNil(discovery.message)
        XCTAssertTrue(client.lookups[0].cancelled)
        client.lookups[0].send(Target(host: "old.local", port: 50000))
        XCTAssertTrue(discovery.computers.isEmpty)

        client.browsers[0].send(.added(desk))
        client.lookups[1].send(Target(host: "new.local", port: 51000))
        client.browsers[0].send(.added(service("Other")))
        client.lookups[2].fail(kDNSServiceErr_NoSuchName)
        XCTAssertNil(discovery.message)
        XCTAssertEqual(discovery.computers.map(\.host), ["new.local"])
    }

    @MainActor
    func testAccessDenialIsActionableAndPublishedOnce() {
        let client = FakeBonjour()
        let discovery = ComputerDiscovery(client: client)
        var messages: [String] = []
        let observation = discovery.$message.compactMap { $0 }.sink { messages.append($0) }
        defer { observation.cancel() }
        discovery.start()
        client.browsers[0].send(.added(service("Desk")))
        client.lookups[0].fail(kDNSServiceErr_PolicyDenied)
        client.browsers[0].fail(kDNSServiceErr_NotPermitted)
        XCTAssertTrue(client.browsers[0].cancelled)
        XCTAssertTrue(client.lookups[0].cancelled)
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(discovery.message?.contains("Local Network") == true)

        discovery.start()
        XCTAssertNil(discovery.message)
        client.browsers[1].fail(kDNSServiceErr_ServiceNotRunning)
        XCTAssertTrue(discovery.message?.contains("Bonjour") == true)
        discovery.stop()
        XCTAssertNil(discovery.message)
    }
}
