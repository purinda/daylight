import AppKit
import CMoonlight
import DaylightClipboard
import DaylightHosts
import DaylightStream
import XCTest
import os
import ScreenCaptureKit
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class LoopbackStreamTests: LoopbackTestCase {
    func pairedHost(allowHEVC: Bool = false, sharing: Bool = false, store: IsolatedPairings = .init(),
                    using existing: EmbeddedHost? = nil) async throws
        -> (EmbeddedHost, HostRun, HostEndpoint, SunshineSessionClient, Data) {
        let host = try XCTUnwrap(existing ?? EmbeddedHost(workspace: NotificationCenter()))
        let run = try await host.startLoopback(name: "Test Mac", streaming: true, sharing: sharing,
                                               allowHEVC: allowHEVC)
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        let client = SunshineSessionClient(store: store)
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
        let der = try ClientCredentials.certificateDER(XCTUnwrap(store.load(run.id)).client.certificate)
        return (host, run, endpoint, client, der)
    }

    func testDaylightDecodesEncryptedSyntheticDesktop() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost()
        defer { host.stop() }
        for (width, height, bitrate) in [(1280, 720, 15_000), (2560, 1440, 35_000), (3840, 2160, 60_000)] {
            try run.authorize(der, .synthetic, [])
            let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: width,
                                                       height: height, fps: 60, bitrateKbps: bitrate)
            try await receivePictures(launch, from: host)
            try await expectDisconnect(host)
        }
    }

    func testMacAdapterReceivesClientInputAndReleasesHeldKeysAndDrag() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost()
        defer { host.stop() }
        for revoke in [false, true] {
            let probe = LiveMacInput()
            let desktop = HostDesktop(input: { probe.make(width: $0, height: $1) }, open: HostDesktop.synthetic.open)
            try run.authorize(der, desktop, [])
            let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                        height: 720, fps: 60, bitrateKbps: 15_000)
            var held: Int?
            try await receivePictures(launch, from: host) {
                held = try await probe.exerciseAndHold()
                if revoke { try run.revoke(der) }
            }
            try await expectDisconnect(host)
            probe.checkRelease(after: try XCTUnwrap(held))
        }
    }

    func testIdleInputRetiresOnDisplayChangeOrPermissionLossWhileVideoContinues() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost()
        defer { host.stop() }
        for loss in [LiveMacInput.Loss.geometry, .permission] {
            let probe = LiveMacInput()
            let desktop = HostDesktop(input: { probe.make(width: $0, height: $1) }, open: HostDesktop.synthetic.open)
            try run.authorize(der, desktop, [])
            let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                        height: 720, fps: 60, bitrateKbps: 15_000)
            let decoder = VideoDecoder()
            try await receivePictures(launch, from: host, decoder: decoder) {
                let held = try await probe.exerciseAndHold()
                try await probe.interruptWhileIdle(loss, after: held, decoder: decoder)
                XCTAssertEqual(host.status, .inSession)
            }
            try await expectDisconnect(host)
        }
    }

    func testResumeReplacesLiveHEVCWithH264AndNarrowerSharingGrants() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost(allowHEVC: true, sharing: true)
        defer { host.stop() }
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        let input = RecordingInput()
        let desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
        try run.authorize(der, desktop, all)
        let initial = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 2560,
                                                    height: 1440, fps: 60, bitrateKbps: 35_000)
        let request = try XCTUnwrap(initial.sharingRequest)
        var replacement: StreamLaunch?
        let source = NSPasteboard.withUniqueName(), destination = NSPasteboard.withUniqueName()
        defer { source.releaseGlobally(); destination.releaseGlobally() }
        let origin = SharingPasteboard(source), target = SharingPasteboard(destination)
        let sample = "Resume 🌅"
        var previous: ClipboardDelivery?
        let termination = LoopbackTermination()
        try await receivePictures(initial, from: host, allowHEVC: true, expectedCodec: .hevc,
                                  termination: termination) {
            let invitation = try await client.sharingInvitation(for: request)
            let remote = try await SharingSession.connect(invitation, grants: all)
            defer { remote.stop() }
            let local = try XCTUnwrap(run.sharing())
            XCTAssertEqual(remote.permissions, all)
            XCTAssertEqual(local.permissions, all)
            try await input.exercise()
            let inbox = SharingInbox(remote)
            _ = try origin.write(sample, ifUnchanged: origin.changeCount)
            try await local.sendClipboard(from: origin)
            previous = try await inbox.takeText(sample)

            // Resume while the original controller is still delivering
            // pictures. A fresh decision omits input and limits sharing.
            try run.authorize(der, .synthetic, [.sendText, .receiveFiles])
            replacement = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                         height: 720, fps: 60, bitrateKbps: 15_000)
            XCTAssertEqual(input.releases, 1)
            XCTAssertTrue(local.permissions.isEmpty)
            XCTAssertNil(run.sharing())
            let deadline = ContinuousClock.now + .seconds(3)
            while !remote.permissions.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(remote.permissions.isEmpty)
            try await termination.expect()
            do {
                _ = try await client.sharingInvitation(for: request)
                XCTFail("Sharing started before the replacement stream delivered a picture")
            } catch { XCTAssertEqual(error as? SessionError, .unauthorized) }
        }

        let resumed = try XCTUnwrap(replacement)
        XCTAssertFalse(initial.inputKey == resumed.inputKey)
        let freshRequest = try XCTUnwrap(resumed.sharingRequest)
        XCTAssertEqual(freshRequest.endpoint, request.endpoint)
        XCTAssertNotEqual(freshRequest.launchID, request.launchID)
        try await receivePictures(resumed, from: host) {
            let invitation = try await client.sharingInvitation(for: freshRequest)
            let remote = try await SharingSession.connect(invitation, grants: [.receiveText, .sendText])
            defer { remote.stop() }
            let local = try XCTUnwrap(run.sharing())
            XCTAssertEqual(local.permissions, [.sendText])
            XCTAssertEqual(remote.permissions, [.receiveText])
            let inbox = SharingInbox(remote)
            _ = try origin.write(sample, ifUnchanged: origin.changeCount)
            let before = target.changeCount
            try await local.sendClipboard(from: origin)
            let fresh = try await inbox.takeText(sample)
            // Same certificate, sequence number and text, different stream.
            let stale = try XCTUnwrap(previous)
            XCTAssertThrowsError(try remote.applyClipboard(stale, to: target, ifUnchanged: before))
            XCTAssertEqual(target.changeCount, before)
            try remote.applyClipboard(fresh, to: target, ifUnchanged: before)
            try await target.expectText(sample)
            _ = try target.write("New local content", ifUnchanged: target.changeCount)
            await remote.expectClipboardFailure(from: target, SharingFailure.denied)
            XCTAssertThrowsError(try local.applyClipboard(fresh, to: origin, ifUnchanged: origin.changeCount))
        }
        try await expectDisconnect(host)
        XCTAssertEqual(input.releases, 1)
    }

    func testFileApprovalCannotFollowTheControllerAcrossStreams() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost(sharing: true)
        defer { host.stop() }
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let source = folder.appendingPathComponent("document.txt")
        let destination = folder.appendingPathComponent("selected.txt")
        var previous: (incoming: FileTransferID, outgoing: FileTransferID)?
        for byte in [UInt8(65), UInt8(66)] {
            let bytes = Data(repeating: byte, count: 4096)
            try bytes.write(to: source)
            try run.authorize(der, .synthetic, [.sendFiles])
            let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                        height: 720, fps: 60, bitrateKbps: 15_000)
            try await receivePictures(launch, from: host) {
                let request = try XCTUnwrap(launch.sharingRequest)
                let ticket = try await client.sharingInvitation(for: request)
                let remote = try await SharingSession.connect(ticket, grants: [.receiveFiles])
                defer { remote.stop() }
                let local = try XCTUnwrap(run.sharing())
                let inbox = SharingInbox(remote), sender = SharingInbox(local)
                let offered = try await local.offer(source)
                let incoming = try await inbox.takeOffer(for: offered, source: source, size: bytes.count)
                guard let stale = previous else {
                    previous = (incoming, offered)
                    return
                }
                // Identical controller, wire number, name and length. Only
                // the content and the stream have changed.
                XCTAssertEqual(stale.incoming.sequence, incoming.sequence)
                XCTAssertNotEqual(stale.incoming, incoming)
                XCTAssertThrowsError(try remote.decline(stale.incoming))
                XCTAssertThrowsError(try remote.cancel(stale.incoming))
                XCTAssertThrowsError(try local.cancel(stale.outgoing))
                do {
                    try await remote.accept(stale.incoming, at: destination)
                    XCTFail("A previous stream's file approval was accepted")
                } catch { XCTAssertEqual(error as? SharingFailure, .denied) }
                XCTAssertFalse(manager.fileExists(atPath: destination.path))
                XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path), [source.lastPathComponent])
                try await remote.accept(incoming, at: destination)
                try await inbox.take(.received(incoming))
                try await sender.take(.sent(offered))
                XCTAssertTrue(try Data(contentsOf: destination) == bytes)
            }
            try await expectDisconnect(host)
        }
    }

    func testReconnectClosesSharingAndRequiresNewGrantsOnEachStream() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost(allowHEVC: true, sharing: true)
        defer { host.stop() }
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        let origin = NSPasteboard.withUniqueName(), target = NSPasteboard.withUniqueName()
        defer { origin.releaseGlobally(); target.releaseGlobally() }
        let extended = ProcessInfo.processInfo.environment["DAYLIGHT_HOST_RECONNECT_TEST"] == "1"
        let lengths = [0, 1, 524_288, 524_289]
        let cycles = extended ? 32 : lengths.count
        for cycle in 1...cycles {
            try await withLoopbackDiagnostics(cycle: cycle) {
                let hevc = cycle.isMultiple(of: 2)
                let input = RecordingInput()
                let desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
                do {
                    _ = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                       height: 720, fps: 60, bitrateKbps: 15_000)
                    XCTFail("Connected without a new local grant")
                } catch let failure as StartupFailure {
                    guard failure.cause == .rejected(403) else { throw failure }
                }
                try run.authorize(der, desktop, all)
                let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                            height: 720, fps: 60, bitrateKbps: 15_000)
                var connected: (host: SharingSession, client: SharingSession)?
                defer { connected?.client.stop() }
                try await receivePictures(launch, from: host, allowHEVC: hevc, expectedCodec: hevc ? .hevc : .h264) {
                    let request = try XCTUnwrap(launch.sharingRequest)
                    let ticket = try await client.sharingInvitation(for: request)
                    let remote = try await SharingSession.connect(ticket, grants: all)
                    let local = try XCTUnwrap(run.sharing())
                    connected = (local, remote)
                    let a = SharingPeer(session: local, inbox: SharingInbox(local), board: SharingPasteboard(origin))
                    let b = SharingPeer(session: remote, inbox: SharingInbox(remote), board: SharingPasteboard(target))
                    _ = try await a.copy(to: b, sequence: 2 * cycle)
                    _ = try await b.copy(to: a, sequence: 2 * cycle + 1)
                    try await input.exercise()
                    let count = lengths[(cycle - 1) % lengths.count]
                    let bytes = Data(repeating: UInt8(cycle), count: count)
                    try await (hevc ? b : a).transfer(bytes, to: hevc ? a : b)
                    XCTAssertEqual(input.releases, 0)
                }
                // Leave the TLS extension connected while the real client
                // stops only its media stream. The host owns this teardown.
                try await expectDisconnect(host)
                let peers = try XCTUnwrap(connected)
                XCTAssertEqual(input.releases, 1)
                XCTAssertNil(run.sharing())
                XCTAssertTrue(peers.host.permissions.isEmpty)
                let deadline = ContinuousClock.now + .seconds(3)
                while !peers.client.permissions.isEmpty, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertTrue(peers.client.permissions.isEmpty)
                await peers.client.expectClipboardFailure(from: SharingPasteboard(target), SharingFailure.denied)
                await peers.host.expectClipboardFailure(from: SharingPasteboard(origin), SharingFailure.denied)
            }
        }
        if extended { print("loopback reconnects=\(cycles)") }
    }

    func testEitherPeerCanRestrictTheStreamToH264() async throws {
        for hostOffersHEVC in [true, false] {
            let (host, run, endpoint, client, der) = try await pairedHost(allowHEVC: hostOffersHEVC)
            defer { host.stop() }
            try run.authorize(der, .synthetic, [])
            let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                       height: 720, fps: 60, bitrateKbps: 15_000)
            XCTAssertEqual(launch.codecSupport, hostOffersHEVC ? 257 : 1)
            try await receivePictures(launch, from: host, allowHEVC: !hostOffersHEVC)
            try await expectDisconnect(host)
        }
    }

    func testMotionThroughEncryptedDesktopStream() async throws {
        try await measureMotion(.h264)
    }

    func testHEVCMotionThroughEncryptedDesktopStream() async throws {
        try await measureMotion(.hevc)
    }

    private func measureMotion(_ codec: HostVideoCodec) async throws {
        let (host, run, endpoint, client, der) = try await pairedHost(allowHEVC: codec == .hevc)
        defer { host.stop() }
        let extended = ProcessInfo.processInfo.environment["DAYLIGHT_HOST_VIDEO_LOAD_TEST"] == "1"
        var modes = [(2560, 1440, 35_000), (3840, 2160, 60_000)]
        if ProcessInfo.processInfo.environment["DAYLIGHT_HOST_4K_FIRST"] == "1" { modes.reverse() }
        for (width, height, bitrate) in modes {
            let source = try MotionFixture(width: width, height: height)
            let desktop = HostDesktop { _, _, _, _ in source }
            try run.authorize(der, desktop, [])
            let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: width,
                                                       height: height, fps: 60, bitrateKbps: bitrate)
            let decoder = VideoDecoder()
            try await receivePictures(launch, from: host, stream: LoopbackVideoClock.stream(),
                                      decoder: decoder, allowHEVC: codec == .hevc, expectedCodec: codec) {
                try await LoopbackAudio.beginMeasurement()
                try await source.measure(decoder, duration: extended ? .seconds(30) : .milliseconds(600))
                let sound = LoopbackAudio.timing
                let shortfall = try XCTUnwrap(sound.shortfallMS)
                print("Audio \(width)x\(height) blocks=\(sound.blocks) shortfallMS=\(String(format: "%.2f", shortfall)) " +
                      "longestGapMS=\(String(format: "%.2f", sound.longestGap / .milliseconds(1)))")
                let clock = LoopbackVideoClock.timing
                let difference = try XCTUnwrap(clock.elapsedDifferenceMS)
                let firstSubmit = try XCTUnwrap(clock.firstSubmitMS)
                print("Video clock \(width)x\(height) elapsedDifferenceMS=\(String(format: "%.2f", difference)) " +
                      "longestIntervalTicks=\(clock.longestInterval) frameGaps=\(clock.frameGaps) " +
                      "invalidTimestamps=\(clock.invalidTimestamps) firstDiscontinuity=\(clock.firstDiscontinuity ?? 0) " +
                      "firstSubmitMS=\(String(format: "%.2f", firstSubmit)) " +
                      "requestIDR=\(clock.lastRefreshRequest ?? 0) recovery=\(clock.recoveryFrame ?? 0)")
                XCTAssertEqual(clock.invalidTimestamps, 0)
                XCTAssertEqual(host.status, .inSession)
            }
            try await expectDisconnect(host)
        }
    }

    // The client disconnect must relinquish the lease without a
    // manual cancel or a restart of the host.
    func expectDisconnect(_ host: EmbeddedHost) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while host.status == .inSession, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(host.status, .available)
    }

    private func displayDesktop(source: OSAllocatedUnfairLock<DisplayCapture?>,
                                stops: OSAllocatedUnfairLock<Int>, input: HostInputFactory? = nil) -> HostDesktop {
        // Only the SCStream producer is replaced. Feed synthetic Core Media
        // samples through the same adapter used for a local display.
        HostDesktop(input: input) { width, height, fps, failed in
            DisplayCapture(displayID: 42, width: width, height: height, fps: fps, systemAudio: true,
                           open: { _, _, capture in
                source.withLock { $0 = capture }
                return DisplayCaptureTests.Session(begin: { [weak capture] completion in
                    do {
                        let image = try CaptureSamples.video(.complete, width: width, height: height)
                        capture?.receive(image, type: .screen)
                        capture?.receive(try CaptureSamples.pcm([0, 0], planar: true), type: .audio)
                        completion(nil)
                    } catch { completion(error) }
                }, end: { stops.withLock { $0 += 1 } })
            }, failed: failed)
        }
    }

    private func dropMiddleAudioPackets(in desktop: inout HostDesktop) -> OSAllocatedUnfairLock<Int> {
        let send = desktop.sendAudio
        let lost = OSAllocatedUnfairLock(initialState: 0)
        desktop.sendAudio = { sockets, packet in
            // Lose both middle data packets after encryption. Deliver all
            // recovery datagrams through the normal UDP path.
            if packet[1] == 97, (1...2).contains(packet[3] & 3) {
                lost.withLock { $0 += 1 }
                return
            }
            send(sockets, packet)
        }
        return lost
    }

    func testCapturedStereoReachesClientDecoderWithoutSystemPlayback() async throws {
        try await capturedStereo(recovery: false)
    }

    func testCapturedStereoSurvivesTwoMissingEncryptedPacketsPerBlock() async throws {
        try await capturedStereo(recovery: true)
    }

    private func capturedStereo(recovery: Bool) async throws {
        let (host, run, endpoint, client, der) = try await pairedHost()
        defer { host.stop() }
        let source = OSAllocatedUnfairLock(initialState: DisplayCapture?.none)
        let stops = OSAllocatedUnfairLock(initialState: 0)
        var desktop = displayDesktop(source: source, stops: stops)
        let lost = recovery ? dropMiddleAudioPackets(in: &desktop) : nil
        try run.authorize(der, desktop, [])
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let decoder = VideoDecoder()
        try await receivePictures(launch, from: host, stream: LoopbackAudio.stream(), decoder: decoder) {
            let before = try XCTUnwrap(decoder.latest?.number)
            let capture = try XCTUnwrap(source.withLock { $0 })
            var beforeAudio = RTP_AUDIO_STATS()
            LiGetRTPAudioStats(&beforeAudio)
            try await LoopbackAudio.checkStereo(capture)
            if let lost {
                var afterAudio = RTP_AUDIO_STATS()
                LiGetRTPAudioStats(&afterAudio)
                XCTAssertGreaterThanOrEqual(lost.withLock { $0 }, 8)
                XCTAssertGreaterThanOrEqual(afterAudio.packetCountFecRecovered, beforeAudio.packetCountFecRecovered + 8)
                XCTAssertEqual(afterAudio.packetCountFecFailed, 0)
                XCTAssertEqual(afterAudio.packetCountInvalid, 0)
            }
            XCTAssertGreaterThan(try XCTUnwrap(decoder.latest?.number), before)
        }
        try await expectDisconnect(host)
        XCTAssertFalse(LoopbackAudio.isActive)
        XCTAssertEqual(stops.withLock { $0 }, 1)
    }

    func testClientRecoversTwoLostEncryptedAudioPacketsPerBlock() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost()
        defer { host.stop() }
        var desktop = HostDesktop.synthetic
        let lost = dropMiddleAudioPackets(in: &desktop)
        try run.authorize(der, desktop, [])
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                     height: 720, fps: 60, bitrateKbps: 15_000)
        try await receivePictures(launch, from: host) {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            var stats = RTP_AUDIO_STATS()
            repeat {
                try await Task.sleep(for: .milliseconds(20))
                LiGetRTPAudioStats(&stats)
            } while stats.packetCountFecRecovered < 8 && ContinuousClock.now < deadline
            XCTAssertGreaterThanOrEqual(lost.withLock { $0 }, 8)
            XCTAssertGreaterThanOrEqual(stats.packetCountFecRecovered, 8)
            XCTAssertGreaterThanOrEqual(stats.packetCountFec, 8)
            XCTAssertEqual(stats.packetCountFecInvalid, 0)
            XCTAssertEqual(stats.packetCountInvalid, 0)
            XCTAssertEqual(stats.packetCountFecFailed, 0)
        }
    }

    func testClientRecoversAfterLosingFirstDatagramOfEveryPicture() async throws {
        try await recoverPictures(.h264)
    }

    func testClientRecoversAfterLosingFirstDatagramOfEveryHEVCPicture() async throws {
        try await recoverPictures(.hevc)
    }

    func testClientRecoversAfterLosingAnEntirePictureIncludingParity() async throws {
        for codec in [HostVideoCodec.h264, .hevc] {
            try await recoverAfterLoss(codec, interruption: .network)
        }
    }

    func testClientRecoversAfterTemporaryVideoSendFailures() async throws {
        for codec in [HostVideoCodec.h264, .hevc] {
            try await recoverAfterLoss(codec, interruption: .localSend)
        }
    }

    private enum Interruption { case network, localSend }

    private func recoverAfterLoss(_ codec: HostVideoCodec, interruption: Interruption) async throws {
        struct Loss {
            var latest: UInt32 = 0
            var target: UInt32?
            var sentFirst = false
            var discarded = 0
            var sawIDR = false
        }
        let (host, run, endpoint, client, der) = try await pairedHost(allowHEVC: codec == .hevc)
        defer { host.stop() }
        let state = OSAllocatedUnfairLock(initialState: Loss())
        var desktop = HostDesktop { width, height, _, _ in
            try MotionFixture(width: width, height: height)
        }
        let send = desktop.sendVideo
        desktop.sendVideo = { sockets, packet, number in
            let lost = state.withLock { loss in
                loss.latest = number
                guard number == loss.target else { return false }
                if interruption == .localSend {
                    // Interrupt a picture partway through, then reject two
                    // consecutive attempts to send a fresh keyframe.
                    if !loss.sentFirst {
                        loss.sentFirst = true
                        return false
                    }
                    loss.target = loss.discarded < 2 ? number &+ 1 : nil
                }
                loss.discarded += 1
                return true
            }
            // Only the sender-side interruption produces a local error.
            return lost ? interruption == .network : send(sockets, packet, number)
        }
        try run.authorize(der, desktop, [])
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let decoder = VideoDecoder()
        try await receivePictures(launch, observe: { bytes, format in
            guard state.withLock({ $0.discarded >= 3 && !$0.sawIDR }),
                  let unit = try? VideoAccessUnit(annexB: bytes, codec: format),
                  unit.isRandomAccess, unit.sps != nil, unit.pps != nil,
                  codec == .h264 || unit.vps != nil else { return }
            state.withLock { $0.sawIDR = true }
        }, from: host, decoder: decoder, allowHEVC: codec == .hevc, expectedCodec: codec) {
            let extended = ProcessInfo.processInfo.environment["DAYLIGHT_HOST_VIDEO_LOAD_TEST"] == "1"
            for attempt in 0..<(extended ? 2 : 1) {
                if attempt > 0 {
                    // Cross the video watchdog interval with a healthy stream.
                    let before = try XCTUnwrap(decoder.latest?.number)
                    try await Task.sleep(for: .seconds(11))
                    XCTAssertGreaterThan(try XCTUnwrap(decoder.latest?.number), before + 100)
                    XCTAssertEqual(host.status, .inSession)
                }
                state.withLock { $0 = Loss(latest: $0.latest, target: $0.latest &+ 1) }
                let until = ContinuousClock.now + .seconds(3)
                while !state.withLock({ $0.sawIDR }), ContinuousClock.now < until {
                    try await Task.sleep(for: .milliseconds(5))
                }
                if interruption == .localSend {
                    XCTAssertEqual(state.withLock { $0.discarded }, 3)
                } else {
                    XCTAssertGreaterThanOrEqual(state.withLock { $0.discarded }, 3)
                }
                XCTAssertTrue(state.withLock { $0.sawIDR })
                let recovered = try XCTUnwrap(decoder.latest?.number)
                while (decoder.latest?.number ?? 0) < recovered + 10, ContinuousClock.now < until {
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(decoder.latest?.number), recovered + 10)
                XCTAssertEqual(host.status, .inSession)
            }
        }
        try await expectDisconnect(host)
    }

    private func recoverPictures(_ codec: HostVideoCodec) async throws {
        let (host, run, endpoint, client, der) = try await pairedHost(allowHEVC: codec == .hevc)
        defer { host.stop() }
        var desktop = HostDesktop.synthetic
        let send = desktop.sendVideo
        let loss = OSAllocatedUnfairLock(initialState: (last: UInt32(0), count: 0))
        desktop.sendVideo = { sockets, packet, frame in
            let drop = loss.withLock { state in
                guard state.last != frame else { return false }
                state.last = frame
                state.count += 1
                return true
            }
            // The host sees a successful local send. No retransmission or
            // fallback frame can bypass this loss pattern.
            return drop || send(sockets, packet, frame)
        }
        try run.authorize(der, desktop, [])
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                     height: 720, fps: 60, bitrateKbps: 15_000)
        try await receivePictures(launch, from: host, allowHEVC: codec == .hevc, expectedCodec: codec) {
            var statistics = RTP_VIDEO_STATS()
            LiGetRTPVideoStats(&statistics)
            XCTAssertGreaterThanOrEqual(loss.withLock { $0.count }, 10)
            XCTAssertGreaterThan(statistics.packetCountFec, 0)
            XCTAssertEqual(statistics.packetCountFecInvalid, 0)
        }
    }

    func testStalledVideoEndsInputAndSharingDespiteLiveControl() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost(sharing: true)
        defer { host.stop() }
        let input = RecordingInput()
        let failures = OSAllocatedUnfairLock<Int?>(initialState: nil)
        var desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
        let send = desktop.sendVideo
        desktop.sendVideo = { sockets, bytes, number in
            let blocked = failures.withLock { count in
                guard let previous = count else { return false }
                count = previous + 1
                return true
            }
            return !blocked && send(sockets, bytes, number)
        }
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        try run.authorize(der, desktop, all)
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let termination = LoopbackTermination()
        try await receivePictures(launch, from: host, termination: termination) {
            let request = try XCTUnwrap(launch.sharingRequest)
            let invitation = try await client.sharingInvitation(for: request)
            let remote = try await SharingSession.connect(invitation, grants: all)
            defer { remote.stop() }
            let local = try XCTUnwrap(run.sharing())
            XCTAssertEqual(local.permissions, all)
            try await input.exercise()
            // The real client keeps sending authenticated control traffic.
            // Fail every local video send without interrupting audio or ENet.
            let start = ContinuousClock.now
            failures.withLock { $0 = 0 }
            let limit = start + .seconds(12)
            while host.status == .inSession, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(9))
            XCTAssertGreaterThan(try XCTUnwrap(failures.withLock { $0 }), 10)
            XCTAssertEqual(host.status, .available)
            try await termination.expect()
            XCTAssertEqual(input.releases, 1)
            XCTAssertNil(run.sharing())
            XCTAssertTrue(local.permissions.isEmpty)
            while !remote.permissions.isEmpty, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(remote.permissions.isEmpty)
            XCTAssertTrue(run.pairedCertificates().contains(der))
        }
    }

    func testDisplayAdapterStreamEndsOnBlankAndReleasesControl() async throws {
        let (host, run, endpoint, client, der) = try await pairedHost()
        defer { host.stop() }
        let source = OSAllocatedUnfairLock<DisplayCapture?>(initialState: nil)
        let stops = OSAllocatedUnfairLock(initialState: 0)
        let input = RecordingInput()
        let desktop = displayDesktop(source: source, stops: stops, input: { _, _ in input })
        try run.authorize(der, desktop, [])
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                     height: 720, fps: 60, bitrateKbps: 15_000)
        XCTAssertNil(source.withLock { $0 })
        let termination = LoopbackTermination()
        try await receivePictures(launch, from: host, termination: termination) {
            let active = try XCTUnwrap(source.withLock { $0 })
            XCTAssertNotNil(active.latestVideo())
            active.receive(try CaptureSamples.video(.blank), type: .screen)
            let until = ContinuousClock.now.advanced(by: .seconds(3))
            while (host.status == .inSession || stops.withLock({ $0 }) == 0), ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertNil(active.latestVideo())
            XCTAssertEqual(host.status, .available)
            try await termination.expect()
            XCTAssertEqual(input.releases, 1)
            XCTAssertEqual(stops.withLock { $0 }, 1)
        }
    }

    func receivePictures(_ launch: StreamLaunch,
                         observe: @escaping @Sendable (Data, CMVideoCodecType) -> Void = { _, _ in },
                         from host: EmbeddedHost, stream: StreamSession = StreamSession(),
                         decoder: VideoDecoder = VideoDecoder(),
                         allowHEVC: Bool = false, expectedCodec: HostVideoCodec = .h264,
                         termination: LoopbackTermination? = nil,
                         whileConnected: () async throws -> Void = {}) async throws {
        let received = OSAllocatedUnfairLock(initialState: Set<CMVideoCodecType>())
        defer { decoder.shutdown() }
        try await stream.startLoopback(launch, allowHEVC: allowHEVC, termination: termination) { data, codec in
            received.withLock { _ = $0.insert(codec) }
            observe(data, codec)
            return decoder.submit(data, codec: codec)
        }
        defer { stream.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (decoder.latest?.number ?? 0) < 10, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let frame = try XCTUnwrap(decoder.latest)
        XCTAssertGreaterThanOrEqual(frame.number, 10)
        XCTAssertEqual(frame.size, CGSize(width: launch.width, height: launch.height))
        XCTAssertEqual(host.status, .inSession)
        try await whileConnected()
        XCTAssertEqual(received.withLock { $0 }, [expectedCodec.type])
    }
}
