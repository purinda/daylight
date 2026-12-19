import AppKit
import DaylightClipboard
import XCTest
@testable import Daylight
@testable import DaylightHosting
@testable import DaylightPairing

/// Run the delegate's quit decision without sending a quit event to macOS.
/// Keep a private staging file alive until the test releases its worker.
extension LoopbackStreamTests {
    func testQuitDuringReservationWaitsForTheStagingFile() async throws {
        try await checkQuit(during: .reservation)
    }

    func testQuitAfterSharingClosedWaitsForTheInterruptedWrite() async throws {
        try await checkQuit(during: .append)
    }

    func testQuitAfterRestartWaitsForThePreviousHostsFlush() async throws {
        try await checkQuit(during: .flush)
    }

    private func checkQuit(during stage: StoragePause.Stage) async throws {
        let delegate = DaylightDelegate()
        let embedded = try XCTUnwrap(delegate.host)
        let (host, run, endpoint, client, peer) = try await pairedHost(sharing: true, using: embedded)
        defer { host.stop() }
        let input = RecordingInput()
        let desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
        try run.authorize(peer, desktop, [.receiveText, .receiveFiles])
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let termination = LoopbackTermination()
        try await receivePictures(launch, from: host, termination: termination) {
            let ticket = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            let remote = try await SharingSession.connect(ticket, grants: [.sendText, .sendFiles])
            defer { remote.stop() }
            let local = try XCTUnwrap(run.sharing())
            let inbox = SharingInbox(local)
            let origin = NSPasteboard.withUniqueName(), target = NSPasteboard.withUniqueName()
            defer { origin.releaseGlobally(); target.releaseGlobally() }
            let sourceBoard = SharingPasteboard(origin), targetBoard = SharingPasteboard(target)
            let text = "Unapplied copy"
            _ = try sourceBoard.write(text, ifUnchanged: sourceBoard.changeCount)
            try await remote.sendClipboard(from: sourceBoard)
            let delivery = try await inbox.takeText(text)
            let before = targetBoard.changeCount

            let manager = FileManager.default
            let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: folder) }
            let source = folder.appendingPathComponent("source.bin")
            let destination = folder.appendingPathComponent("received.bin")
            let bytes = Data(repeating: 0x51, count: 524_289)
            try bytes.write(to: source)
            let outgoing = try await remote.offer(source)
            let incoming = try await inbox.takeOffer(for: outgoing, source: source, size: bytes.count)
            let pause = StoragePause()
            defer { pause.release() }
            let accepting = Task {
                try await local.accept(incoming) { size in
                    try SlowStorage(url: destination, size: size, stage: stage, pause: pause)
                }
            }
            try await pause.waitUntilBlocked()
            try await input.exercise()
            switch stage {
            case .reservation: break
            case .append:
                local.stop()
                XCTAssertNil(run.sharing())
            case .flush:
                host.stop()
                _ = try await host.startLoopback(name: "Restarted", streaming: true)
                XCTAssertEqual(host.status, .available)
            }
            XCTAssertFalse(delegate.session.busy)
            let finished = XCTestExpectation(description: "Quit after private staging removal")
            var replyCount = 0
            let decision = delegate.prepareToTerminate {
                replyCount += 1
                XCTAssertEqual(try? manager.contentsOfDirectory(atPath: folder.path), [source.lastPathComponent])
                finished.fulfill()
            }
            XCTAssertEqual(decision, .terminateLater)
            XCTAssertEqual(host.status, .stopped)
            XCTAssertEqual(input.releases, 1)
            XCTAssertNil(run.sharing())
            XCTAssertTrue(local.permissions.isEmpty)
            XCTAssertThrowsError(try local.applyClipboard(delivery, to: targetBoard, ifUnchanged: before))
            XCTAssertEqual(before, targetBoard.changeCount)
            try await termination.expect()
            XCTAssertEqual(replyCount, 0)
            let pending = try manager.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(pending.filter { $0.hasSuffix(".partial") }.count, 1)
            XCTAssertFalse(manager.fileExists(atPath: destination.path))

            pause.release()
            if stage == .reservation {
                do {
                    try await accepting.value
                    XCTFail("Accepted an offer after quit")
                } catch let error as SharingFailure { XCTAssertEqual(error, .inactive) }
            } else { try await accepting.value }
            if decision == .terminateLater {
                await fulfillment(of: [finished], timeout: 3)
                XCTAssertEqual(replyCount, 1)
            }
            XCTAssertEqual(delegate.prepareToTerminate { XCTFail("Unexpected deferred reply") }, .terminateNow)
            XCTAssertTrue(try Data(contentsOf: source) == bytes)
        }
    }
}
