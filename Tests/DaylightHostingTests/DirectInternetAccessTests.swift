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
    /// each lease it issues carries that restricted LAN binding.
    private func restricting(_ run: HostRun, to allowed: HostSource) -> HostRun {
        HostRun(id: run.id, address: run.address, port: run.port, securePort: run.securePort,
                streamPort: run.streamPort, wakePort: run.wakePort, directPeer: { peer in
                    let (lease, lan) = try run.directPeer(peer)
                    return (lease, HostRoute.Binding(index: lan.index, local: lan.local, mask: lan.mask,
                                                     allowed: allowed))
                }, acceptWake: run.acceptWake, acceptInvitation: run.acceptInvitation, approve: run.approve, pendingPairing: run.pendingPairing,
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
        // The LAN binding the restricted host hands each meeting.
        let (unused, lan) = try run.directPeer(peer)
        unused.revoke()
        let internet = try LoopbackInternet()
        let (hostSide, clientSide) = try await meetOverInternet(run, client, stun: internet.stun)
        defer {
            hostSide.stop()
            clientSide.stop()
        }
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
        let internet = try LoopbackInternet()
        func invitation(_ lease: DirectPeerLease) throws -> DirectInvitation {
            try DirectInvitation(wire: .invitation(by: lease.identity, to: run.id))
        }

        for (lease, peer) in [(blockedLease, blocked), (forgottenLease, forgotten)] {
            // A signed invitation goes unanswered, and no meeting starts.
            let invitation = try invitation(lease)
            XCTAssertThrowsError(try run.acceptInvitation(invitation.wire)) {
                XCTAssertEqual($0 as? DirectWakeRequest.Failure, .unknownPeer)
            }
            XCTAssertThrowsError(try run.directPeer(peer))
            do {
                let link = try await DirectSession.accept(invitation, on: run, peer: peer, stun: internet.stun,
                                                          timeout: .seconds(2)) { _ in
                    XCTFail("The host answered a device without connection access")
                }
                link.stop()
                XCTFail("A device without connection access met the host")
            } catch {}
        }

        XCTAssertEqual(internet.devices, 0, "The host asked for its address on behalf of a refused device")

        // Allowing connections again lets the device meet the host.
        try await saveAccess(.all, for: blocked, on: run)
        XCTAssertEqual(try run.acceptInvitation(invitation(blockedLease).wire).peer, blocked)
        XCTAssertNoThrow(try run.directPeer(blocked))
        XCTAssertTrue(hosting.media.media.isEmpty)
    }
}
