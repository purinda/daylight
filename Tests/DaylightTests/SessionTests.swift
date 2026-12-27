import AppKit
import CoreMedia
import DaylightHosts
import XCTest
@testable import Daylight
@testable import DaylightPairing

private struct FixtureError: LocalizedError {
    var errorDescription: String? { "Check the fixture host." }
}

private final class TestStream: StreamControl, @unchecked Sendable {
    enum Startup { case success, failure, waitForInterrupt }

    private let lock = NSLock()
    private var history: [String] = []
    private var terminated: PreparedStream.Termination?
    private let interrupted = DispatchSemaphore(value: 0)
    var events: [String] { lock.withLock { history } }
    var estimatedRTT: Int? { 12 }
    let delta: Int
    init(delta: Int = 0) { self.delta = delta }
    var bitrateAdjustmentPercent: Int {
        XCTAssertEqual(events.last, "stop")
        return delta
    }

    func record(_ event: String) { lock.withLock { history.append(event) } }

    func prepare(_ startup: Startup, inputAllowed: Bool = true) -> PreparedStream {
        PreparedStream(control: self, inputAllowed: inputAllowed) { [self] video, end in
            XCTAssertFalse(Thread.isMainThread)
            lock.withLock { terminated = end }
            record("start")
            switch startup {
            case .success:
                XCTAssertTrue(video(Data([1, 2, 3]), kCMVideoCodecType_H264))
            case .failure:
                throw FixtureError()
            case .waitForInterrupt:
                // Simulate startup completing successfully despite an interrupt.
                XCTAssertEqual(interrupted.wait(timeout: .now() + 3), .success)
            }
        }
    }

    func interrupt() {
        record("interrupt")
        interrupted.signal()
    }

    func stop() {
        XCTAssertFalse(Thread.isMainThread)
        record("stop")
    }

    func end() { lock.withLock { terminated }?(-1) }
}

@MainActor
private final class TestSurface: SessionSurface {
    let stream: TestStream
    init(_ stream: TestStream) { self.stream = stream }

    var inputEnabled = false {
        didSet {
            if oldValue != inputEnabled { stream.record(inputEnabled ? "enable" : "disable") }
        }
    }
    var keepsLastFrame = false
    var lastJPEG: Data?
    func takeLastFrameJPEG() -> Task<Data?, Never>? {
        guard keepsLastFrame, let lastJPEG else { return nil }
        XCTAssertFalse(stream.events.contains("shutdown"))
        return Task { lastJPEG }
    }
    var macHost = false
    var terminalProfile = false
    var sharpening = 0.0
    var onReleaseInput: (() -> Void)?
    var onClipboardShortcut: ((Bool) -> Bool)?
    var onClipboardTextInterrupted: (() -> Void)?
    var canSend = true
    var sent: [String] = []
    func sendClipboardShortcut(paste: Bool) -> Bool {
        sent.append((terminalProfile ? "terminal-" : "editor-") + (paste ? "paste" : "copy"))
        return canSend
    }
    func sendClipboardText(_ text: String) -> Bool {
        sent.append("sunshine-" + text)
        return canSend
    }
    var frameSize: CGSize { .zero }
    var presentedFPS: Int { 0 }
    func focus() { stream.record("focus") }
    func releaseInput() {
        stream.record("release")
        if inputEnabled { inputEnabled = false }
    }
    func shutdown() { stream.record("shutdown") }
    nonisolated func submit(_ annexB: Data, codec: CMVideoCodecType) -> Bool {
        XCTAssertFalse(Thread.isMainThread)
        stream.record("video")
        return annexB == Data([1, 2, 3])
    }
}

@MainActor
private final class TestClipboard: ClipboardLink {
    var enabled = false
    var ready = false
    var host: String?
    var user: String?
    var cancellations = 0
    var fallbackCalls = 0
    var onPaste: ((@escaping @MainActor (String) -> Bool) -> String)?
    func pasteViaSunshine(send: @escaping @MainActor (String) -> Bool) -> String {
        fallbackCalls += 1
        if let onPaste { return onPaste(send) }
        return send("sample") ? "Queued" : "Rejected"
    }
    var pending: (@MainActor (Bool) -> Bool)?

    private(set) var attempts: [Bool] = []
    func connect(host: String, user: String, allowFirstUse: Bool) {
        attempts.append(allowFirstUse)
        enabled = true
        ready = false
        self.host = host
        self.user = user
    }

    func disconnect() {
        enabled = false
        ready = false
    }

    func cancelPending() { cancellations += 1 }

    func handleShortcut(paste: Bool, send: @escaping @MainActor (Bool) -> Bool) -> Bool {
        guard enabled else { return false }
        if ready { pending = send }
        return true
    }
}

private actor TestHosts: HostSessions {
    var paired: Bool
    let requests: [PreparedStream]
    let failForget: Bool
    let delayLaunch: Bool
    let launchFailure: any Error
    private(set) var modes: [DesktopMode] = []
    private(set) var codecPreferences: [Bool] = []
    private var pendingPIN: (@Sendable (String) -> Void)?
    private var pairing: CheckedContinuation<Void, Error>?
    private var launch: CheckedContinuation<Void, Never>?

    init(paired: Bool = true, requests: [PreparedStream] = [], failForget: Bool = false,
         delayLaunch: Bool = false, launchFailure: any Error = FixtureError()) {
        self.paired = paired
        self.requests = requests
        self.failForget = failForget
        self.delayLaunch = delayLaunch
        self.launchFailure = launchFailure
    }

    func localPairing(id: UUID) -> (status: PairingStatus, clientID: UUID)? {
        paired ? (.paired, id) : nil
    }

    func pair(id: UUID, endpoint: HostEndpoint, onPIN: @escaping @Sendable (String) -> Void) async throws {
        pendingPIN = onPIN
        onPIN("0123")
        try await withCheckedThrowingContinuation { pairing = $0 }
        if !Task.isCancelled { paired = true }
    }

    func finishPairing(success: Bool) {
        if success { pairing?.resume() } else { pairing?.resume(throwing: FixtureError()) }
        pairing = nil
    }

    func latePIN() { pendingPIN?("9999") }

    func forget(id: UUID) throws {
        if failForget { throw FixtureError() }
        paired = false
    }

    func prepare(_ computer: SavedComputer, mode: DesktopMode, preferHEVC: Bool) async throws -> PreparedStream {
        modes.append(mode)
        codecPreferences.append(preferHEVC)
        guard modes.count <= requests.count else { throw launchFailure }
        if delayLaunch { await withCheckedContinuation { launch = $0 } }
        return requests[modes.count - 1]
    }

    func finishLaunch() {
        launch?.resume()
        launch = nil
    }
}

