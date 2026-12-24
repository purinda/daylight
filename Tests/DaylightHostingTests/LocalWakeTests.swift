import DaylightHosts
import Network
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

/// Direct connections on the host's own network, with no account, directory
/// or coordinator anywhere in these tests.
@MainActor
final class LocalWakeTests: LoopbackTestCase {
    private let request = DirectLaunchRequest(resume: false, width: 1280, height: 720, fps: 60, hevc: false,
                                              audio: false, startBitrateKbps: 10_000, maximumBitrateKbps: 10_000,
                                              sharing: [])
    private let keyA = Data([0, 0, 0, 10, 3, 0, 0, 0, 0, 0x41, 0x80, 0, 0, 0])

    private struct Hosting {
        let host: EmbeddedHost
        let run: HostRun
        let media: FakeDirectMediaFactory
        let input: RecordingInput
    }

    private func startHosting(direct: Bool = true) async throws -> Hosting {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        let media = FakeDirectMediaFactory(), input = RecordingInput()
        let settings = HostRuntime.SavedHosting(inputReady: true, directMedia: direct ? media.factory : nil) { access in
            let factory: HostInputFactory?
            if access.input { factory = { _, _ in input } } else { factory = nil }
            return HostDesktop(input: factory, open: HostDesktop.synthetic.open)
        }
        let run = try await host.start(name: "Studio", on: .loopback, streaming: true, sharing: true,
                                       savedHosting: settings)
        return Hosting(host: host, run: run, media: media, input: input)
    }

    func testAPairedDeviceReachesTheDesktopWithoutAnAccount() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let store = IsolatedPairings()
        let (client, peer) = try await pairDirectClient(hosting.run, store: store)
        let link = try await LocalDevice.connect(to: hosting.run, using: client)
        let session = try await DirectClientSession.launch(request, over: link, media: FakeClientMediaFactory().factory)
        defer { session.stop() }
        try session.play(video: { _, _ in true }, ended: { _ in })
        try await until { hosting.media.media.first?.calls.started == 1 }
        try await until { session.send(input: self.keyA) && hosting.input.count > 0 }

        // The panel shows the device's address, as for any local connection.
        let shown = await hosting.run.activity()?.session
        XCTAssertEqual(shown?.peer, peer)
        XCTAssertEqual(shown?.address, "127.0.0.1")
        XCTAssertEqual(shown?.overInternet, false)

