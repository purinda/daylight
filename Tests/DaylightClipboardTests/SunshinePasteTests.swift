import XCTest
@testable import DaylightClipboard

@MainActor
final class SunshinePasteTests: XCTestCase {
    func testSingleGestureSendsExactUnicodeAndLeavesSSHOff() async {
        let fixture = Fixture()
        let originalStatus = fixture.link.status
        let sender = Recorder()
        for text in ["e\u{301} 👩🏽‍💻 東京", String(repeating: "🌅", count: 8192)] {
            fixture.board.change(to: text)
            let before = sender.calls.count
            XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), "Text queued for Linux")
            XCTAssertEqual(sender.calls.count, before + 1)
            XCTAssertTrue(sender.calls.last?.utf8.elementsEqual(text.utf8) == true)
        }
        XCTAssertFalse(fixture.link.enabled)
        XCTAssertFalse(fixture.link.ready)
        XCTAssertFalse(fixture.link.busy)
        XCTAssertEqual(fixture.link.status, originalStatus)
        XCTAssertEqual(fixture.board.reads, 2)
        XCTAssertEqual(fixture.board.writes, 0)
        XCTAssertTrue(fixture.channel.requests.isEmpty)
    }

    func testRejectsUnsafeEmptyOversizedAndProtectedTextWithoutEchoingIt() async {
        let fixture = Fixture()
        let sender = Recorder()
        let controls = (0...31).filter { ![9, 10, 13].contains($0) } + Array(127...159)
        for value in controls {
            fixture.board.change(to: "fixture-secret\(Unicode.Scalar(value)!)")
            let message = fixture.link.pasteViaSunshine(send: sender.send)
            XCTAssertFalse(message.contains("fixture-secret"))
            XCTAssertFalse(message.contains("⌘V"))
        }
        fixture.board.change(to: "")
        XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), ClipboardFailure.not_text.message)
        fixture.board.change(to: String(repeating: "🌅", count: 8192) + "x")
        XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), ClipboardFailure.too_large.message)
        fixture.board.deny = true
        XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), ClipboardFailure.protected.message)
        XCTAssertTrue(sender.calls.isEmpty)
    }

    func testReturnTabAndLineBreaksNeedFreshSingleUseConfirmation() async {
        for text in ["\r", "\n", "\r\n", "\t", "\nfirst", "a\rb", "a\nb", "a\tb", "a\u{2028}b", "a\u{2029}b"] {
            let fixture = Fixture()
            let sender = Recorder()
            fixture.board.change(to: text)
            XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
            XCTAssertTrue(sender.calls.isEmpty)
            XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), "Text queued for Linux")
            XCTAssertEqual(sender.calls, [text])
            XCTAssertEqual(fixture.board.reads, 2)
            XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
            XCTAssertEqual(sender.calls.count, 1)
        }
    }

    func testExpiryAndGenerationChangesRequireFreshApproval() async {
        var instant = ContinuousClock.now
        let fixture = Fixture(now: { instant })
        let sender = Recorder()
        fixture.board.change(to: "line\n")
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        instant += .seconds(4)
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        fixture.board.change(to: "line\n") // Identical contents, new clipboard owner.
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        XCTAssertTrue(sender.calls.isEmpty)
        instant += .milliseconds(3999)
        XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), "Text queued for Linux")
        XCTAssertEqual(sender.calls.count, 1)
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        fixture.board.change(to: "unrelated")
        XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), ClipboardFailure.changed.message)
        XCTAssertEqual(sender.calls.count, 1)
    }

    func testCancellationDisconnectSSHOperationAndReadFailureInvalidateConfirmation() async {
        let fixture = Fixture()
        let sender = Recorder()
        fixture.board.change(to: "text\t")
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        fixture.link.cancelPending()
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        fixture.link.disconnect()
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        fixture.link.fetch()
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        fixture.board.deny = true
        XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), ClipboardFailure.protected.message)
        fixture.board.deny = false
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        XCTAssertTrue(sender.calls.isEmpty)
    }

    func testChangeOrFocusLossDuringReadCannotSend() async {
        let fixture = Fixture()
        let sender = Recorder()
        fixture.board.duringRead = { [weak board = fixture.board] in board?.change(to: "later") }
        XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), ClipboardFailure.changed.message)
        fixture.board.duringRead = { [weak link = fixture.link] in link?.cancelPending() }
        XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), "Paste cancelled.")
        XCTAssertTrue(sender.calls.isEmpty)
    }

    func testRejectedSendConsumesConfirmationAndCannotReenter() async {
        let fixture = Fixture()
        let sender = Recorder()
        fixture.board.change(to: "fixture-secret\n")
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        var attempts = 0
        let message = fixture.link.pasteViaSunshine { _ in
            attempts += 1
            fixture.board.change(to: "single line")
            _ = fixture.link.pasteViaSunshine(send: sender.send)
            return false
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(message.contains("fixture-secret"))
        XCTAssertFalse(message.contains("queued"))
        XCTAssertTrue(sender.calls.isEmpty)
        fixture.board.change(to: "fixture-secret\n")
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        _ = fixture.link.pasteViaSunshine { _ in false }
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        XCTAssertTrue(sender.calls.isEmpty)
    }

    func testConnectingAndFailedSSHStillAllowFreshGestureWithoutMaskingStatus() async throws {
        let fixture = Fixture()
        let sender = Recorder()
        fixture.board.change(to: "text\n")
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        fixture.link.connect(host: "test", user: "test")
        try await fixture.channel.waitFor(.hello)
        let connecting = fixture.link.status
        XCTAssertTrue(fixture.link.pasteViaSunshine(send: sender.send).contains("⌘V"))
        XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), "Text queued for Linux")
        XCTAssertTrue(fixture.link.busy)
        XCTAssertEqual(fixture.link.status, connecting)
        fixture.channel.reject(.auth)
        try await fixture.idle()
        fixture.board.change(to: "single line")
        XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), "Text queued for Linux")
        XCTAssertEqual(fixture.link.status, ClipboardFailure.auth.message)
        XCTAssertTrue(fixture.link.enabled)
        XCTAssertFalse(fixture.link.ready)
        XCTAssertEqual(sender.calls.count, 2)
    }

    func testNoFallbackOnSSHWriteOrFailureUntilANewGesture() async throws {
        let fixture = Fixture()
        let sender = Recorder()
        try await fixture.connect()
        try await fixture.begin(.write)
        let reads = fixture.board.reads
        _ = fixture.link.pasteViaSunshine(send: sender.send)
        XCTAssertEqual(fixture.board.reads, reads)
        fixture.channel.reject(.connection)
        try await fixture.idle()
        XCTAssertFalse(fixture.link.ready)
        XCTAssertTrue(fixture.sent.isEmpty)
        XCTAssertTrue(sender.calls.isEmpty)
        XCTAssertEqual(fixture.link.pasteViaSunshine(send: sender.send), "Text queued for Linux")
        XCTAssertEqual(sender.calls.count, 1)
        XCTAssertEqual(fixture.link.status, ClipboardFailure.connection.message)
    }

    func testCancelledSSHWriteDoesNotEnableFallbackWhileACKDrains() async throws {
        let fixture = Fixture()
        let sender = Recorder()
        try await fixture.connect()
        try await fixture.begin(.write)
        fixture.link.cancelPending()
        XCTAssertTrue(fixture.link.ready)
        XCTAssertFalse(fixture.link.busy)
        _ = fixture.link.pasteViaSunshine(send: sender.send)
        fixture.channel.respond(nil)
        await fixture.channel.drain()
        XCTAssertEqual(fixture.board.reads, 1)
        XCTAssertTrue(fixture.sent.isEmpty)
        XCTAssertTrue(sender.calls.isEmpty)
    }
}

@MainActor
private final class Recorder {
    var calls = [String]()
    func send(_ text: String) -> Bool {
        calls.append(text)
        return true
    }
}
