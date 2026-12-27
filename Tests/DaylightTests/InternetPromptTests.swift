#if arch(arm64)
import AppKit
import CoreMedia
import DaylightDesktop
import DaylightHosting
import DaylightHosts
import XCTest
import dnssd
import os
@testable import Daylight
@testable import DaylightPairing

private struct LookupFixtureError: LocalizedError {
    var errorDescription: String? { "Check the fixture host." }
}

/// The local network fails every lookup as configured, or plays one stream.
private actor LocalNetwork: HostSessions {
    private var status: PairingStatus
    private var failure: any Error
    private let stream: PreparedStream?
    private(set) var modes: [DesktopMode] = []
    private(set) var codecPreferences: [Bool] = []

    init(status: PairingStatus = .daylight,
         failure: any Error = StartupFailure(step: .lookup, cause: .network(.ECONNREFUSED), pairedForDirect: true),
         stream: PreparedStream? = nil) {
        self.status = status
        self.failure = failure
        self.stream = stream
    }

    func pair(as status: PairingStatus) { self.status = status }

    func localPairing(id: UUID) -> (status: PairingStatus, clientID: UUID)? {
        status.isPaired ? (status, id) : nil
    }

    func pair(id: UUID, endpoint: HostEndpoint, onPIN: @escaping @Sendable (String) -> Void) throws {
        throw LookupFixtureError()
    }

    func forget(id: UUID) {}

    func prepare(_ computer: SavedComputer, mode: DesktopMode, preferHEVC: Bool) throws -> PreparedStream {
        modes.append(mode)
        codecPreferences.append(preferHEVC)
        if let stream { return stream }
        throw failure
    }
}

/// The account's presence for each host, and the desktops it opens in order.
@MainActor
private final class AccountRoute: InternetRoute {
    var listed: Set<UUID>
    var outcomes: [Result<RemoteDesktop, any Error>] = []
    /// Hold the next attempt until `release()`, ignoring cancellation, as a
    /// desktop that opens just as the user cancels would.
    var holdsNext = false
    private(set) var listings = 0
    private(set) var hosts: [UUID] = []
    private(set) var requests: [DirectDesktopRequest] = []
    private var held: CheckedContinuation<Void, Never>?
    var holding: Bool { held != nil }

    init(listing hosts: UUID...) { listed = Set(hosts) }

    func lists(_ host: UUID) -> Bool {
        listings += 1
        return listed.contains(host)
    }

    func open(_ host: UUID, _ request: DirectDesktopRequest) async throws -> any DirectDesktopSession {
        hosts.append(host)
        requests.append(request)
        if holdsNext {
            holdsNext = false
            await withCheckedContinuation { held = $0 }
        }
        guard !outcomes.isEmpty else { throw DirectDesktopFailure.unreachable }
        return try outcomes.removeFirst().get()
    }

    func release() {
        held?.resume()
        held = nil
    }
}

private final class RemoteDesktop: DirectDesktopSession, @unchecked Sendable {
    let inputAllowed: Bool
    private let ending: DirectDesktopEnding?
    private let holdsPlay: Bool
    private let interrupted = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var history: [String] = []
    private var payloads: [Data] = []
    private var reads = 0
    private var report: (@Sendable (DirectDesktopEnding) -> Void)?
    @MainActor private(set) var sharing: ClientSharing?
    @MainActor private(set) var ready: (@MainActor () async throws -> Bool)?

    /// `ending` ends the desktop before it plays. `holdsPlay` keeps playing
    /// until interrupted, then plays anyway, as a start racing Cancel can.
    init(inputAllowed: Bool = true, ending: DirectDesktopEnding? = nil, holdsPlay: Bool = false) {
        self.inputAllowed = inputAllowed
        self.ending = ending
        self.holdsPlay = holdsPlay
    }

    var events: [String] { lock.withLock { history } }
    var input: [Data] { lock.withLock { payloads } }
    var bitrateReads: Int { lock.withLock { reads } }
    var estimatedRTT: Int? { 42 }
    var bitrateAdjustmentPercent: Int {
        lock.withLock { reads += 1 }
        return -40
    }

