import AppKit
import DaylightClipboard
import Foundation
import Network
import Security
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

/// Forward real TLS frames but hold local write completions. This lets a
/// receiver fill its outgoing queue without blocking its incoming direction.
private final class DelayedCompletions: SharingChannel {
    private let pipe: SharingPipe
    private let queue: DispatchQueue
    private let gate: DispatchGroup

    init(_ pipe: SharingPipe, queue: DispatchQueue, gate: DispatchGroup) {
        self.pipe = pipe
        self.queue = queue
        self.gate = gate
    }

    var isReady: Bool { pipe.isReady }
    func send(_ frame: Data, completion: @escaping (Bool) -> Void) {
        pipe.send(frame) { [gate, queue] sent in
            gate.notify(queue: queue) { completion(sent) }
        }
    }
    func receive(_ completion: @escaping (Data?) -> Void) { pipe.receive(completion) }
    func stop() { pipe.stop() }
}

final class SharingTransportTests: LoopbackTestCase {
    private let queue = DispatchQueue(label: "test.daylight.sharing")
    private var server: ClientCredentials!
    private var client: ClientCredentials!
    private var serverDER = Data()
    private var clientDER = Data()
    private var listener: SharingListener?
    private var accepted: SharingPipe?

    override func setUpWithError() throws {
        server = try ClientCredentials.generate()
        client = try ClientCredentials.generate()
        serverDER = try ClientCredentials.certificateDER(server.certificate)
        clientDER = try ClientCredentials.certificateDER(client.certificate)
    }

    override func tearDown() {
        listener?.stop()
        queue.sync { accepted = nil }
    }

    private func listen(onAccept: XCTestExpectation, source: HostSource = .loopback) async throws -> UInt16 {
        let queue = queue, expected = clientDER
        let listener = try SharingListener(queue: queue, source: source, identity: server.identity(), verify: { der in
            dispatchPrecondition(condition: .onQueue(queue))
            return der == expected
        }, accept: { [weak self] der, pipe in
            dispatchPrecondition(condition: .onQueue(queue))
            XCTAssertEqual(der, expected)
            self?.accepted = pipe
            onAccept.fulfill()
        })
        self.listener = listener
        return try await listener.start()
    }

    private func connect() async throws -> (SharingPipe, SharingPipe) {
        let ready = expectation(description: "Authenticated sharing peer")
        let port = try await listen(onAccept: ready)
        let client = try await SharingPipe.connect(queue: queue, address: .loopback, port: port,
                                                   identity: self.client.identity(), serverDER: serverDER)
        await fulfillment(of: [ready], timeout: 3)
        return try (client, XCTUnwrap(queue.sync { accepted }))
    }

    @MainActor
    func testFullClipboardQueueCannotLoseFileReceipt() async throws {
        try await checkFullQueue(.receipt)
    }

    @MainActor
    func testFullClipboardQueueAllowsCreditAndContinuedTransfer() async throws {
        try await checkFullQueue(.credit)
    }

    @MainActor
    func testFullClipboardQueueAllowsCancellingAnAcceptedFile() async throws {
        try await checkFullQueue(.cancellation)
    }

    @MainActor
    func testFullClipboardQueueAllowsSenderToReportAChangedSource() async throws {
        try await checkFullQueue(.changedSource)
    }

    private enum PendingAction { case receipt, credit, cancellation, changedSource }

