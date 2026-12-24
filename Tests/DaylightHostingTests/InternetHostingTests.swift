import AppKit
import DaylightDiscovery
import Darwin
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

/// Stands in for the account directory and the internet. Each
/// answer the host starts collects requests from an inbox of its own, which
/// records how collection ended. Devices meet the host in memory.
final class InternetStandIn: DirectWakeRelay, Sendable {
    typealias Ending = AsyncStream<ConnectionRequest>.Continuation.Termination

    /// One answer the host started, for one run.
    struct Answer: Sendable {
        let run: UUID
        let stun: StunServer
        fileprivate let inbox: AsyncStream<ConnectionRequest>.Continuation
        fileprivate let ending: OSAllocatedUnfairLock<Ending?>

        var collecting: Bool { ending.withLock { $0 } == nil }
        /// The host stopped collecting, rather than the directory ending.
        var cancelled: Bool { ending.withLock { $0 } == .cancelled }
    }

    let meeting = DirectMeetingPoint(wait: .seconds(2))
    let media = FakeDirectMediaFactory()
    private let started = OSAllocatedUnfairLock(initialState: [Answer]())
    var answers: [Answer] { started.withLock { $0 } }

    @MainActor var source: HostInternetSource {
        HostInternetSource(answer: { [started, meeting] run, _, stun in
            let (requests, inbox) = AsyncStream.makeStream(of: ConnectionRequest.self)
            let ending = OSAllocatedUnfairLock<Ending?>(initialState: nil)
            inbox.onTermination = { reason in ending.withLock { $0 = reason } }
            started.withLock {
                $0.append(Answer(run: run.id, stun: stun, inbox: inbox, ending: ending))
            }
            return DirectWakeService(run: run, requests: requests) { run, caller in
                let (lease, _) = try run.directPeer(caller.peer)
                do {
                    return try await DirectSession.attach(lease, meeting.host())
                } catch {
                    lease.revoke()
                    throw error
                }
            }
        }, media: media.factory)
    }

    /// Opens desktops as a paired device away from the host's network does.
    func connector(_ client: SunshineSessionClient, media: @escaping DirectClientMediaFactory) -> DirectConnector {
        DirectConnector(relay: self, media: media) { [meeting] host, exchange in
            let lease = try await client.beginDirectConnection(to: host)
            do {
                _ = try await exchange(.invitation(by: lease.identity, to: host))
                return try await DirectSession.attach(lease, meeting.client())
            } catch {
                lease.revoke()
                throw error
            }
        }
    }

    /// The directory hands a request to the host's current collection only.
    func deliver(_ request: Data, to host: UUID) async throws -> UUID {
        guard let answer = answers.last(where: { $0.run == host && $0.collecting }) else {
            throw AccountDiscovery.Failure.httpStatus(404)
        }
        let id = UUID()
        answer.inbox.yield(ConnectionRequest(id: id, payload: request))
        return id
    }

    /// The two meet in memory, so the host's reply says nothing.
    func answer(to id: UUID, from host: UUID) async throws -> Data { Data() }

    func withdraw(_ id: UUID, from host: UUID) async {}
}

extension Data {
    /// A signed invitation from an address where nothing listens.
    static func invitation(by identity: DirectPeerIdentity, to host: UUID, at now: Date = Date()) throws -> Data {
        try DirectInvitation(by: identity, to: host, at: DirectEndpoint(.loopback, 40_000),
                             fingerprint: Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }), now: now).wire
    }
}

@MainActor
final class InternetHostingTests: LoopbackTestCase {
    private let request = DirectLaunchRequest(resume: false, width: 1280, height: 720, fps: 60, hevc: false,
                                              audio: false, startBitrateKbps: 10_000, maximumBitrateKbps: 10_000,
                                              sharing: [])

