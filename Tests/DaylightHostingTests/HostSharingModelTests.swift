import AppKit
import SwiftUI
import XCTest
@testable import DaylightClipboard
@testable import DaylightHosting

/// Both ends use the real Rust protocol on the same serial queue. No ports,
/// file pickers or general pasteboard are involved.
private final class LocalChannel: SharingChannel, @unchecked Sendable {
    let queue: DispatchQueue
    weak var peer: LocalChannel?
    private var frames: [Data] = []
    private var reader: ((Data?) -> Void)?
    private(set) var isReady = true

    init(_ queue: DispatchQueue) { self.queue = queue }

    func send(_ frame: Data, completion: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            guard let peer = self?.peer, peer.isReady else { return completion(false) }
            peer.frames.append(frame)
            peer.deliver()
            completion(true)
        }
    }

    func receive(_ completion: @escaping (Data?) -> Void) {
        reader = completion
        deliver()
    }

    private func deliver() {
        guard let reader, !frames.isEmpty else { return }
        self.reader = nil
        reader(frames.removeFirst())
    }

    func stop() {
        reader = nil
        isReady = false
    }
}

@MainActor
final class HostSharingModelTests: XCTestCase {
    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func exercise(_ permissions: SharingPermissions, board shared: NSPasteboard? = nil,
                          provider: SharingPasteboard.ReadString? = nil,
                          destination: SharingDestinationHint? = nil,
                          _ test: (HostSharingModel, SharingSession, NSPasteboard, SharingPeer, URL) async throws -> Void) async throws {
        let queue = DispatchQueue(label: "test.daylight.sharing.controls")
        let a = LocalChannel(queue), b = LocalChannel(queue)
        a.peer = b
        b.peer = a
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        let local = SharingSession(queue: queue, pipe: a, engine: try .init(local: permissions, remote: all.rawValue),
                                   destination: destination)
        let remote = SharingSession(queue: queue, pipe: b, engine: try .init(local: all, remote: permissions.rawValue))
        let first = shared ?? NSPasteboard.withUniqueName(), second = NSPasteboard.withUniqueName()
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let board = provider.map { SharingPasteboard(first, readString: $0) } ?? SharingPasteboard(first)
        let model = HostSharingModel(board: board, downloads: root)
        defer {
            model.detach()
            local.stop()
            remote.stop()
            try? FileManager.default.removeItem(at: root)
            if shared == nil { first.releaseGlobally() }
            second.releaseGlobally()
        }
        queue.sync { local.listen(); remote.listen() }
        model.attach(local)
        XCTAssertEqual(model.permissions, permissions)
        try await test(model, local, first, SharingPeer(session: remote, inbox: SharingInbox(remote),
                                                       board: SharingPasteboard(second)), root)
    }

    func testOnlyNewLocalCopiesSyncAndReceivedChangesAreNotReflected() async throws {
        try await exercise([.sendText, .receiveText]) { model, local, privateBoard, peer, _ in
            let board = SharingPasteboard(privateBoard)
            model.detach()
            let count = try board.write("café", ifUnchanged: board.changeCount)
            do {
                try await local.sendClipboard(from: board, matching: (count, "cafe\u{301}"))
                XCTFail("Equivalent Unicode must not satisfy byte-exact matching")
            } catch { XCTAssertEqual(error as? SharingFailure, .denied) }
            _ = try board.write("Already on the clipboard", ifUnchanged: count)
            model.attach(local)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertNil(model.notice)
            _ = try board.write("New copy", ifUnchanged: board.changeCount)
            _ = try await peer.inbox.takeText("New copy")
            try await waitUntil { model.notice == .textSent }

            let text = "Meeting at 8 🌄"
            _ = try peer.board.write(text, ifUnchanged: peer.board.changeCount)
            try await peer.session.sendClipboard(from: peer.board)
            try await waitUntil { model.notice == .textCopied }
            try await board.expectText(text)
            XCTAssertTrue(board.isRemoteCopy)
            await local.expectClipboardFailure(from: board, SharingFailure.denied)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(model.notice, .textCopied)
            _ = try board.write(text, ifUnchanged: board.changeCount)
            _ = try await peer.inbox.takeText(text)
            try await waitUntil { model.notice == .textSent }
            _ = try board.write("Final", ifUnchanged: board.changeCount)
            _ = try await peer.inbox.takeText("Final")
        }
    }