@MainActor
final class SessionTests: XCTestCase {
    private func studio() throws -> SavedComputer {
        try SavedComputer(info: ServerInfo(id: UUID().uuidString, name: "Studio"),
                          endpoint: HostEndpoint(parsing: "studio.example"))
    }

    private func wait(until condition: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), line: line)
    }

    func testFirstConnectFromVersionOneSavedComputer() async throws {
        // Keep the 1.0 wire format independent of the current encoder.
        let bytes = Data("""
        [{"id":"2E1445BB-DDF8-4CF2-80DD-7D220DF2BE27","name":"Studio",
          "endpoint":{"host":"studio.local","port":48989}}]
        """.utf8)
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try bytes.write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let library = ComputerLibrary(file: file)
        let saved = try XCTUnwrap(library.selected)
        XCTAssertEqual(saved.id.uuidString, "2E1445BB-DDF8-4CF2-80DD-7D220DF2BE27")
        XCTAssertEqual(saved.endpoint.displayAddress, "studio.local:48989")
        let stream = TestStream()
        let client = TestHosts(requests: [stream.prepare(.success)])
        let model = SessionModel(client: client) { TestSurface(stream) }
        await model.refreshPairing(for: saved)
        model.connect(saved)
        await model.operation?.value
        XCTAssertEqual(model.phase, .playing)
        XCTAssertEqual(model.host, saved)
        XCTAssertNil(model.failure)
        let invitation = try await model.sharingInvitation()
        XCTAssertTrue(invitation == nil)
        let modes = await client.modes
        XCTAssertEqual(modes, [DesktopMode(width: 1920, height: 1080, bitrateKbps: 20_000, automaticPercent: 100)])
        model.disconnect()
        await model.operation?.value
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testPINThenExplicitConnectOnly() async throws {
        let host = try studio()
        let hosts = TestHosts(paired: false)
        let model = SessionModel(client: hosts)
        await model.refreshPairing(for: host)
        model.connect(host)
        XCTAssertNil(model.operation)
        model.pair(host)
        try await wait { model.pin == "0123" }
        XCTAssertEqual(model.phase, .pairing)
        await hosts.finishPairing(success: true)
        await model.operation?.value
        XCTAssertEqual(model.pairing[host.id], .paired)
        XCTAssertNil(model.pin)
        XCTAssertFalse(model.busy)
        let launches = await hosts.modes
        XCTAssertTrue(launches.isEmpty)
    }

    func testCancelledPairingDiscardsLatePINAndSuccess() async throws {
        let host = try studio()
        let hosts = TestHosts(paired: false)
        let model = SessionModel(client: hosts)
        model.pair(host)
        try await wait { model.pin != nil }
        model.disconnect()
        XCTAssertNil(model.pin)
        XCTAssertEqual(model.phase, .stopping)
        await hosts.finishPairing(success: true)
        await model.operation?.value
        await hosts.latePIN()
        await Task.yield()
        XCTAssertNil(model.pin)
        XCTAssertEqual(model.pairing[host.id], .unpaired)
        XCTAssertNil(model.failure)
        XCTAssertFalse(model.busy)
    }

    func testRejectedRePairRetainsPreviousStatusAndClearsPIN() async throws {
        let host = try studio()
        let hosts = TestHosts()
        let model = SessionModel(client: hosts)
        await model.refreshPairing(for: host)
        model.saveClipboardAccount(for: host, user: "alex", autoConnect: true)
        model.pair(host)
        try await wait { model.pin != nil }
        await hosts.finishPairing(success: false)
        await model.operation?.value
        XCTAssertEqual(model.pairing[host.id], .paired)
        XCTAssertNil(model.pin)
        XCTAssertEqual(model.failure?.message, "Check the fixture host.")
        XCTAssertEqual(model.clipboardAccounts[host]?.user, "alex")
        model.pair(host)
        try await wait { model.pin != nil }
        await hosts.finishPairing(success: true)
        await model.operation?.value
        XCTAssertNil(model.clipboardAccounts[host])
    }

    func testViewOnlyKeepsInputLocalUntilAnAllowedReconnect() async throws {
        let host = try studio()
        let stream = TestStream()
        let hosts = TestHosts(requests: [stream.prepare(.success, inputAllowed: false), stream.prepare(.success)])
        let model = SessionModel(client: hosts) { TestSurface(stream) }
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        XCTAssertEqual(model.phase, .playing)
        XCTAssertFalse(model.inputAllowed)
        model.captureInput()
        XCTAssertFalse(model.captured)
        XCTAssertEqual(model.surface?.inputEnabled, false)
        XCTAssertFalse(stream.events.contains("focus"))
        model.disconnect()
        await model.operation?.value
        model.connect(host)
        await model.operation?.value
        XCTAssertTrue(model.inputAllowed)
        XCTAssertTrue(model.captured)
        XCTAssertEqual(model.surface?.inputEnabled, true)
        model.disconnect()
        await model.operation?.value
    }

    func testBlockedDaylightAccessKeepsPairingAndIdentifiesTheHost() async throws {
        let host = try studio()
        let rejection = StartupFailure(step: .launch, cause: .rejected(403), verifiedDaylight: true)
        let model = SessionModel(client: TestHosts(launchFailure: rejection))
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        XCTAssertEqual(model.failure?.title, "Couldn’t connect to Studio")
        XCTAssertEqual(model.failure?.message, "Check Paired Devices and the allowed IP address on Studio.")
        XCTAssertEqual(model.pairing[host.id], .paired)
        XCTAssertEqual(model.phase, .idle)
        XCTAssertNil(model.surface)
    }

    func testLaunchFailureDoesNotAllocateADesktop() async throws {
        let host = try studio()
        let model = SessionModel(client: TestHosts()) {
            XCTFail("Launch failure must not allocate a desktop")
            return TestSurface(TestStream())
        }
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        XCTAssertEqual(model.failure?.title, "Couldn’t connect to Sunshine")
        XCTAssertEqual(model.failure?.message, "Check the fixture host.")
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.surface)
        await model.refreshPairing(for: host)
        XCTAssertNotNil(model.failure, "Refreshing the picker must not clear the connection alert")
    }

    func testCancelledLaunchCannotStartAStreamAfterReturningLate() async throws {
        let host = try studio()
        let stream = TestStream()
        let hosts = TestHosts(requests: [stream.prepare(.success)], delayLaunch: true)
        let model = SessionModel(client: hosts) { TestSurface(stream) }
        await model.refreshPairing(for: host)
        model.connect(host)
        let deadline = ContinuousClock.now + .seconds(2)
        while await hosts.modes.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        let modes = await hosts.modes
        XCTAssertEqual(modes, [DesktopMode(width: 1920, height: 1080, bitrateKbps: 20_000, automaticPercent: 100)])
        model.disconnect()
        await hosts.finishLaunch()
        await model.operation?.value
        XCTAssertTrue(stream.events.isEmpty)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.failure)
    }

    func testDisconnectUsesLastPictureAndEmptyReconnectPreservesItUntilDisabled() async throws {
        let host = try studio()
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = LastScreenCache(folder: folder)
        let streams = [TestStream(), TestStream(), TestStream()]
        let hosts = TestHosts(requests: streams.map { $0.prepare(.success) })
        var surfaces = streams.map(TestSurface.init)
        surfaces[0].lastJPEG = try sampleJPEG()
        surfaces[2].lastJPEG = try sampleJPEG(width: 99)
        let model = SessionModel(client: hosts, screenCache: cache) { surfaces.removeFirst() }
        await model.refreshPairing(for: host)
        for index in 0...2 {
            if index == 2 { await model.lastScreens.setEnabled(false, for: host.id) }
            model.connect(host)
            await model.operation?.value
            XCTAssertEqual(model.surface?.keepsLastFrame, index != 2)
            if index == 0 {
                streams[0].end()
                try await wait { !model.busy }
            } else {
                model.disconnect()
                await model.operation?.value
            }
            let saved = await cache.load(host.id, pairing: host.id)
            XCTAssertEqual(saved?.width, index == 2 ? nil : 80)
            XCTAssertEqual(model.lastScreens.image(for: host.id) == nil, index == 2)
        }
    }

    func testUnreachableRetainsTheLastScreenButRejectedCredentialsClearIt() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let host = try studio()
        let cache = LastScreenCache(folder: folder)
        for cause in [SessionError.timedOut, .unauthorized] {
            let client = TestHosts(launchFailure: StartupFailure(step: .verify, cause: cause))
            let model = SessionModel(client: client, screenCache: cache)
            await model.refreshPairing(for: host)
            await model.lastScreens.save(try sampleJPEG(), for: host.id)
            model.connect(host)
            await model.operation?.value
            XCTAssertEqual(model.lastScreens.image(for: host.id) == nil, cause == .unauthorized)
        }
    }

    func testVideoInputReleaseRecaptureAndSingleStop() async throws {
        let host = try studio()
        let stream = TestStream()
        let hosts = TestHosts(requests: [stream.prepare(.success)])
        let surface = TestSurface(stream)
        let model = SessionModel(client: hosts) { surface }
        await model.refreshPairing(for: host)
        model.saveVideo(VideoSettings(resolution: .hd), for: host)
        model.connect(host)
        model.connect(host)
        await model.operation?.value
        let modes = await hosts.modes
        XCTAssertEqual(modes, [DesktopMode(width: 1280, height: 720, bitrateKbps: 10_000, automaticPercent: 100)])
        XCTAssertEqual(model.phase, .playing)
        XCTAssertEqual(model.roundTrip, 12)
        XCTAssertTrue(surface.inputEnabled)
        surface.onReleaseInput?()
        XCTAssertFalse(surface.inputEnabled)
        model.captureInput()
        model.terminal = true
        XCTAssertTrue(surface.terminalProfile)
        XCTAssertTrue(surface.inputEnabled)
        model.disconnect()
        model.disconnect()
        await model.operation?.value
        XCTAssertNil(model.roundTrip)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.surface)
        XCTAssertEqual(stream.events, [
            "start", "video", "enable", "focus", "release", "disable",
            "enable", "focus", "release", "disable", "enable", "focus", "release", "disable", "stop", "shutdown"
        ])
    }

    func testCancelDuringBlockingStartJoinsBeforeRetry() async throws {
        let host = try studio()
        let stream = TestStream()
        let hosts = TestHosts(requests: [stream.prepare(.waitForInterrupt)])
        let model = SessionModel(client: hosts) { TestSurface(stream) }
        await model.refreshPairing(for: host)
        model.connect(host)
        try await wait { stream.events == ["start"] }
        model.disconnect()
        model.connect(host)
        await model.operation?.value
        XCTAssertEqual(stream.events, ["start", "interrupt", "stop", "shutdown"])
        XCTAssertNil(model.failure)
        XCTAssertFalse(model.busy)
    }

    func testTerminationDuringStartupTearsDownBeforeAcceptingInput() async throws {
        let host = try studio()
        let stream = TestStream()
        let hosts = TestHosts(requests: [stream.prepare(.waitForInterrupt)])
        let model = SessionModel(client: hosts) { TestSurface(stream) }
        await model.refreshPairing(for: host)
        model.connect(host)
        try await wait { stream.events == ["start"] }
        stream.end()
        await model.operation?.value
        XCTAssertEqual(stream.events, ["start", "interrupt", "stop", "shutdown"])
        XCTAssertFalse(model.captured)
        XCTAssertNotNil(model.failure)
    }

    func testStartFailureShutsDownWithoutStoppingAFailedStream() async throws {
        let host = try studio()
        let stream = TestStream()
        let hosts = TestHosts(requests: [stream.prepare(.failure)])
        let model = SessionModel(client: hosts) { TestSurface(stream) }
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        XCTAssertEqual(stream.events, ["start", "shutdown"])
        XCTAssertEqual(model.failure?.message, "Check the fixture host.")
        XCTAssertFalse(model.busy)
    }

    func testStartFailureThenExplicitConnectUsesFreshSurfaceAndIgnoresLateTermination() async throws {
        let host = try studio()
        let first = TestStream(), second = TestStream()
        let hosts = TestHosts(requests: [first.prepare(.failure), second.prepare(.success)])
        let old = TestSurface(first)
        var surfaces = [old, TestSurface(second)]
        let model = SessionModel(client: hosts) { surfaces.removeFirst() }
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        XCTAssertEqual(first.events, ["start", "shutdown"])
        XCTAssertTrue(second.events.isEmpty)
        XCTAssertNil(old.onClipboardTextInterrupted)
        XCTAssertNotNil(model.failure)
        model.connect(host)
        await model.operation?.value
        first.end()
        await Task.yield()
        XCTAssertEqual(model.phase, .playing)
        XCTAssertNil(model.failure)
        model.disconnect()
        await model.operation?.value
        XCTAssertEqual(Array(second.events.suffix(2)), ["stop", "shutdown"])
    }

    func testDisplaySleepDuringLaunchPreventsCaptureAndAllowsH264Retry() async throws {
        let center = NotificationCenter()
        let host = try studio()
        let first = TestStream(), retry = TestStream()
        let hosts = TestHosts(requests: [first.prepare(.success), retry.prepare(.success)], delayLaunch: true)
        let session = SessionModel(client: hosts, workspace: center) { TestSurface(retry) }
        await session.refreshPairing(for: host)
        session.connect(host)
        let deadline = ContinuousClock.now + .seconds(3)
        while await hosts.modes.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        await hosts.finishLaunch()
        await session.operation?.value
        XCTAssertTrue(first.events.isEmpty)
        XCTAssertFalse(session.captured)
        XCTAssertEqual(session.phase, .idle)
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        session.saveVideo(VideoSettings(preferHEVC: false), for: host)
        session.connect(host)
        let retryDeadline = ContinuousClock.now + .seconds(3)
        while await hosts.modes.count < 2, ContinuousClock.now < retryDeadline { await Task.yield() }
        await hosts.finishLaunch()
        await session.operation?.value
        let preferences = await hosts.codecPreferences
        XCTAssertEqual(preferences, [true, false])
        XCTAssertTrue(session.captured)
        session.disconnect()
        await session.operation?.value
    }

    func testTenSleepWakeAndTenNetworkLossCyclesReleaseEverythingBeforeReconnect() async throws {
        let center = NotificationCenter()
        let host = try studio()
        let streams = (0..<21).map { _ in TestStream() }
        let hosts = TestHosts(requests: streams.map { $0.prepare(.success) })
        var surfaces = streams.map(TestSurface.init)
        let clipboard = TestClipboard()
        let session = SessionModel(client: hosts, clipboard: clipboard, workspace: center) { surfaces.removeFirst() }
        await session.refreshPairing(for: host)
        for (index, stream) in streams.enumerated() {
            session.connect(host)
            await session.operation?.value
            XCTAssertEqual(session.phase, .playing)
            XCTAssertTrue(session.captured)
            XCTAssertFalse(clipboard.enabled)
            XCTAssertNil(session.failure)
            if index > 0 { streams[index - 1].end() }
            await Task.yield()
            let view = try XCTUnwrap(session.surface as? TestSurface)
            session.enableClipboard(user: "fixture")
            clipboard.ready = true
            XCTAssertTrue(view.onClipboardShortcut?(true) == true)
            if index == 20 {
                session.disconnect()
            } else if index.isMultiple(of: 2) {
                center.post(name: NSWorkspace.willSleepNotification, object: nil)
                center.post(name: NSWorkspace.didWakeNotification, object: nil)
                XCTAssertNil(session.failure)
            } else {
                stream.end()
                try await wait { session.phase == .idle }
                XCTAssertEqual(session.failure?.title, "Stream ended")
            }
            await session.operation?.value
            XCTAssertEqual(session.phase, .idle)
            XCTAssertFalse(session.captured)
            XCTAssertFalse(clipboard.enabled)
            XCTAssertEqual(clipboard.pending?(true), false)
            XCTAssertTrue(view.sent.isEmpty)
            XCTAssertNil(session.surface)
            XCTAssertEqual(stream.events.filter { $0 == "stop" }.count, 1)
            XCTAssertEqual(Array(stream.events.suffix(4)), ["release", "disable", "stop", "shutdown"])
            let launches = await hosts.modes.count
            XCTAssertEqual(launches, index + 1)
        }
    }

    func testScreenSleepKeepsVideoButRequiresRecaptureAndNewClipboardGrant() async throws {
        let center = NotificationCenter()
        let host = try studio()
        let stream = TestStream()
        let hosts = TestHosts(requests: [stream.prepare(.success)])
        let clipboard = TestClipboard()
        let model = SessionModel(client: hosts, clipboard: clipboard, workspace: center) { TestSurface(stream) }
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        for event in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            model.enableClipboard(user: "fixture")
            center.post(name: event, object: nil)
            center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
            XCTAssertEqual(model.phase, .playing)
            XCTAssertFalse(model.captured)
            XCTAssertFalse(clipboard.enabled)
            model.captureInput()
            XCTAssertTrue(model.captured)
        }
        model.disconnect()
        await model.operation?.value
    }

    func testSleepDuringBlockingStartupInterruptsAndJoinsOnce() async throws {
        let center = NotificationCenter()
        let host = try studio()
        let stream = TestStream()
        let hosts = TestHosts(requests: [stream.prepare(.waitForInterrupt)])
        let session = SessionModel(client: hosts, workspace: center) { TestSurface(stream) }
        await session.refreshPairing(for: host)
        session.connect(host)
        try await wait { stream.events.contains("start") }
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await session.operation?.value
        XCTAssertEqual(stream.events, ["start", "interrupt", "stop", "shutdown"])
        XCTAssertEqual(session.phase, .idle)
        XCTAssertFalse(session.captured)
        XCTAssertNil(session.failure)
    }

    func testTerminationAndReconnectIgnoreOldCallbacks() async throws {
        let host = try studio()
        let first = TestStream(), second = TestStream()
        let hosts = TestHosts(requests: [first.prepare(.success), second.prepare(.success)])
        var surfaces = [TestSurface(first), TestSurface(second)]
        let model = SessionModel(client: hosts) { surfaces.removeFirst() }
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        let oldRelease = model.surface?.onReleaseInput
        first.end()
        try await wait { model.phase == .idle }
        XCTAssertNotNil(model.failure)
        XCTAssertEqual(Array(first.events.suffix(4)), ["release", "disable", "stop", "shutdown"])
        model.connect(host)
        await model.operation?.value
        oldRelease?()
        first.end()
        await Task.yield()
        XCTAssertEqual(model.phase, .playing)
        XCTAssertTrue(model.captured)
        XCTAssertNil(model.failure)
        model.disconnect()
        await model.operation?.value
        XCTAssertEqual(Array(second.events.suffix(2)), ["stop", "shutdown"])
    }

    func testForgetOnlyRemovesSavedHostAfterCredentialDeletion() async throws {
        let host = try studio()
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "hosts.json")
        let library = ComputerLibrary(file: file)
        try library.add(ServerInfo(id: host.id.uuidString, name: host.name), at: host.endpoint)
        let preferences = try isolatedPreferences()
        let denied = SessionModel(client: TestHosts(failForget: true), preferences: preferences)
        denied.saveClipboardAccount(for: host, user: "alex", autoConnect: true)
        denied.saveVideo(VideoSettings(resolution: .qhd), for: host)
        denied.forget(host, from: library)
        await denied.operation?.value
        XCTAssertNotNil(denied.failure)
        XCTAssertEqual(VideoPreferences(preferences)[host].resolution, .qhd)
        XCTAssertEqual(ClipboardPreferences(preferences)[host]?.user, "alex")
        XCTAssertEqual(ComputerLibrary(file: file).selected, host)
        let hosts = TestHosts()
        let model = SessionModel(client: hosts, preferences: preferences)
        model.forget(host, from: library)
        await model.operation?.value
        let stillPaired = await hosts.paired
        XCTAssertFalse(stillPaired)
        XCTAssertNil(ClipboardPreferences(preferences)[host])
        XCTAssertTrue(ComputerLibrary(file: file).computers.isEmpty)
        XCTAssertEqual(VideoPreferences(preferences)[host], VideoSettings())
    }

    func testLiveSharpeningAndAutomaticRateUseOnlyTheActiveStream() async throws {
        let host = try studio(), other = try studio()
        let preferences = try isolatedPreferences()
        let first = TestStream(delta: -20), second = TestStream(delta: 5)
        let hosts = TestHosts(requests: [first.prepare(.success), second.prepare(.success)])
        let original = TestSurface(first), next = TestSurface(second)
        var screens = [original, next]
        let model = SessionModel(client: hosts, preferences: preferences) { screens.removeFirst() }
        model.saveVideo(VideoSettings(resolution: .matchDisplay, preferHEVC: false), for: host)
        await model.refreshPairing(for: host)
        model.connect(host) // Missing display must fail before launching the host.
        XCTAssertNil(model.operation)
        XCTAssertNotNil(model.failure)
        let pixels = CGSize(width: 3840, height: 2160)
        model.connect(host, displayPixels: pixels)
        await model.operation?.value
        XCTAssertEqual(original.sharpening, 0.25)
        model.setSharpening(85, for: other)
        model.setSharpening(-1, for: host)
        XCTAssertEqual(original.sharpening, 0.25)
        model.setSharpening(100, for: host)
        XCTAssertEqual(original.sharpening, 1)
        model.setSharpening(0, for: host)
        XCTAssertEqual(original.sharpening, 0)
        XCTAssertTrue(model.captured)
        model.saveVideo(VideoSettings(), for: host)
        XCTAssertEqual(model.video[host].resolution, .matchDisplay)
        first.end()
        try await wait { model.phase == .idle }
        model.disconnect()
        model.setSharpening(50, for: host)
        let saved = VideoPreferences(preferences)
        XCTAssertEqual(saved[host].sharpeningPercent, 0)
        XCTAssertEqual(saved[other], VideoSettings())
        XCTAssertEqual(saved.mode(for: host, displayPixels: pixels)?.bitrateKbps, 64_000)
        model.connect(host, displayPixels: pixels)
        await model.operation?.value
        XCTAssertEqual(next.sharpening, 0)
        let modes = await hosts.modes
        XCTAssertEqual(modes.map(\.bitrateKbps), [80_000, 64_000])
        XCTAssertEqual(modes.map(\.dimensions), ["3840 × 2160", "3840 × 2160"])
        let codecs = await hosts.codecPreferences
        XCTAssertEqual(codecs, [false, false])
        model.disconnect()
        model.disconnect()
        await model.operation?.value
        XCTAssertEqual(model.video.mode(for: host, displayPixels: pixels)?.automaticPercent, 85)
    }

    func testManualRateCustomSizeAndCancelledStartNeverTrainAutomaticRate() async throws {
        let host = try studio()
        let manual = TestStream(delta: -20), cancelled = TestStream(delta: 5)
        let hosts = TestHosts(requests: [manual.prepare(.success), cancelled.prepare(.waitForInterrupt)])
        var screens = [TestSurface(manual), TestSurface(cancelled)]
        let model = SessionModel(client: hosts) { screens.removeFirst() }
        await model.refreshPairing(for: host)
        var settings = VideoSettings(resolution: .custom, customWidth: 3440, customHeight: 1440,
                                     manualMbps: 125, sharpeningPercent: 65)
        model.saveVideo(settings, for: host)
        model.connect(host)
        await model.operation?.value
        XCTAssertEqual(model.surface?.sharpening, 0.65)
        model.disconnect()
        await model.operation?.value
        settings.manualMbps = nil
        model.saveVideo(settings, for: host)
        model.connect(host)
        try await wait { cancelled.events.contains("start") }
        model.disconnect()
        await model.operation?.value
        let modes = await hosts.modes
        XCTAssertEqual(modes.first, DesktopMode(width: 3440, height: 1440, bitrateKbps: 125_000, automaticPercent: nil))
        XCTAssertEqual(modes.last?.automaticPercent, 100)
        XCTAssertEqual(model.video.mode(for: host, displayPixels: .zero)?.automaticPercent, 100)
    }

    private func isolatedPreferences() throws -> UserDefaults {
        let domain = "DaylightClipboardTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        addTeardownBlock { defaults.removePersistentDomain(forName: domain) }
        return defaults
    }

    func testRememberedAccountRestartsOnceOnlyAfterStreamStarts() async throws {
        let preferences = try isolatedPreferences()
        let host = try studio()
        let first = TestStream()
        let link = TestClipboard()
        let original = SessionModel(client: TestHosts(requests: [first.prepare(.success)]),
                                    clipboard: link, preferences: preferences) { TestSurface(first) }
        await original.refreshPairing(for: host)
        original.connect(host)
        await original.operation?.value
        XCTAssertTrue(link.attempts.isEmpty)
        original.enableClipboard(user: "  alex  ", remember: true)
        XCTAssertEqual(link.attempts, [true])
        original.disconnect()
        await original.operation?.value
        XCTAssertFalse(link.enabled)

        let failed = TestStream(), second = TestStream()
        let surface = TestSurface(second)
        let afterRestart = TestClipboard()
        let client = TestHosts(requests: [failed.prepare(.failure), second.prepare(.success)])
        let model = SessionModel(client: client, clipboard: afterRestart, preferences: preferences) {
            TestSurface(failed)
        }
        await model.refreshPairing(for: host)
        XCTAssertTrue(afterRestart.attempts.isEmpty)
        model.connect(host)
        await model.operation?.value
        XCTAssertEqual(model.phase, .idle)
        XCTAssertTrue(afterRestart.attempts.isEmpty)
        let retry = SessionModel(client: client, clipboard: afterRestart, preferences: preferences) { surface }
        await retry.refreshPairing(for: host)
        retry.connect(host)
        await retry.operation?.value
        XCTAssertEqual(retry.phase, .playing)
        XCTAssertEqual(afterRestart.user, "alex")
        XCTAssertEqual(afterRestart.host, host.endpoint.host)
        retry.releaseInput()
        retry.captureInput()
        retry.terminal = true
        XCTAssertEqual(afterRestart.attempts, [false], "No reenrollment or retry on focus changes")
        XCTAssertNil(afterRestart.pending)
        XCTAssertTrue(surface.sent.isEmpty, "Opening the clipboard channel must not transfer text")
        afterRestart.ready = true
        XCTAssertTrue(surface.onClipboardShortcut?(false) == true)
        XCTAssertTrue(afterRestart.pending?(false) == true)
        XCTAssertTrue(surface.onClipboardShortcut?(true) == true)
        XCTAssertTrue(afterRestart.pending?(true) == true)
        XCTAssertEqual(surface.sent, ["terminal-copy", "terminal-paste"])
        retry.disconnect()
        await retry.operation?.value
    }

    func testSettingsScopeAccountToComputerAndEndpointAndDisableKeepsUsername() async throws {
        let preferences = try isolatedPreferences()
        let host = try studio()
        let other = try studio() // Same name and address, different Sunshine ID.
        let moved = try SavedComputer(info: ServerInfo(id: host.id.uuidString, name: "Studio"),
                                      endpoint: HostEndpoint(parsing: "studio.example:48000"))
        let link = TestClipboard()
        let first = TestStream(), second = TestStream()
        let client = TestHosts(requests: [first.prepare(.success), second.prepare(.success)])
        let model = SessionModel(client: client, clipboard: link, preferences: preferences) { TestSurface(first) }
        model.saveClipboardAccount(for: host, user: "alex", autoConnect: true)
        model.saveClipboardAccount(for: host, user: "bad account", autoConnect: true)
        XCTAssertNil(model.clipboardAccounts[moved])
        XCTAssertNil(model.clipboardAccounts[other])
        XCTAssertTrue(link.attempts.isEmpty)
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        XCTAssertEqual(link.attempts, [true])
        XCTAssertEqual(link.user, "alex")
        XCTAssertEqual(ClipboardPreferences(preferences)[host]?.startup, .automatic)
        model.saveClipboardAccount(for: other, user: "sam", autoConnect: true)
        XCTAssertEqual(link.attempts.count, 1)
        model.disableClipboard()
        XCTAssertFalse(link.enabled)
        XCTAssertEqual(ClipboardPreferences(preferences)[host]?.user, "alex")
        XCTAssertEqual(ClipboardPreferences(preferences)[host]?.autoConnect, false)
        XCTAssertEqual(ClipboardPreferences(preferences)[other]?.user, "sam")
        model.disconnect()
        await model.operation?.value
        let reopened = SessionModel(client: client, clipboard: link, preferences: preferences) { TestSurface(second) }
        await reopened.refreshPairing(for: host)
        reopened.connect(host)
        await reopened.operation?.value
        XCTAssertEqual(link.attempts.count, 1)
        reopened.enableClipboard(user: "temporary", remember: false)
        XCTAssertEqual(link.user, "temporary")
        reopened.disconnect()
        await reopened.operation?.value
        XCTAssertEqual(ClipboardPreferences(preferences)[host]?.user, "alex")
        XCTAssertEqual(ClipboardPreferences(preferences)[host]?.autoConnect, false)
    }

    func testChangeAccountCancelsOldPasteAndForgetStopsSharing() async throws {
        let preferences = try isolatedPreferences()
        let host = try studio()
        let link = TestClipboard()
        let stream = TestStream()
        let surface = TestSurface(stream)
        let session = SessionModel(client: TestHosts(requests: [stream.prepare(.success)]),
                                   clipboard: link, preferences: preferences) { surface }
        await session.refreshPairing(for: host)
        session.connect(host)
        await session.operation?.value
        session.enableClipboard(user: "alex", remember: false)
        link.ready = true
        session.saveClipboardAccount(for: host, user: "alex", autoConnect: true)
        XCTAssertEqual(link.attempts.count, 1, "Remembering the current login keeps its link")
        XCTAssertTrue(surface.onClipboardShortcut?(true) == true)
        let old = try XCTUnwrap(link.pending)
        session.saveClipboardAccount(for: host, user: "sam", autoConnect: true)
        XCTAssertEqual(link.user, "sam")
        link.ready = true
        XCTAssertFalse(old(true))
        XCTAssertTrue(surface.sent.isEmpty)
        session.forgetClipboardAccount(for: host)
        XCTAssertFalse(link.enabled)
        XCTAssertNil(ClipboardPreferences(preferences)[host])
        XCTAssertEqual(session.phase, .playing)
        session.disconnect()
        await session.operation?.value
    }

    func testRememberedSharingReturnsAfterWakeOnlyOnRecaptureOrNewStream() async throws {
        let host = try studio()
        let center = NotificationCenter()
        let link = TestClipboard()
        let streams = [TestStream(), TestStream()]
        let client = TestHosts(requests: streams.map { $0.prepare(.success) })
        var views = streams.map(TestSurface.init)
        let session = SessionModel(client: client, clipboard: link, workspace: center) { views.removeFirst() }
        await session.refreshPairing(for: host)
        session.connect(host)
        await session.operation?.value
        session.enableClipboard(user: "alex", remember: true)
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertFalse(link.enabled)
        session.captureInput()
        XCTAssertEqual(link.attempts, [true, false])
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        await session.operation?.value
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(link.enabled)
        session.connect(host)
        await session.operation?.value
        XCTAssertEqual(link.attempts, [true, false, false])
        session.disconnect()
        await session.operation?.value
    }

    func testSharingRequiresOptInAndSendsOnlyOneAcknowledgedChord() async throws {
        let host = try studio()
        let stream = TestStream()
        let surface = TestSurface(stream)
        let hosts = TestHosts(requests: [stream.prepare(.success)])
        let link = TestClipboard()
        let model = SessionModel(client: hosts, clipboard: link) { surface }
        model.enableClipboard(user: "studio")
        XCTAssertFalse(link.enabled)
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        let shortcut = try XCTUnwrap(surface.onClipboardShortcut)
        model.sunshinePaste = false
        XCTAssertFalse(shortcut(false))
        XCTAssertFalse(shortcut(true))
        model.enableClipboard(user: " studio ")
        XCTAssertEqual(link.host, host.endpoint.host)
        XCTAssertEqual(link.user, "studio")
        XCTAssertFalse(shortcut(true))
        XCTAssertFalse(shortcut(false))
        XCTAssertNil(link.pending)
        link.ready = true
        XCTAssertTrue(shortcut(false))
        XCTAssertTrue(surface.sent.isEmpty)
        let copy = try XCTUnwrap(link.pending)
        XCTAssertTrue(copy(false))
        XCTAssertFalse(copy(false))
        model.terminal = true
        XCTAssertTrue(shortcut(true))
        let paste = try XCTUnwrap(link.pending)
        XCTAssertTrue(paste(true))
        XCTAssertFalse(paste(true))
        XCTAssertEqual(surface.sent, ["editor-copy", "terminal-paste"])
        surface.canSend = false
        XCTAssertTrue(shortcut(true))
        let rejected = try XCTUnwrap(link.pending)
        XCTAssertFalse(rejected(true))
        surface.canSend = true
        XCTAssertFalse(rejected(true))
        XCTAssertEqual(surface.sent.count, 3)
        model.disconnect()
        await model.operation?.value
        XCTAssertFalse(link.enabled)
        XCTAssertNil(surface.onClipboardShortcut)
    }

    func testLateClipboardRepliesCannotCrossCaptureProfileOrSessionBoundaries() async throws {
        let host = try studio()
        let stream = TestStream()
        let surface = TestSurface(stream)
        let hosts = TestHosts(requests: [stream.prepare(.success), stream.prepare(.success)])
        let link = TestClipboard()
        let model = SessionModel(client: hosts, clipboard: link) { surface }
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        model.enableClipboard(user: "studio")
        link.ready = true
        let shortcut = try XCTUnwrap(surface.onClipboardShortcut)
        let cancellations = link.cancellations
        XCTAssertTrue(shortcut(true))
        let stalePaste = try XCTUnwrap(link.pending)
        surface.onReleaseInput?()
        XCTAssertFalse(shortcut(false))
        model.captureInput()
        XCTAssertFalse(stalePaste(true))
        XCTAssertTrue(shortcut(false))
        let staleCopy = try XCTUnwrap(link.pending)
        model.terminal = true
        model.terminal = false
        XCTAssertFalse(staleCopy(false))
        XCTAssertGreaterThan(link.cancellations, cancellations)
        XCTAssertTrue(shortcut(true))
        let beforeDisable = try XCTUnwrap(link.pending)
        model.disableClipboard()
        model.sunshinePaste = false
        XCTAssertFalse(shortcut(true))
        model.enableClipboard(user: "studio")
        link.ready = true
        XCTAssertFalse(beforeDisable(true))
        XCTAssertTrue(shortcut(true))
        let beforeDisconnect = try XCTUnwrap(link.pending)
        model.disconnect()
        await model.operation?.value
        model.connect(host)
        await model.operation?.value
        XCTAssertFalse(link.enabled)
        XCTAssertFalse(shortcut(true))
        model.enableClipboard(user: "studio")
        link.ready = true
        XCTAssertFalse(beforeDisconnect(true))
        XCTAssertTrue(surface.sent.isEmpty)
        model.disconnect()
        await model.operation?.value
    }

    func testOnlyFreshPasteUsesSunshineWhenSSHIsUnavailable() async throws {
        let host = try studio()
        let stream = TestStream()
        let surface = TestSurface(stream)
        let hosts = TestHosts(requests: [stream.prepare(.success)])
        let link = TestClipboard()
        let model = SessionModel(client: hosts, clipboard: link) { surface }
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        let shortcut = try XCTUnwrap(surface.onClipboardShortcut)
        XCTAssertTrue(model.sunshinePaste)
        XCTAssertFalse(shortcut(false))
        XCTAssertEqual(link.fallbackCalls, 0)
        XCTAssertTrue(shortcut(true))
        XCTAssertEqual(model.pasteNotice?.message, "Queued")
        model.terminal = true
        model.enableClipboard(user: "studio")
        XCTAssertFalse(shortcut(false))
        surface.canSend = false
        XCTAssertTrue(shortcut(true))
        XCTAssertEqual(model.pasteNotice?.message, "Rejected")
        XCTAssertEqual(surface.sent, ["sunshine-sample", "sunshine-sample"])
        XCTAssertEqual(link.fallbackCalls, 2)
        link.ready = true
        XCTAssertTrue(shortcut(true))
        let attempt = try XCTUnwrap(link.pending)
        XCTAssertFalse(attempt(true))
        link.ready = false
        XCTAssertFalse(attempt(true))
        XCTAssertEqual(link.fallbackCalls, 2)
        XCTAssertEqual(surface.sent.last, "terminal-paste")
        XCTAssertEqual(surface.sent.count, 3)
        // A subsequent gesture can choose a new route. Never retry the SSH write.
        surface.canSend = true
        XCTAssertTrue(shortcut(true))
        XCTAssertEqual(link.fallbackCalls, 3)
        model.sunshinePaste = false
        XCTAssertFalse(shortcut(true))
        XCTAssertNil(model.pasteNotice)
        XCTAssertEqual(surface.sent.count, 4)
        model.disconnect()
        await model.operation?.value
    }

    func testInterruptedTypingWarnsOnceForAnAcceptedPasteInThisSessionOnly() async throws {
        let host = try studio()
        let first = TestStream(), second = TestStream()
        let surface = TestSurface(first), next = TestSurface(second)
        var surfaces = [surface, next]
        let hosts = TestHosts(requests: [first.prepare(.success), second.prepare(.success)])
        let model = SessionModel(client: hosts, clipboard: TestClipboard()) { surfaces.removeFirst() }
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        let shortcut = try XCTUnwrap(surface.onClipboardShortcut)
        let interrupted = try XCTUnwrap(surface.onClipboardTextInterrupted)
        surface.canSend = false
        XCTAssertTrue(shortcut(true))
        interrupted()
        XCTAssertEqual(model.pasteNotice?.message, "Rejected")
        surface.canSend = true
        XCTAssertTrue(shortcut(true))
        interrupted()
        XCTAssertEqual(model.pasteNotice?.message, "Paste stopped. Check the text before retrying.")
        XCTAssertEqual(surface.sent.count, 2)
        model.dismissPasteNotice()
        interrupted()
        XCTAssertNil(model.pasteNotice)
        XCTAssertTrue(shortcut(true))
        model.releaseInput()
        model.captureInput()
        interrupted()
        XCTAssertNil(model.pasteNotice)
        model.disconnect()
        await model.operation?.value
        XCTAssertNil(surface.onClipboardTextInterrupted)
        model.connect(host)
        await model.operation?.value
        XCTAssertTrue(try XCTUnwrap(next.onClipboardShortcut)(true))
        interrupted()
        XCTAssertEqual(model.pasteNotice?.message, "Queued")
        XCTAssertEqual(next.sent.count, 1)
        model.disconnect()
        await model.operation?.value
    }

    func testSunshineDeliveryGuardsProfileSessionReadinessAndRepeats() async throws {
        let host = try studio()
        let stream = TestStream()
        let surface = TestSurface(stream)
        let hosts = TestHosts(requests: [stream.prepare(.success)])
        let link = TestClipboard()
        let model = SessionModel(client: hosts, clipboard: link) { surface }
        await model.refreshPairing(for: host)
        model.connect(host)
        await model.operation?.value
        let shortcut = try XCTUnwrap(surface.onClipboardShortcut)
        var pending: (@MainActor (String) -> Bool)?
        link.onPaste = { pending = $0; return "Confirm" }
        XCTAssertTrue(shortcut(true))
        XCTAssertEqual(model.pasteNotice?.message, "Confirm")
        model.releaseInput()
        XCTAssertNil(model.pasteNotice)
        model.captureInput()
        XCTAssertFalse(try XCTUnwrap(pending)("old capture"))
        XCTAssertTrue(shortcut(true))
        model.terminal = true
        XCTAssertFalse(try XCTUnwrap(pending)("old profile"))
        model.enableClipboard(user: "studio")
        XCTAssertTrue(shortcut(true))
        link.ready = true
        XCTAssertFalse(try XCTUnwrap(pending)("old route"))
        model.disableClipboard()
        XCTAssertTrue(shortcut(true))
        let queued = try XCTUnwrap(pending)
        XCTAssertTrue(queued("once"))
        XCTAssertFalse(queued("again"))
        XCTAssertTrue(shortcut(true))
        model.disconnect()
        await model.operation?.value
        XCTAssertFalse(try XCTUnwrap(pending)("ended"))
        XCTAssertEqual(surface.sent, ["sunshine-once"])
    }

    func testDirectionIndicatorSeparatesDisabledConnectingUnavailableAndReady() {
        let off = ClipboardAvailability(enabled: false, ready: false, busy: false, status: "", sunshinePaste: true)
        XCTAssertTrue(off.canSend)
        XCTAssertFalse(off.issue)
        XCTAssertTrue(off.help.contains("Sunshine"))
        XCTAssertTrue(off.help.contains("Requires SSH"))
        let connecting = ClipboardAvailability(enabled: true, ready: false, busy: true, status: "Waiting", sunshinePaste: true)
        XCTAssertFalse(connecting.issue)
        let failed = ClipboardAvailability(enabled: true, ready: false, busy: false, status: "Check SSH", sunshinePaste: true)
        XCTAssertTrue(failed.issue)
        XCTAssertTrue(failed.canSend)
        XCTAssertTrue(failed.help.contains("Check SSH"))
        let disabled = ClipboardAvailability(enabled: false, ready: false, busy: false, status: "", sunshinePaste: false)
        XCTAssertFalse(disabled.canSend)
        let ready = ClipboardAvailability(enabled: true, ready: true, busy: false, status: "X11", sunshinePaste: false)
        XCTAssertTrue(ready.canSend)
        XCTAssertEqual(ready.inbound, ready.outbound)
    }
}

/// Use the in-memory host, input surface and stream for native control tests.
@MainActor
func playingSession(for computer: SavedComputer, clipboard: any ClipboardLink) async -> SessionModel {
    let stream = TestStream()
    let client = TestHosts(requests: [stream.prepare(.success)])
    let session = SessionModel(client: client, clipboard: clipboard) { TestSurface(stream) }
    await session.refreshPairing(for: computer)
    session.connect(computer)
    await session.operation?.value
    return session
}
