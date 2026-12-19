import AppKit
import DaylightClipboard
import SwiftUI
import XCTest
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

    private func exercise(_ permissions: SharingPermissions,
                          _ test: (HostSharingModel, SharingSession, NSPasteboard, SharingPeer) async throws -> Void) async throws {
        let queue = DispatchQueue(label: "test.daylight.sharing.controls")
        let a = LocalChannel(queue), b = LocalChannel(queue)
        a.peer = b
        b.peer = a
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        let local = SharingSession(queue: queue, pipe: a, engine: try .init(local: permissions, remote: all.rawValue))
        let remote = SharingSession(queue: queue, pipe: b, engine: try .init(local: all, remote: permissions.rawValue))
        let first = NSPasteboard.withUniqueName(), second = NSPasteboard.withUniqueName()
        let model = HostSharingModel(board: SharingPasteboard(first))
        defer {
            model.detach()
            local.stop()
            remote.stop()
            first.releaseGlobally()
            second.releaseGlobally()
        }
        queue.sync { local.listen(); remote.listen() }
        model.attach(local)
        XCTAssertEqual(model.permissions, permissions)
        try await test(model, local, first, SharingPeer(session: remote, inbox: SharingInbox(remote),
                                                       board: SharingPasteboard(second)))
    }

    func testApprovalIsForExactTextOnlyAndNeverReflectsAReceivedCopy() async throws {
        try await exercise([.sendText, .receiveText]) { model, local, privateBoard, peer in
            let board = SharingPasteboard(privateBoard)
            let count = try board.write("café", ifUnchanged: board.changeCount)
            do {
                try await local.sendClipboard(from: board, matching: (count, "cafe\u{301}"))
                XCTFail("Equivalent Unicode with different bytes must require a new preview")
            } catch { XCTAssertEqual(error as? SharingFailure, .denied) }
            model.previewText()
            try await waitUntil { model.prompt != nil }
            let stale = try XCTUnwrap(model.prompt)
            _ = try board.write("Changed", ifUnchanged: count)
            model.approve(stale)
            try await waitUntil { !model.usingClipboard }
            guard case .error = model.notice else { return XCTFail("A changed preview was accepted") }
            model.previewText()
            try await waitUntil { model.prompt != nil }
            model.approve(stale)
            model.approve(try XCTUnwrap(model.prompt))
            _ = try await peer.inbox.takeText("Changed")
            try await waitUntil { model.notice == .textSent }

            _ = try peer.board.write("Meeting at 8 🌄", ifUnchanged: peer.board.changeCount)
            try await peer.session.sendClipboard(from: peer.board)
            try await waitUntil { model.prompt != nil }
            try await board.expectText("Changed")
            model.approve(try XCTUnwrap(model.prompt))
            XCTAssertEqual(model.notice, .textCopied)
            try await board.expectText("Meeting at 8 🌄")
            model.previewText()
            try await waitUntil { model.prompt != nil }
            model.approve(try XCTUnwrap(model.prompt))
            try await waitUntil { !model.usingClipboard }
            guard case .error = model.notice else { return XCTFail("A remote copy was reflected") }
        }
    }

    func testDisabledDirectionsAndSensitiveClipboardStayUnavailable() async throws {
        try await exercise([.sendText, .receiveFiles]) { model, _, board, _ in
            model.chooseFile()
            XCTAssertNil(model.prompt)
            board.declareTypes([.string, .init("org.nspasteboard.ConcealedType")], owner: nil)
            board.setString("protected", forType: .string)
            model.previewText()
            try await waitUntil { !model.usingClipboard }
            XCTAssertNil(model.prompt)
            guard case .error = model.notice else { return XCTFail("Protected text was exposed") }
        }
    }

    func testLocalChangeDetachAndSessionEndRetireOldApprovals() async throws {
        try await exercise([.receiveText]) { model, local, first, peer in
            let board = SharingPasteboard(first)
            @MainActor func send(_ text: String) async throws {
                _ = try peer.board.write(text, ifUnchanged: peer.board.changeCount)
                try await peer.session.sendClipboard(from: peer.board)
                try await waitUntil { model.prompt != nil }
            }
            try await send("First")
            _ = try board.write("Local", ifUnchanged: board.changeCount)
            model.approve(try XCTUnwrap(model.prompt))
            try await board.expectText("Local")
            try await send("Second")
            let stale = try XCTUnwrap(model.prompt)
            model.detach()
            XCTAssertNil(model.prompt)
            XCTAssertTrue(model.permissions.isEmpty)
            XCTAssertEqual(local.permissions, [.receiveText])
            model.attach(local)
            try await send("Third")
            model.approve(stale)
            try await board.expectText("Local")
            local.stop()
            try await waitUntil { model.prompt == nil && model.permissions.isEmpty }
        }
    }

    func testBidirectionalFilesRetryCollisionAndWaitForBothReceipts() async throws {
        try await exercise([.sendFiles, .receiveFiles]) { model, local, _, peer in
            let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
            let downloads = folder.appending(component: "Downloads")
            try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let source = folder.appending(component: "Trail guide.pdf")
            let target = downloads.appending(component: source.lastPathComponent)
            let bytes = Data(repeating: 0x4e, count: 1_048_577)
            try bytes.write(to: source)
            model.chooseFile()
            let request = try XCTUnwrap(model.prompt)
            let file = try await model.prepareFile(source, for: request)
            XCTAssertThrowsError(try peer.session.offer(file))
            let sent = try await peer.session.offer(source)
            model.approve(request, file: file)
            let outgoing = try XCTUnwrap(model.outgoing)
            let incoming = try await peer.inbox.takeOffer(for: outgoing.id, source: source, size: bytes.count)
            try await waitUntil { model.prompt != nil }
            let offer = try XCTUnwrap(model.prompt)
            model.approve(offer, folder: folder)
            try await waitUntil {
                if case .chooseFolder = model.incoming?.state { return true }
                return false
            }
            XCTAssertTrue(try Data(contentsOf: source) == bytes)
            XCTAssertEqual(outgoing.state, .active)
            let compact = HostSharingControls(model: model, deviceName: "Orchid")
                .frame(width: 476)
                .background(Color(nsColor: .textBackgroundColor))
            try render(compact, named: "09-transfer-retry", width: 476, maxHeight: 265)
            model.chooseFolder(for: try XCTUnwrap(model.incoming).id)
            model.approve(try XCTUnwrap(model.prompt), folder: downloads)
            let received = folder.appending(component: "peer.bin")
            let pause = StoragePause()
            var held = true
            defer { if held { pause.release() } }
            try await peer.session.accept(incoming) { size in
                try SlowStorage(url: received, size: size, stage: .flush, pause: pause)
            }
            try await pause.waitUntilBlocked()
            XCTAssertGreaterThan(model.progress(for: outgoing), 0)
            XCTAssertEqual(model.outgoing?.state, .active)
            XCTAssertFalse(FileManager.default.fileExists(atPath: received.path))
            held = false
            pause.release()
            try await peer.inbox.take(.sent(sent))
            try await peer.inbox.take(.received(incoming))
            try await waitUntil { model.incoming?.state == .saved && model.outgoing?.state == .sent }
            XCTAssertTrue(try Data(contentsOf: target) == bytes)
            XCTAssertTrue(try Data(contentsOf: received) == bytes)
            XCTAssertThrowsError(try local.offer(file))
            model.dismissTransfer(outgoing.id)
            XCTAssertNil(model.outgoing)
            XCTAssertEqual(model.incoming?.state, .saved)
        }
    }

    func testCancellationAndDeclineAreScopedToOneFileDirection() async throws {
        try await exercise([.sendFiles, .receiveFiles]) { model, _, _, peer in
            let source = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
            try Data([1, 2, 3]).write(to: source)
            defer { try? FileManager.default.removeItem(at: source) }
            model.chooseFile()
            let request = try XCTUnwrap(model.prompt)
            let file = try await model.prepareFile(source, for: request)
            model.approve(request, file: file)
            let outgoing = try XCTUnwrap(model.outgoing)
            let remote = try await peer.inbox.takeOffer(for: outgoing.id, source: source, size: 3)
            let other = try await peer.session.offer(source)
            try await waitUntil { model.prompt != nil }
            model.cancel(outgoing.id)
            try await peer.inbox.take(.cancelled(remote))
            try await waitUntil { model.outgoing?.state == .cancelled }
            model.dismiss(try XCTUnwrap(model.prompt))
            try await peer.inbox.take(.declined(other))
            XCTAssertNil(model.prompt)

            let withdrawn = try await peer.session.offer(source)
            try await waitUntil { model.prompt != nil }
            try peer.session.cancel(withdrawn)
            try await waitUntil { model.prompt == nil && model.incoming?.state == .cancelled }
        }
    }

    private func render(_ view: some View, named name: String, width: CGFloat, maxHeight: CGFloat) throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            let content = view.environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: content)
            let bounds = NSRect(origin: .zero, size: host.fittingSize)
            XCTAssertEqual(bounds.width, width, accuracy: 1)
            XCTAssertLessThanOrEqual(bounds.height, maxHeight)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            defer { window.contentView = nil }
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            host.frame = bounds
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: bounds))
            host.cacheDisplay(in: bounds, to: image)
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(image.colorAt(x: 4, y: 4)?.alphaComponent, 1)
            if let path = ProcessInfo.processInfo.environment["DAYLIGHT_HOST_RENDERS"] {
                let output = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                let filename = name + (dark ? "-dark.png" : ".png")
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try png.write(to: output.appending(component: filename))
            }
        }
    }

    func testSharingControlsAndConfirmationsFitOpaqueNativeSheets() async throws {
        try await exercise([.sendText, .receiveText, .sendFiles, .receiveFiles]) { model, _, first, peer in
            let controls = HostSharingControls(model: model, deviceName: "Orchid")
                .frame(width: 636)
                .background(Color(nsColor: .textBackgroundColor))
            try render(controls, named: "08-sharing-controls", width: 636, maxHeight: 160)

            @MainActor func checkPrompt(_ name: String) async throws {
                try await waitUntil { model.prompt != nil }
                let prompt = try XCTUnwrap(model.prompt)
                let sheet = HostSharingSheet(model: model, deviceName: "Orchid", prompt: prompt)
                try render(sheet, named: name, width: 446, maxHeight: 380)
                model.dismiss(prompt)
            }

            let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let source = folder.appending(component: "Trail guide.pdf")
            try Data().write(to: source)
            let file = try FileHandle(forWritingTo: source)
            try file.truncate(atOffset: 18_400_000)
            try file.close()
            let sent = try await peer.session.offer(source)
            try await checkPrompt("09-receive-file")
            try await peer.inbox.take(.declined(sent))

            model.chooseFile()
            try await checkPrompt("09-send-file")
            let board = SharingPasteboard(first)
            _ = try board.write("Lake walk · Saturday morning", ifUnchanged: board.changeCount)
            model.previewText()
            try await checkPrompt("09-send-text")
            _ = try peer.board.write("Meet at the trailhead at 8 am.", ifUnchanged: peer.board.changeCount)
            try await peer.session.sendClipboard(from: peer.board)
            try await checkPrompt("09-copy-text")
        }
    }
}
