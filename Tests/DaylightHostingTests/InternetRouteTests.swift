import AppKit
import CoreMedia
import Darwin
import DaylightClipboard
import DaylightHosts
import XCTest
@testable import Daylight
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

/// The account lists the host. The relay and the coordinator meet both Macs
/// in memory, on this Mac's loopback interface.
@MainActor
private final class AwayRoute: InternetRoute {
    private let desktops: DirectDesktopConnector
    private(set) var opened = 0

    init(_ desktops: DirectDesktopConnector) { self.desktops = desktops }

    func lists(_ host: UUID) -> Bool { true }

    func open(_ host: UUID, _ request: DirectDesktopRequest) async throws -> any DirectDesktopSession {
        opened += 1
        return try await desktops.open(host, request)
    }
}

/// Decodes in hardware and keeps the app's input sender. No window, system
/// input, sound device or general pasteboard.
@MainActor
private final class AwaySurface: SessionSurface {
    nonisolated let decoder = VideoDecoder()
    let sendInput: RemoteInputPayloadSender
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

    init(_ sendInput: @escaping RemoteInputPayloadSender) { self.sendInput = sendInput }

    func focus() {}
    func releaseInput() { inputEnabled = false }
    func shutdown() {
        decoder.shutdown()
        stopped = true
    }
    func sendClipboardShortcut(paste: Bool) -> Bool {
        XCTFail("A Daylight Mac shares through its own channel")
        return false
    }
    func sendClipboardText(_ text: String) -> Bool {
        XCTFail("A Daylight Mac shares through its own channel")
        return false
    }
    nonisolated func submit(_ annexB: Data, codec: CMVideoCodecType) -> Bool {
        decoder.submit(annexB, codec: codec)
    }
}

/// Connect on a Mac away from the host's network, through the app's session
/// model, the direct connector and a real host. The saved address refuses
/// the local lookup at once, as a host on another network does.
@MainActor
final class InternetRouteTests: LoopbackTestCase {
    private struct Harbor {
        let host: EmbeddedHost
        let run: HostRun
        let input: RecordingInput
        let media: DirectMediaTaps
    }

    private struct Away {
        let app: SessionModel
        let route: AwayRoute
        let computer: SavedComputer
        let board: NSPasteboard
    }

    /// A key press, as the app's input encoder writes it.
    private let keyA = Data([0, 0, 0, 10, 3, 0, 0, 0, 0, 0x41, 0x80, 0, 0, 0])
    private let unsteady = "Check that Harbor is still hosting. If the problem continues, try another network."

    private func startHosting() async throws -> Harbor {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        let input = RecordingInput()
        let media = DirectMediaTaps()
        let settings = HostRuntime.SavedHosting(inputReady: true, directMedia: media.host) { access in
            let factory: HostInputFactory?
            if access.input { factory = { _, _ in input } } else { factory = nil }
            return HostDesktop(input: factory, open: HostDesktop.synthetic.open)
        }
        let run = try await host.start(name: "Harbor", on: .loopback, streaming: true, sharing: true,
                                       allowHEVC: true, savedHosting: settings)
        return Harbor(host: host, run: run, input: input, media: media)
    }

    /// The host answers wake requests by meeting the client at `meeting`.
    private func answer(_ run: HostRun, _ relay: DirectTestRelay, _ meeting: DirectMeetingPoint) -> DirectWakeService {
        DirectWakeService(run: run, requests: relay.inbox()) { run, caller in
            let (lease, _) = try run.directPeer(caller.peer)
            do {
                return try await DirectSession.attach(lease, meeting.host())
            } catch {
                lease.revoke()
                throw error
            }
        }
    }

    /// The app on a Mac paired with `harbor`, with private sharing storage.
    private func away(from harbor: Harbor, client: SunshineSessionClient, relay: DirectTestRelay,
                      meeting: DirectMeetingPoint, saved endpoint: HostEndpoint, downloads: URL) throws -> Away {
        let connector = DirectConnector(relay: relay, media: harbor.media.client) { host, exchange in
            let lease = try await client.beginDirectConnection(to: host)
            do {
                _ = try await exchange(.invitation(by: lease.identity, to: host))
                return try await DirectSession.attach(lease, meeting.client())
            } catch {
                lease.revoke()
                throw error
            }
        }
        let route = AwayRoute(DirectDesktopConnector(connector))
        let board = NSPasteboard.withUniqueName()
        let app = SessionModel(client: client, workspace: NotificationCenter())
        app.makeDirectSurface = { AwaySurface($0) }
        app.makeSharing = {
            ClientSharing(model: HostSharingModel(board: SharingPasteboard(board), downloads: downloads))
        }
        app.internet = route
        let computer = try SavedComputer(info: ServerInfo(id: harbor.run.id.uuidString, name: "Harbor"),
                                         endpoint: endpoint)
        return Away(app: app, route: route, computer: computer, board: board)
    }

