import AppKit
import DaylightClipboard
import DaylightHosts
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

/// The panel drives a real listener and client, but only on loopback.
@MainActor
final class HostPanelFixture {
    let workspace = NotificationCenter()
    let storage = MemoryHostIdentityStorage()
    let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    let host: EmbeddedHost
    var screenAccess = true
    var screenRequests = 0
    var inputRequests = 0
    var opened: HostPermission?
    var displays = [HostDisplayChoice(id: 41, title: "Studio Display"),
                    HostDisplayChoice(id: 42, title: "Built-in Display")]
    var networks = [HostNetworkChoice(id: "en0", title: "Ethernet · 192.168.1.12", address: "192.168.1.12") {
        $0.isEmpty || $0 == "192.168.1.42" ? .loopback : nil
    }]
    var granted: (CGDirectDisplayID, HostAccess)?
    let clipboard = NSPasteboard.withUniqueName()
    deinit { clipboard.releaseGlobally() }

    init() throws {
        host = try XCTUnwrap(EmbeddedHost(workspace: workspace, store: HostIdentityStore(storage: storage),
                                         now: { [clock] in clock.withLock { $0 } }))
    }

    func makeModel(downloads: URL = .downloadsDirectory) async -> HostPanelModel {
        let source = HostConfigurationSource(networks: { [self] in
            AsyncStream { $0.yield(networks); $0.finish() }
        }, displays: { self.displays }, screenAccess: { self.screenAccess }, inputAccess: { false },
            requestScreenAccess: { self.screenRequests += 1; return false },
            requestInputAccess: { self.inputRequests += 1; return false },
            openSettings: { self.opened = $0; return true })
        let model = HostPanelModel(host: host, configuration: source, identity: HostIdentityStore(storage: storage),
                                   name: "Harbor", hostname: "harbor.local",
                                   sharing: HostSharingModel(board: SharingPasteboard(clipboard), downloads: downloads)) { display, access, _ in
            self.granted = (display, access)
            return .synthetic
        }
        await model.observeChoices()
        model.peer = "192.168.1.42"
        return model
    }

    func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if !condition() {
            XCTFail("Host panel did not reach the expected state", file: file, line: line)
            throw CancellationError()
        }
    }

    func pair(_ model: HostPanelModel, decline: Bool = false,
              onRequest: (HostPairingRequest) throws -> Void = { _ in }) async throws
        -> (SunshineSessionClient, HostEndpoint) {
        let run = try XCTUnwrap(model.run)
        let client = SunshineSessionClient(store: IsolatedPairings())
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        let code = OSAllocatedUnfairLock<String?>(initialState: nil)
        let pairing = Task {
            try await client.pair(id: run.id, endpoint: endpoint) { pin in code.withLock { $0 = pin } }
        }
        defer { pairing.cancel() }
        try await wait { model.sheet != nil }
        guard case .pair(let request) = model.sheet else { throw CancellationError() }
        try onRequest(request)
        let pin = try XCTUnwrap(code.withLock { $0 })
        model.decide(request, pin: "1a34")
        XCTAssertEqual(model.sheet, .pair(request))
        model.decide(request, pin: decline ? nil : pin)
        XCTAssertNil(model.sheet)
        if decline {
            do { try await pairing.value; XCTFail("Declined client paired") } catch is SessionError {}
            XCTAssertTrue(model.devices.isEmpty)
        } else {
            XCTAssertEqual(model.verifying?.id, request.id)
            try await pairing.value
            try await wait { model.verifying == nil }
            XCTAssertEqual(model.selectedDevice?.fingerprint, request.fingerprint)
        }
        return (client, endpoint)
    }
}