    func testConcurrentSessionsDoNotForwardOnePeersTextToAnother() async throws {
        try await exercise([.receiveText]) { first, _, pasteboard, origin, _ in
            try await self.exercise([.sendText], board: pasteboard) { second, _, _, other, _ in
                _ = try origin.board.write("Stay on this Mac", ifUnchanged: origin.board.changeCount)
                try await origin.session.sendClipboard(from: origin.board)
                try await self.waitUntil { first.notice == .textCopied }
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertNil(second.notice)
                let local = SharingPasteboard(pasteboard)
                _ = try local.write("Explicit local copy", ifUnchanged: local.changeCount)
                _ = try await other.inbox.takeText("Explicit local copy")
            }
        }
    }

    func testDisabledDirectionsAndSensitiveClipboardStayUnavailable() async throws {
        try await exercise([.sendText, .receiveFiles]) { model, _, board, peer, _ in
            XCTAssertFalse(model.canSendFile)
            board.declareTypes([.string, .init("org.nspasteboard.ConcealedType")], owner: nil)
            board.setString("protected", forType: .string)
            try await waitUntil { model.notice == .error("Protected text skipped.") }
            board.clearContents()
            board.setString(String(repeating: "é", count: 16_385), forType: .string)
            try await waitUntil { model.notice == .error("Text over 32 KiB skipped.") }
            board.clearContents()
            board.setString("Allowed", forType: .string)
            _ = try await peer.inbox.takeText("Allowed")
        }
    }

    func testDetachAndSessionEndRetireObserversAndOldPermissions() async throws {
        try await exercise([.receiveText]) { model, local, first, peer, _ in
            let board = SharingPasteboard(first)
            @MainActor func send(_ text: String) async throws {
                _ = try peer.board.write(text, ifUnchanged: peer.board.changeCount)
                try await peer.session.sendClipboard(from: peer.board)
            }
            try await send("First")
            try await waitUntil { model.notice == .textCopied }
            _ = try board.write("Local", ifUnchanged: board.changeCount)
            model.detach()
            XCTAssertNil(model.notice)
            XCTAssertTrue(model.permissions.isEmpty)
            XCTAssertEqual(local.permissions, [.receiveText])
            try await send("Second")
            try await Task.sleep(for: .milliseconds(120))
            try await board.expectText("Local")
            model.attach(local)
            try await send("Third")
            try await waitUntil { model.notice == .textCopied }
            try await board.expectText("Third")
            local.stop()
            try await waitUntil { model.permissions.isEmpty && model.notice == nil }
        }
    }

    func testDetachCancelsPromisedTextAndReattachingSkipsIt() async throws {
        let pause = StoragePause()
        defer { pause.release() }
        try await exercise([.sendText], provider: { board in
            let text = board.string(forType: .string)
            if text == "Waiting for owner" { try pause.wait() }
            return text
        }) { model, session, pasteboard, peer, _ in
            let board = SharingPasteboard(pasteboard)
            _ = try board.write("Waiting for owner", ifUnchanged: board.changeCount)
            try await pause.waitUntilBlocked()
            model.detach()
            model.attach(session)
            pause.release()
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertNil(model.notice)
            _ = try board.write("After reattaching", ifUnchanged: board.changeCount)
            _ = try await peer.inbox.takeText("After reattaching")
        }
    }