    /// Signed in to a directory that never answers, which only listing uses.
    private func directory(_ token: Character = "0") throws -> AccountDiscovery {
        try AccountDiscovery(baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:47996")),
                             token: String(repeating: token, count: 64))
    }

    func testAWakeServiceStopsWithItsRunWhateverStopsHosting() async throws {
        let workspace = NotificationCenter()
        let host = try XCTUnwrap(EmbeddedHost(workspace: workspace,
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        defer { host.stop() }
        let settings = HostRuntime.SavedHosting(inputReady: true) { _ in .synthetic }
        let lost = OSAllocatedUnfairLock(initialState: false)
        let network = HostRoute { lost.withLock { $0 } ? 0 : if_nametoindex("lo0") }
        let stops: [(String, () -> Void)] = [
            ("Sleep", { workspace.post(name: NSWorkspace.willSleepNotification, object: nil) }),
            ("A user switch", { workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil) }),
            ("Stop Hosting", { host.stop() }),
            ("Quitting", { _ = host.stopForTermination() }),
            ("A lost network", { lost.withLock { $0 = true } })
        ]
        for (reason, stop) in stops {
            lost.withLock { $0 = false }
            let run = try await host.start(name: "Harbor", on: network, streaming: true, sharing: true,
                                           savedHosting: settings)
            // Nothing but the run itself stops this service.
            let (requests, inbox) = AsyncStream.makeStream(of: ConnectionRequest.self)
            let ending = OSAllocatedUnfairLock<InternetStandIn.Ending?>(initialState: nil)
            inbox.onTermination = { reason in ending.withLock { $0 = reason } }
            let service = DirectWakeService(run: run, requests: requests) { _, _ in throw CancellationError() }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertNil(ending.withLock { $0 }, "\(reason): the service stopped while hosting")
            stop()
            try await until(.seconds(3), "\(reason) left the run's service collecting requests") {
                ending.withLock { $0 } == .cancelled
            }
            withExtendedLifetime(service) {}
        }

        // A service made for a run that has already stopped never collects.
        lost.withLock { $0 = false }
        let stopped = try await host.start(name: "Harbor", on: network, streaming: true, sharing: true,
                                           savedHosting: settings)
        host.stop()
        let (requests, inbox) = AsyncStream.makeStream(of: ConnectionRequest.self)
        let ending = OSAllocatedUnfairLock<InternetStandIn.Ending?>(initialState: nil)
        inbox.onTermination = { reason in ending.withLock { $0 = reason } }
        let late = DirectWakeService(run: stopped, requests: requests) { _, _ in throw CancellationError() }
        try await until(.seconds(1), "A stopped run's service collected requests") {
            ending.withLock { $0 } == .cancelled
        }
        withExtendedLifetime(late) {}
    }

    func testInternetRequestsAreAnsweredOnlyWhileHostingWithADirectoryAndACoordinator() async throws {
        let standIn = InternetStandIn()
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel(internet: standIn.source)
        defer { model.stop() }
        let account = try directory()
        let stun = try StunServer.loopback()

        // Configuring the account before hosting answers nothing yet.
        model.configureDirectory(account, stun: stun)
        XCTAssertTrue(model.internetConnections)
        XCTAssertTrue(standIn.answers.isEmpty)
        model.start()
        try await fixture.wait { model.hosting }
        let first = try XCTUnwrap(standIn.answers.first)
        XCTAssertEqual(standIn.answers.count, 1)
        XCTAssertEqual(first.run, model.run?.id)
        XCTAssertEqual(first.stun, stun)
        XCTAssertTrue(first.collecting)

        // The same configuration again changes nothing.
        model.configureDirectory(account, stun: stun)
        XCTAssertEqual(standIn.answers.count, 1)
        XCTAssertTrue(first.collecting)

        // A new STUN server, or new credentials, replace the answer at once.
        let moved = try StunServer.loopback(47_996)
        model.configureDirectory(account, stun: moved)
        try await until(.seconds(1), "The previous server's answer kept collecting") { first.cancelled }
        let second = try XCTUnwrap(standIn.answers.last)
        XCTAssertEqual(second.stun, moved)
        model.configureDirectory(try directory("1"), stun: moved)
        try await until(.seconds(1), "The previous credentials' answer kept collecting") { second.cancelled }
        XCTAssertEqual(standIn.answers.count, 3)

        // A directory without a STUN server lists this Mac and answers nothing.
        model.configureDirectory(account)
        XCTAssertFalse(model.internetConnections)
        let third = standIn.answers[2]
        try await until(.seconds(1), "Signing out of internet connections kept collecting") { third.cancelled }
        XCTAssertEqual(standIn.answers.count, 3)
        XCTAssertTrue(model.hosting, "Hosting on the local network continues")
        model.configureDirectory(nil, stun: stun)
        XCTAssertFalse(model.internetConnections)
        XCTAssertEqual(standIn.answers.count, 3)

        // Stop Hosting ends the answer. Starting again answers the new run only.
        model.configureDirectory(account, stun: stun)
        let fourth = try XCTUnwrap(standIn.answers.last)
        XCTAssertEqual(standIn.answers.count, 4)
        model.stop()
        try await until(.seconds(1), "Stop Hosting kept collecting") { fourth.cancelled }
        XCTAssertEqual(standIn.answers.count, 4)
        model.start()
        try await fixture.wait { model.hosting }
        XCTAssertEqual(standIn.answers.count, 5)
        XCTAssertTrue(standIn.answers[4].collecting)
    }

    func testSleepAndQuittingStopAnsweringAndWakingNeedsAnExplicitStart() async throws {
        let standIn = InternetStandIn()
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel(internet: standIn.source)
        defer { model.stop() }
        try model.configureDirectory(directory(), stun: .loopback())
        model.start()
        try await fixture.wait { model.hosting }
        let asleep = try XCTUnwrap(standIn.answers.last)

        fixture.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await until(.seconds(1), "Sleep left the host collecting requests") { asleep.cancelled }
        try await fixture.wait { !model.hosting }
        fixture.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(standIn.answers.count, 1, "Waking answered requests without Start Hosting")

        model.start()
        try await fixture.wait { model.hosting }
        let awake = try XCTUnwrap(standIn.answers.last)
        XCTAssertEqual(standIn.answers.count, 2)
        // Quitting withdraws this Mac from the account before stopping the host.
        model.withdrawPresence()
        try await until(.seconds(1), "Quitting left the host collecting requests") { awake.cancelled }
        XCTAssertTrue(model.hosting)
        await fixture.host.stopForTermination()?.value
        try await fixture.wait { !model.hosting }
        XCTAssertEqual(standIn.answers.count, 2)
    }

    func testAPairedDeviceOpensADesktopOverTheInternetWhileTheLocalNetworkIsRestricted() async throws {
        let standIn = InternetStandIn()
        let fixture = try HostPanelFixture()
        let restrictions = OSAllocatedUnfairLock(initialState: [String]())
        fixture.networks = [HostNetworkChoice(id: "en0", title: "Ethernet · 192.168.1.12",
                                              address: "192.168.1.12") { literal in
            restrictions.withLock { $0.append(literal) }
            return literal == "192.168.1.42" ? .loopback : nil
        }]
        let model = await fixture.makeModel(internet: standIn.source)
        defer { model.stop() }
        try model.configureDirectory(directory(), stun: .loopback())
        XCTAssertEqual(model.peer, "192.168.1.42")
        model.start()
        try await fixture.wait { model.hosting }
        // Local pairing and connections keep the Allowed Local IP.
        XCTAssertEqual(Set(restrictions.withLock { $0 }), ["192.168.1.42"])
        let (client, _) = try await fixture.pair(model)
        let device = try XCTUnwrap(model.selectedDevice)
        let host = try XCTUnwrap(model.run?.id)

        let connector = standIn.connector(client, media: FakeClientMediaFactory().factory)
        let session = try await connector.open(host, request: request)
        defer { session.stop() }
        let ended = OSAllocatedUnfairLock<DirectEndReason?>(initialState: nil)
        try session.play(video: { _, _ in true }) { reason in ended.withLock { $0 = $0 ?? reason } }
        try await fixture.wait { model.connected }
        XCTAssertEqual(model.session?.peer, device.id)
        XCTAssertNil(model.session?.address)
        XCTAssertEqual(model.sessionAddress, "Direct internet connection", "The panel showed an address")
        XCTAssertEqual(model.selectedDevice, device)
        XCTAssertEqual(model.access, .all, "The desktop uses the device's saved access")
        XCTAssertEqual(standIn.media.media.count, 1, "The run's internet media did not send the desktop")
        XCTAssertEqual(fixture.granted?.1, .all)

        // Blocking the device ends its desktop, and its next request goes unanswered.
        await model.showDevices()
        await model.saveDevices([device.id: .review])
        try await fixture.wait { model.session == nil }
        try await until(.seconds(3), "The blocked device's desktop kept running") {
            ended.withLock { $0 } == .revoked
        }
        do {
            let again = try await connector.open(host, request: request)
            again.stop()
            XCTFail("A blocked device opened a desktop over the internet")
        } catch {}
        XCTAssertEqual(standIn.media.media.count, 1)
        XCTAssertTrue(model.hosting)
    }

    func testTheAllowedIPIsLocalOnlyOnceDevicesCanConnectOverTheInternet() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel(internet: InternetStandIn().source)
        defer { model.stop() }
        let local = "Only 192.168.1.42 can request pairing on this network.\n"
            + "Allowed devices can reconnect without asking while hosting is on."
        XCTAssertEqual(model.allowedAddressTitle, "Allowed Device IP")
        XCTAssertEqual(model.setupHint, local)
        // Listing this Mac on the account connects nothing over the internet.
        try model.configureDirectory(directory())
        XCTAssertEqual(model.allowedAddressTitle, "Allowed Device IP")
        XCTAssertEqual(model.setupHint, local)

        try model.configureDirectory(directory(), stun: .loopback())
        let internet = "Allowed devices on your account can connect over the internet from any IP address."
        XCTAssertEqual(model.allowedAddressTitle, "Allowed Local IP")
        XCTAssertEqual(model.setupHint, "Only 192.168.1.42 can pair or connect locally. " + internet)
        model.peer = ""
        XCTAssertEqual(model.setupHint, "Any IP can pair or connect locally. " + internet)
        model.peer = "192.168.1.420"
        XCTAssertEqual(model.setupHint, "Enter one IPv4 address for another device or leave blank for any IP.")
        model.peer = "192.168.1.42"

        model.start()
        try await fixture.wait { model.hosting }
        XCTAssertEqual(model.savedAccessHint,
                       "No paired devices. You’ll be asked to enter a PIN when the device requests pairing.")
        _ = try await fixture.pair(model)
        let device = try XCTUnwrap(model.selectedDevice)
        XCTAssertEqual(model.allowedAddress, "192.168.1.42")
        XCTAssertEqual(model.savedAccessHint, "\(device.name) can connect over the internet from any IP address.")
        await model.showDevices()
        await model.saveDevices([device.id: .review])
        XCTAssertEqual(model.savedAccessHint, "No paired device has permission to connect.")
        await model.showDevices()
        await model.saveDevices([device.id: .all])

        // Signing out leaves hosting on the local network as it was.
        model.configureDirectory(nil)
        XCTAssertTrue(model.hosting)
        XCTAssertEqual(model.allowedAddressTitle, "Allowed Device IP")
        XCTAssertEqual(model.savedAccessHint,
                       "Allowed devices can connect from 192.168.1.42 without another approval while hosting is on.")
    }
}
