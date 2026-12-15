import DaylightHosts
import XCTest
@testable import Daylight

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

    func record(_ event: String) { lock.withLock { history.append(event) } }

    func prepare(_ startup: Startup) -> PreparedStream {
        PreparedStream(control: self) { [self] video, end in
            XCTAssertFalse(Thread.isMainThread)
            lock.withLock { terminated = end }
            record("start")
            switch startup {
            case .success:
                XCTAssertTrue(video(Data([1, 2, 3])))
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
    var terminalProfile = false
    var onReleaseInput: (() -> Void)?
    var frameSize: CGSize { .zero }
    var presentedFPS: Int { 0 }
    func focus() { stream.record("focus") }
    func releaseInput() {
        stream.record("release")
        if inputEnabled { inputEnabled = false }
    }
    func shutdown() { stream.record("shutdown") }
    nonisolated func submit(_ annexB: Data) -> Bool {
        XCTAssertFalse(Thread.isMainThread)
        stream.record("video")
        return annexB == Data([1, 2, 3])
    }
}

private actor TestHosts: HostSessions {
    var paired: Bool
    let requests: [PreparedStream]
    let failForget: Bool
    let delayLaunch: Bool
    private(set) var modes: [DesktopMode] = []
    private var pendingPIN: (@Sendable (String) -> Void)?
    private var pairing: CheckedContinuation<Void, Error>?
    private var launch: CheckedContinuation<Void, Never>?

    init(paired: Bool = true, requests: [PreparedStream] = [], failForget: Bool = false, delayLaunch: Bool = false) {
        self.paired = paired
        self.requests = requests
        self.failForget = failForget
        self.delayLaunch = delayLaunch
    }

    func isPaired(id: UUID) -> Bool { paired }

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

    func prepare(_ computer: SavedComputer, mode: DesktopMode) async throws -> PreparedStream {
        modes.append(mode)
        guard modes.count <= requests.count else { throw FixtureError() }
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
        XCTAssertEqual(model.pairing[host.id], true)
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
        XCTAssertEqual(model.pairing[host.id], false)
        XCTAssertNil(model.failure)
        XCTAssertFalse(model.busy)
    }

    func testRejectedRePairRetainsPreviousStatusAndClearsPIN() async throws {
        let host = try studio()
        let hosts = TestHosts()
        let model = SessionModel(client: hosts)
        model.pair(host)
        try await wait { model.pin != nil }
        await hosts.finishPairing(success: false)
        await model.operation?.value
        XCTAssertEqual(model.pairing[host.id], true)
        XCTAssertNil(model.pin)
        XCTAssertEqual(model.failure?.message, "Check the fixture host.")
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
        XCTAssertEqual(model.failure?.message, "Check the fixture host.")
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.surface)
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
        XCTAssertEqual(modes, [.fullHD])
        model.disconnect()
        await hosts.finishLaunch()
        await model.operation?.value
        XCTAssertTrue(stream.events.isEmpty)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.failure)
    }

    func testVideoInputReleaseRecaptureAndSingleStop() async throws {
        let host = try studio()
        let stream = TestStream()
        let hosts = TestHosts(requests: [stream.prepare(.success)])
        let surface = TestSurface(stream)
        let model = SessionModel(client: hosts) { surface }
        await model.refreshPairing(for: host)
        model.mode = .hd
        model.connect(host)
        model.connect(host)
        await model.operation?.value
        let modes = await hosts.modes
        XCTAssertEqual(modes, [.hd])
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
        let denied = SessionModel(client: TestHosts(failForget: true))
        denied.forget(host, from: library)
        await denied.operation?.value
        XCTAssertNotNil(denied.failure)
        XCTAssertEqual(ComputerLibrary(file: file).selected, host)
        let hosts = TestHosts()
        let model = SessionModel(client: hosts)
        model.forget(host, from: library)
        await model.operation?.value
        let stillPaired = await hosts.paired
        XCTAssertFalse(stillPaired)
        XCTAssertTrue(ComputerLibrary(file: file).computers.isEmpty)
    }
}