    func testBidirectionalFilesKeepBothNamesAndWaitForBothReceipts() async throws {
        let hint = SharingDestinationHint()
        try await exercise([.sendFiles, .receiveFiles], destination: hint) { model, local, _, peer, folder in
            let source = folder.appending(component: "Trail guide.pdf")
            let bytes = Data(repeating: 0x4e, count: 1_048_577)
            try bytes.write(to: source)
            let prepared = try await local.prepareOffer(source)
            XCTAssertThrowsError(try peer.session.offer(prepared))
            let saved = folder.appending(path: "Daylight/Trail guide.pdf")
            try FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: false,
                                                   attributes: [.posixPermissions: 0o700])
            try Data([42]).write(to: saved)
            let sent = try await peer.session.offer(source)
            model.sendFile(source)
            try await waitUntil { model.outgoing != nil }
            let outgoing = try XCTUnwrap(model.outgoing)
            let incoming = try await peer.inbox.takeOffer(for: outgoing.id, source: source, size: bytes.count)
            XCTAssertEqual(outgoing.state, .active)
            XCTAssertFalse(model.canSendFile)

            let received = folder.appending(component: "peer.bin")
            let pause = StoragePause()
            var held = true
            defer { if held { pause.release() } }
            try await peer.session.accept(incoming) { size in
                try SlowStorage(url: received, size: size, stage: .flush, pause: pause)
            }
            try await pause.waitUntilBlocked()
            hint.record(.iPhoneReceived)
            XCTAssertGreaterThan(model.progress(for: outgoing), 0)
            XCTAssertEqual(model.outgoing?.state, .active)
            XCTAssertEqual(model.outgoing?.sentDestinations, [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: received.path))
            held = false
            pause.release()
            try await peer.inbox.take(.sent(sent))
            try await peer.inbox.take(.received(incoming))
            try await waitUntil { model.incoming?.state == .saved && model.outgoing?.state == .sent }
            XCTAssertEqual(model.outgoing?.sentDestinations, [.iPhoneReceived])
            XCTAssertEqual(model.incoming?.sentDestinations, [])
            XCTAssertEqual(model.incoming?.displayName, "Trail guide 2.pdf")
            XCTAssertTrue(try Data(contentsOf: folder.appending(path: "Daylight/Trail guide 2.pdf")) == bytes)
            XCTAssertEqual(try Data(contentsOf: saved), Data([42]))
            XCTAssertTrue(try Data(contentsOf: received) == bytes)
            let compact = HostSharingControls(model: model, deviceName: "Orchid")
                .frame(width: 476)
                .background(Color(nsColor: .textBackgroundColor))
            try renderHostView(compact, named: "09-transfers-saved", width: 476, maxHeight: 265)
            model.dismissTransfer(outgoing.id)
            XCTAssertNil(model.outgoing)
            XCTAssertEqual(model.incoming?.state, .saved)
            XCTAssertTrue(model.canSendFile)
            let another = try local.offer(prepared)
            let offer = try await peer.inbox.takeOffer(for: another, source: source, size: bytes.count)
            try peer.session.decline(offer)
            try await waitUntil { local.transferredBytes(for: another) == nil }
            XCTAssertThrowsError(try local.offer(prepared))
        }
    }

    func testOnlyConfirmedSendsShowTheReceivingFolderIncludingLegacyFallback() async throws {
        let phone = "Files › Browse › On My iPhone › Daylight › Received"
        let pad = "Files › Browse › On My iPad › Daylight › Received"
        let mac = "Finder › Downloads › Daylight"
        let cases: [(SharingDestination?, String, [String])] = [
            (.iPhoneReceived, "iphone", [phone]), (.iPadReceived, "ipad", [pad]),
            (.macDownloads, "mac", [mac]), (nil, "legacy", [phone, pad, mac])
        ]
        for (destination, name, paths) in cases {
            let hint = destination.map { SharingDestinationHint($0) }
            try await exercise([.sendFiles], destination: hint) { model, _, _, peer, folder in
                let source = folder.appending(component: "Invoice 2041.pdf")
                try Data([42]).write(to: source)
                model.sendFile(source)
                try await waitUntil { model.outgoing != nil }
                let offer = try await peer.inbox.takeOffer(for: XCTUnwrap(model.outgoing).id, source: source, size: 1)
                let saved = folder.appending(component: "peer.pdf")
                try await peer.session.accept(offer) { try SharedFileDestination(url: saved, size: $0) }
                try await waitUntil { model.outgoing?.state == .sent }
                let file = try XCTUnwrap(model.outgoing)
                XCTAssertEqual(file.sentDestinations.map(\.folderPath), paths)
                let panel = HostSharingControls(model: model, deviceName: "Device 8EDF4A61")
                    .frame(width: 472).padding(16).background(Color(nsColor: .windowBackgroundColor))
                try renderHostView(panel, named: "sent-\(name)", width: 504, maxHeight: 275)
                let compact = SharingTransferRow(model: model, file: file, deviceName: "Studio Mac")
                    .frame(width: 326).background(Color(nsColor: .windowBackgroundColor))
                try renderHostView(compact, named: "sent-\(name)-compact", width: 326, maxHeight: 200)
                model.dismissTransfer(file.id)
                XCTAssertNil(model.outgoing)
            }
        }
    }

    func testCancellationAndDeclineAreScopedToOneFileDirection() async throws {
        try await exercise([.sendFiles, .receiveFiles]) { model, _, _, peer, folder in
            let source = folder.appending(component: "item")
            try Data([1, 2, 3]).write(to: source)
            model.sendFile(source)
            try await waitUntil { model.outgoing != nil }
            let outgoing = try XCTUnwrap(model.outgoing)
            let remote = try await peer.inbox.takeOffer(for: outgoing.id, source: source, size: 3)
            let unsafe = folder.appending(component: ".hidden")
            try Data([9]).write(to: unsafe)
            let other = try await peer.session.offer(unsafe)
            try await peer.inbox.take(.declined(other))
            XCTAssertEqual(model.incoming?.state, .declined)
            XCTAssertEqual(model.outgoing?.state, .active)
            model.cancel(outgoing.id)
            try await peer.inbox.take(.cancelled(remote))
            try await waitUntil { model.outgoing?.state == .cancelled }
            XCTAssertEqual(model.outgoing?.sentDestinations, [])

            let next = try await peer.session.prepareOffer(source)
            let withdrawn = try peer.session.offer(next)
            try peer.session.cancel(withdrawn)
            try await waitUntil { model.incoming?.state == .cancelled }
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "Daylight/item").path))
        }
    }

    func testUnavailableInboxDeclinesWithoutWritingAndNextOfferCanRecover() async throws {
        try await exercise([.receiveFiles]) { model, _, _, peer, folder in
            let source = folder.appending(component: "data.txt")
            let contents = Data([1, 2, 3])
            try contents.write(to: source)
            let inbox = folder.appending(component: "Daylight")
            let manager = FileManager.default
            try manager.createSymbolicLink(at: inbox, withDestinationURL: folder)
            let first = try await peer.session.offer(source)
            try await peer.inbox.take(.declined(first))
            try await waitUntil { model.incoming?.state == .declined }
            guard case .error = model.notice else { return XCTFail("Missing save failure") }
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path).sorted(), ["Daylight", "data.txt"])
            try manager.removeItem(at: inbox)
            let second = try await peer.session.offer(source)
            try await peer.inbox.take(.sent(second))
            try await waitUntil { model.incoming?.state == .saved }
            XCTAssertNil(model.notice)
            XCTAssertEqual(try Data(contentsOf: inbox.appending(component: "data.txt")), contents)
        }
    }

    func testSharingControlsFitNativeHostAndCompactFileRows() async throws {
        try await exercise([.sendText, .receiveText, .sendFiles, .receiveFiles]) { model, _, _, peer, folder in
            let controls = HostSharingControls(model: model, deviceName: "Orchid")
                .frame(width: 636)
                .background(Color(nsColor: .textBackgroundColor))
            try renderHostView(controls, named: "08-sharing-controls", width: 636, maxHeight: 160)
            let source = folder.appending(component: "Trail guide.pdf")
            try Data([7]).write(to: source)
            model.sendFile(source)
            try await waitUntil { model.outgoing != nil }
            let outgoing = try XCTUnwrap(model.outgoing)
            let offer = try await peer.inbox.takeOffer(for: outgoing.id, source: source, size: 1)
            let row = SharingTransferRow(model: model, file: outgoing, deviceName: "Orchid")
                .frame(width: 326)
                .background(Color(nsColor: .textBackgroundColor))
            try renderHostView(row, named: "09-sending", width: 326, maxHeight: 90)
            try peer.session.decline(offer)
            try await waitUntil { model.outgoing?.state == .declined }
            XCTAssertEqual(model.outgoing?.sentDestinations, [])
        }
    }
}