@MainActor
final class HostPanelModelTests: LoopbackTestCase {
    func testOptionalAddressDoesNotSkipPairingOrFollowTheLastCaller() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.peer = "invalid"
        XCTAssertFalse(model.canStart)
        model.peer = " \n"
        XCTAssertEqual(model.allowedAddress, "Any IP address")
        XCTAssertTrue(model.setupHint.contains("Any IP can request pairing"))
        XCTAssertTrue(model.canStart)
        XCTAssertFalse(model.advertise)
        model.start()
        try await fixture.wait { model.hosting }
        _ = try await fixture.pair(model) { request in
            XCTAssertEqual(request.address, "127.0.0.1")
        }
        XCTAssertEqual(model.address, "")
        XCTAssertNil(model.session)
    }

    func testNoListenersCredentialsOrPromptsUntilExplicitStartWithValidPeer() async throws {
        let fixture = try HostPanelFixture()
        fixture.screenAccess = false
        let model = await fixture.makeModel()
        defer { model.stop() }
        XCTAssertFalse(model.advertise)
        XCTAssertFalse(model.hosting)
        XCTAssertEqual(model.access, HostAccess())
        await model.showDevices()
        XCTAssertTrue(model.devices.isEmpty)
        model.sheet = nil
        model.peer = "192.168.1.12"
        model.start()
        XCTAssertFalse(model.canStart)
        XCTAssertEqual(fixture.screenRequests, 0)
        model.peer = "192.168.1.42"
        model.start()
        XCTAssertEqual(fixture.screenRequests, 1)
        XCTAssertEqual(model.permission, .screenRecording)
        model.openSettings()
        XCTAssertEqual(fixture.opened, .screenRecording)
        XCTAssertEqual(fixture.host.status, .stopped)
        XCTAssertNil(try fixture.storage.read())
        fixture.screenAccess = true
        model.checkSettings()
        XCTAssertNil(model.permission)
        model.start()
        model.stop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(model.starting)
        XCTAssertEqual(fixture.host.status, .stopped)
    }

    func testPairDenyInputCancelExpireAndForgetWhileOffline() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.hosting }
        _ = try await fixture.pair(model, decline: true)
        XCTAssertNotNil(model.issue)
        _ = try await fixture.pair(model)
        let device = try XCTUnwrap(model.selectedDevice)
        model.beginApproval()
        XCTAssertEqual(model.sheet, .access(device))
        model.allow(device, access: HostAccess(input: true))
        XCTAssertEqual(model.permission, .accessibility)
        XCTAssertEqual(fixture.inputRequests, 1)
        XCTAssertNil(fixture.granted)
        model.allow(device, access: HostAccess(audio: true))
        try await fixture.wait { model.session != nil }
        let first = try XCTUnwrap(model.session)
        model.endSession(first.id)
        XCTAssertEqual(model.access, HostAccess())
        model.beginApproval()
        model.allow(device, access: HostAccess())
        try await fixture.wait { model.session != nil }
        model.endSession(first.id)
        XCTAssertNotNil(model.session)
        fixture.clock.withLock { $0 += .seconds(61) }
        try await fixture.wait { model.session == nil }
        XCTAssertTrue(model.issue?.contains("expired") == true)
        fixture.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await fixture.wait { !model.hosting }
        XCTAssertEqual(fixture.host.status, .stopped)
        await model.showDevices()
        XCTAssertEqual(model.devices, [device])
        await model.manageDevices(removing: device)
        XCTAssertTrue(model.devices.isEmpty)
        model.sheet = nil
        model.start()
        try await fixture.wait { model.hosting }
        XCTAssertEqual(model.run?.pairedCertificates(), [])
        XCTAssertNil(model.session)
    }

    func testDisplayLossAndNetworkLossNeverSwitchAnActiveRunToAnotherTarget() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.hosting }
        fixture.displays.removeFirst()
        model.refreshDisplays()
        XCTAssertEqual(fixture.host.status, .stopped)
        XCTAssertEqual(model.displayID, 42)
        XCTAssertNotNil(model.issue)
        model.start()
        try await fixture.wait { model.hosting }
        fixture.networks.removeAll()
        await model.observeChoices()
        XCTAssertEqual(fixture.host.status, .stopped)
        XCTAssertEqual(model.peer, "192.168.1.42", "Losing the network must not remove the IP restriction")
        XCTAssertNotNil(model.issue)
        XCTAssertFalse(model.canStart)
    }
}

extension LoopbackStreamTests {
    func testHostPanelControlsRealDaylightSessionAndNegotiatedSharing() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.displayID = 42
        model.start()
        try await fixture.wait { model.hosting }
        let (client, endpoint) = try await fixture.pair(model)
        let device = try XCTUnwrap(model.selectedDevice)
        XCTAssertNil(fixture.granted)
        model.beginApproval()
        let access = HostAccess(sharing: [.sendText, .receiveFiles])
        model.allow(device, access: access)
        try await fixture.wait { model.session != nil }
        let session = try XCTUnwrap(model.session)
        XCTAssertEqual(fixture.granted?.0, 42)
        XCTAssertEqual(fixture.granted?.1, access)
        let launch = try await client.launchDesktop(id: XCTUnwrap(model.run?.id), endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let termination = LoopbackTermination()
        try await receivePictures(launch, from: fixture.host, termination: termination) {
            try await fixture.wait { model.connected }
            XCTAssertEqual(model.sessionAddress, "127.0.0.1")
            XCTAssertTrue(model.sharing.permissions.isEmpty)
            let invitation = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            let remote = try await SharingSession.connect(invitation, grants: [.receiveText, .sendText])
            defer { remote.stop() }
            try await fixture.wait { model.sharing.permissions == [.sendText] }
            model.stopSharing(session.id)
            XCTAssertTrue(model.sharing.permissions.isEmpty)
            XCTAssertTrue(model.connected)
            model.endSession(session.id)
            try await termination.expect()
        }
        XCTAssertTrue(model.hosting)
        XCTAssertEqual(model.access, HostAccess())
        XCTAssertEqual(model.selectedDevice, device)
        await model.showDevices()
        await model.manageDevices(removing: device)
        XCTAssertTrue(model.devices.isEmpty)
        XCTAssertEqual(model.run?.pairedCertificates(), [])
    }
}
