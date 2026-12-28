import AppKit
import CoreMedia
import DaylightClipboard
import DaylightHosts
import XCTest
import os
@testable import Daylight
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

/// Use the app's production preparation path with its audio decoder
/// directed into memory. Pairings and all server credentials are ephemeral.
private struct ApplicationClient: HostSessions {
    let client: SunshineSessionClient

    func localPairing(id: UUID) async -> (status: PairingStatus, clientID: UUID)? {
        await client.localPairing(id: id)
    }
    func forget(id: UUID) async throws { try await client.forget(id: id) }
    func pair(id: UUID, endpoint: HostEndpoint, onPIN: @escaping @Sendable (String) -> Void) async throws {
        try await client.pair(id: id, endpoint: endpoint, onPIN: onPIN)
    }

    func prepare(_ computer: SavedComputer, mode: DesktopMode, preferHEVC: Bool) async throws -> PreparedStream {
        try await client.prepare(computer, mode: mode, preferHEVC: preferHEVC, makeStream: { LoopbackAudio.stream() })
    }
}

/// No window, system input, sound device or general pasteboard.
@MainActor
private final class ApplicationSurface: SessionSurface {
    nonisolated let decoder = VideoDecoder()
    nonisolated let codec = OSAllocatedUnfairLock<CMVideoCodecType?>(initialState: nil)
    private(set) var stopped = false
    var inputEnabled = false
    var macHost = false
    var terminalProfile = false
    var sharpening = 0.0
    var onReleaseInput: (() -> Void)?
    var onClipboardShortcut: ((Bool) -> Bool)?
    var onClipboardTextInterrupted: (() -> Void)?
    var frameSize: CGSize { decoder.latest?.size ?? .zero }
    var presentedFPS: Int { 0 }
    func focus() {}
    func releaseInput() { inputEnabled = false }
    func shutdown() {
        decoder.shutdown()
        stopped = true
    }
    func sendClipboardShortcut(paste: Bool) -> Bool {
        XCTFail("Unexpected keyboard shortcut during native sharing")
        return false
    }
    func sendClipboardText(_ text: String) -> Bool {
        XCTFail("Unexpected simulated paste during native sharing")
        return false
    }
    nonisolated func submit(_ annexB: Data, codec: CMVideoCodecType) -> Bool {
        self.codec.withLock { $0 = codec }
        return decoder.submit(annexB, codec: codec)
    }
}

@MainActor
final class ApplicationSessionTests: LoopbackTestCase {
    private func renderSharing(_ sharing: ClientSharing, _ name: String) throws {
        let panel = ClientSharingPanel(sharing: sharing, host: "Harbor", window: nil) {}
        try renderHostView(panel, named: name, width: 362, maxHeight: 500)
    }

    func testSharingCanRetryAnUnavailableInvitationAndCancelWhileWaiting() async throws {
        let sharing = ClientSharing()
        try renderSharing(sharing, "10-client-joining")
        var requests = 0
        sharing.start {
            requests += 1
            if requests == 1 { throw SessionError.timedOut }
            try await Task.sleep(for: .seconds(10))
            XCTFail("A cancelled ticket request should not finish")
            return nil
        }
        try await waitUntil { sharing.state == .unavailable }
        try renderSharing(sharing, "10-client-retry")
        XCTAssertFalse(sharing.canSend)
        XCTAssertFalse(sharing.canReceive)
        sharing.retry()
        sharing.retry()
        try await waitUntil { requests == 2 }
        sharing.stop()
        await sharing.drain()
        sharing.retry()
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(sharing.state, .ended)
        try renderSharing(sharing, "10-client-ended")
    }

