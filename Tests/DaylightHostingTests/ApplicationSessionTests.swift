import AppKit
import CoreMedia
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

    func isPaired(id: UUID) async -> Bool { await client.isPaired(id: id) }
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
        defer { model.disconnect() }
        model.pair(computer)
        try await waitUntil { model.pin != nil && run.pendingPairing() != nil }
        try run.decidePairing(XCTUnwrap(run.pendingPairing()).id, XCTUnwrap(model.pin))
        await model.operation?.value
        XCTAssertNil(model.failure)
        XCTAssertTrue(model.pin == nil)
        XCTAssertEqual(model.pairing[computer.id], true)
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
