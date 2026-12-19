import AppKit
@testable import DaylightClipboard
import DaylightHosts
import DaylightStream
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class LiveSharingTests: LoopbackTestCase {
    private let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]

    func testTwoWayClipboardAndFilesOnLiveStream() async throws {
        try await exchange(ending: .sleep)
    }

    func testTwoWayClipboardAndFilesWith4KHEVCMotion() async throws {
        try await exchange(ending: .sleep, motion4K: .hevc)
    }

    func testTwoWayClipboardAndFilesWith4KH264Motion() async throws {
        try await exchange(ending: .sleep, motion4K: .h264)
    }

    func testTwoWayClipboardAndFilesAfterSharingPortConflict() async throws {
        try await exchange(ending: .sleep, motion4K: .hevc, exercise: .portConflict)
    }

    func testInterfaceLossEndsTheLiveStreamAndBothSharingDirections() async throws {
        try await exchange(ending: .interfaceLoss)
    }

    func testRevocationWhileBothPeersAreWritingDiscardsFilesAndStopsClipboard() async throws {
        try await exchange(ending: .revocation(nil))
    }

    func testRevocationReleasesInputDuringStalledReservation() async throws {
        try await exchange(ending: .revocation(.reservation))
    }

    func testRevocationReleasesInputDuringStalledFlush() async throws {
        try await exchange(ending: .revocation(.flush))
    }

    func testSleepCancelsThePendingFileReservationBeforeWake() async throws {
        try await exchange(ending: .workspace(NSWorkspace.willSleepNotification,
                                              NSWorkspace.didWakeNotification, .reservation))
    }

    func testDisplaySleepEndsSharingDuringAStalledWrite() async throws {
        try await exchange(ending: .workspace(NSWorkspace.screensDidSleepNotification,
                                              NSWorkspace.screensDidWakeNotification, .append))
    }

    func testUserSwitchCancelsTheFinalFlushBeforeReactivation() async throws {
        try await exchange(ending: .workspace(NSWorkspace.sessionDidResignActiveNotification,
                                              NSWorkspace.sessionDidBecomeActiveNotification, .flush))
    }

    func testIdleFileOfferExpiresWithoutClosingClipboardOrOppositeTransfer() async throws {
        try await exchange(ending: .sleep, exercise: .expiry)
    }

    func testChangedSourceAndLateDestinationCollisionAllowFreshOffers() async throws {
        try await exchange(ending: .sleep, exercise: .fileConflicts)
    }

    func testSlowStorageDoesNotBlockClipboardOrOppositeTransfer() async throws {
        try await exchange(ending: .sleep, exercise: .slowStorage)
    }

    func testCancelledStorageCannotPublishOverANewOffer() async throws {
        try await exchange(ending: .sleep, exercise: .replaceCancelled)
    }

    func testClientSharingLossDiscardsBothFilesAndKeepsDesktopAlive() async throws {
        try await exchange(ending: .sharingLoss(hostStops: false))
    }

    func testHostCanEndSharingWithoutEndingDesktopOrReusingConsent() async throws {
        try await exchange(ending: .sharingLoss(hostStops: true))
    }

    private enum Ending {
        case sleep, interfaceLoss, sharingLoss(hostStops: Bool), revocation(StoragePause.Stage?)
        case workspace(Notification.Name, Notification.Name, StoragePause.Stage)
    }
    private enum Exercise { case ordinary, portConflict, expiry, fileConflicts, slowStorage, replaceCancelled }

    private func exchange(ending: Ending, motion4K: HostVideoCodec? = nil, exercise: Exercise = .ordinary) async throws {
        let workspace = NotificationCenter()
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let host = try XCTUnwrap(EmbeddedHost(workspace: workspace, now: { clock.withLock { $0 } }))
        let recorder = RecordingInput()
        let codec = motion4K ?? .h264
        let (width, height, bitrate) = motion4K != nil ? (3840, 2160, 60_000) : (1280, 720, 15_000)
        let desktop = HostDesktop(input: { _, _ in recorder }) { width, height, fps, failed in
            if motion4K != nil { return try MotionFixture(width: width, height: height) }
            return try HostDesktop.synthetic.open(width, height, fps, failed)
        }
        let index = OSAllocatedUnfairLock(initialState: if_nametoindex("lo0"))
        let route = HostRoute(loopbackIndex: { index.withLock { $0 } })
        let run = try await host.start(name: "Mac", on: route, streaming: true, sharing: true,
                                       allowHEVC: codec == .hevc)
        defer { host.stop() }
        XCTAssertEqual(run.address, .loopback)
        let endpoint = try HostEndpoint(host: run.address.literal, port: Int(run.port))
        let store = IsolatedPairings()
        let client = SunshineSessionClient(store: store)
        try await pair(client, with: run, at: endpoint)
        let otherStore = IsolatedPairings()
        let other = SunshineSessionClient(store: otherStore)
        try await pair(other, with: run, at: endpoint)
        let der = try ClientCredentials.certificateDER(XCTUnwrap(store.load(run.id)).client.certificate)
        try run.authorize(der, desktop, all)
        do {
            _ = try await other.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                              height: 720, fps: 60, bitrateKbps: 15_000)
            XCTFail("Another paired controller consumed the authorization")
        } catch let failure as StartupFailure {
            XCTAssertEqual(failure.cause, .rejected(403))
        }
        XCTAssertEqual(host.status, .available)
        clock.withLock { $0 = $0.advanced(by: .seconds(60)) }
        do {
            _ = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                               height: 720, fps: 60, bitrateKbps: 15_000)
            XCTFail("Accepted an expired local authorization")
        } catch let failure as StartupFailure {
            XCTAssertEqual(failure.cause, .rejected(403))
        }
        try run.authorize(der, desktop, all)
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: width,
                                                     height: height, fps: 60, bitrateKbps: bitrate)
        let request = try XCTUnwrap(launch.sharingRequest)
        XCTAssertEqual(request.endpoint, endpoint)
        try await expectDenied(client, request)
        let measureLoad = ProcessInfo.processInfo.environment["DAYLIGHT_HOST_LOAD_TEST"] == "1"
        let stream = measureLoad ? LoopbackVideoClock.stream() : StreamSession()
        let decoder = VideoDecoder()
        defer { decoder.shutdown() }
        let termination = LoopbackTermination()
        try await stream.startLoopback(launch, allowHEVC: codec == .hevc, termination: termination) {
            $1 == codec.type && decoder.submit($0, codec: $1)
        }
        defer { stream.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while decoder.latest == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let first = try XCTUnwrap(decoder.latest?.number)
        XCTAssertEqual(decoder.latest?.size, CGSize(width: width, height: height))
        try await recorder.exercise()
        try await expectDenied(other, request)
        let expired = try await client.sharingInvitation(for: request)
        clock.withLock { $0 = $0.advanced(by: .seconds(10)) }
        do {
            let stale = try await SharingSession.connect(expired, grants: all)
            stale.stop()
            XCTFail("Accepted an expired ticket")
        } catch {}
        let invitation = try await client.sharingInvitation(for: request)
        let remote: SharingSession
        if exercise == .portConflict {
            remote = try await connectAfterPortConflict(invitation, on: run, grants: all)
        } else {
            remote = try await SharingSession.connect(invitation, grants: all)
        }
        defer { remote.stop() }
        let local = try XCTUnwrap(run.sharing())
        XCTAssertEqual(remote.permissions, all)
        XCTAssertEqual(local.permissions, all)
        let competing = try XCTUnwrap(otherStore.load(run.id))
        try await checkOccupiedHost(run, request: request, client: other, pairing: competing)
        XCTAssertEqual(host.status, .inSession)
        XCTAssertTrue(run.sharing() === local)
        XCTAssertEqual(recorder.releases, 0)
        XCTAssertEqual(local.permissions, all)
        XCTAssertEqual(remote.permissions, all)
        do {
            let replay = try await SharingSession.connect(invitation, grants: all)
            replay.stop()
            XCTFail("Ticket was accepted twice")
        } catch {}
        let localInbox = SharingInbox(local), remoteInbox = SharingInbox(remote)
        // Each endpoint has a single pasteboard counter for the whole session.
        let origin = NSPasteboard.withUniqueName(), target = NSPasteboard.withUniqueName()
        defer { origin.releaseGlobally(); target.releaseGlobally() }
        try await clipboard(local, remote, localInbox, remoteInbox, origin, target)
        try await files(local, remote, localInbox, remoteInbox)
        let isolated = SharingPasteboard(origin)
        _ = try isolated.write("after cancellation", ifUnchanged: isolated.changeCount)
        try await local.sendClipboard(from: isolated)
        let toClient = try await remoteInbox.takeText("after cancellation")
        let second = SharingPasteboard(target)
        _ = try second.write("late reply", ifUnchanged: second.changeCount)
        try await remote.sendClipboard(from: second)
        let toHost = try await localInbox.takeText("late reply")
        XCTAssertGreaterThan(try XCTUnwrap(decoder.latest?.number), first)
        let a = SharingPeer(session: local, inbox: localInbox, board: isolated)
        let b = SharingPeer(session: remote, inbox: remoteInbox, board: second)
        switch exercise {
        case .ordinary, .portConflict: break
        case .expiry:
            try await checkUnansweredOffers(a, b) { elapsed in
                clock.withLock { $0 = $0.advanced(by: elapsed) }
            }
        case .fileConflicts:
            let before = try XCTUnwrap(decoder.latest?.number)
            try await checkFileConflict(sender: a, receiver: b, changeSource: true)
            try await checkFileConflict(sender: b, receiver: a, changeSource: false)
            XCTAssertGreaterThan(try XCTUnwrap(decoder.latest?.number), before)
        case .slowStorage:
            try await checkSlowStorage(a, b, recorder, decoder)
        case .replaceCancelled:
            try await checkReplacement(a, b, during: .reservation)
            try await checkReplacement(b, a, during: .append)
            try await checkReplacement(a, b, during: .flush)
        }
        if exercise != .ordinary {
            XCTAssertEqual(host.status, .inSession)
            try await recorder.exercise()
        }
        func checkSharingClosed() async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !local.permissions.isEmpty || !remote.permissions.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            for (peer, delivery) in [(a, toHost), (b, toClient)] {
                XCTAssertTrue(peer.session.permissions.isEmpty)
                let before = peer.board.changeCount
                await peer.session.expectClipboardFailure(from: peer.board, SharingFailure.denied)
                XCTAssertThrowsError(try peer.session.applyClipboard(delivery, to: peer.board, ifUnchanged: before))
                XCTAssertEqual(peer.board.changeCount, before)
            }
        }
        switch ending {
        case .sharingLoss(let hostStops):
            try await concurrentTransfers(a, b, recorder, decoder) {
                if hostStops { local.stop() }
                else { remote.pipe.stop() }
            }
            try await checkSharingClosed()
            XCTAssertNil(run.sharing())
            try await expectDenied(client, request)
            XCTAssertEqual(run.pairedCertificates(), [der])
            XCTAssertEqual(recorder.releases, 0)
            let before = try XCTUnwrap(decoder.latest?.number)
            try await recorder.exercise()
            let deadline = ContinuousClock.now + .seconds(3)
            while (decoder.latest?.number ?? 0) < before + 5, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(decoder.latest?.number), before + 5)
            XCTAssertEqual(host.status, .inSession)
            XCTAssertFalse(termination.received)
            workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
            XCTAssertEqual(host.status, .stopped)
        case .revocation(let stage):
            if let stage {
                try await checkInterruption(a, b, recorder, during: stage) { try run.revoke(der) }
            } else {
                try await concurrentTransfers(a, b, recorder, decoder) { try run.revoke(der) }
            }
            XCTAssertEqual(host.status, .available)
            XCTAssertTrue(run.pairedCertificates().isEmpty)
            XCTAssertNil(run.sharing())
        case .workspace(let stop, let resume, let stage):
            // Simulate a quick return while the old worker still holds
            // the file. Only the embedded host observes this private center.
            try await checkInterruption(a, b, recorder, during: stage) {
                workspace.post(name: stop, object: nil)
                workspace.post(name: resume, object: nil)
            }
            XCTAssertEqual(host.status, .stopped)
            XCTAssertNil(run.sharing())
        case .sleep:
            if measureLoad {
                try await concurrentTransfers(a, b, recorder, decoder)
            }
            workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
            XCTAssertEqual(host.status, .stopped)
        case .interfaceLoss:
            // Only change the injected view of lo0. No connection is needed
            // to discover that the chosen interface has disappeared.
            index.withLock { $0 = 0 }
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while host.status != .stopped, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(host.status, .stopped)
        }
        try await termination.expect()
        XCTAssertThrowsError(try run.authorize(der, desktop, all))
        XCTAssertEqual(recorder.releases, 1)
        XCTAssertTrue(local.permissions.isEmpty)
        try await checkSharingClosed()
    }

    private func checkFileConflict(sender: SharingPeer, receiver: SharingPeer, changeSource: Bool) async throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.bin")
        let destination = folder.appendingPathComponent("destination.bin")
        let opposite = folder.appendingPathComponent("opposite.bin")
        let oppositeTarget = folder.appendingPathComponent("returned.bin")
        let bytes = changeSource ? 256 * 1024 : 16 * 1024 * 1024
        let other = Data(repeating: 0x53, count: 256 * 1024 + 1)
        let edit = Data("local edit".utf8)
        try Data(repeating: 0x42, count: bytes).write(to: source)
        try other.write(to: opposite)
        let out = try await sender.session.offer(source)
        let incoming = try await receiver.inbox.takeOffer(for: out, source: source, size: bytes)
        let back = try await receiver.session.offer(opposite)
        let returning = try await sender.inbox.takeOffer(for: back, source: opposite, size: other.count)

        if changeSource { try edit.write(to: source) }
        try await receiver.session.accept(incoming, at: destination)
        if !changeSource {
            // Wait for a real write in the private staging file, then create
            // the competing entry without replacing anything at that path.
            let limit = ContinuousClock.now + .seconds(3)
            func writing() throws -> Bool {
                let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
                return try files.contains {
                    guard $0.pathExtension == "partial" else { return false }
                    let size = try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    return size > 0 && size < bytes
                }
            }
            while try !writing(), ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(1))
            }
            guard try writing() else { return XCTFail("Did not observe the staged transfer") }
            try edit.write(to: destination, options: .withoutOverwriting)
        }
        try await sender.inbox.take(.cancelled(out))
        try await receiver.inbox.take(.cancelled(incoming))
        XCTAssertTrue(try Data(contentsOf: changeSource ? source : destination) == edit)
        let expected = changeSource ? [source, opposite] : [source, opposite, destination]
        XCTAssertEqual(try Set(manager.contentsOfDirectory(atPath: folder.path)), Set(expected.map(\.lastPathComponent)))

        _ = try await sender.copy(to: receiver, sequence: 1)
        _ = try await receiver.copy(to: sender, sequence: 2)
        try await sender.session.accept(returning, at: oppositeTarget)
        try await sender.inbox.take(.received(returning))
        try await receiver.inbox.take(.sent(back))
        XCTAssertTrue(try Data(contentsOf: oppositeTarget) == other)

        let retry = try await sender.session.offer(source)
        let next = try await receiver.inbox.takeOffer(for: retry, source: source, size: changeSource ? edit.count : bytes)
        let fresh = folder.appendingPathComponent("fresh.bin")
        try await receiver.session.accept(next, at: fresh)
        try await receiver.inbox.take(.received(next))
        try await sender.inbox.take(.sent(retry))
        XCTAssertTrue(manager.contentsEqual(atPath: source.path, andPath: fresh.path))
    }

    private func checkUnansweredOffers(_ host: SharingPeer, _ client: SharingPeer, advance: (Duration) -> Void) async throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let source = folder.appendingPathComponent("item.txt")
        let data = Data(repeating: 0x32, count: 256 * 1024 + 1)
        try data.write(to: source)
        for (index, (first, second)) in [(host, client), (client, host)].enumerated() {
            let stale = try await first.session.offer(source)
            let old = try await second.inbox.takeOffer(for: stale, source: source, size: data.count)
            // Advance only the host's monotonic clock. The newer offer
            // travels in the opposite direction on the same TLS connection.
            advance(.seconds(50))
            let fresh = try await second.session.offer(source)
            let current = try await first.inbox.takeOffer(for: fresh, source: source, size: data.count)
            advance(.seconds(11))
            // The production watchdog checks every five seconds with one
            // second of leeway. Both peers must receive cancellation.
            do {
                defer {
                    XCTAssertEqual(first.session.permissions, all)
                    XCTAssertEqual(second.session.permissions, all)
                }
                try await first.inbox.take(.cancelled(stale), within: .seconds(8))
                try await second.inbox.take(.cancelled(old))
            }
            _ = try await first.copy(to: second, sequence: index * 2)
            _ = try await second.copy(to: first, sequence: index * 2 + 1)
            let target = folder.appendingPathComponent("received-\(index).txt")
            try await first.session.accept(current, at: target)
            try await first.inbox.take(.received(current))
            try await second.inbox.take(.sent(fresh))
            XCTAssertTrue(try Data(contentsOf: target) == data)
        }
    }

    private func checkOccupiedHost(_ run: HostRun, request: SharingRequest,
                                   client: SunshineSessionClient, pairing: Pairing) async throws {
        let endpoint = request.endpoint
        // Even a new local authorization for a second controller cannot
        // transfer ownership of the running desktop, input or sharing.
        let der = try ClientCredentials.certificateDER(pairing.client.certificate)
        try run.authorize(der, .synthetic, all)
        do {
            _ = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                               height: 720, fps: 60, bitrateKbps: 15_000)
            XCTFail("Second controller resumed the first controller's desktop")
        } catch { XCTAssertEqual(error as? SessionError, .unauthorized) }
        let trust = try SunshineHTTP.Trust(port: Int(run.securePort), identity: pairing.client.identity(),
                                            serverDER: pairing.serverDER)
        let http = SunshineHTTP(endpoint: endpoint, trust: trust)
        let cancel = try await http.request("/cancel", query: "uniqueid=" + pairing.client.uniqueID)
        XCTAssertThrowsError(try SunshineResponse(cancel)) { error in
            XCTAssertEqual(error as? SessionError, .unauthorized)
        }
        try await expectDenied(client, request)
        try run.revoke(der)
    }

    private func pair(_ client: SunshineSessionClient, with run: HostRun, at endpoint: HostEndpoint) async throws {
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
    }

    private func expectDenied(_ client: SunshineSessionClient, _ request: SharingRequest) async throws {
        do {
            _ = try await client.sharingInvitation(for: request)
            XCTFail("Issued a ticket without an unused sharing grant for this controller")
        } catch { XCTAssertEqual(error as? SessionError, .unauthorized) }
    }

    private func clipboard(_ local: SharingSession, _ remote: SharingSession,
                           _ localInbox: SharingInbox, _ remoteInbox: SharingInbox,
                           _ origin: NSPasteboard, _ target: NSPasteboard) async throws {
        let a = SharingPasteboard(origin), b = SharingPasteboard(target)
        let text = "First line\r\n🌄 Sí 日本語"
        _ = try a.write(text, ifUnchanged: a.changeCount)
        try await local.sendClipboard(from: a)
        let first = try await remoteInbox.takeText(text)
        try remote.applyClipboard(first, to: b, ifUnchanged: b.changeCount)
        try await b.expectText(text)
        await remote.expectClipboardFailure(from: b, SharingFailure.denied)
        let delivered = b.changeCount
        XCTAssertThrowsError(try remote.applyClipboard(first, to: b, ifUnchanged: delivered))
        XCTAssertEqual(b.changeCount, delivered)

        _ = try a.write("earlier", ifUnchanged: a.changeCount)
        try await local.sendClipboard(from: a)
        let earlier = try await remoteInbox.takeText("earlier")
        _ = try a.write("newer", ifUnchanged: a.changeCount)
        try await local.sendClipboard(from: a)
        let newer = try await remoteInbox.takeText("newer")
        let pending = b.changeCount
        XCTAssertThrowsError(try remote.applyClipboard(earlier, to: b, ifUnchanged: pending))
        XCTAssertEqual(b.changeCount, pending)
        try remote.applyClipboard(newer, to: b, ifUnchanged: pending)
        try await b.expectText("newer")
        // Copy the same bytes deliberately. The previous approval stays spent.
        _ = try a.write("newer", ifUnchanged: a.changeCount)
        try await local.sendClipboard(from: a)
        let repeated = try await remoteInbox.takeText("newer")
        let again = b.changeCount
        XCTAssertThrowsError(try remote.applyClipboard(newer, to: b, ifUnchanged: again))
        try remote.applyClipboard(repeated, to: b, ifUnchanged: again)
        await remote.expectClipboardFailure(from: b, SharingFailure.denied)
        let old = a.changeCount
        _ = try b.write("reply", ifUnchanged: b.changeCount)
        try await remote.sendClipboard(from: b)
        let reply = try await localInbox.takeText("reply")
        _ = try a.write("local change", ifUnchanged: old)
        XCTAssertThrowsError(try local.applyClipboard(reply, to: a, ifUnchanged: old))
        try await a.expectText("local change")
        try local.applyClipboard(reply, to: a, ifUnchanged: a.changeCount)
        try await a.expectText("reply")
        origin.clearContents()
        XCTAssertTrue(origin.setString("private", forType: .string))
        XCTAssertTrue(origin.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")))
        await local.expectClipboardFailure(from: a, ClipboardFailure.protected)
    }

    private func files(_ local: SharingSession, _ remote: SharingSession,
                       _ localInbox: SharingInbox, _ remoteInbox: SharingInbox) async throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        let sourceA = directory.appendingPathComponent("Report.txt")
        let sourceB = directory.appendingPathComponent("写真.bin")
        let targetA = directory.appendingPathComponent("Received.bin")
        let targetB = directory.appendingPathComponent("Received.txt")
        let dataA = Data(repeating: 0x41, count: 2_097_199)
        let dataB = Data(repeating: 0x52, count: 1_048_577)
        try dataA.write(to: sourceA)
        try dataB.write(to: sourceB)
        let outA = try await local.offer(sourceA)
        let outB = try await remote.offer(sourceB)
        let inB = try await remoteInbox.takeOffer(for: outA, source: sourceA, size: dataA.count)
        let inA = try await localInbox.takeOffer(for: outB, source: sourceB, size: dataB.count)
        // Both directions start at one. The sender's handle and a handle
        // from the other endpoint cannot approve this incoming file.
        XCTAssertEqual(inA.sequence, outA.sequence)
        for wrong in [outA, inB] {
            XCTAssertThrowsError(try local.decline(wrong))
            do {
                try await local.accept(wrong, at: targetA)
                XCTFail("An unrelated handle approved a file")
            } catch { XCTAssertEqual(error as? SharingFailure, .denied) }
        }
        XCTAssertThrowsError(try local.cancel(inB))
        XCTAssertFalse(manager.fileExists(atPath: targetA.path))
        do {
            try await local.accept(inA, at: sourceA)
            XCTFail("Overwrote existing file")
        } catch { XCTAssertTrue(try Data(contentsOf: sourceA) == dataA) }
        try await local.accept(inA, at: targetA)
        try await remote.accept(inB, at: targetB)
        try await localInbox.take(.received(inA))
        try await remoteInbox.take(.received(inB))
        try await localInbox.take(.sent(outA))
        try await remoteInbox.take(.sent(outB))
        XCTAssertTrue(try Data(contentsOf: targetB) == dataA)
        XCTAssertTrue(try Data(contentsOf: targetA) == dataB)
        let decline = try await local.offer(sourceA)
        let rejected = try await remoteInbox.takeOffer(for: decline, source: sourceA, size: dataA.count)
        try remote.decline(rejected)
        try await localInbox.take(.declined(decline))
        let cancel = try await remote.offer(sourceB)
        let cancelled = try await localInbox.takeOffer(for: cancel, source: sourceB, size: dataB.count)
        try remote.cancel(cancel)
        try await localInbox.take(.cancelled(cancelled))
        // Cancel after accepting while the sender can already be writing
        // its first chunk. A crossed packet must leave the channel usable.
        let race = try await remote.offer(sourceB)
        let interrupted = try await localInbox.takeOffer(for: race, source: sourceB, size: dataB.count)
        let unfinished = directory.appendingPathComponent("Interrupted.bin")
        try await local.accept(interrupted, at: unfinished)
        try local.cancel(interrupted)
        XCTAssertFalse(manager.fileExists(atPath: unfinished.path))
        try await remoteInbox.take(.cancelled(race))
        try await localInbox.take(.cancelled(interrupted))
        XCTAssertFalse(manager.fileExists(atPath: unfinished.path))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: directory.path).count, 4)
    }

    private func concurrentTransfers(_ host: SharingPeer, _ client: SharingPeer,
                                     _ recorder: RecordingInput, _ decoder: VideoDecoder,
                                     interrupt: (() throws -> Void)? = nil) async throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        let bytes = (interrupt == nil ? 64 : 16) * 1024 * 1024
        let a = directory.appendingPathComponent("a.bin"), b = directory.appendingPathComponent("b.bin")
        let download = directory.appendingPathComponent("download.bin")
        let upload = directory.appendingPathComponent("upload.bin")
        try Data(repeating: 0x42, count: bytes).write(to: a)
        try Data(repeating: 0x53, count: bytes).write(to: b)
        let out = try await host.session.offer(a)
        let back = try await client.session.offer(b)
        let downloadID = try await client.inbox.takeOffer(for: out, source: a, size: bytes)
        let uploadID = try await host.inbox.takeOffer(for: back, source: b, size: bytes)

        // Only partially written destinations have a nonzero length below
        // the source size. Check both before and after each timed sample.
        func bothWriting() throws -> Bool {
            let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            return files.filter {
                guard let size = try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
                return size > 0 && size < bytes
            }.count == 2
        }
        if interrupt == nil { try await LoopbackAudio.beginMeasurement() }
        let start = ContinuousClock.now
        try await client.session.accept(downloadID, at: download)
        try await host.session.accept(uploadID, at: upload)
        let deadline = start.advanced(by: .seconds(30))
        while try !bothWriting(), !manager.fileExists(atPath: download.path),
              !manager.fileExists(atPath: upload.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        if let interrupt {
            guard try bothWriting() else { return XCTFail("Never observed two partial files") }
            try interrupt()
            let sources = Set([a.lastPathComponent, b.lastPathComponent])
            let until = ContinuousClock.now + .seconds(3)
            while try Set(manager.contentsOfDirectory(atPath: directory.path)) != sources,
                  ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(5))
            }
            // Neither a published file nor a staging file may survive. Both
            // explicitly selected sources must remain intact.
            XCTAssertTrue(try Set(manager.contentsOfDirectory(atPath: directory.path)) == sources)
            XCTAssertTrue(try Data(contentsOf: a) == Data(repeating: 0x42, count: bytes))
            XCTAssertTrue(try Data(contentsOf: b) == Data(repeating: 0x53, count: bytes))
            return
        }
        let first = try XCTUnwrap(decoder.latest?.number)
        let firstAudio = LoopbackAudio.timing.blocks
        var last = first
        var lastAudio = firstAudio
        var input = [Duration](), toClient = [Duration](), toHost = [Duration]()
        while try bothWriting(), ContinuousClock.now < deadline {
            let index = input.count
            let move = try await recorder.measureMove(index)
            let sent = try await host.copy(to: client, sequence: index * 2)
            let reply = try await client.copy(to: host, sequence: index * 2 + 1)
            let frame = try XCTUnwrap(decoder.latest?.number)
            let blocks = LoopbackAudio.timing.blocks
            guard try bothWriting() else { break }
            input.append(move)
            toClient.append(sent)
            toHost.append(reply)
            last = frame
            lastAudio = blocks
        }
        try await client.inbox.take(.received(downloadID))
        try await host.inbox.take(.received(uploadID))
        try await host.inbox.take(.sent(out))
        try await client.inbox.take(.sent(back))
        let elapsed = start.duration(to: .now)
        let sound = LoopbackAudio.timing
        let clock = LoopbackVideoClock.timing
        XCTAssertGreaterThan(lastAudio, firstAudio)
        XCTAssertEqual(clock.invalidTimestamps, 0)
        let shortfall = try XCTUnwrap(sound.shortfallMS)
        for (source, destination) in [(a, download), (b, upload)] {
            XCTAssertEqual(try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes)
            XCTAssertTrue(manager.contentsEqual(atPath: source.path, andPath: destination.path))
        }
        XCTAssertGreaterThan(last, first)
        guard !input.isEmpty else { return XCTFail("No samples completed during both transfers") }

        func micros(_ duration: Duration) -> Int64 {
            let parts = duration.components
            return parts.seconds * 1_000_000 + parts.attoseconds / 1_000_000_000_000
        }
        func metrics(_ name: String, _ values: [Duration]) -> String {
            let sorted = values.sorted()
            let p50 = sorted[(sorted.count - 1) / 2], p95 = sorted[(95 * sorted.count - 1) / 100]
            return "\(name)_p50_us=\(micros(p50)) \(name)_p95_us=\(micros(p95))"
        }
        print("bytes_each=\(bytes) transfer_us=\(micros(elapsed)) frames=\(last - first) samples=\(input.count)",
              "frame_gaps=\(clock.frameGaps) audio_blocks=\(lastAudio - firstAudio)",
              "audio_shortfall_ms=\(String(format: "%.2f", shortfall)) audio_gap_us=\(micros(sound.longestGap))",
              metrics("input", input), metrics("clipboard_down", toClient), metrics("clipboard_up", toHost))
    }
}
