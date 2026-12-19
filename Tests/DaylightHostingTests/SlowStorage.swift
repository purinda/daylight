import Foundation
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting

/// Hold the real Mac staging file at a chosen operation. Only the storage
/// worker waits. A timeout is a test failure, never a substitute for release.
private final class StoragePause: Sendable {
    enum Stage { case append, flush }
    private let entered = OSAllocatedUnfairLock(initialState: false)
    private let resume = DispatchSemaphore(value: 0)

    func wait() throws {
        entered.withLock { $0 = true }
        guard resume.wait(timeout: .now() + 12) == .success else {
            XCTFail("The file worker was never released")
            throw POSIXError(.ETIMEDOUT)
        }
    }

    func waitUntilBlocked() async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !entered.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        guard entered.withLock({ $0 }) else { throw POSIXError(.ETIMEDOUT) }
    }

    func release() { resume.signal() }
}

private final class SlowStorage: SharedFileSink {
    let target: SharedFileDestination
    let stage: StoragePause.Stage
    let pause: StoragePause

    init(url: URL, size: UInt64, stage: StoragePause.Stage, pause: StoragePause) throws {
        self.target = try SharedFileDestination(url: url, size: size)
        self.stage = stage
        self.pause = pause
    }

    func append(_ bytes: Data, offset: UInt64) throws {
        if stage == .append, offset == 0 { try pause.wait() }
        try target.append(bytes, offset: offset)
    }

    func flush() throws {
        if stage == .flush { try pause.wait() }
        try target.flush()
    }

    func commit() throws { try target.commit() }
    func cancel() { target.cancel() }
}

extension LiveSharingTests {
    func checkSlowStorage(_ host: LoadPeer, _ client: LoadPeer,
                          _ input: RecordingInput, _ decoder: VideoDecoder) async throws {
        let manager = FileManager.default
        for (from, to, stage) in [(host, client, StoragePause.Stage.append), (client, host, .flush)] {
            let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: folder) }
            let source = folder.appendingPathComponent("source.bin")
            let returned = folder.appendingPathComponent("returned.bin")
            let destination = folder.appendingPathComponent("received.bin")
            let data = Data(repeating: 0x31, count: 1024 * 1024 + 127)
            try data.write(to: source)

            let sent = try await from.session.offer(source)
            let receive = try await to.inbox.takeOffer(for: sent, source: source, size: data.count)
            let back = try await to.session.offer(source)
            let opposite = try await from.inbox.takeOffer(for: back, source: source, size: data.count)
            let pause = StoragePause()
            defer { pause.release() }
            try await to.session.accept(receive) { size in
                try SlowStorage(url: destination, size: size, stage: stage, pause: pause)
            }
            try await pause.waitUntilBlocked()
            let before = try XCTUnwrap(decoder.latest?.number)
            _ = try await to.copy(to: from, sequence: 1)
            _ = try await from.copy(to: to, sequence: 2)
            try await from.session.accept(opposite, at: returned)
            try await from.inbox.take(.received(opposite))
            try await to.inbox.take(.sent(back))
            XCTAssertTrue(try Data(contentsOf: returned) == data)
            try await input.exercise()
            let deadline = ContinuousClock.now + .seconds(2)
            while decoder.latest?.number == before, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertGreaterThan(try XCTUnwrap(decoder.latest?.number), before)
            XCTAssertFalse(manager.fileExists(atPath: destination.path))
            pause.release()
            try await to.inbox.take(.received(receive))
            try await from.inbox.take(.sent(sent))
            XCTAssertTrue(try Data(contentsOf: destination) == data)
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path).count, 3)
        }
    }
}
