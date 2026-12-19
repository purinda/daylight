import AppKit
import DaylightClipboard
import DaylightHosts
import DaylightStream
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class LiveSharingTests: XCTestCase {
    private let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]

    private final class Inbox {
        private var pending: [SharingEvent] = []
        private var reader: Task<Void, Never>?

        @MainActor
        init(_ session: SharingSession) {
            let events = session.events
            reader = Task { [weak self] in
                for await event in events { self?.pending.append(event) }
            }
        }

        deinit { reader?.cancel() }

        @MainActor
        func take(_ event: SharingEvent) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !pending.contains(event), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let index = try XCTUnwrap(pending.firstIndex(of: event), "Missing sharing event")
            pending.remove(at: index)
        }
    }

    func testTwoWayClipboardAndFilesOnLiveStream() async throws {
        let workspace = NotificationCenter()
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let host = try XCTUnwrap(EmbeddedHost(workspace: workspace, now: { clock.withLock { $0 } }))
        let recorder = RecordingInput()
        let desktop = HostDesktop(input: { _, _ in recorder }, open: HostDesktop.synthetic.open)
        let run = try await host.startLoopback(name: "Mac", streaming: true, sharing: true)
        defer { host.stop() }
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        let store = IsolatedPairings()
        let client = SunshineSessionClient(store: store)
        try await pair(client, with: run, at: endpoint)
        let other = SunshineSessionClient(store: IsolatedPairings())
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
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                     height: 720, fps: 60, bitrateKbps: 15_000)
        try await expectDenied(client, run, endpoint)
        let stream = StreamSession()
        let decoder = VideoDecoder()
        defer { decoder.shutdown() }
        try await Task.detached {
            try stream.start(host: launch.host, appVersion: launch.appVersion, gfeVersion: launch.gfeVersion,
                             codecSupport: launch.codecSupport, sessionURL: launch.sessionURL,
                             inputKey: launch.inputKey, inputIV: launch.inputIV,
                             width: launch.width, height: launch.height,
                             fps: launch.fps, bitrateKbps: launch.bitrateKbps,
                             video: { decoder.submit($0, codec: $1) }, terminated: { _ in })
        }.value
        defer { stream.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while decoder.latest == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let first = try XCTUnwrap(decoder.latest?.number)
        try await recorder.exercise()
        try await expectDenied(other, run, endpoint)
        let expired = try await client.sharingInvitation(id: run.id, endpoint: endpoint)
        clock.withLock { $0 = $0.advanced(by: .seconds(10)) }
        do {
            let stale = try await SharingSession.connect(expired, grants: all)
            stale.stop()
            XCTFail("Accepted an expired ticket")
        } catch {}
        let invitation = try await client.sharingInvitation(id: run.id, endpoint: endpoint)
        let remote = try await SharingSession.connect(invitation, grants: all)
        defer { remote.stop() }
        let local = try XCTUnwrap(run.sharing())
        XCTAssertEqual(remote.permissions, all)
        XCTAssertEqual(local.permissions, all)
        do {
            let replay = try await SharingSession.connect(invitation, grants: all)
            replay.stop()
            XCTFail("Ticket was accepted twice")
        } catch {}
        let localInbox = Inbox(local), remoteInbox = Inbox(remote)
        // Each endpoint has a single pasteboard counter for the whole session.
        let origin = NSPasteboard.withUniqueName(), target = NSPasteboard.withUniqueName()
        defer { origin.releaseGlobally(); target.releaseGlobally() }
        try await clipboard(local, remote, localInbox, remoteInbox, origin, target)
        try await files(local, remote, localInbox, remoteInbox)
        let isolated = SharingPasteboard(origin)
        _ = try isolated.write("after cancellation", ifUnchanged: isolated.changeCount)
        try local.sendClipboard(from: isolated)
        try await remoteInbox.take(.text("after cancellation"))
        XCTAssertGreaterThan(try XCTUnwrap(decoder.latest?.number), first)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(host.status, .stopped)
        XCTAssertEqual(recorder.releases, 1)
        XCTAssertTrue(local.permissions.isEmpty)
        let timeout = ContinuousClock.now.advanced(by: .seconds(3))
        while !remote.permissions.isEmpty, ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(remote.permissions.isEmpty)
    }

    private func pair(_ client: SunshineSessionClient, with run: LoopbackHost, at endpoint: HostEndpoint) async throws {
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
    }

    private func expectDenied(_ client: SunshineSessionClient, _ run: LoopbackHost,
                              _ endpoint: HostEndpoint) async throws {
        do {
            _ = try await client.sharingInvitation(id: run.id, endpoint: endpoint)
            XCTFail("Issued a ticket without a live stream owned by the caller")
        } catch { XCTAssertEqual(error as? SessionError, .unauthorized) }
    }

    private func clipboard(_ local: SharingSession, _ remote: SharingSession,
                           _ localInbox: Inbox, _ remoteInbox: Inbox,
                           _ origin: NSPasteboard, _ target: NSPasteboard) async throws {
        let a = SharingPasteboard(origin), b = SharingPasteboard(target)
        let text = "First line\r\n🌄 Sí 日本語"
        _ = try a.write(text, ifUnchanged: a.changeCount)
        try local.sendClipboard(from: a)
        try await remoteInbox.take(.text(text))
        try remote.applyClipboard(text, to: b, ifUnchanged: b.changeCount)
        XCTAssertEqual(try b.read().1, text)
        XCTAssertThrowsError(try remote.sendClipboard(from: b))
        let old = a.changeCount
        _ = try b.write("reply", ifUnchanged: b.changeCount)
        try remote.sendClipboard(from: b)
        try await localInbox.take(.text("reply"))
        _ = try a.write("local change", ifUnchanged: old)
        XCTAssertThrowsError(try local.applyClipboard("reply", to: a, ifUnchanged: old))
        XCTAssertEqual(try a.read().1, "local change")
        try local.applyClipboard("reply", to: a, ifUnchanged: a.changeCount)
        XCTAssertEqual(try a.read().1, "reply")
        origin.clearContents()
        XCTAssertTrue(origin.setString("private", forType: .string))
        XCTAssertTrue(origin.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")))
        XCTAssertThrowsError(try local.sendClipboard(from: a))
    }

    private func files(_ local: SharingSession, _ remote: SharingSession,
                       _ localInbox: Inbox, _ remoteInbox: Inbox) async throws {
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
        try await remoteInbox.take(.offered(id: outA, name: sourceA.lastPathComponent, size: UInt64(dataA.count)))
        try await localInbox.take(.offered(id: outB, name: sourceB.lastPathComponent, size: UInt64(dataB.count)))
        XCTAssertFalse(manager.fileExists(atPath: targetA.path))
        do {
            try await local.accept(outB, at: sourceA)
            XCTFail("Overwrote existing file")
        } catch { XCTAssertTrue(try Data(contentsOf: sourceA) == dataA) }
        try await local.accept(outB, at: targetA)
        try await remote.accept(outA, at: targetB)
        try await localInbox.take(.received(outB))
        try await remoteInbox.take(.received(outA))
        try await localInbox.take(.sent(outA))
        try await remoteInbox.take(.sent(outB))
        XCTAssertTrue(try Data(contentsOf: targetB) == dataA)
        XCTAssertTrue(try Data(contentsOf: targetA) == dataB)
        let decline = try await local.offer(sourceA)
        try await remoteInbox.take(.offered(id: decline, name: sourceA.lastPathComponent, size: UInt64(dataA.count)))
        try remote.decline(decline)
        try await localInbox.take(.declined(decline))
        let cancel = try await remote.offer(sourceB)
        try await localInbox.take(.offered(id: cancel, name: sourceB.lastPathComponent, size: UInt64(dataB.count)))
        try remote.cancel(cancel, sending: true)
        try await localInbox.take(.cancelled(cancel, sending: false))
        // Cancel after accepting while the sender can already be writing
        // its first chunk. A crossed packet must leave the channel usable.
        let race = try await remote.offer(sourceB)
        try await localInbox.take(.offered(id: race, name: sourceB.lastPathComponent, size: UInt64(dataB.count)))
        let unfinished = directory.appendingPathComponent("Interrupted.bin")
        try await local.accept(race, at: unfinished)
        try local.cancel(race, sending: false)
        try await remoteInbox.take(.cancelled(race, sending: true))
        XCTAssertFalse(manager.fileExists(atPath: unfinished.path))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: directory.path).count, 4)
    }
}
