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
    var screenChecks = 0
    var canInput = true
    var grantInputOnRequest = false
    var screenRequests = 0
    var inputRequests = 0
    var opened: HostPermission?
    var displays = [HostDisplayChoice(id: 41, title: "Studio Display"),
                    HostDisplayChoice(id: 42, title: "Built-in Display")]
    var networks = [HostNetworkChoice(id: "en0", title: "Ethernet · 192.168.1.12", address: "192.168.1.12") {
        $0.isEmpty || $0 == "192.168.1.42" ? .loopback : nil
    }]
    private let launched = OSAllocatedUnfairLock<(CGDirectDisplayID, HostAccess)?>(initialState: nil)
    var granted: (CGDirectDisplayID, HostAccess)? { launched.withLock { $0 } }
    let clipboard = NSPasteboard.withUniqueName()
    deinit { clipboard.releaseGlobally() }

    init() throws {
        _ = NSApplication.shared
        host = try XCTUnwrap(EmbeddedHost(workspace: workspace, store: HostIdentityStore(storage: storage),
                                         now: { [clock] in clock.withLock { $0 } }))
    }

    func makeModel(downloads: URL = .downloadsDirectory, internet: HostInternetSource = .live,
                   previewEnabled: Bool = false) async -> HostPanelModel {
        let source = HostConfigurationSource(networks: { [self] in
            AsyncStream { $0.yield(networks); $0.finish() }
        }, displays: { self.displays }, screenAccess: { self.screenChecks += 1; return self.screenAccess },
            inputAccess: { self.canInput },
            requestScreenAccess: { self.screenRequests += 1; return false },
            requestInputAccess: {
                self.inputRequests += 1
                if self.grantInputOnRequest { self.canInput = true }
                return self.canInput
            },
            openSettings: { self.opened = $0; return true })
        let model = HostPanelModel(host: host, configuration: source, identity: HostIdentityStore(storage: storage),
                                   name: "Harbor", hostname: "harbor.local",
                                   sharing: HostSharingModel(board: SharingPasteboard(clipboard), downloads: downloads),
                                   internet: internet, previewEnabled: previewEnabled) { display, access, _ in
            self.launched.withLock { $0 = (display, access) }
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

    func pair(_ model: HostPanelModel, decline: Bool = false, access: HostAccess? = nil,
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
        model.decide(request, pin: decline ? nil : pin, access: access)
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
        fixture.canInput = false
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
        XCTAssertEqual(fixture.inputRequests, 0)
        XCTAssertEqual(model.permission, .screenRecording)
        XCTAssertFalse(model.canStartWithoutControl)
        model.openSettings()
        XCTAssertEqual(fixture.opened, .screenRecording)
        XCTAssertEqual(fixture.host.status, .stopped)
        XCTAssertNil(try fixture.storage.read())
        fixture.screenAccess = true
        fixture.canInput = true
        model.checkSettings()
        XCTAssertNil(model.permission)
        model.start()
        model.stop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(model.starting)
        XCTAssertEqual(fixture.host.status, .stopped)
    }

    func testInputSetupPrecedesListeningAndWaitsForExplicitStartAfterSettings() async throws {
        let fixture = try HostPanelFixture()
        fixture.canInput = false
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { !model.starting }
        XCTAssertEqual(fixture.inputRequests, 1)
        XCTAssertEqual(model.permission, .accessibility)
        XCTAssertTrue(model.canStartWithoutControl)
        XCTAssertEqual(fixture.host.status, .stopped)
        XCTAssertNil(try fixture.storage.read())
        XCTAssertNil(model.sheet)
        model.openSettings()
        XCTAssertEqual(fixture.opened, .accessibility)
        fixture.clock.withLock { $0 += .seconds(120) }
        model.checkSettings()
        XCTAssertEqual(model.permission, .accessibility)
        fixture.canInput = true
        model.checkSettings()
        XCTAssertNil(model.permission)
        XCTAssertNil(model.issue)
        XCTAssertFalse(model.canStartWithoutControl)
        XCTAssertFalse(model.starting)
        XCTAssertEqual(fixture.host.status, .stopped)
        model.start()
        try await fixture.wait { model.hosting }
        _ = try await fixture.pair(model)
        XCTAssertEqual(model.permissions.values.first, .all)
        XCTAssertEqual(fixture.inputRequests, 1)
    }

    func testGrantingControlAtStartDoesNotAskAgainOnPairingOrRestart() async throws {
        let fixture = try HostPanelFixture()
        fixture.canInput = false
        fixture.grantInputOnRequest = true
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.hosting }
        XCTAssertNil(model.permission)
        _ = try await fixture.pair(model)
        XCTAssertEqual(model.permissions.values.first, .all)
        model.stop()
        model.start()
        try await fixture.wait { model.hosting }
        XCTAssertEqual(fixture.inputRequests, 1)
    }

    func testStartWithoutControlLimitsNewDevicesOnlyAndPersistsTheirChoice() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.hosting }
        _ = try await fixture.pair(model, access: .review)
        let blocked = try XCTUnwrap(model.selectedDevice)
        model.stop()

        fixture.canInput = false
        model.start()
        try await fixture.wait { model.canStartWithoutControl }
        XCTAssertEqual(fixture.host.status, .stopped)
        model.startWithoutControl()
        try await fixture.wait { model.hosting }
        XCTAssertNil(model.permission)
        var limited = HostAccess.all
        limited.input = false
        XCTAssertEqual(model.newDeviceAccess, limited)
        _ = try await fixture.pair(model)
        let allowed = try XCTUnwrap(model.selectedDevice)
        XCTAssertEqual(model.permissions, [blocked.id: .review, allowed.id: limited])
        XCTAssertEqual(fixture.inputRequests, 1)
        model.stop()
        fixture.canInput = true
        model.start()
        try await fixture.wait { model.hosting }
        XCTAssertEqual(model.newDeviceAccess, .all)
        XCTAssertEqual(model.permissions, [blocked.id: .review, allowed.id: limited])
    }

    func testStartWithoutControlRechecksSavedAccessAndFailsClosedIfUnreadable() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        fixture.canInput = false
        fixture.storage.fail(.read)
        model.start()
        try await fixture.wait { !model.starting }
        XCTAssertFalse(model.canStartWithoutControl)
        XCTAssertTrue(model.issue?.contains("Keychain") == true)
        XCTAssertEqual(fixture.host.status, .stopped)

        fixture.storage.fail(nil)
        model.start()
        try await fixture.wait { model.canStartWithoutControl }
        let store = HostIdentityStore(storage: fixture.storage)
        var record = try store.loadOrCreate()
        let peer = try ClientCredentials.certificateDER(ClientCredentials.generate().certificate)
        record.trusted.insert(peer)
        record.permissions[peer] = .all
        try store.save(record)
        model.startWithoutControl()
        try await fixture.wait { !model.starting }
        XCTAssertEqual(fixture.host.status, .stopped)
        XCTAssertFalse(model.canStartWithoutControl)
        XCTAssertEqual(model.permission, .accessibility)
        XCTAssertEqual(model.permissions[peer], .all)
        XCTAssertEqual(fixture.inputRequests, 2)
    }

    func testPairingExpiresAfterLosingInputAccessAndCanRetryWithoutRestart() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.hosting }
        fixture.canInput = false
        let run = try XCTUnwrap(model.run)
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        let client = SunshineSessionClient(store: IsolatedPairings())
        let attempt = Task { try await client.pair(id: run.id, endpoint: endpoint) { _ in } }
        defer { attempt.cancel() }
        try await fixture.wait { model.sheet != nil }
        guard case .pair(let request) = model.sheet else { return XCTFail("Missing PIN request") }
        model.decide(request, pin: "1234")
        XCTAssertEqual(model.sheet, .pair(request))
        model.openSettings()
        XCTAssertEqual(fixture.opened, .accessibility)
        fixture.clock.withLock { $0 += .seconds(90) }
        try await fixture.wait { model.sheet == nil }
        do { try await attempt.value; XCTFail("Expired request paired") }
        catch let error as SessionError { XCTAssertEqual(error, .pairingRejected) }
        XCTAssertTrue(model.devices.isEmpty)
        XCTAssertNil(model.permission)
        let expired = try XCTUnwrap(model.issue)
        XCTAssertTrue(expired.contains("Request a new PIN"))
        fixture.canInput = true
        model.checkSettings()
        XCTAssertEqual(model.issue, expired)
        XCTAssertTrue(model.hosting)
        _ = try await fixture.pair(model)
        XCTAssertNil(model.issue)
        XCTAssertEqual(model.devices.count, 1)
        XCTAssertEqual(fixture.inputRequests, 0, "Never prompt for macOS access during a timed PIN")
    }

    func testPairDenyInputEditAndForgetWhileOffline() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.hosting }
        _ = try await fixture.pair(model, decline: true)
        XCTAssertNotNil(model.issue)
        fixture.canInput = false
        let limited = HostAccess(connections: true, audio: true)
        _ = try await fixture.pair(model, access: limited)
        let device = try XCTUnwrap(model.selectedDevice)
        XCTAssertEqual(model.permissions[device.id], limited)
        await model.showDevices()
        await model.saveDevices([device.id: .all])
        XCTAssertEqual(model.permission, .accessibility)
        XCTAssertEqual(fixture.inputRequests, 1)
        XCTAssertNil(fixture.granted)
        XCTAssertEqual(model.permissions[device.id], limited)
        XCTAssertEqual(model.sheet, .devices)
        fixture.canInput = true
        model.checkSettings()
        await model.saveDevices([device.id: .all])
        XCTAssertEqual(model.permissions[device.id], .all)
        XCTAssertNil(model.sheet)
        XCTAssertEqual(model.access, HostAccess())
        fixture.clock.withLock { $0 += .seconds(61) }
        fixture.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await fixture.wait { !model.hosting }
        XCTAssertEqual(fixture.host.status, .stopped)
        await model.showDevices()
        XCTAssertEqual(model.devices, [device])
        XCTAssertEqual(model.permissions[device.id], .all)
        await model.saveDevices([device.id: .review])
        await model.showDevices()
        XCTAssertEqual(model.permissions[device.id], .review)
        await model.manageDevices(removing: device)
        XCTAssertTrue(model.devices.isEmpty)
        model.sheet = nil
        model.start()
        try await fixture.wait { model.hosting }
        XCTAssertEqual(model.run?.pairedCertificates(), [])
        XCTAssertNil(model.session)
    }

    func testOnlyMultipleDisplaysRequestPreviewsAndTheRemainingDisplayIsSelected() async throws {
        let fixture = try HostPanelFixture()
        let displays = fixture.displays
        fixture.displays = []
        let model = await fixture.makeModel(previewEnabled: true)
        defer { model.stop() }
        XCTAssertTrue(model.showsDisplaySection)
        XCTAssertFalse(model.canStart)
        XCTAssertFalse(model.canPreviewDisplays)
        fixture.displays = [displays[0]]
        model.refreshDisplays()
        XCTAssertEqual(model.displayID, displays[0].id)
        XCTAssertTrue(model.canStart)
        XCTAssertFalse(model.showsDisplaySection)
        XCTAssertFalse(model.canPreviewDisplays)
        XCTAssertEqual(fixture.screenChecks, 0)

        fixture.displays = displays
        fixture.screenAccess = false
        model.refreshDisplays()
        XCTAssertTrue(model.showsDisplaySection)
        XCTAssertFalse(model.canPreviewDisplays)
        model.displayID = displays[1].id
        fixture.screenAccess = true
        XCTAssertTrue(model.canPreviewDisplays)
        XCTAssertEqual(model.display, displays[1])
        fixture.displays.removeLast()
        model.refreshDisplays()
        XCTAssertFalse(model.showsDisplaySection)
        XCTAssertFalse(model.canPreviewDisplays)
        XCTAssertEqual(model.display, displays[0])
        XCTAssertEqual(fixture.screenRequests, 0)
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
        XCTAssertEqual(model.issue, "The selected display disconnected.")
        XCTAssertFalse(model.showsDisplaySection)
        model.start()
        try await fixture.wait { model.hosting }
        fixture.networks.removeAll()
        await model.observeChoices()
        XCTAssertEqual(fixture.host.status, .stopped)
        XCTAssertEqual(model.peer, "192.168.1.42", "Losing the network must not remove the IP restriction")
        XCTAssertNotNil(model.issue)
        XCTAssertFalse(model.canStart)
    }

    func testLegacyReviewPreservesStartWithoutControlAndReturningToPanelRechecksAccess() async throws {
        let fixture = try HostPanelFixture()
        let store = HostIdentityStore(storage: fixture.storage)
        var old = try store.loadOrCreate()
        let peer = try ClientCredentials.certificateDER(ClientCredentials.generate().certificate)
        old.trusted.insert(peer)
        try store.save(old)
        fixture.canInput = false
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.canStartWithoutControl }
        model.startWithoutControl()
        try await fixture.wait { model.reviewingBeforeStart }
        XCTAssertEqual(fixture.host.status, .stopped)
        await model.saveDevices([peer: .review])
        try await fixture.wait { !model.starting }
        XCTAssertTrue(model.hosting)
        XCTAssertFalse(model.newDeviceAccess.input)
        XCTAssertEqual(model.permissions[peer], .review)
        XCTAssertEqual(fixture.inputRequests, 1)
        model.stop()
        model.start()
        try await fixture.wait { model.canStartWithoutControl }
        fixture.canInput = true
        await model.observeChoices()
        XCTAssertNil(model.permission)
        XCTAssertFalse(model.canStartWithoutControl)
        XCTAssertEqual(fixture.host.status, .stopped)
    }

    func testReviewBeforeListeningIsOnlyNeededOnceAndDoesNotApproveUnselectedDevices() async throws {
        let fixture = try HostPanelFixture()
        let store = HostIdentityStore(storage: fixture.storage)
        var old = try store.loadOrCreate()
        let first = try ClientCredentials.certificateDER(ClientCredentials.generate().certificate)
        let second = try ClientCredentials.certificateDER(ClientCredentials.generate().certificate)
        old.trusted = [first, second]
        try store.save(old)
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.reviewingBeforeStart }
        XCTAssertEqual(fixture.host.status, .stopped)
        XCTAssertNil(model.run)
        fixture.storage.fail(.replace)
        await model.saveDevices([first: .all, second: .review])
        XCTAssertFalse(model.hosting)
        XCTAssertNotNil(model.deviceIssue)
        XCTAssertEqual(model.sheet, .devices)
        fixture.storage.fail(nil)
        await model.saveDevices([first: .all, second: .review])
        try await fixture.wait { model.hosting }
        XCTAssertFalse(model.reviewingBeforeStart)
        XCTAssertNil(model.sheet)
        model.stop()
        model.start()
        try await fixture.wait { model.hosting }
        XCTAssertNil(model.sheet)
        XCTAssertEqual(model.permissions, [first: .all, second: .review])

        // A lost system permission shouldn't prevent revoking other rights.
        fixture.canInput = false
        await model.showDevices()
        await model.saveDevices([first: .all, second: HostAccess()])
        XCTAssertNil(model.sheet)
        XCTAssertEqual(fixture.inputRequests, 0)
        model.stop()
        model.start()
        try await fixture.wait { model.permission == .accessibility }
        XCTAssertFalse(model.hosting)
        XCTAssertFalse(model.canStartWithoutControl)
        model.startWithoutControl()
        XCTAssertFalse(model.starting)
        XCTAssertEqual(fixture.inputRequests, 1)
        await model.showDevices()
        await model.saveDevices([first: HostAccess(connections: true), second: HostAccess()])
        model.start()
        try await fixture.wait { model.canStartWithoutControl }
        model.startWithoutControl()
        try await fixture.wait { model.hosting }
        XCTAssertNil(model.sheet)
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
        let access = HostAccess(connections: true, sharing: [.sendText, .receiveFiles])
        let (client, endpoint) = try await fixture.pair(model, access: access)
        let device = try XCTUnwrap(model.selectedDevice)
        XCTAssertNil(fixture.granted)
        fixture.clock.withLock { $0 += .seconds(3600) }
        let launch = try await client.launchDesktop(id: XCTUnwrap(model.run?.id), endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        try await fixture.wait { model.session != nil }
        let session = try XCTUnwrap(model.session)
        XCTAssertEqual(fixture.granted?.0, 42)
        XCTAssertEqual(fixture.granted?.1, access)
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
