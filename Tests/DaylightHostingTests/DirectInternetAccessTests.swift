import Network
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

/// The Allowed Local IP limits who can pair and connect on the local network.
/// A device that reaches the host over the internet proves who it is with its
/// pairing instead, so it can connect from any address, but only with
/// connection access saved in Paired Devices.
@MainActor
final class DirectInternetAccessTests: LoopbackTestCase {
    private let request = DirectLaunchRequest(resume: false, width: 1280, height: 720, fps: 60, hevc: false,
                                              audio: false, startBitrateKbps: 10_000, maximumBitrateKbps: 10_000,
                                              sharing: [])
    private let lanDevice = HostSource("192.168.1.42")!

    private struct Hosting {
        let host: EmbeddedHost
        let run: HostRun
        let media: FakeDirectMediaFactory
    }

    private func startHosting() async throws -> Hosting {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        let media = FakeDirectMediaFactory()
        let settings = HostRuntime.SavedHosting(inputReady: true, directMedia: media.factory) { _ in .synthetic }
        let run = try await host.start(name: "Harbor", on: .loopback, streaming: true, sharing: true,
                                       savedHosting: settings)
        return Hosting(host: host, run: run, media: media)
    }

    /// `run` as a host whose local network admits only `allowed` runs it:
    /// each rendezvous it issues carries that restricted LAN binding.
    private func restricting(_ run: HostRun, to allowed: HostSource) -> HostRun {
        HostRun(id: run.id, address: run.address, port: run.port, securePort: run.securePort,
                streamPort: run.streamPort, wakePort: run.wakePort, directPeer: { peer in
                    let (lease, lan) = try run.directPeer(peer)
                    return (lease, HostRoute.Binding(index: lan.index, local: lan.local, mask: lan.mask,
                                                     allowed: allowed))
                }, acceptWake: run.acceptWake, approve: run.approve, pendingPairing: run.pendingPairing,
                pairWithAccess: run.pairWithAccess, updateAccess: run.updateAccess,
                pairedCertificates: run.pairedCertificates, authorize: run.authorize, revoke: run.revoke,
                serveDirect: run.serveDirect, sharing: run.sharing, activity: run.activity,
                endSession: run.endSession, stopSharing: run.stopSharing, whenStopped: run.whenStopped)
    }

    func testAPairedDeviceConnectsOverTheInternetFromAnAddressTheLocalNetworkRefuses() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, peer) = try await pairDirectClient(hosting.run)
        let run = restricting(hosting.run, to: lanDevice)
        // The LAN binding the restricted host hands each rendezvous.
        let (unused, lan) = try run.directPeer(peer)
        unused.revoke()
        let coordinator = try LoopbackRendezvous()
        let accepting = Task { [endpoint = coordinator.endpoint] in
            try await DirectSession.accept(on: run, peer: peer, coordinator: endpoint, timeout: .seconds(9))
        }
        let connecting = Task { [endpoint = coordinator.endpoint] in
            try await DirectSession.connect(to: run.id, using: client, coordinator: endpoint, timeout: .seconds(9))
        }
        defer {
            accepting.cancel()
            connecting.cancel()
        }
        let hostSide: DirectSession
        do {
            hostSide = try await accepting.value
        } catch {
            return XCTFail("The host refused its paired device over the internet: \(error)")
        }
        defer { hostSide.stop() }
        let clientSide = try await connecting.value
        defer { clientSide.stop() }
        // The host's local network would refuse this device at its address.
        let remote = try XCTUnwrap(hostSide.connection.currentPath?.remoteEndpoint)
        XCTAssertNotNil(HostRoute.loopback.binding.source(of: remote))
        XCTAssertNil(lan.source(of: remote), "The LAN binding admitted a device outside the Allowed Local IP")

        // The link is served and its launch passes saved access as usual.
        try run.serveDirect(hostSide, peer)
        let controller = DirectTestController(clientSide.transport)
        defer { controller.close() }
        controller.channel.send(.launch(request))
        guard case .launched(let reply) = try await controller.message() else {
            return XCTFail("The paired device's internet desktop was refused")
        }
        XCTAssertEqual(reply.media.width, 1280)
        let admitted = await run.activity()?.session
        XCTAssertEqual(admitted?.peer, peer)
        XCTAssertNil(admitted?.address, "An internet desktop has no LAN address")
    }

    func testABlockedOrForgottenDeviceGetsNoInternetDesktopFromAnyAddress() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let run = restricting(hosting.run, to: lanDevice)
        let (blockedClient, blocked) = try await pairDirectClient(run, access: .review)
        let (forgottenClient, forgotten) = try await pairDirectClient(run)
        let blockedLease = try await blockedClient.beginDirectConnection(to: run.id)
        let forgottenLease = try await forgottenClient.beginDirectConnection(to: run.id)
        try run.revoke(forgotten)
        let coordinator = try LoopbackRendezvous()

        for (lease, peer) in [(blockedLease, blocked), (forgottenLease, forgotten)] {
            // A signed request goes unanswered, and no rendezvous starts.
            XCTAssertThrowsError(try run.acceptWake(DirectWakeRequest.make(by: lease.identity, for: run.id))) {
                XCTAssertEqual($0 as? DirectWakeRequest.Failure, .unknownPeer)
            }
            XCTAssertThrowsError(try run.directPeer(peer))
            do {
                let link = try await DirectSession.accept(on: run, peer: peer, coordinator: coordinator.endpoint,
                                                          timeout: .seconds(2))
                link.stop()
                XCTFail("A device without connection access met the host")
            } catch {}
        }

        // Allowing connections again lets the device meet the host.
        try await saveAccess(.all, for: blocked, on: run)
        XCTAssertEqual(try run.acceptWake(DirectWakeRequest.make(by: blockedLease.identity, for: run.id)), blocked)
        XCTAssertNoThrow(try run.directPeer(blocked))
        XCTAssertTrue(hosting.media.media.isEmpty)
    }
}