        // The same device can't take this desktop over, or end it, with GameStream.
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(hosting.run.port))
        do {
            _ = try await client.launchDesktop(id: hosting.run.id, endpoint: endpoint,
                                               width: 1280, height: 720, fps: 60, bitrateKbps: 10_000)
            XCTFail("GameStream resumed a direct desktop")
        } catch let failure as StartupFailure {
            XCTAssertEqual(failure.step, .resume)
            XCTAssertEqual(failure.cause, .rejected(409))
        }
        let pairing = try XCTUnwrap(store.load(hosting.run.id))
        let gameStream = try SunshineHTTP(endpoint: endpoint, trust: .init(
            port: Int(hosting.run.securePort), identity: pairing.client.identity(), serverDER: pairing.serverDER))
        let cancel = try await gameStream.request("/cancel", query: "uniqueid=" + pairing.client.uniqueID)
        XCTAssertTrue(String(decoding: cancel, as: UTF8.self).contains("403"))
        let after = await hosting.run.activity()?.session
        XCTAssertEqual(after?.id, shown?.id)
        XCTAssertEqual(hosting.media.media.first?.calls.stopped, 0)
    }

    func testARepeatedRequestHearsTheSameAnswerAndASpentOneHearsNothing() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, _) = try await pairDirectClient(hosting.run)
        let lease = try await client.beginDirectConnection(to: hosting.run.id)
        defer { lease.revoke() }
        let device = try LocalDevice(), other = try LocalDevice()
        let port = try XCTUnwrap(hosting.run.wakePort)
        let wake = try DirectWakeRequest.make(by: lease.identity, for: hosting.run.id)
        device.send(wake, to: port)
        let first = try await device.receive(within: .seconds(2))
        XCTAssertNotNil(first)
        // As if that answer had been lost.
        device.send(wake, to: port)
        let second = try await device.receive(within: .seconds(2))
        XCTAssertEqual(second, first)
        // Someone who copied the request off the network hears nothing.
        other.send(wake, to: port)
        let copied = try await other.receive(within: .milliseconds(300))
        XCTAssertNil(copied)

        // Once its link has opened, the request is spent, even for its own device.
        let transport = try await device.open(LocalDevice.port(in: XCTUnwrap(first), to: wake, as: lease.identity),
                                              as: lease.identity)
        defer { transport.stop() }
        try await Task.sleep(for: .milliseconds(100))
        other.send(wake, to: port)
        let spent = try await other.receive(within: .milliseconds(300))
        XCTAssertNil(spent)
    }

    func testADeviceMayOpenItsLinkFromAnotherPortEvenAfterAStrangerTries() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let (client, _) = try await pairDirectClient(hosting.run)
        let (neighbour, _) = try await pairDirectClient(hosting.run)
        let lease = try await client.beginDirectConnection(to: hosting.run.id)
        let other = try await neighbour.beginDirectConnection(to: hosting.run.id)
        defer { other.revoke() }
        let device = try LocalDevice()
        let wake = try DirectWakeRequest.make(by: lease.identity, for: hosting.run.id)
        device.send(wake, to: try XCTUnwrap(hosting.run.wakePort))
        let answer = try await device.receive(within: .seconds(2))
        let port = try LocalDevice.port(in: XCTUnwrap(answer), to: wake, as: lease.identity)
        // Another paired device didn't ask for this one.
        do {
            try await LocalDevice().open(port, as: other.identity, timeout: .seconds(1)).stop()
            XCTFail("The host took a device that didn't ask")
        } catch is DirectTransport.Failure {
        } catch is NWError {}
        // The device that asked needn't keep the port it asked from.
        let link = try await DirectSession.attach(lease, LocalDevice().open(port, as: lease.identity))
        let session = try await DirectClientSession.launch(request, over: link, media: FakeClientMediaFactory().factory)
        defer { session.stop() }
        try session.play(video: { _, _ in true }, ended: { _ in })
        try await until { hosting.media.media.first?.calls.started == 1 }
    }

    func testOnlyAnAllowedPairedDeviceWithAFreshRequestForThisMacIsAnswered() async throws {
        let hosting = try await startHosting()
        defer { hosting.host.stop() }
        let run = hosting.run
        let (allowed, _) = try await pairDirectClient(run)
        let (blocked, _) = try await pairDirectClient(run, access: .review)
        let port = try XCTUnwrap(run.wakePort)
        let good = try await allowed.beginDirectConnection(to: run.id).identity
        let barred = try await blocked.beginDirectConnection(to: run.id).identity
        let hostDER = try ClientCredentials.certificateDER(ClientCredentials.generate().certificate)
        let stranger = try DirectPeerIdentity(local: .generate(), peerDER: hostDER, role: .client)
        let fresh = try DirectWakeRequest.make(by: good, for: run.id)
        var forged = fresh
        forged[355] ^= 1
        let refused: [(String, Data)] = try [
            ("blocked", DirectWakeRequest.make(by: barred, for: run.id)),
            ("unpaired", DirectWakeRequest.make(by: stranger, for: run.id)),
            ("another Mac", DirectWakeRequest.make(by: good, for: UUID())),
            ("old", DirectWakeRequest.make(by: good, for: run.id, at: Date(timeIntervalSinceNow: -120))),
            ("forged", forged), ("short", fresh.dropLast()), ("long", fresh + Data([0])), ("empty", Data())
        ]
        for (name, wire) in refused {
            let device = try LocalDevice()
            device.send(wire, to: port)
            let answer = try await device.receive(within: .milliseconds(200))
            XCTAssertNil(answer, "The host answered a request that was \(name)")
        }
        // None of that used up the allowed device's own request.
        let device = try LocalDevice()
        device.send(fresh, to: port)
        let answer = try await device.receive(within: .seconds(2))
        XCTAssertNotNil(answer)
    }

    func testARunWithoutDirectDesktopsOpensNoPort() async throws {
        let hosting = try await startHosting(direct: false)
        defer { hosting.host.stop() }
        XCTAssertNil(hosting.run.wakePort)
    }

    func testStoppingHostingFreesThePortAtOnceAndEndsAnAttempt() async throws {
        let hosting = try await startHosting()
        let (client, _) = try await pairDirectClient(hosting.run)
        let lease = try await client.beginDirectConnection(to: hosting.run.id)
        defer { lease.revoke() }
        let device = try LocalDevice()
        let port = try XCTUnwrap(hosting.run.wakePort)
        let wake = try DirectWakeRequest.make(by: lease.identity, for: hosting.run.id)
        device.send(wake, to: port)
        let answer = try await device.receive(within: .seconds(2))
        let offered = try LocalDevice.port(in: XCTUnwrap(answer), to: wake, as: lease.identity)
        hosting.host.stop()
        let again = try LocalWakeSocket(binding: HostRoute.loopback.binding, port: port)
        defer { again.stop() }
        XCTAssertEqual(again.port, port)
        do {
            try await device.open(offered, as: lease.identity, timeout: .milliseconds(500)).stop()
            XCTFail("A stopped host opened a link")
        } catch is DirectTransport.Failure {
        } catch is NWError {}
    }
}

private extension LocalDevice {
    /// Asks `run`, then opens the link the host offers this device alone.
    static func connect(to run: HostRun, using client: SunshineSessionClient) async throws -> DirectSession {
        let lease = try await client.beginDirectConnection(to: run.id)
        let device = try LocalDevice()
        let wake = try DirectWakeRequest.make(by: lease.identity, for: run.id)
        device.send(wake, to: try XCTUnwrap(run.wakePort))
        let received = try await device.receive(within: .seconds(2))
        let port = try Self.port(in: XCTUnwrap(received, "The host didn't answer"), to: wake, as: lease.identity)
        return try await DirectSession.attach(lease, device.open(port, as: lease.identity))
    }
}