    private func record(_ event: String) { lock.withLock { history.append(event) } }

    func play(video: @escaping PreparedStream.Video, ended: @escaping @Sendable (DirectDesktopEnding) -> Void) throws {
        XCTAssertFalse(Thread.isMainThread)
        record("play")
        if holdsPlay { XCTAssertEqual(interrupted.wait(timeout: .now() + 3), .success) }
        if let ending { throw ending }
        lock.withLock { report = ended }
        XCTAssertTrue(video(Data([1, 2, 3]), kCMVideoCodecType_H264))
    }

    func send(input payload: Data) -> Bool {
        lock.withLock { payloads.append(payload) }
        return inputAllowed
    }

    @MainActor func share(_ sharing: ClientSharing, when ready: @escaping @MainActor () async throws -> Bool) {
        record("share")
        self.sharing = sharing
        self.ready = ready
    }

    func interrupt() {
        record("interrupt")
        interrupted.signal()
    }

    func stop() { record("stop") }

    /// An ending this Mac did not ask for, reported on another queue.
    func end(_ ending: DirectDesktopEnding) {
        guard let report = lock.withLock({ report }) else { return XCTFail("The desktop never played") }
        DispatchQueue.global().async { report(ending) }
    }
}

@MainActor
private final class DirectSurface: SessionSurface {
    let sendInput: RemoteInputPayloadSender
    init(_ sendInput: @escaping RemoteInputPayloadSender) { self.sendInput = sendInput }

    var keepsLastFrame = false
    var jpeg: Data?
    func takeLastFrameJPEG() -> Task<Data?, Never>? {
        guard keepsLastFrame, let jpeg else { return nil }
        return Task { jpeg }
    }
    var inputEnabled = false
    var macHost = false
    var terminalProfile = false
    var sharpening = 0.0
    var onReleaseInput: (() -> Void)?
    var onClipboardShortcut: ((Bool) -> Bool)?
    var onClipboardTextInterrupted: (() -> Void)?
    /// The size of the latest decoded picture.
    var picture = CGSize.zero
    private(set) var focused = 0
    private(set) var closed = false
    private let decoded = OSAllocatedUnfairLock(initialState: 0)
    nonisolated var pictures: Int { decoded.withLock { $0 } }

    var frameSize: CGSize { picture }
    var presentedFPS: Int { 0 }
    func sendClipboardShortcut(paste: Bool) -> Bool {
        XCTFail("A Daylight Mac never takes the Sunshine clipboard shortcut")
        return false
    }
    func sendClipboardText(_ text: String) -> Bool {
        XCTFail("A Daylight Mac never takes typed paste")
        return false
    }
    func focus() { focused += 1 }
    func releaseInput() { inputEnabled = false }
    func shutdown() { closed = true }
    nonisolated func submit(_ annexB: Data, codec: CMVideoCodecType) -> Bool {
        XCTAssertFalse(Thread.isMainThread)
        decoded.withLock { $0 += 1 }
        return annexB == Data([1, 2, 3])
    }
}

@MainActor
private final class SSHClipboard: ClipboardLink {
    var enabled = false
    var ready = false
    private(set) var connections = 0
    func connect(host: String, user: String, allowFirstUse: Bool) {
        connections += 1
        enabled = true
    }
    func disconnect() { enabled = false }
    func cancelPending() {}
    func handleShortcut(paste: Bool, send: @escaping @MainActor (Bool) -> Bool) -> Bool {
        XCTFail("A Daylight Mac never uses the SSH clipboard")
        return false
    }
    func pasteViaSunshine(send: @escaping @MainActor (String) -> Bool) -> String {
        XCTFail("A Daylight Mac never uses typed paste")
        return ""
    }
}

@MainActor
final class InternetPromptTests: XCTestCase {
    private let hosting = "Check that Harbor is hosting and both Macs are online on the same account."
    private let unsteady = "Check that Harbor is still hosting. If the problem continues, try another network."

    private func harbor() throws -> SavedComputer {
        try SavedComputer(info: ServerInfo(id: UUID().uuidString, name: "Harbor"),
                          endpoint: HostEndpoint(parsing: "harbor.example"))
    }

