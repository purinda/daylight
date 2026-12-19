import Foundation
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting

/// Hold the real Mac staging file at a chosen operation. Only the storage
/// worker waits. A timeout is a test failure, never a substitute for release.
final class StoragePause: Sendable {
    enum Stage { case reservation, append, flush }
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

final class SlowStorage: SharedFileSink {
    let target: SharedFileDestination
    let stage: StoragePause.Stage
    let pause: StoragePause

    init(url: URL, size: UInt64, stage: StoragePause.Stage, pause: StoragePause) throws {
        self.target = try SharedFileDestination(url: url, size: size)
        self.stage = stage
        self.pause = pause
        if stage == .reservation { try pause.wait() }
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
    func checkReplacement(_ sender: SharingPeer, _ receiver: SharingPeer, during stage: StoragePause.Stage) async throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let source = folder.appendingPathComponent("original.bin")
        let replacement = folder.appendingPathComponent("replacement.bin")
        let target = folder.appendingPathComponent("target.bin")
        let old = Data(repeating: 0x11, count: 1024 * 1024 + 17)
        let new = Data(repeating: 0x22, count: old.count)
        try old.write(to: source)
        try new.write(to: replacement)
        let sent = try await sender.session.offer(source)
        let incoming = try await receiver.inbox.takeOffer(for: sent, source: source, size: old.count)
        let pause = StoragePause()
        defer { pause.release() }
        let first = Task {
            try await receiver.session.accept(incoming) { size in
                try SlowStorage(url: target, size: size, stage: stage, pause: pause)
            }
        }
        try await pause.waitUntilBlocked()
        if stage == .flush { try sender.session.cancel(sent) }
        else { try receiver.session.cancel(incoming) }
        try await sender.inbox.take(.cancelled(sent))
        // The same destination can be selected again while its previous
        // staging file is busy. The new offer must keep its own identity.
        let fresh = try await sender.session.offer(replacement)
        let next = try await receiver.inbox.takeOffer(for: fresh, source: replacement, size: new.count)
        XCTAssertNotEqual(incoming, next)
        let second = Task { try await receiver.session.accept(next, at: target) }
        _ = try await sender.copy(to: receiver, sequence: 1)
        _ = try await receiver.copy(to: sender, sequence: 2)
        try await receiver.transfer(Data([3, 4, 5]), to: sender)
        XCTAssertFalse(manager.fileExists(atPath: target.path))
        pause.release()
        if stage == .reservation {
            do {
                try await first.value
                XCTFail("Accepted a cancelled reservation")
            } catch { XCTAssertEqual(error as? SharingFailure, .inactive) }
        } else { try await first.value }
        try await receiver.inbox.take(.cancelled(incoming))
        try await second.value
        try await receiver.inbox.take(.received(next))
        try await sender.inbox.take(.sent(fresh))
        XCTAssertTrue(try Data(contentsOf: target) == new)
        XCTAssertTrue(try Data(contentsOf: source) == old)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path).count, 3)
    }

    func checkInterruption(_ host: SharingPeer, _ client: SharingPeer, _ input: RecordingInput,
                           during stage: StoragePause.Stage, interrupt: @escaping @Sendable () throws -> Void) async throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.bin")
        let destination = folder.appendingPathComponent("received.bin")
        let data = Data(repeating: 0x39, count: 512 * 1024 + 1)
        try data.write(to: source)
        let sent = try await client.session.offer(source)
        let receive = try await host.inbox.takeOffer(for: sent, source: source, size: data.count)
        let pause = StoragePause()
        defer { pause.release() }
        let accepting = Task {
            try await host.session.accept(receive) { size in
                try SlowStorage(url: destination, size: size, stage: stage, pause: pause)
            }
        }
        try await pause.waitUntilBlocked()
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path).count, 2)
        let finished = OSAllocatedUnfairLock(initialState: false)
        let interruption = Task.detached {
            try interrupt()
            finished.withLock { $0 = true }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !finished.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Check before releasing the worker. Waiting on the host queue
        // here would hide the dependency under test.
        XCTAssertEqual(input.releases, 1)
        let completed = finished.withLock { $0 }
        XCTAssertTrue(completed)
        if completed { XCTAssertTrue(host.session.permissions.isEmpty) }
        XCTAssertFalse(manager.fileExists(atPath: destination.path))
        pause.release()
        try await interruption.value
        if stage == .reservation {
            do {
                try await accepting.value
                XCTFail("A late reservation accepted an inactive offer")
            } catch { XCTAssertEqual(error as? SharingFailure, .inactive) }
        } else { try await accepting.value }
        let cleanup = ContinuousClock.now + .seconds(3)
        while try manager.contentsOfDirectory(atPath: folder.path).count > 1, ContinuousClock.now < cleanup {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path), [source.lastPathComponent])
        XCTAssertTrue(try Data(contentsOf: source) == data)
    }

    func checkSlowStorage(_ host: SharingPeer, _ client: SharingPeer,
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
