import AppKit
import XCTest
@testable import DaylightClipboard
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

extension LoopbackStreamTests {
    func testMaximumUnicodeClipboardIsReadOffTheMainThreadInBothDirections() async throws {
        try await withClipboardStream { local, remote, _, _, _ in
            let left = NSPasteboard.withUniqueName(), right = NSPasteboard.withUniqueName()
            defer { left.releaseGlobally(); right.releaseGlobally() }
            let toLocal = SharingInbox(local), toRemote = SharingInbox(remote)
            for (sender, receiver, source, target, inbox) in [
                (local, remote, left, right, toRemote), (remote, local, right, left, toLocal)
            ] {
                let receiving = SharingPasteboard(target)
                let board = SharingPasteboard(source) { selected in
                    XCTAssertFalse(Thread.isMainThread, "A promised string can block while its owner prepares it")
                    return selected.string(forType: .string)
                }
                let text = String(repeating: "a🌄e\u{301}", count: 4096)
                XCTAssertEqual(text.utf8.count, 32 * 1024)
                source.clearContents()
                XCTAssertTrue(source.setString(text + "!", forType: .string))
                await sender.expectClipboardFailure(from: board, ClipboardFailure.too_large)
                _ = try board.write(text, ifUnchanged: board.changeCount)
                let before = receiving.changeCount
                try await sender.sendClipboard(from: board)
                let delivery = try await inbox.takeText(text)
                try receiver.applyClipboard(delivery, to: receiving, ifUnchanged: before)
                let written = try XCTUnwrap(target.string(forType: .string))
                XCTAssertTrue(written.utf8.elementsEqual(text.utf8))
            }
        }
    }

