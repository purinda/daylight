import AppKit
import DaylightClipboard
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

extension LoopbackStreamTests {
    func testResumeReusesBothFileDestinationsWhilePriorFlushesAreBlocked() async throws {
        let (host, run, endpoint, client, peer) = try await pairedHost(sharing: true)
        defer { host.stop() }
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let received = folder.appendingPathComponent("received")
        try manager.createDirectory(at: received, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let targets = ["controller.bin", "host.bin"].map { received.appendingPathComponent($0) }
        let pauses = [StoragePause(), StoragePause()]
        defer { for pause in pauses { pause.release() } }
        let origin = NSPasteboard.withUniqueName(), target = NSPasteboard.withUniqueName()
        defer { origin.releaseGlobally(); target.releaseGlobally() }
        let inputs = [RecordingInput(), RecordingInput()]
        func launch(_ input: RecordingInput) async throws -> StreamLaunch {
            let desktop = HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open)
            try run.authorize(peer, desktop, all)
            return try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                  height: 720, fps: 60, bitrateKbps: 15_000)
        }
        var current = try await launch(inputs[0])
        var prior: [FileTransferID] = []
        for pass in 0...1 {
            let termination = LoopbackTermination()
            let sources = folder.appendingPathComponent("sources-\(pass)")
            try manager.createDirectory(at: sources, withIntermediateDirectories: false)
            let contents = targets.indices.map { Data(repeating: UInt8(1 + pass * 2 + $0), count: 524_289) }
            try await receivePictures(current, from: host, termination: termination) {
                let ticket = try await client.sharingInvitation(for: XCTUnwrap(current.sharingRequest))
                let remote = try await SharingSession.connect(ticket, grants: all)
                defer { remote.stop() }
                let local = try XCTUnwrap(run.sharing())
                let a = SharingPeer(session: local, inbox: SharingInbox(local), board: SharingPasteboard(origin))
                let b = SharingPeer(session: remote, inbox: SharingInbox(remote), board: SharingPasteboard(target))
                for (index, pair) in [(a, b), (b, a)].enumerated() {
                    let (from, to) = pair
                    let destination = targets[index]
                    let source = sources.appendingPathComponent(destination.lastPathComponent)
                    try contents[index].write(to: source)
                    let outgoing = try await from.session.offer(source)
                    let incoming = try await to.inbox.takeOffer(for: outgoing, source: source, size: contents[index].count)
                    if pass == 0 {
                        prior.append(incoming)
                        try await to.session.accept(incoming) { size in
                            try SlowStorage(url: destination, size: size, stage: .flush, pause: pauses[index])
                        }
                    } else {
                        // Same controller, destination, name, length and wire sequence.
                        XCTAssertEqual(incoming.sequence, prior[index].sequence)
                        XCTAssertNotEqual(incoming, prior[index])
                        XCTAssertThrowsError(try to.session.cancel(prior[index]))
                        try await to.session.accept(incoming, at: destination)
                        try await to.inbox.take(.received(incoming))
                        try await from.inbox.take(.sent(outgoing))
                        XCTAssertTrue(try Data(contentsOf: destination) == contents[index])
                    }
                }
                if pass == 0 {
                    for pause in pauses { try await pause.waitUntilBlocked() }
                    XCTAssertTrue(targets.allSatisfy { !manager.fileExists(atPath: $0.path) })
                }
                try await inputs[pass].exercise()
                _ = try await a.copy(to: b, sequence: 1 + pass * 2)
                _ = try await b.copy(to: a, sequence: 2 + pass * 2)
                let entries = try manager.contentsOfDirectory(atPath: received.path)
                XCTAssertEqual(entries.filter { $0.hasSuffix(".partial") }.count, 2)
                if pass == 0 {
                    current = try await launch(inputs[1])
                    try await termination.expect()
                    XCTAssertEqual(inputs[0].releases, 1)
                    XCTAssertTrue(local.permissions.isEmpty)
                    XCTAssertNil(run.sharing())
                } else {
                    // Leave one destination vacant. A stale publication there
                    // would succeed even with exclusive rename protection.
                    let moved = received.appendingPathComponent("moved.bin")
                    try manager.moveItem(at: targets[0], to: moved)
                    for pause in pauses { pause.release() }
                    let limit = ContinuousClock.now + .seconds(3)
                    while try manager.contentsOfDirectory(atPath: received.path).count > 2,
                          ContinuousClock.now < limit {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    XCTAssertEqual(try manager.contentsOfDirectory(atPath: received.path).sorted(),
                                   [targets[1].lastPathComponent, moved.lastPathComponent])
                    XCTAssertTrue(try Data(contentsOf: moved) == contents[0])
                    XCTAssertTrue(try Data(contentsOf: targets[1]) == contents[1])
                    XCTAssertTrue(run.sharing() === local)
                    XCTAssertFalse(termination.received)
                    _ = try await a.copy(to: b, sequence: 5)
                    _ = try await b.copy(to: a, sequence: 6)
                }
            }
        }
        try await expectDisconnect(host)
        XCTAssertEqual(inputs.map(\.releases), [1, 1])
    }
}