    @MainActor
    private func checkFullQueue(_ action: PendingAction) async throws {
        let (client, host) = try await connect()
        let gate = DispatchGroup()
        let held = DelayedCompletions(host, queue: queue, gate: gate)
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        let holdSender = action == .changedSource
        let sender = SharingSession(queue: queue, pipe: holdSender ? held : client,
                                    engine: try SharingProtocol(local: all, remote: all.rawValue))
        let receiver = SharingSession(queue: queue, pipe: holdSender ? client : held,
                                      engine: try SharingProtocol(local: all, remote: all.rawValue))
        defer { sender.stop(); receiver.stop() }
        queue.sync { sender.listen(); receiver.listen() }
        let sending = SharingInbox(sender), receiving = SharingInbox(receiver)
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.bin")
        let target = folder.appendingPathComponent("target.bin")
        let window = 512 * 1024
        let bytes = Data(repeating: 7, count: action == .credit ? 2 * window : 65_537)
        try bytes.write(to: source)
        gate.enter()
        var blocked = true
        defer { if blocked { gate.leave() } }
        let out = try await sender.offer(source)
        let incoming = try await receiving.takeOffer(for: out, source: source, size: bytes.count)
        let pause = StoragePause()
        defer { pause.release() }
        if !holdSender {
            try await receiver.accept(incoming) { size in
                try SlowStorage(url: target, size: size, stage: action == .credit ? .append : .flush, pause: pause)
            }
            try await pause.waitUntilBlocked()
        }
        let writer = holdSender ? sender : receiver
        let reader = holdSender ? receiving : sending
        let privateBoard = NSPasteboard.withUniqueName()
        defer { privateBoard.releaseGlobally() }
        let board = SharingPasteboard(privateBoard)
        let messages = (1...8).map { "Pending copy \($0)" }
        for text in messages {
            _ = try board.write(text, ifUnchanged: board.changeCount)
            try await writer.sendClipboard(from: board)
        }
        _ = try board.write("retry", ifUnchanged: board.changeCount)
        await writer.expectClipboardFailure(from: board, SharingFailure.busy)
        switch action {
        case .changedSource:
            try Data([0x12]).write(to: source)
            try await receiver.accept(incoming, at: target)
            try await sending.take(.cancelled(out), within: .seconds(2))
        case .cancellation:
            try receiver.cancel(incoming)
            pause.release()
            try await receiving.take(.cancelled(incoming), within: .seconds(2))
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path), [source.lastPathComponent])
        case .receipt:
            pause.release()
            try await receiving.take(.received(incoming), within: .seconds(2))
            XCTAssertTrue(try Data(contentsOf: target) == bytes)
        case .credit:
            // The initial window can drain to storage but no further
            // bytes can arrive until the sender sees a progress message.
            let entries = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let staging = try XCTUnwrap(entries.first { $0.pathExtension == "partial" })
            func staged() throws -> Int {
                try manager.attributesOfItem(atPath: staging.path)[.size] as? Int ?? 0
            }
            pause.release()
            let deadline = ContinuousClock.now + .seconds(2)
            while try staged() < window, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(try staged(), window)
            XCTAssertFalse(manager.fileExists(atPath: target.path))
        }
        XCTAssertEqual(sender.permissions, all)
        XCTAssertEqual(receiver.permissions, all)
        blocked = false
        gate.leave()
        for text in messages { _ = try await reader.takeText(text) }
        if action == .credit {
            try await receiving.take(.received(incoming))
            XCTAssertTrue(try Data(contentsOf: target) == bytes)
        }
        if action == .changedSource {
            try await receiving.take(.cancelled(incoming))
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path), [source.lastPathComponent])
        } else {
            try await sending.take(action == .cancellation ? .cancelled(out) : .sent(out))
        }
        // The busy call must leave both the change count and sequence usable.
        try await writer.sendClipboard(from: board)
        _ = try await reader.takeText("retry")
    }

    func testSimultaneousDuplexAndRepeatedMaximumFrames() async throws {
        let (client, host) = try await connect()
        defer { client.stop() }
        let queue = queue
        for size in [1, 32_768, 65_558, 3] {
            let complete = expectation(description: "Both peers sent and received")
            complete.expectedFulfillmentCount = 4
            let up = Data(repeating: 0x41, count: size), down = Data(repeating: 0x85, count: size)
            for (sender, receiver, payload) in [(client, host, up), (host, client, down)] {
                receiver.receive { frame in
                    dispatchPrecondition(condition: .onQueue(queue))
                    XCTAssertEqual(frame, payload)
                    complete.fulfill()
                }
                sender.send(payload) { sent in
                    dispatchPrecondition(condition: .onQueue(queue))
                    XCTAssertTrue(sent)
                    complete.fulfill()
                }
            }
            await fulfillment(of: [complete], timeout: 3)
        }
    }

    func testBusyOperationsFailWithoutCancellingTheFirstOperation() async throws {
        let (client, host) = try await connect()
        defer { client.stop() }
        let done = expectation(description: "Only one frame admitted in each direction")
        done.expectedFulfillmentCount = 4
        // The callbacks cannot run until the serial queue returns.
        queue.sync {
            host.receive { frame in
                XCTAssertEqual(frame, Data([9]))
                done.fulfill()
            }
            host.receive { frame in
                XCTAssertNil(frame)
                done.fulfill()
            }
            client.send(Data([9])) { ok in
                XCTAssertTrue(ok)
                done.fulfill()
            }
            client.send(Data([8])) { ok in
                XCTAssertFalse(ok)
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 3)
    }

    func testListenerStopCompletesPendingOperationsOnlyOnce() async throws {
        let (client, host) = try await connect()
        let closed = expectation(description: "Both pipe readers and one sender cancelled")
        closed.expectedFulfillmentCount = 3
        queue.sync {
            host.receive { frame in
                XCTAssertNil(frame)
                closed.fulfill()
            }
            client.receive { frame in
                XCTAssertNil(frame)
                closed.fulfill()
            }
            listener?.stop()
            listener?.stop()
            host.send(Data([1])) { ok in
                XCTAssertFalse(ok)
                closed.fulfill()
            }
        }
        await fulfillment(of: [closed], timeout: 3)
        host.stop()
        client.stop()
    }

    func testWrongServerPinRejectedBeforeSharing() async throws {
        let rejected = expectation(description: "A client with a changed server pin cannot be admitted")
        rejected.isInverted = true
        let port = try await listen(onAccept: rejected)
        do {
            let unexpected = try await SharingPipe.connect(queue: queue, address: .loopback, port: port,
                                                            identity: client.identity(), serverDER: clientDER)
            unexpected.stop()
            XCTFail("Changed server certificate was accepted")
        } catch {}
        await fulfillment(of: [rejected], timeout: 0.1)
    }

    func testReplacementSharingSocketChecksTheHostPinAgain() async throws {
        let rejected = expectation(description: "No sharing peer is admitted with a changed server pin")
        rejected.isInverted = true
        let port = try await listen(onAccept: rejected)
        let control = try ControlListener(queue: queue, identity: nil, verify: { _ in false }) { _, _, _ in
            XCTFail("No request should reach the reserved port")
            return .init("")
        }
        defer { control.stop() }
        let conflict = try await OccupiedSourcePort(control.start())
        do {
            let pipe = try await SharingPipe.connect(queue: queue, address: .loopback, port: port,
                                                     identity: client.identity(), serverDER: clientDER,
                                                     connector: conflict.connector)
            pipe.stop()
            XCTFail("Accepted a changed certificate after replacing the socket")
        } catch let error as SharingTransportError {
            XCTAssertNotEqual(error, .network(.EADDRINUSE))
        }
        XCTAssertEqual(conflict.attempts, 2)
        await fulfillment(of: [rejected], timeout: 0.1)
    }

    func testCancellationWhileReplacementSharingSocketWaitsForTLS() async throws {
        let ready = expectation(description: "Loopback listener ready")
        let pending = expectation(description: "Replacement socket started TLS")
        let held = OSAllocatedUnfairLock<NWConnection?>(initialState: nil)
        let listener = try HostNetwork().listener(.sharing, tls: nil)
        defer {
            listener.cancel()
            held.withLock { $0 }?.forceCancel()
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.newConnectionHandler = { [queue] connection in
            held.withLock { $0 = connection }
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { bytes, _, _, _ in
                if bytes?.count == 1 { pending.fulfill() }
            }
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 3)
        let port = try XCTUnwrap(listener.port?.rawValue)
        let spare = expectation(description: "No unexpected sharing session")
        spare.isInverted = true
        let conflict = try await OccupiedSourcePort(listen(onAccept: spare))
        let task = Task {
            try await SharingPipe.connect(queue: queue, address: .loopback, port: port,
                                          identity: client.identity(), serverDER: serverDER,
                                          connector: conflict.connector)
        }
        await fulfillment(of: [pending], timeout: 3)
        task.cancel()
        do {
            let pipe = try await task.value
            pipe.stop()
            XCTFail("Established a cancelled sharing connection")
        } catch is CancellationError {}
        XCTAssertEqual(conflict.attempts, 2)
        await fulfillment(of: [spare], timeout: 0.1)
    }

    func testPinnedControlServiceCannotBeUsedAsSharingEndpoint() async throws {
        let expected = clientDER
        let control = try ControlListener(queue: queue, identity: server.identity(),
                                          verify: { $0 == expected }) { _, _, _ in
            XCTFail("Sharing traffic reached the HTTP handler")
            return .init("")
        }
        defer { control.stop() }
        let port = try await control.start()
        do {
            let unexpected = try await SharingPipe.connect(queue: queue, address: .loopback, port: port,
                                                            identity: client.identity(), serverDER: serverDER)
            unexpected.stop()
            XCTFail("Sharing proceeded without negotiating the extension protocol")
        } catch {}
    }

    func testKnownClientFromDifferentStreamAddressCannotConnect() async throws {
        let denied = expectation(description: "The authenticated source must match the media launch")
        denied.isInverted = true
        let port = try await listen(onAccept: denied, source: XCTUnwrap(HostSource("10.0.0.42")))
        do {
            let pipe = try await SharingPipe.connect(queue: queue, address: .loopback, port: port,
                                                     identity: client.identity(), serverDER: serverDER)
            pipe.stop()
            XCTFail("Sharing admitted another source")
        } catch {}
        await fulfillment(of: [denied], timeout: 0.1)
    }

    func testUnknownClientCannotBeAdmitted() async throws {
        let rejected = expectation(description: "No sharing peer receives an unapproved certificate")
        rejected.isInverted = true
        let port = try await listen(onAccept: rejected)
        let unknown = try ClientCredentials.generate()
        // TLS 1.3 can report client readiness before a server rejection arrives.
        if let pipe = try? await SharingPipe.connect(queue: queue, address: .loopback, port: port,
                                                      identity: unknown.identity(), serverDER: serverDER) {
            let ended = expectation(description: "Server terminated the unauthorised channel")
            pipe.receive { frame in
                XCTAssertNil(frame)
                ended.fulfill()
            }
            await fulfillment(of: [ended], timeout: 3)
            pipe.stop()
        }
        await fulfillment(of: [rejected], timeout: 0.1)
    }

    func testOversizedSendFailsClosedAndReleasesPendingReceive() async throws {
        let (client, host) = try await connect()
        defer { client.stop() }
        let end = expectation(description: "Invalid send closes both directions")
        end.expectedFulfillmentCount = 2
        host.receive { frame in
            XCTAssertNil(frame)
            end.fulfill()
        }
        client.send(Data(count: 65_559)) { ok in
            XCTAssertFalse(ok)
            end.fulfill()
        }
        await fulfillment(of: [end], timeout: 3)
    }

    // Write raw lengths through a real TLS connection, bypassing the
    // well-behaved sender's validation so the receiver gets invalid input.
    private func rawClient(port: UInt16) throws -> NWConnection {
        let local = try XCTUnwrap(sec_identity_create(client.identity()))
        let pin = serverDER
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_add_tls_application_protocol(options, "daylight-sharing/1")
        var pinned = false
        sec_protocol_options_set_verify_block(options, { _, peer, complete in
            let trust = sec_trust_copy_ref(peer).takeRetainedValue()
            SecTrustSetNetworkFetchAllowed(trust, false)
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
            pinned = chain?.first.map { SecCertificateCopyData($0) as Data } == pin
            complete(pinned)
        }, queue)
        sec_protocol_options_set_challenge_block(options, { _, reply in
            reply(pinned ? local : nil)
        }, queue)
        return NWConnection(host: .ipv4(.loopback), port: try XCTUnwrap(.init(rawValue: port)),
                            using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
    }

    func testFragmentedFrameThenInvalidLengthClosesWithoutWaitingForBody() async throws {
        for invalid in [Data([0, 0, 0, 0]), Data([0, 1, 0, 23]), Data(repeating: 255, count: 4)] {
            let ready = expectation(description: "Raw peer authenticated")
            let port = try await listen(onAccept: ready)
            let socket = try rawClient(port: port)
            defer {
                socket.cancel()
                listener?.stop()
            }
            socket.start(queue: queue)
            await fulfillment(of: [ready], timeout: 3)
            let host = try XCTUnwrap(queue.sync { accepted })
            let rejected = expectation(description: "Receiver discarded invalid length")
            host.receive { frame in
                XCTAssertEqual(frame, Data([1, 2, 3]))
                host.receive { next in
                    XCTAssertNil(next)
                    rejected.fulfill()
                }
            }
            socket.send(content: Data([0, 0]), completion: .contentProcessed { error in
                XCTAssertNil(error)
                socket.send(content: Data([0, 3, 1, 2]), completion: .contentProcessed { error in
                    XCTAssertNil(error)
                    socket.send(content: Data([3]) + invalid, completion: .idempotent)
                })
            })
            await fulfillment(of: [rejected], timeout: 3)
        }
    }
}