    private func makeSession(_ lan: LocalNetwork = LocalNetwork(), route: AccountRoute,
                         workspace: NotificationCenter? = nil) -> SessionModel {
        let session = SessionModel(client: lan, workspace: workspace)
        session.makeDirectSurface = { DirectSurface($0) }
        session.internet = route
        return session
    }

    private func wait(until condition: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), line: line)
    }

    /// Connect, which tries the local network first. Returns the alert, as
    /// the user answers it: the alert's binding clears the failure.
    private func offer(_ session: SessionModel, _ computer: SavedComputer,
                       line: UInt = #line) async throws -> SessionModel.Failure {
        await session.refreshPairing(for: computer)
        session.connect(computer)
        await session.operation?.value
        let prompt = try XCTUnwrap(session.failure, line: line)
        XCTAssertEqual(prompt.offer, .tryOverInternet, prompt.message, line: line)
        session.failure = nil
        return prompt
    }

    func testUnansweredLocalLookupAsksBeforeAnythingGoesOverTheInternet() async throws {
        let computer = try harbor()
        let lan = LocalNetwork()
        let route = AccountRoute(listing: computer.id)
        let session = makeSession(lan, route: route)
        await session.refreshPairing(for: computer)
        session.connect(computer)
        XCTAssertFalse(session.overInternet)
        XCTAssertEqual(SessionProgress(session: session, host: computer).title, "Opening Desktop on Harbor…")
        await session.operation?.value

        let prompt = try XCTUnwrap(session.failure)
        XCTAssertEqual(prompt.title, "Connect to Harbor over the internet?")
        XCTAssertEqual(prompt.message, "Harbor didn’t respond on your local network, but it’s online on your account.")
        XCTAssertEqual(prompt.offer?.label, "Try Over the Internet")
        XCTAssertFalse(session.busy)
        XCTAssertFalse(session.overInternet)
        XCTAssertNil(session.host)
        XCTAssertTrue(route.requests.isEmpty)

        // Cancel leaves the computer as it was, with nothing left to accept.
        session.failure = nil
        session.declineInternet(prompt.id)
        session.connectOverInternet(prompt.id)
        XCTAssertFalse(session.busy)
        XCTAssertNil(session.operation)
        XCTAssertNil(session.failure)
        XCTAssertEqual(session.pairing[computer.id], .daylight)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(route.requests.isEmpty)
        let lookups = await lan.modes.count
        XCTAssertEqual(lookups, 1)
    }

    func testALocalDesktopThatAnswersNeverConsultsTheAccount() async throws {
        let computer = try harbor()
        let control = RemoteDesktop()
        let stream = PreparedStream(control: control) { video, _ in _ = video(Data([1, 2, 3]), kCMVideoCodecType_H264) }
        let route = AccountRoute(listing: computer.id)
        let session = SessionModel(client: LocalNetwork(stream: stream)) { DirectSurface { _ in false } }
        session.internet = route
        await session.refreshPairing(for: computer)
        session.connect(computer)
        await session.operation?.value
        XCTAssertEqual(session.phase, .playing)
        XCTAssertFalse(session.overInternet)
        XCTAssertEqual(route.listings, 0)
        XCTAssertTrue(route.requests.isEmpty)
        session.disconnect()
        await session.operation?.value
        XCTAssertEqual(session.phase, .idle)
    }

    func testOnlyAPairedDaylightMacListedOnTheAccountIsOffered() async throws {
        let computer = try harbor()
        let listed = AccountRoute(listing: computer.id)

        // Sunshine on Linux pairs without Daylight's handshake.
        var session = makeSession(LocalNetwork(status: .paired), route: listed)
        await session.refreshPairing(for: computer)
        session.connect(computer)
        await session.operation?.value
        XCTAssertEqual(session.failure?.title, "Couldn’t connect to Sunshine")
        XCTAssertNil(session.failure?.offer)
        XCTAssertEqual(listed.listings, 0)

        // Absent from the account, or this Mac signed out.
        let absent = AccountRoute(listing: UUID())
        session = makeSession(route: absent)
        await session.refreshPairing(for: computer)
        session.connect(computer)
        await session.operation?.value
        XCTAssertEqual(session.failure?.title, "Couldn’t connect to Harbor")
        XCTAssertEqual(session.failure?.message, "Start hosting in Daylight on Harbor and try again.")
        XCTAssertNil(session.failure?.offer)
        XCTAssertEqual(absent.listings, 1)

        // A build without an account directory.
        session = SessionModel(client: LocalNetwork())
        await session.refreshPairing(for: computer)
        session.connect(computer)
        await session.operation?.value
        XCTAssertEqual(session.failure?.message, "Start hosting in Daylight on Harbor and try again.")
        XCTAssertNil(session.failure?.offer)
        XCTAssertTrue(listed.requests.isEmpty)
        XCTAssertTrue(absent.requests.isEmpty)
    }

    func testOnlyAnUnreachableLocalLookupOffersTheInternet() async throws {
        let computer = try harbor()
        let route = AccountRoute(listing: computer.id)
        let declined: [any Error] = [
            // The picker recognized a legacy Daylight Mac, but its saved
            // pairing does not carry the handshake marker.
            StartupFailure(step: .lookup, cause: .timedOut),
            // Local Network permission, or a firewall, blocked the lookup.
            StartupFailure(step: .lookup, cause: .localNetworkDenied, pairedForDirect: true),
            StartupFailure(step: .lookup, cause: .network(.EACCES), pairedForDirect: true),
            // The host answered with a certificate this Mac doesn't trust.
            StartupFailure(step: .lookup, cause: .tls, pairedForDirect: true),
            StartupFailure(step: .verify, cause: .changedCertificate),
            // The host answered, so a later step may have launched a desktop.
            StartupFailure(step: .verify, cause: .timedOut),
            StartupFailure(step: .launch, cause: .timedOut),
            StartupFailure(step: .launch, cause: .rejected(403), verifiedDaylight: true),
            StartupFailure(step: .resume, cause: .connectionLost),
            LookupFixtureError()
        ]
        for error in declined {
            let session = makeSession(LocalNetwork(failure: error), route: route)
            await session.refreshPairing(for: computer)
            session.connect(computer)
            await session.operation?.value
            let failure = try XCTUnwrap(session.failure, "\(error)")
            XCTAssertNil(failure.offer, "\(error)")
            session.connectOverInternet(failure.id)
            XCTAssertFalse(session.busy, "\(error)")
        }
        let offered: [StartupFailure] = [
            StartupFailure(step: .lookup, cause: .timedOut, pairedForDirect: true),
            StartupFailure(step: .lookup, cause: .connectionLost, pairedForDirect: true),
            StartupFailure(step: .lookup, cause: .network(.ECONNREFUSED), pairedForDirect: true),
            StartupFailure(step: .lookup, cause: .network(.EHOSTUNREACH), pairedForDirect: true),
            StartupFailure(step: .lookup, cause: .nameLookup(Int32(kDNSServiceErr_NoSuchName)), pairedForDirect: true)
        ]
        for error in offered {
            let session = makeSession(LocalNetwork(failure: error), route: route)
            _ = try await offer(session, computer)
        }
        XCTAssertTrue(route.requests.isEmpty)
    }

    func testInternetLastScreenSurvivesLossAndClearsOnRevocation() async throws {
        let computer = try harbor()
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = LastScreenCache(folder: folder)
        let route = AccountRoute(listing: computer.id)
        let session = SessionModel(client: LocalNetwork(), screenCache: cache)
        session.makeDirectSurface = { DirectSurface($0) }
        session.internet = route
        for ending in [DirectDesktopEnding.lost, .revoked] {
            let desktop = RemoteDesktop()
            route.outcomes = [.success(desktop)]
            let prompt = try await offer(session, computer)
            session.connectOverInternet(prompt.id)
            await session.operation?.value
            let surface = try XCTUnwrap(session.surface as? DirectSurface)
            XCTAssertTrue(surface.keepsLastFrame)
            surface.jpeg = try sampleJPEG()
            desktop.end(ending)
            try await wait { !session.busy }
            XCTAssertEqual(session.lastScreens.image(for: computer.id) == nil, ending == .revoked)
        }
    }

    func testAcceptedOfferPlaysThePairedDesktopWithoutTheSSHClipboard() async throws {
        let computer = try harbor()
        let lan = LocalNetwork(failure: StartupFailure(step: .lookup, cause: .timedOut, pairedForDirect: true))
        let route = AccountRoute(listing: computer.id)
        let desktop = RemoteDesktop()
        route.outcomes = [.success(desktop)]
        let clipboard = SSHClipboard()
        let session = SessionModel(client: lan, clipboard: clipboard)
        var surfaces: [DirectSurface] = []
        session.makeDirectSurface = { send in
            let surface = DirectSurface(send)
            surfaces.append(surface)
            return surface
        }
        session.internet = route
        // An SSH account saved for this address must stay unused, and its
        // first-use approval unspent.
        session.saveClipboardAccount(for: computer, user: "alex", autoConnect: true)
        let prompt = try await offer(session, computer)

        session.connectOverInternet(prompt.id)
        XCTAssertEqual(session.phase, .launching)
        XCTAssertTrue(session.overInternet)
        XCTAssertEqual(session.host, computer)
        XCTAssertEqual(SessionProgress(session: session, host: computer).title, "Connecting to Harbor over the internet…")
        await session.operation?.value

        XCTAssertNil(session.failure)
        XCTAssertEqual(session.phase, .playing)
        XCTAssertTrue(session.overInternet)
        XCTAssertEqual(route.hosts, [computer.id])
        let modes = await lan.modes
        let codecPreferences = await lan.codecPreferences
        let mode = try XCTUnwrap(modes.first)
        let preferHEVC = try XCTUnwrap(codecPreferences.first)
        XCTAssertEqual(route.requests, [DirectDesktopRequest(mode, preferHEVC: preferHEVC)])
        XCTAssertEqual(route.requests.first?.width, mode.width)
        XCTAssertEqual(route.requests.first?.bitrateKbps, mode.bitrateKbps)

        let surface = try XCTUnwrap(surfaces.first)
        XCTAssertEqual(surfaces.count, 1)
        XCTAssertTrue(session.surface === surface)
        XCTAssertTrue(surface.macHost)
        XCTAssertEqual(surface.sharpening, Double(session.video[computer].sharpeningPercent) / 100)
        XCTAssertEqual(surface.pictures, 1)
        XCTAssertTrue(session.inputAllowed)
        XCTAssertTrue(session.captured)
        XCTAssertTrue(surface.inputEnabled)
        XCTAssertEqual(surface.focused, 1)
        XCTAssertEqual(session.roundTrip, 42)
        XCTAssertTrue(surface.sendInput(Data([7, 8])))
        XCTAssertEqual(desktop.input, [Data([7, 8])])

        XCTAssertNil(surface.onClipboardShortcut)
        XCTAssertEqual(clipboard.connections, 0)
        session.enableClipboard(user: "alex")
        XCTAssertEqual(clipboard.connections, 0)
        XCTAssertEqual(session.clipboardAccounts[computer]?.startup, .firstUse)

        // Sharing uses the desktop's own connection once its picture plays.
        let sharing = try XCTUnwrap(session.sharing)
        XCTAssertTrue(desktop.sharing === sharing)
        let ready = try XCTUnwrap(desktop.ready)
        surface.picture = CGSize(width: 1920, height: 1080)
        let playing = try await ready()
        XCTAssertTrue(playing)

        session.disconnect()
        XCTAssertEqual(session.phase, .stopping)
        await session.operation?.value
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(desktop.events, ["play", "share", "stop"])
        XCTAssertTrue(surface.closed)
        XCTAssertNil(session.surface)
        XCTAssertNil(session.sharing)
        XCTAssertEqual(sharing.state, .ended)
        XCTAssertNil(session.host)
        XCTAssertFalse(session.overInternet)
        XCTAssertNil(session.failure)
        // Automatic bitrate history stays with the local network.
        XCTAssertEqual(desktop.bitrateReads, 0)
        // A desktop that has gone never opens its sharing channel.
        let stale = try await ready()
        XCTAssertFalse(stale)
    }

    func testViewOnlyInternetDesktopKeepsInputLocal() async throws {
        let computer = try harbor()
        let route = AccountRoute(listing: computer.id)
        let desktop = RemoteDesktop(inputAllowed: false)
        route.outcomes = [.success(desktop)]
        let session = makeSession(route: route)
        let prompt = try await offer(session, computer)
        session.connectOverInternet(prompt.id)
        await session.operation?.value
        XCTAssertEqual(session.phase, .playing)
        XCTAssertFalse(session.inputAllowed)
        session.captureInput()
        XCTAssertFalse(session.captured)
        XCTAssertEqual(session.surface?.inputEnabled, false)
        session.disconnect()
        await session.operation?.value
        XCTAssertTrue(session.inputAllowed)
    }

    func testAcceptanceChecksTheAccountAndPairingAgain() async throws {
        let computer = try harbor()
        let lan = LocalNetwork()
        let route = AccountRoute(listing: computer.id)
        let session = makeSession(lan, route: route)

        // The host left the account, or this Mac signed out, while the alert was open.
        var prompt = try await offer(session, computer)
        route.listed = []
        session.connectOverInternet(prompt.id)
        await session.operation?.value
        XCTAssertEqual(session.failure?.title, "Couldn’t connect to Harbor")
        XCTAssertEqual(session.failure?.message, hosting)
        XCTAssertNil(session.failure?.offer)
        XCTAssertFalse(session.overInternet)
        XCTAssertTrue(route.requests.isEmpty)

        // The saved pairing changed while the alert was open.
        route.listed = [computer.id]
        prompt = try await offer(session, computer)
        await lan.pair(as: .paired)
        await session.refreshPairing(for: computer)
        session.connectOverInternet(prompt.id)
        await session.operation?.value
        XCTAssertEqual(session.failure?.message, hosting)
        XCTAssertTrue(route.requests.isEmpty)

        // Connect again retires an earlier alert.
        await lan.pair(as: .daylight)
        let older = try await offer(session, computer)
        let newer = try await offer(session, computer)
        session.connectOverInternet(older.id)
        XCTAssertFalse(session.busy)
        XCTAssertTrue(route.requests.isEmpty)

        // An answer can start only one attempt.
        route.holdsNext = true
        session.connectOverInternet(newer.id)
        session.connectOverInternet(newer.id)
        try await wait { route.holding }
        XCTAssertEqual(route.requests.count, 1)
        session.disconnect()
        route.release()
        await session.operation?.value
        XCTAssertEqual(route.requests.count, 1)
        XCTAssertNil(session.failure)
    }

    func testTransientFailureOffersOnlyAManualRetryOfTheSameDesktop() async throws {
        let computer = try harbor()
        let lan = LocalNetwork(failure: StartupFailure(step: .lookup, cause: .network(.EHOSTUNREACH), pairedForDirect: true))
        let route = AccountRoute(listing: computer.id)
        let desktop = RemoteDesktop()
        route.outcomes = [.failure(DirectDesktopFailure.unreachable), .success(desktop)]
        let session = makeSession(lan, route: route)
        let prompt = try await offer(session, computer)
        session.connectOverInternet(prompt.id)
        await session.operation?.value

        let retry = try XCTUnwrap(session.failure)
        XCTAssertEqual(retry.title, "Couldn’t connect to Harbor")
        XCTAssertEqual(retry.message, unsteady)
        XCTAssertEqual(retry.offer?.label, "Retry Over the Internet")
        XCTAssertFalse(session.busy)
        XCTAssertFalse(session.overInternet)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(route.requests.count, 1)
        session.failure = nil
        session.connectOverInternet(prompt.id)
        XCTAssertFalse(session.busy)

        session.connectOverInternet(retry.id)
        XCTAssertTrue(session.overInternet)
        await session.operation?.value
        XCTAssertEqual(session.phase, .playing)
        XCTAssertEqual(route.hosts, [computer.id, computer.id])
        XCTAssertEqual(route.requests.count, 2)
        XCTAssertEqual(route.requests.first, route.requests.last)
        // A retry never repeats the local lookup.
        let lookups = await lan.modes.count
        XCTAssertEqual(lookups, 1)
        session.disconnect()
        await session.operation?.value
        XCTAssertEqual(desktop.events.last, "stop")
    }

    func testRetryNeedsTheHostStillListed() async throws {
        let computer = try harbor()
        let route = AccountRoute(listing: computer.id)
        route.outcomes = [.failure(DirectDesktopFailure.unreachable), .failure(DirectDesktopFailure.unreachable)]
        let session = makeSession(route: route)

        // The host left the account while the attempt ran.
        route.holdsNext = true
        let prompt = try await offer(session, computer)
        session.connectOverInternet(prompt.id)
        try await wait { route.holding }
        route.listed = []
        route.release()
        await session.operation?.value
        XCTAssertEqual(session.failure?.message, hosting)
        XCTAssertNil(session.failure?.offer)

        // The host left after the retry was offered.
        route.listed = [computer.id]
        let next = try await offer(session, computer)
        session.connectOverInternet(next.id)
        await session.operation?.value
        let retry = try XCTUnwrap(session.failure)
        XCTAssertEqual(retry.offer, .retryOverInternet)
        session.failure = nil
        route.listed = []
        session.connectOverInternet(retry.id)
        await session.operation?.value
        XCTAssertEqual(session.failure?.message, hosting)
        XCTAssertNil(session.failure?.offer)
        XCTAssertEqual(route.requests.count, 2)
    }

    func testRefusalsExplainWhyWithoutOfferingARetry() async throws {
        let computer = try harbor()
        let route = AccountRoute(listing: computer.id)
        let session = makeSession(route: route)
        let refusals: [(any Error, String)] = [
            (DirectDesktopFailure.denied, "On Harbor, open Paired Devices and check Allow Connections for this Mac."),
            (DirectDesktopFailure.busy, "Another device is connected. Wait for it to disconnect and try again."),
            (DirectDesktopFailure.unsupported, "Choose a supported stream size, frame rate and bitrate."),
            (DirectDesktopFailure.incompatible, "Update Daylight on both Macs and try again."),
            (DirectDesktopFailure.unavailable, hosting),
            (SessionError.missingPairing, "Pair this computer with Daylight before connecting.")
        ]
        for (error, message) in refusals {
            route.outcomes = [.failure(error)]
            let prompt = try await offer(session, computer)
            session.connectOverInternet(prompt.id)
            await session.operation?.value
            let failure = try XCTUnwrap(session.failure, "\(error)")
            XCTAssertEqual(failure.title, "Couldn’t connect to Harbor")
            XCTAssertEqual(failure.message, message)
            XCTAssertNil(failure.offer, "\(error)")
            XCTAssertFalse(session.busy)
            XCTAssertFalse(session.overInternet)
            session.failure = nil
            session.connectOverInternet(failure.id)
            session.connectOverInternet(prompt.id)
            XCTAssertFalse(session.busy)
        }
        XCTAssertEqual(route.requests.count, refusals.count)
    }

    func testCancellingWhileConnectingStopsADesktopThatOpensLate() async throws {
        let computer = try harbor()
        let route = AccountRoute(listing: computer.id)
        let late = RemoteDesktop()
        route.outcomes = [.success(late), .failure(CancellationError())]
        var surfaces = 0
        let session = makeSession(route: route)
        session.makeDirectSurface = { send in
            surfaces += 1
            return DirectSurface(send)
        }
        for _ in 0..<2 {
            route.holdsNext = true
            let prompt = try await offer(session, computer)
            session.connectOverInternet(prompt.id)
            try await wait { route.holding }
            XCTAssertEqual(SessionProgress(session: session, host: computer).title, "Connecting to Harbor over the internet…")
            session.disconnect()
            XCTAssertEqual(session.phase, .stopping)
            route.release()
            await session.operation?.value
            XCTAssertNil(session.failure)
            XCTAssertEqual(session.phase, .idle)
            XCTAssertFalse(session.overInternet)
            XCTAssertNil(session.host)
            // Cancel also retires the alert that started the attempt.
            session.connectOverInternet(prompt.id)
            XCTAssertFalse(session.busy)
        }
        XCTAssertEqual(late.events, ["stop"])
        XCTAssertEqual(surfaces, 0)
        XCTAssertEqual(route.requests.count, 2)
    }

    func testCancellingWhileStartingStopsTheDesktop() async throws {
        let computer = try harbor()
        let route = AccountRoute(listing: computer.id)
        let desktop = RemoteDesktop(holdsPlay: true)
        route.outcomes = [.success(desktop)]
        let session = makeSession(route: route)
        let prompt = try await offer(session, computer)
        session.connectOverInternet(prompt.id)
        try await wait { session.phase == .starting }
        XCTAssertEqual(SessionProgress(session: session, host: computer).title, "Starting the stream…")
        session.disconnect()
        await session.operation?.value
        XCTAssertEqual(Set(desktop.events), ["play", "interrupt", "stop"])
        XCTAssertEqual(desktop.events.last, "stop")
        XCTAssertNil(session.failure)
        XCTAssertNil(session.sharing)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertFalse(session.overInternet)
    }

    func testEndingsExplainAndNeverReconnectOnTheirOwn() async throws {
        let computer = try harbor()
        let route = AccountRoute(listing: computer.id)
        let session = makeSession(route: route)
        let endings: [(DirectDesktopEnding, String)] = [
            (.endedByHost, "Harbor ended the session. Choose Connect to open Desktop again."),
            (.revoked, "On Harbor, open Paired Devices and check Allow Connections for this Mac."),
            (.hostStopped, hosting),
            (.mediaFailed, unsteady),
            (.lost, unsteady)
        ]
        for (ending, message) in endings {
            let desktop = RemoteDesktop()
            route.outcomes = [.success(desktop)]
            let prompt = try await offer(session, computer)
            session.connectOverInternet(prompt.id)
            await session.operation?.value
            XCTAssertEqual(session.phase, .playing)
            desktop.end(ending)
            try await wait { session.failure != nil }
            await session.operation?.value
            let failure = try XCTUnwrap(session.failure)
            XCTAssertEqual(failure.title, "Stream ended")
            XCTAssertEqual(failure.message, message)
            XCTAssertNil(failure.offer)
            XCTAssertEqual(session.phase, .idle)
            XCTAssertEqual(desktop.events, ["play", "share", "stop"])
            XCTAssertNil(session.sharing)
            XCTAssertFalse(session.overInternet)
            session.failure = nil
        }

        // A desktop that ended before it played.
        let ended = RemoteDesktop(ending: .hostStopped)
        route.outcomes = [.success(ended)]
        let prompt = try await offer(session, computer)
        session.connectOverInternet(prompt.id)
        await session.operation?.value
        XCTAssertEqual(session.failure?.title, "Stream ended")
        XCTAssertEqual(session.failure?.message, hosting)
        XCTAssertNil(session.failure?.offer)
        XCTAssertEqual(ended.events, ["play"])
        XCTAssertNil(session.surface)
        XCTAssertEqual(session.phase, .idle)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(route.requests.count, endings.count + 1)
    }

    func testSleepEndsAnInternetAttemptAndDesktop() async throws {
        let computer = try harbor()
        let workspace = NotificationCenter()
        let route = AccountRoute(listing: computer.id)
        let late = RemoteDesktop()
        let desktop = RemoteDesktop()
        route.outcomes = [.success(late), .success(desktop)]
        let session = makeSession(route: route, workspace: workspace)

        route.holdsNext = true
        var prompt = try await offer(session, computer)
        session.connectOverInternet(prompt.id)
        try await wait { route.holding }
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertEqual(session.phase, .stopping)
        route.release()
        await session.operation?.value
        XCTAssertEqual(late.events, ["stop"])
        XCTAssertNil(session.failure)

        prompt = try await offer(session, computer)
        session.connectOverInternet(prompt.id)
        await session.operation?.value
        XCTAssertEqual(session.phase, .playing)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(session.phase, .stopping)
        await session.operation?.value
        XCTAssertEqual(desktop.events, ["play", "share", "stop"])
        XCTAssertEqual(session.phase, .idle)
        XCTAssertNil(session.failure)
        XCTAssertFalse(session.overInternet)
    }
}
#endif