    func testAutomaticSharingOnRealAppStreamWithPrivateClipboardsAndDownloads() async throws {
        let fixture = try HostPanelFixture()
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        let local = root.appending(component: "Client"), remote = root.appending(component: "Host")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        for directory in [local, remote] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let host = await fixture.makeModel(downloads: remote)
        defer { host.stop() }
        host.peer = ""
        host.start()
        try await fixture.wait { host.hosting }
        let (client, endpoint) = try await fixture.pair(host)
        let info = try await SunshineClient().serverInfo(at: endpoint)
        let computer = try SavedComputer(info: info, endpoint: endpoint)
        let workspace = NotificationCenter()
        let app = SessionModel(client: ApplicationClient(client: client), workspace: workspace,
                               makeSurface: { ApplicationSurface() })
        app.makeSharing = {
            ClientSharing(model: HostSharingModel(board: SharingPasteboard(board), downloads: local))
        }
        defer { app.disconnect() }
        await app.refreshPairing(for: computer)
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        let device = try XCTUnwrap(host.selectedDevice)
        let localBoard = SharingPasteboard(board), remoteBoard = SharingPasteboard(fixture.clipboard)
        let limited = HostAccess(connections: true, sharing: [.receiveText])
        let sessions: [HostAccess] = [.all, .all, limited, HostAccess(connections: true)]
        for (index, expected) in sessions.enumerated() {
            let grants = expected.sharing
            let initial = try localBoard.write("Existing client text", ifUnchanged: localBoard.changeCount)
            let previous = try remoteBoard.write("Existing host text", ifUnchanged: remoteBoard.changeCount)
            if grants.isEmpty {
                await host.showDevices()
                await host.saveDevices([device.id: expected])
            }
            XCTAssertEqual(host.permissions[device.id], expected)
            app.connect(computer, displayPixels: CGSize(width: 1920, height: 1080))
            await app.operation?.value
            XCTAssertNil(app.failure)
            let sharing = try XCTUnwrap(app.sharing)
            try await fixture.wait { sharing.state != .connecting && host.connected && host.sharing.permissions == grants }
            XCTAssertEqual(app.phase, .playing)
            XCTAssertNil(host.sheet)
            XCTAssertEqual(host.access, expected)
            XCTAssertEqual(app.captured, expected.input)
            XCTAssertEqual(app.surface?.inputEnabled, expected.input)
            XCTAssertEqual(sharing.state, grants.isEmpty ? .denied : .connected)
            XCTAssertEqual(localBoard.changeCount, initial)
            XCTAssertEqual(remoteBoard.changeCount, previous)
            if index == 1 {
                // Stop Sharing on the previous session didn't revoke the
                // saved rights. Restricting them now must retire this stream.
                XCTAssertEqual(sharing.model.permissions, all)
                await host.showDevices()
                await host.saveDevices([device.id: limited])
                XCTAssertNil(host.session)
                XCTAssertTrue(host.sharing.permissions.isEmpty)
                try await fixture.wait { !app.busy }
                XCTAssertTrue(sharing.model.permissions.isEmpty)
                continue
            } else if grants == all {
                try renderSharing(sharing, "10-client-sharing")
                let clientChange = try localBoard.write("Mac → Mac ☀️", ifUnchanged: initial)
                try await fixture.wait { fixture.clipboard.string(forType: .string) == "Mac → Mac ☀️" }
                let hostChange = try remoteBoard.write("Return\ntext", ifUnchanged: remoteBoard.changeCount)
                try await fixture.wait { board.string(forType: .string) == "Return\ntext" }
                XCTAssertNotEqual(localBoard.changeCount, clientChange)
                XCTAssertTrue(localBoard.isRemoteCopy)
                for (sender, recipient, from, to) in [(sharing.model, host.sharing, local, remote),
                                                       (host.sharing, sharing.model, remote, local)] {
                    let source = from.appending(component: "Sample.txt")
                    let content = Data("File from \(from.lastPathComponent)".utf8)
                    try content.write(to: source)
                    sender.sendFile(source)
                    try await fixture.wait { recipient.incoming?.state == .saved && sender.outgoing?.state == .sent }
                    XCTAssertEqual(sender.outgoing?.sentDestinations, [.macDownloads])
                    XCTAssertEqual(recipient.incoming?.sentDestinations, [])
                    XCTAssertEqual(try Data(contentsOf: to.appending(path: "Daylight/Sample.txt")), content)
                }
                XCTAssertEqual(remoteBoard.changeCount, hostChange)
                try renderSharing(sharing, "11-client-delivered")
                sharing.stop()
                try await fixture.wait { host.sharing.permissions.isEmpty }
            } else if !grants.isEmpty {
                try renderSharing(sharing, "10-client-limited")
                XCTAssertEqual(sharing.model.permissions, [.sendText])
                XCTAssertTrue(sharing.canSend)
                XCTAssertFalse(sharing.canReceive)
                XCTAssertFalse(sharing.model.canSendFile)
                workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
                XCTAssertEqual(sharing.state, .ended)
                XCTAssertTrue(sharing.model.permissions.isEmpty)
            } else {
                try renderSharing(sharing, "10-client-denied")
            }
            XCTAssertEqual(app.phase, .playing)
            app.disconnect()
            await app.operation?.value
            XCTAssertNil(app.sharing)
            try await fixture.wait { host.session == nil }
        }
    }

    func testPairAndRequestSharingOnDemandAcrossTwoAppConnections() async throws {
        try await exercise(.none)
    }

    func testDisconnectCancelsTheOutstandingTicketBeforeAppReconnect() async throws {
        try await exercise(.disconnect)
    }

    func testCallerCancellationAllowsFreshInvitationOnTheSameDesktop() async throws {
        try await exercise(.cancelRequest)
    }

