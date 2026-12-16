import XCTest
@testable import DaylightClipboard

@MainActor
final class SharedClipboardTests: XCTestCase {
    func testCopyArmsThenSendsThenReadsAndExplicitFetchSkipsShortcut() async throws {
        let fixture = Fixture()
        let link = fixture.link
        XCTAssertFalse(link.handleShortcut(paste: false, send: fixture.send))
        try await fixture.connect()
        XCTAssertEqual(fixture.board.reads, 0)
        XCTAssertEqual(fixture.board.writes, 0)
        let text = "e\u{301} 🌄\r\n東京\n"
        for _ in 0..<20 {
            let before = fixture.sent.count
            XCTAssertTrue(link.handleShortcut(paste: false, send: fixture.send))
            try await fixture.channel.waitFor(.arm)
            XCTAssertEqual(fixture.sent.count, before)
            fixture.channel.respond(nil)
            try await fixture.channel.waitFor(.read)
            XCTAssertEqual(fixture.sent.count, before + 1)
            XCTAssertEqual(fixture.sent.last, false)
            fixture.channel.respond(text)
            try await fixture.idle()
            XCTAssertTrue(fixture.board.text.utf8.elementsEqual(text.utf8))
            XCTAssertEqual(link.status, "Copied to Mac")
        }
        XCTAssertEqual(fixture.board.writes, 20)
        link.fetch()
        try await fixture.channel.waitFor(.fetch)
        fixture.channel.respond("menu copy")
        try await fixture.idle()
        XCTAssertEqual(fixture.board.text, "menu copy")
        XCTAssertEqual(fixture.board.writes, 21)
        XCTAssertEqual(fixture.board.reads, 0)
        XCTAssertEqual(fixture.sent.count, 20)
    }

    func testPasteSendsOnlyOnceAfterWriteACKAndConsumesConcurrentGesture() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        for i in 0..<20 {
            let text = "例🌄 \(i)\r\nabc"
            fixture.board.change(to: text)
            XCTAssertTrue(fixture.link.handleShortcut(paste: true, send: fixture.send))
            let outbound = try await fixture.channel.waitFor(.write)
            XCTAssertEqual(outbound, text)
            XCTAssertTrue(fixture.link.handleShortcut(paste: true, send: fixture.send))
            XCTAssertEqual(fixture.sent.count, i)
            fixture.channel.respond(nil)
            try await fixture.idle()
            XCTAssertEqual(fixture.sent, Array(repeating: true, count: i + 1))
        }
        XCTAssertEqual(fixture.board.reads, 20)
        XCTAssertEqual(fixture.board.writes, 0)
    }

    func testReadySSHStillSendsFull32KiBOfUnicode() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        let text = String(repeating: "🌅", count: 8192)
        fixture.board.change(to: text)
        XCTAssertTrue(fixture.link.handleShortcut(paste: true, send: fixture.send))
        let outbound = try await fixture.channel.waitFor(.write)
        XCTAssertTrue(outbound?.utf8.elementsEqual(text.utf8) == true)
        fixture.channel.respond(nil)
        try await fixture.idle()
        XCTAssertEqual(fixture.sent, [true])
    }

    func testCancelAndDisconnectSuppressLateACKsAndCopies() async throws {
        for op: ClipboardOperation in [.arm, .read, .write, .fetch] {
            for disconnect in [true, false] {
                let fixture = Fixture()
                try await fixture.connect()
                try await fixture.begin(op)
                let sent = fixture.sent
                if disconnect { fixture.link.disconnect() } else { fixture.link.cancelPending() }
                let status = fixture.link.status
                fixture.channel.respond("late")
                await fixture.channel.drain()
                XCTAssertEqual(fixture.sent, sent)
                XCTAssertEqual(fixture.board.writes, 0)
                XCTAssertFalse(fixture.link.busy)
                XCTAssertEqual(fixture.link.ready, !disconnect)
                XCTAssertEqual(fixture.link.enabled, !disconnect)
                XCTAssertEqual(fixture.link.status, status)
            }
        }
    }

    func testNewMacCopyWinsDuringTransfer() async throws {
        for op: ClipboardOperation in [.read, .fetch, .write] {
            let fixture = Fixture()
            try await fixture.connect()
            try await fixture.begin(op)
            let sent = fixture.sent
            fixture.board.change(to: "newer")
            fixture.channel.respond("stale")
            try await fixture.idle()
            XCTAssertEqual(fixture.sent, sent)
            XCTAssertEqual(fixture.board.text, "newer")
            XCTAssertEqual(fixture.link.status, ClipboardFailure.changed.message)
        }
    }

    func testDelayedMacProviderCannotSendAfterCancellationOrChange() async throws {
        for cancel in [true, false] {
            let fixture = Fixture()
            try await fixture.connect()
            fixture.board.delay = true
            fixture.link.handleShortcut(paste: true, send: fixture.send)
            try await until { fixture.board.waiter != nil }
            if cancel { fixture.link.cancelPending() }
            else { fixture.board.change(to: "newer") }
            fixture.board.waiter?.resume()
            try await until { fixture.board.waiter == nil }
            try await fixture.idle()
            XCTAssertEqual(fixture.channel.requests, [.hello])
            XCTAssertTrue(fixture.sent.isEmpty)
        }
    }

    func testConnectionFailureAndDelayedHelloDoNotFallThrough() async throws {
        let fixture = Fixture()
        fixture.link.connect(host: "test", user: "test")
        try await fixture.channel.waitFor(.hello)
        XCTAssertTrue(fixture.link.handleShortcut(paste: true, send: fixture.send))
        fixture.channel.reject(.trust)
        try await fixture.idle()
        XCTAssertTrue(fixture.link.enabled)
        XCTAssertFalse(fixture.link.ready)
        XCTAssertTrue(fixture.link.handleShortcut(paste: true, send: fixture.send))
        XCTAssertEqual(fixture.link.status, ClipboardFailure.trust.message)
        XCTAssertEqual(fixture.board.reads, 0)
        fixture.link.connect(host: "test", user: "test")
        try await fixture.channel.waitFor(.hello)
        fixture.link.disconnect()
        fixture.channel.respond("wayland")
        await fixture.channel.drain()
        XCTAssertFalse(fixture.link.enabled)
        XCTAssertFalse(fixture.link.ready)
        XCTAssertFalse(fixture.link.handleShortcut(paste: true, send: fixture.send))
        XCTAssertTrue(fixture.sent.isEmpty)
    }

    func testFailureAndFocusRefusalCannotPasteOrOverwrite() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.begin(.write)
        fixture.channel.reject(.timeout)
        try await fixture.idle()
        XCTAssertTrue(fixture.sent.isEmpty)
        fixture.link.handleShortcut(paste: false) { _ in false }
        try await fixture.channel.waitFor(.arm)
        fixture.channel.respond(nil)
        try await fixture.idle()
        XCTAssertEqual(fixture.board.writes, 0)
        fixture.board.deny = true
        fixture.link.handleShortcut(paste: true, send: fixture.send)
        try await fixture.idle()
        XCTAssertTrue(fixture.sent.isEmpty)
        XCTAssertEqual(fixture.link.status, ClipboardFailure.protected.message)
    }
}