    func testClipboardBecomingConcealedDuringTheReadNeverReachesThePeer() async throws {
        try await withClipboardStream { local, remote, _, _, _ in
            let source = NSPasteboard.withUniqueName()
            defer { source.releaseGlobally() }
            let inbox = SharingInbox(remote)
            let board = SharingPasteboard(source) { selected in
                let text = selected.string(forType: .string)
                // An owner can supply another representation during a read.
                XCTAssertTrue(selected.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")))
                return text
            }
            _ = try board.write("Withheld", ifUnchanged: board.changeCount)
            do {
                try await local.sendClipboard(from: board)
                XCTFail("Sent text after its owner marked it private")
            } catch let failure as ClipboardFailure {
                XCTAssertTrue(failure == .protected || failure == .changed)
            }
            let clean = SharingPasteboard(source)
            _ = try clean.write("Fresh copy", ifUnchanged: clean.changeCount)
            try await local.sendClipboard(from: clean)
            _ = try await inbox.takeText("Fresh copy")
        }
    }

    func testMixedClipboardRejectsConcealedItemsAndFileURLsBeforeReadingText() async throws {
        try await withClipboardStream { local, remote, _, _, _ in
            let source = NSPasteboard.withUniqueName()
            defer { source.releaseGlobally() }
            let inbox = SharingInbox(remote)
            let blocked = SharingPasteboard(source) { _ in
                XCTFail("Requested text from a protected or mixed file selection")
                return nil
            }
            let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
            for (type, failure) in [(concealed, ClipboardFailure.protected), (.fileURL, .not_text)] {
                let first = NSPasteboardItem(), second = NSPasteboardItem()
                XCTAssertTrue(first.setString("Visible item", forType: .string))
                XCTAssertTrue(second.setString("Excluded item", forType: .string))
                XCTAssertTrue(second.setData(Data(), forType: type))
                source.clearContents()
                XCTAssertTrue(source.writeObjects([first, second]))
                await local.expectClipboardFailure(from: blocked, failure)
            }
            let clean = SharingPasteboard(source)
            _ = try clean.write("Text only", ifUnchanged: clean.changeCount)
            try await local.sendClipboard(from: clean)
            _ = try await inbox.takeText("Text only")
        }
    }

    func testLateHostClipboardReadCannotReplaceANewerCopyFromTheClient() async throws {
        try await checkDelayedRead(.replaced)
    }

    func testCancellationDuringClientClipboardReadAllowsRetryOfTheSameSelection() async throws {
        try await checkDelayedRead(.cancelled)
    }

    func testRevocationEndsInputAndSharingBeforeHostClipboardReadReturns() async throws {
        try await checkDelayedRead(.revoked)
    }

    private enum Interruption { case replaced, cancelled, revoked }

    private func checkDelayedRead(_ interruption: Interruption) async throws {
        try await withClipboardStream { local, remote, input, decoder, revoke in
            let (sender, receiver) = interruption == .cancelled ? (remote, local) : (local, remote)
            let source = NSPasteboard.withUniqueName(), target = NSPasteboard.withUniqueName()
            defer { source.releaseGlobally(); target.releaseGlobally() }
            let a = SharingPeer(session: sender, inbox: SharingInbox(sender), board: SharingPasteboard(source))
            let b = SharingPeer(session: receiver, inbox: SharingInbox(receiver), board: SharingPasteboard(target))
            let pause = StoragePause()
            let slow = SharingPasteboard(source) { selected in
                guard !Thread.isMainThread else { throw ClipboardFailure.pasteboard }
                let text = selected.string(forType: .string)
                try pause.wait()
                return text
            }
            let original = "Waiting for promised text"
            _ = try slow.write(original, ifUnchanged: slow.changeCount)
            let pending = Task { try await sender.sendClipboard(from: slow) }
            defer { pending.cancel(); pause.release() }
            try await pause.waitUntilBlocked()
            let unavailable = SharingPasteboard(source) { _ in
                XCTFail("Requested a second string while busy or after revocation")
                return nil
            }
            await sender.expectClipboardFailure(from: unavailable, SharingFailure.busy)

            let frame = try XCTUnwrap(decoder.latest?.number)
            try await input.exercise()
            try await a.transfer(Data(repeating: 0x5d, count: 524_289), to: b)
            try await b.transfer(Data([0x35]), to: a)
            let deadline = ContinuousClock.now + .seconds(2)
            while (decoder.latest?.number ?? 0) <= frame, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThan(try XCTUnwrap(decoder.latest?.number), frame)
            switch interruption {
            case .replaced: _ = try await b.copy(to: a, sequence: 1)
            case .cancelled: pending.cancel()
            case .revoked:
                try revoke()
                XCTAssertTrue(local.permissions.isEmpty)
                XCTAssertEqual(input.releases, 1)
                await sender.expectClipboardFailure(from: unavailable, SharingFailure.denied)
            }
            pause.release()
            do {
                try await pending.value
                XCTFail("Sent text after an interrupted provider read")
            } catch {
                switch interruption {
                case .replaced: XCTAssertEqual(error as? ClipboardFailure, .changed)
                case .cancelled: XCTAssertTrue(error is CancellationError)
                case .revoked: XCTAssertEqual(error as? SharingFailure, .inactive)
                }
            }
            guard interruption != .revoked else { return }
            if interruption == .cancelled {
                try await sender.sendClipboard(from: a.board)
                _ = try await b.inbox.takeText(original)
            }
            _ = try await a.copy(to: b, sequence: 2)
            _ = try await b.copy(to: a, sequence: 3)
        }
    }

    private func withClipboardStream(
        _ exercise: (SharingSession, SharingSession, RecordingInput, VideoDecoder, () throws -> Void) async throws -> Void
    ) async throws {
        let (host, run, endpoint, client, der) = try await pairedHost(sharing: true)
        defer { host.stop() }
        let input = RecordingInput()
        let desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        try run.authorize(der, desktop, all)
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let decoder = VideoDecoder()
        let termination = LoopbackTermination()
        try await receivePictures(launch, from: host, decoder: decoder, termination: termination) {
            let ticket = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            let remote = try await SharingSession.connect(ticket, grants: all)
            defer { remote.stop() }
            let local = try XCTUnwrap(run.sharing())
            try await exercise(local, remote, input, decoder) { try run.revoke(der) }
            if host.status == .available {
                try await termination.expect()
                XCTAssertTrue(run.pairedCertificates().isEmpty)
                XCTAssertEqual(input.releases, 1)
            }
        }
    }
}