    private enum Interruption { case none, disconnect, cancelRequest }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func exercise(_ interruption: Interruption) async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter()))
        let run = try await host.startLoopback(name: "Studio", streaming: true, sharing: true, allowHEVC: true)
        defer { host.stop() }
        let endpoint = try HostEndpoint(host: run.address.literal, port: Int(run.port))
        let info = try await SunshineClient().serverInfo(at: endpoint)
        let computer = try SavedComputer(info: info, endpoint: endpoint)
        XCTAssertEqual(computer.id, run.id)
        let store = IsolatedPairings()
        let invitations = OSAllocatedUnfairLock(initialState: 0)
        let client = SunshineSessionClient(store: store) { http, path, query, timeout in
            let reply = try await http.reply(path, query: query, timeout: timeout)
            if path == "/daylight-share" {
                let number = invitations.withLock { $0 += 1; return $0 }
                if interruption != .none && number == 1 {
                    // Hold the genuine reply after the host issued the ticket.
                    try await Task.sleep(for: .seconds(10))
                }
            }
            return reply
        }
        let model = SessionModel(client: ApplicationClient(client: client), makeSurface: { ApplicationSurface() })
        // Exercise the low-level ticket API without the normal automatic consumer.
        model.makeSharing = { nil }
        defer { model.disconnect() }
        model.pair(computer)
        try await waitUntil { model.pin != nil && run.pendingPairing() != nil }
        try run.decidePairing(XCTUnwrap(run.pendingPairing()).id, XCTUnwrap(model.pin))
        await model.operation?.value
        XCTAssertNil(model.failure)
        XCTAssertTrue(model.pin == nil)
        XCTAssertEqual(model.pairing[computer.id], .daylight)
        let peer = try ClientCredentials.certificateDER(XCTUnwrap(store.load(run.id)).client.certificate)
        let grants: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]

        var requests = 0
        for cycle in 0...1 {
            let hevc = cycle == 1
            let input = RecordingInput()
            let desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
            try run.authorize(peer, desktop, grants)
            var settings = VideoSettings()
            settings.resolution = hevc ? .uhd : .qhd
            settings.manualMbps = hevc ? 60 : 35
            settings.preferHEVC = hevc
            model.saveVideo(settings, for: computer)
            model.connect(computer)
            let premature = try await model.sharingInvitation()
            XCTAssertTrue(premature == nil)
            await model.operation?.value
            XCTAssertNil(model.failure)
            XCTAssertEqual(model.phase, .playing)
            let surface = try XCTUnwrap(model.surface as? ApplicationSurface)
            try await waitUntil { (surface.decoder.latest?.number ?? 0) >= 10 }
            let expected = hevc ? CGSize(width: 3840, height: 2160) : CGSize(width: 2560, height: 1440)
            XCTAssertEqual(surface.frameSize, expected)
            XCTAssertEqual(surface.codec.withLock { $0 }, hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264)
            XCTAssertTrue(surface.inputEnabled)
            XCTAssertTrue(surface.macHost)
            XCTAssertTrue(LoopbackAudio.isActive)
            try await input.exercise()
            XCTAssertEqual(invitations.withLock { $0 }, requests)
            XCTAssertNil(run.sharing())

            if cycle == 0 && interruption != .none {
                requests += 1
                let pending = Task { try await model.sharingInvitation() }
                defer { pending.cancel() }
                try await waitUntil { invitations.withLock { $0 } == 1 }
                let duplicate = try await model.sharingInvitation()
                XCTAssertTrue(duplicate == nil)
                let started = ContinuousClock.now
                if interruption == .disconnect {
                    model.disconnect()
                    await model.operation?.value
                } else { pending.cancel() }
                do {
                    _ = try await pending.value
                    XCTFail("A cancelled invitation reached the caller")
                } catch is CancellationError {}
                XCTAssertLessThan(started.duration(to: .now), .seconds(3))
            }
            if cycle != 0 || interruption != .disconnect {
                XCTAssertEqual(model.phase, .playing)
                XCTAssertEqual(input.releases, 0)
                requests += 1
                let result = try await model.sharingInvitation()
                let ticket = try XCTUnwrap(result)
                let remote = try await SharingSession.connect(ticket, grants: grants)
                defer { remote.stop() }
                let local = try XCTUnwrap(run.sharing())
                try await SharingPeer.exchangeTextAndFiles(local, remote)
                if cycle == 0 { model.disconnect() }
                else { try run.revoke(peer) }
                try await waitUntil { !model.busy && local.permissions.isEmpty && remote.permissions.isEmpty }
            }
            try await waitUntil { host.status == .available && !model.busy }
            let retired = try await model.sharingInvitation()
            XCTAssertTrue(retired == nil)
            XCTAssertEqual(invitations.withLock { $0 }, requests)
            XCTAssertEqual(input.releases, 1)
            XCTAssertNil(run.sharing())
            XCTAssertNil(model.surface)
            XCTAssertTrue(surface.stopped)
            XCTAssertFalse(surface.inputEnabled)
            XCTAssertFalse(LoopbackAudio.isActive)
            if cycle == 0 { XCTAssertNil(model.failure) }
            else { XCTAssertEqual(model.failure?.title, "Stream ended") }
        }
    }
}
