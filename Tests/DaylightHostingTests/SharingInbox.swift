import AppKit
import DaylightClipboard
import Foundation
import XCTest
@testable import DaylightHosting

extension SharingSession {
    @MainActor
    func expectClipboardFailure<E: Error & Equatable>(from board: SharingPasteboard, _ expected: E,
                                                       file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await sendClipboard(from: board)
            XCTFail("Unexpected clipboard send", file: file, line: line)
        } catch { XCTAssertEqual(error as? E, expected, file: file, line: line) }
    }
}

extension SharingPasteboard {
    func expectText(_ expected: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let (_, text) = try await read()
        XCTAssertTrue(text.utf8.elementsEqual(expected.utf8), file: file, line: line)
    }
}

@MainActor
final class SharingInbox {
    private enum Failure: Error { case timedOut, unexpectedText, unexpectedOffer }
    private var pending: [SharingEvent] = []
    private var waiting: (matches: (SharingEvent) -> Bool, completion: CheckedContinuation<SharingEvent, Error>)?
    private var reader: Task<Void, Never>?

    init(_ session: SharingSession) {
        let events = session.events
        reader = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                if let waiting = self.waiting, waiting.matches(event) {
                    self.waiting = nil
                    waiting.completion.resume(returning: event)
                } else {
                    self.pending.append(event)
                }
            }
        }
    }

    deinit { reader?.cancel() }

    func take(_ event: SharingEvent, within timeout: Duration = .seconds(5)) async throws {
        _ = try await next(within: timeout) { $0 == event }
    }

    func takeText(_ expected: String) async throws -> ClipboardDelivery {
        let event = try await next {
            if case .text = $0 { return true }
            return false
        }
        guard case .text(let delivery) = event, delivery.text.utf8.elementsEqual(expected.utf8)
        else { throw Failure.unexpectedText }
        return delivery
    }

    func takeOffer(for sent: FileTransferID, source: URL, size: Int) async throws -> FileTransferID {
        let event = try await next {
            if case .offered = $0 { return true }
            return false
        }
        guard case let .offered(transfer, name, length) = event, transfer.direction == .incoming,
              sent.direction == .outgoing, transfer.sequence == sent.sequence,
              name == source.lastPathComponent, length == UInt64(size)
        else { throw Failure.unexpectedOffer }
        return transfer
    }

    private func next(within timeout: Duration = .seconds(5),
                      matching matches: @escaping (SharingEvent) -> Bool) async throws -> SharingEvent {
        if let index = pending.firstIndex(where: matches) { return pending.remove(at: index) }
        // One consumer per endpoint. Resume it on delivery so measured
        // clipboard latency never includes a polling interval.
        precondition(waiting == nil)
        let timer = Task {
            try await Task.sleep(for: timeout)
            try Task.checkCancellation()
            let completion = waiting?.completion
            waiting = nil
            completion?.resume(throwing: Failure.timedOut)
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation {
            waiting = (matches, $0)
        }
    }
}

@MainActor
struct SharingPeer {
    let session: SharingSession
    let inbox: SharingInbox
    let board: SharingPasteboard

    static func exchangeTextAndFiles(_ local: SharingSession, _ remote: SharingSession) async throws {
        let origin = NSPasteboard.withUniqueName(), target = NSPasteboard.withUniqueName()
        defer { origin.releaseGlobally(); target.releaseGlobally() }
        let a = Self(session: local, inbox: SharingInbox(local), board: SharingPasteboard(origin))
        let b = Self(session: remote, inbox: SharingInbox(remote), board: SharingPasteboard(target))
        _ = try await a.copy(to: b, sequence: 1)
        _ = try await b.copy(to: a, sequence: 2)
        try await a.transfer(Data(repeating: 0x5a, count: 262_145), to: b)
        try await b.transfer(Data(repeating: 0xc3, count: 262_147), to: a)
    }

    func transfer(_ data: Data, to peer: SharingPeer) async throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.bin")
        let target = folder.appendingPathComponent("received.bin")
        try data.write(to: source)
        let outgoing = try await session.offer(source)
        let incoming = try await peer.inbox.takeOffer(for: outgoing, source: source, size: data.count)
        try await peer.session.accept(incoming, at: target)
        try await peer.inbox.take(.received(incoming))
        try await inbox.take(.sent(outgoing))
        XCTAssertTrue(try Data(contentsOf: target) == data)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path).count, 2)
    }

    func copy(to peer: SharingPeer, sequence: Int) async throws -> Duration {
        let text = "Sample \(sequence) 🌄"
        _ = try board.write(text, ifUnchanged: board.changeCount)
        let before = peer.board.changeCount
        let started = ContinuousClock.now
        try await session.sendClipboard(from: board)
        let delivery = try await peer.inbox.takeText(text)
        try peer.session.applyClipboard(delivery, to: peer.board, ifUnchanged: before)
        let elapsed = started.duration(to: .now)
        try await peer.board.expectText(text)
        return elapsed
    }
}
