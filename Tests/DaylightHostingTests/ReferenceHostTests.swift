#if DAYLIGHT_REFERENCE_STREAM
import DaylightHosts
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class ReferenceHostTests: LoopbackTestCase {
    private let request = DirectLaunchRequest(resume: false, width: 1920, height: 1080, fps: 60,
                                              hevc: true, audio: true, startBitrateKbps: 5_000,
                                              maximumBitrateKbps: 5_000, sharing: HostAccess.all.sharing)

    func testPanelHasOnlyTheGeneratedDisplayAndCannotRequestThumbnails() {
        let model = HostPanelModel(host: nil)
        model.refreshDisplays()
        XCTAssertFalse(model.canPreviewDisplays)
        XCTAssertFalse(model.showsDisplaySection)
        XCTAssertEqual(model.displays, [HostDisplayChoice(id: 0, title: "Reference stream")])
        XCTAssertEqual(model.newDeviceAccess, .all)
    }

    func testOnlyTheExactProfileIsAdmissible() {
        XCTAssertTrue(ReferenceHost.accepts(request, hevcAvailable: true))
        XCTAssertFalse(ReferenceHost.accepts(request, hevcAvailable: false))
        for change in [
            { (r: inout DirectLaunchRequest) in r.width = 1280 },
            { (r: inout DirectLaunchRequest) in r.height = 720 },
            { (r: inout DirectLaunchRequest) in r.fps = 120 },
            { (r: inout DirectLaunchRequest) in r.hevc = false },
            { (r: inout DirectLaunchRequest) in r.startBitrateKbps = 5_001 },
            { (r: inout DirectLaunchRequest) in r.maximumBitrateKbps = 10_000 }
        ] {
            var other = request
            change(&other)
            XCTAssertFalse(ReferenceHost.accepts(other, hevcAvailable: true))
        }
    }

    func testAllSavedGrantsStillYieldOnlyGeneratedVideoAndSilence() throws {
        let desktop = HostRuntime.SavedHosting.referenceHost().desktop(.all)
        XCTAssertNil(desktop.input)
        XCTAssertNil(desktop.pointer)
        XCTAssertNil(desktop.cursor)
        XCTAssertNil(desktop.displays)
        let source = try desktop.open(1920, 1080, 60) { XCTFail("Unexpected source failure") }
        defer { source.stop() }
        XCTAssertTrue(source is BenchmarkDesktop)
        XCTAssertNotNil(source.latestVideo())
        var samples = [Float](repeating: 1, count: 960)
        samples.withUnsafeMutableBufferPointer { source.drainStereo(into: $0) }
        XCTAssertTrue(samples.allSatisfy { $0 == 0 })
    }

    func testNoSharingListenerOrUnverifiedProfile() async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        defer { host.stop() }
        for (sharing, hevc) in [(true, true), (false, false)] {
            do {
                _ = try await host.start(name: "Reference", on: .loopback, streaming: true, sharing: sharing,
                                         allowHEVC: hevc, savedHosting: .referenceHost())
                XCTFail("Invalid reference host started")
            } catch HostRuntime.Failure.invalidConfiguration {}
            XCTAssertEqual(host.status, .stopped)
        }
    }

    func testPairedControllerCannotFallBackToGameStreamOrGainAccessOnEitherPath() async throws {
        let output = URL.temporaryDirectory.appending(component: UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: output) }
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        defer { host.stop() }
        let run = try await host.start(name: "Reference", on: .loopback, streaming: true, sharing: false,
                                       allowHEVC: true, savedHosting: .referenceHost(output: output))
        let (client, peer) = try await pairDirectClient(run)
        do {
            _ = try await client.launchDesktop(id: run.id,
                                               endpoint: HostEndpoint(host: "127.0.0.1", port: Int(run.port)),
                                               width: 1920, height: 1080, fps: 60, bitrateKbps: 5_000)
            XCTFail("Unexpected RTSP launch")
        } catch is StartupFailure {}

        for local in [true, false] {
            let (lease, _) = try run.directPeer(peer)
            let (hostSide, clientSide) = try await DirectLoopbackPeers().connect()
            let link = try DirectSession.attach(lease, hostSide, source: local ? .loopback : nil)
            try run.serveDirect(link, peer)
            let controller = DirectTestController(clientSide)
            defer { controller.close() }
            controller.channel.send(.launch(request))
            guard case .launched(let reply) = try await controller.message() else {
                return XCTFail("Reference launch refused")
            }
            XCTAssertEqual(reply.media.codec, .hevc)
            XCTAssertTrue(reply.media.audio)
            XCTAssertFalse(reply.inputAllowed)
            XCTAssertTrue(reply.sharing.isEmpty)
            controller.channel.send(.play)
            try await until { await run.activity()?.session?.phase == .streaming(width: 1920, height: 1080, fps: 60) }
            XCTAssertNil(run.sharing())
            // This controller never reports media progress. Leave time for
            // the 300 ms silence trigger and a compact audio block.
            try await Task.sleep(for: .milliseconds(700))
            controller.channel.send(.end(.disconnected))
            try await until { await run.activity()?.session == nil }
            let saved = await run.activity()?.devices.permissions[peer]
            XCTAssertEqual(saved, .all)
            let data = try Data(contentsOf: output)
            let report = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(report["schema"] as? Int, 1)
            XCTAssertEqual(report["role"] as? String, "host")
            XCTAssertEqual(report["path"] as? String, local ? "lan" : "internet")
            XCTAssertEqual(report["workload"] as? String, "reference-v2")
            XCTAssertEqual(report["codec"] as? String, "HEVC")
            XCTAssertEqual(report["maximumKbps"] as? Int, 5_000)
            XCTAssertGreaterThan(try XCTUnwrap(report["pictures"] as? Int), 0)
            XCTAssertEqual((report["referenceTicks"] as? [Int])?.first, 0)
            XCTAssertNotNil(report["summary"])
            XCTAssertNotNil(report["surfaceMS"])
            let recovery = try XCTUnwrap(report["recovery"] as? [String: Any])
            XCTAssertEqual(recovery["bufferGuard"] as? Bool, true)
            XCTAssertEqual(recovery["emergencyBudget"] as? Bool, true)
            XCTAssertEqual(recovery["guardPauses"] as? Int, 1)
            XCTAssertEqual(recovery["emergencyEntries"] as? Int, 1)
            XCTAssertGreaterThan(try XCTUnwrap(recovery["compactPackets"] as? Int), 0)
            XCTAssertNil(recovery["events"])
        }
    }
}
#endif