@MainActor
final class Fixture {
    let board = MemoryBoard()
    let channel = DelayedChannel()
    let link: SharedClipboard
    var sent = [Bool]()

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        link = SharedClipboard(board: board, now: now) { [channel] _, _, _, _ in channel }
    }

    func connect() async throws {
        link.connect(host: "test", user: "test")
        try await channel.waitFor(.hello)
        channel.respond("x11")
        try await idle()
        XCTAssertTrue(link.ready)
        XCTAssertTrue(link.status.contains("X11"))
    }

    func send(_ paste: Bool) -> Bool {
        sent.append(paste)
        return true
    }

    func begin(_ op: ClipboardOperation) async throws {
        if op == .fetch { link.fetch() }
        else { link.handleShortcut(paste: op == .write, send: send) }
        if op == .read {
            try await channel.waitFor(.arm)
            channel.respond(nil)
        }
        try await channel.waitFor(op)
    }

    func idle() async throws { try await until { !self.link.busy } }
}

@MainActor
private func until(_ condition: () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(2)
    while !condition() {
        guard ContinuousClock.now < end else { throw ClipboardFailure.expired }
        try await Task.sleep(for: .milliseconds(1))
    }
}

@MainActor
final class MemoryBoard: MacClipboard {
    var text = "initial"
    var changeCount = 0
    var reads = 0
    var writes = 0
    var deny = false
    var duringRead: (() -> Void)?
    var delay = false
    var waiter: CheckedContinuation<Void, Never>?

    func readNow(ifUnchanged count: Int) throws -> String {
        guard count == changeCount else { throw ClipboardFailure.changed }
        reads += 1
        if deny { throw ClipboardFailure.protected }
        let value = text
        duringRead?()
        return value
    }

    func read(ifUnchanged count: Int) async throws -> String {
        let value = try readNow(ifUnchanged: count)
        if delay {
            await withCheckedContinuation { waiter = $0 }
            waiter = nil
        }
        return value
    }

    func replace(with text: String, ifUnchanged count: Int) throws {
        guard count == changeCount else { throw ClipboardFailure.changed }
        writes += 1
        change(to: text)
    }

    func change(to text: String) {
        self.text = text
        changeCount += 1
    }
}

@MainActor
final class DelayedChannel: ClipboardChannel {
    private(set) var requests: [ClipboardOperation] = []
    private var operation: ClipboardOperation?
    private var text: String?
    private var waiter: CheckedContinuation<String?, Error>?
    private var inFlight = false

    func request(_ op: ClipboardOperation, text: String?) async throws -> String? {
        XCTAssertNil(waiter)
        requests.append(op)
        operation = op
        self.text = text
        inFlight = true
        defer { inFlight = false }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    nonisolated func close() {}

    @discardableResult
    func waitFor(_ op: ClipboardOperation) async throws -> String? {
        try await until { self.waiter != nil }
        XCTAssertEqual(operation, op)
        return text
    }

    func respond(_ value: String?) {
        waiter?.resume(returning: value)
        waiter = nil
    }

    func reject(_ error: ClipboardFailure) {
        waiter?.resume(throwing: error)
        waiter = nil
    }

    func drain() async {
        while inFlight { await Task.yield() }
        await Task.yield()
    }
}