    /// A loopback port bound without listening, so a lookup is refused at
    /// once without reaching any other service on this Mac.
    private func unansweredEndpoint(_ socket: Int32) throws -> HostEndpoint {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(address.sin_len)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, length) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        return try HostEndpoint(host: "127.0.0.1", port: Int(UInt16(bigEndian: address.sin_port)))
    }

    private func temporaryDownloads() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    func testOnlyTheUsersChoicePlaysThePairedDesktopWithItsSavedAccess() async throws {
        let harbor = try await startHosting()
        defer { harbor.host.stop() }
        // Keyboard and mouse, and text from this Mac to the host only.
        let (client, _) = try await pairDirectClient(
            harbor.run, access: HostAccess(connections: true, input: true, sharing: [.receiveText]))
        let relay = DirectTestRelay()
        let meeting = DirectMeetingPoint()
        let service = answer(harbor.run, relay, meeting)
        defer { service.stop() }
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard socket >= 0 else { throw POSIXError(.EIO) }
        defer { close(socket) }
        let downloads = try temporaryDownloads()
        defer { try? FileManager.default.removeItem(at: downloads) }
        let away = try away(from: harbor, client: client, relay: relay, meeting: meeting,
                            saved: unansweredEndpoint(socket), downloads: downloads)
        defer { away.board.releaseGlobally() }
        let app = away.app
        defer { app.disconnect() }
        await app.refreshPairing(for: away.computer)
        XCTAssertEqual(app.pairing[away.computer.id], .daylight)

        app.connect(away.computer)
        await app.operation?.value
        let prompt = try XCTUnwrap(app.failure)
        XCTAssertEqual(prompt.title, "Connect to Harbor over the internet?")
        XCTAssertEqual(prompt.offer, .tryOverInternet)
        // Nothing reached the account or the host before the user chose it.
        XCTAssertEqual(relay.record, DirectTestRelay.Record())
        XCTAssertEqual(away.route.opened, 0)
        let before = await harbor.run.activity()
        XCTAssertNil(before?.session)

        app.failure = nil
        app.connectOverInternet(prompt.id)
        XCTAssertEqual(SessionProgress(session: app, host: away.computer).title,
                       "Connecting to Harbor over the internet…")
        await app.operation?.value
        XCTAssertNil(app.failure, app.failure?.message ?? "")
        XCTAssertEqual(app.phase, .playing)
        XCTAssertTrue(app.overInternet)
        XCTAssertEqual(relay.record.delivered.count, 1)
        let surface = try XCTUnwrap(app.surface as? AwaySurface)
        try await until(.seconds(5), "No picture decoded") { surface.frameSize == CGSize(width: 1920, height: 1080) }
        XCTAssertTrue(surface.macHost)
        XCTAssertTrue(app.captured)
        XCTAssertTrue(surface.inputEnabled)
        let typed = harbor.input.count
        XCTAssertTrue(surface.sendInput(keyA))
        try await until(.seconds(5), "Input didn't reach the host") { harbor.input.count > typed }

        // Sharing keeps the device's saved direction, on the desktop's own connection.
        let sharing = try XCTUnwrap(app.sharing)
        try await until(.seconds(10), "Sharing didn't connect") { sharing.state == .connected }
        XCTAssertEqual(sharing.model.permissions, [.sendText])
        let remote = try XCTUnwrap(harbor.run.sharing())
        XCTAssertEqual(remote.permissions, [.receiveText])
        let inbox = SharingInbox(remote)
        let local = SharingPasteboard(away.board)
        _ = try local.write("Away → Harbor ☀️", ifUnchanged: local.changeCount)
        _ = try await inbox.takeText("Away → Harbor ☀️")

        app.disconnect()
        await app.operation?.value
        XCTAssertEqual(app.phase, .idle)
        XCTAssertNil(app.failure)
        XCTAssertFalse(app.overInternet)
        XCTAssertNil(app.sharing)
        XCTAssertEqual(sharing.state, .ended)
        XCTAssertTrue(surface.stopped)
        try await until(.seconds(5), "The host kept the desktop") { await harbor.run.activity()?.session == nil }
        try await until(.seconds(5), "The host kept sharing") { remote.permissions.isEmpty }
        XCTAssertEqual(relay.record.withdrawn, [])
        XCTAssertEqual(away.route.opened, 1)
    }

    func testAnUndeliveredWakeOffersARetryAndCancellingWithdrawsTheRequest() async throws {
        let harbor = try await startHosting()
        defer { harbor.host.stop() }
        // Keyboard and mouse, with no sharing direction saved for this device.
        let (client, _) = try await pairDirectClient(harbor.run, access: HostAccess(connections: true, input: true))
        let relay = DirectTestRelay()
        let meeting = DirectMeetingPoint()
        let service = answer(harbor.run, relay, meeting)
        defer { service.stop() }
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard socket >= 0 else { throw POSIXError(.EIO) }
        defer { close(socket) }
        let downloads = try temporaryDownloads()
        defer { try? FileManager.default.removeItem(at: downloads) }
        let away = try away(from: harbor, client: client, relay: relay, meeting: meeting,
                            saved: unansweredEndpoint(socket), downloads: downloads)
        defer { away.board.releaseGlobally() }
        let app = away.app
        defer { app.disconnect() }
        await app.refreshPairing(for: away.computer)

        // The account directory doesn't take the request.
        relay.refusing = true
        app.connect(away.computer)
        await app.operation?.value
        let prompt = try XCTUnwrap(app.failure)
        XCTAssertEqual(prompt.offer, .tryOverInternet)
        app.failure = nil
        app.connectOverInternet(prompt.id)
        await app.operation?.value
        let retry = try XCTUnwrap(app.failure)
        XCTAssertEqual(retry.title, "Couldn’t connect to Harbor")
        XCTAssertEqual(retry.message, unsteady)
        XCTAssertEqual(retry.offer, .retryOverInternet)
        XCTAssertFalse(app.busy)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(away.route.opened, 1)
        XCTAssertEqual(relay.record, DirectTestRelay.Record())
        app.failure = nil

        // The directory takes the retry, but the host never collects it.
        // Cancel while connecting withdraws the request.
        relay.refusing = false
        relay.holding = true
        app.connectOverInternet(retry.id)
        try await until(.seconds(5), "The retry wasn't delivered") { relay.record.delivered.count == 1 }
        XCTAssertEqual(SessionProgress(session: app, host: away.computer).title,
                       "Connecting to Harbor over the internet…")
        app.disconnect()
        await app.operation?.value
        XCTAssertNil(app.failure)
        XCTAssertEqual(app.phase, .idle)
        XCTAssertFalse(app.overInternet)
        try await until(.seconds(5), "The cancelled request wasn't withdrawn") {
            relay.record.withdrawn == relay.record.delivered
        }
        XCTAssertEqual(away.route.opened, 2)
        let idle = await harbor.run.activity()
        XCTAssertNil(idle?.session)

        // A later Connect tries the local network first and plays once accepted.
        relay.holding = false
        app.connect(away.computer)
        await app.operation?.value
        let again = try XCTUnwrap(app.failure)
        XCTAssertEqual(again.offer, .tryOverInternet)
        app.failure = nil
        app.connectOverInternet(again.id)
        await app.operation?.value
        XCTAssertNil(app.failure, app.failure?.message ?? "")
        XCTAssertEqual(app.phase, .playing)
        XCTAssertTrue(app.captured)
        try await until(.seconds(5), "The host has no desktop") { await harbor.run.activity()?.session != nil }
        let sharing = try XCTUnwrap(app.sharing)
        XCTAssertEqual(sharing.state, .denied)
        XCTAssertNil(harbor.run.sharing())
        app.disconnect()
        await app.operation?.value
        try await until(.seconds(5), "The host kept the desktop") { await harbor.run.activity()?.session == nil }
        XCTAssertEqual(relay.record.delivered.count, 2)
        XCTAssertEqual(relay.record.withdrawn.count, 1)
        XCTAssertEqual(away.route.opened, 3)
    }
}
