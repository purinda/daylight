import Network
import os
import XCTest
@testable import DaylightHosting

final class DirectControlTests: XCTestCase {
    private let request = DirectLaunchRequest(resume: true, width: 2560, height: 1440, fps: 60, hevc: true,
                                              audio: true, startBitrateKbps: 40_000, maximumBitrateKbps: 60_000,
                                              sharing: [.sendText, .receiveFiles])

    private func reply() throws -> DirectLaunchReply {
        let media = try XCTUnwrap(DirectMediaConfiguration(width: 3840, height: 2160, fps: 60, codec: .hevc,
                                                           startBitrateKbps: 60_000, maximumBitrateKbps: 80_000,
                                                           audio: false))
        return DirectLaunchReply(media: media, inputAllowed: true, sharing: [.sendText, .receiveText])
    }

    private func roundTrip(_ message: DirectControlMessage) throws -> DirectControlMessage {
        let frame = DirectControlFrame.encode(message)
        let (kind, length) = try DirectControlFrame.header(frame.prefix(DirectControlFrame.headerSize))
        XCTAssertEqual(length, frame.count - DirectControlFrame.headerSize)
        return try DirectControlFrame.decode(kind, frame.dropFirst(DirectControlFrame.headerSize))
    }

    func testRegularAndGeneratedDesktopsCannotLaunchEachOther() throws {
        #if DAYLIGHT_REFERENCE_STREAM
        let expected: UInt8 = 0xf2
        #else
        let expected: UInt8 = 1
        #endif
        var other = request.wire
        XCTAssertEqual(other[0], expected)
        other[0] = expected == 1 ? 0xf2 : 1
        XCTAssertThrowsError(try DirectLaunchRequest(wire: other)) {
            XCTAssertEqual($0 as? DirectRefusal, .unsupportedVersion)
        }
        var response = try reply().wire
        XCTAssertEqual(response[0], expected)
        response[0] = other[0]
        XCTAssertThrowsError(try DirectLaunchReply(wire: response))
    }

    func testEveryMessageKindRoundTripsExactly() throws {
        let messages: [DirectControlMessage] = [
            .launch(request), .launched(try reply()), .refused(.busy), .play, .input(Data([0, 0, 0, 0x06, 2, 0, 0, 0, 1])),
            .media(Data(repeating: 7, count: DirectControlFrame.maximumMedia)), .ping(.max), .pong(1), .end(.revoked)
        ]
        for message in messages {
            XCTAssertEqual(try roundTrip(message), message)
        }
        XCTAssertEqual(request.wire.count, DirectLaunchRequest.size)
        XCTAssertEqual(try reply().wire.count, DirectLaunchReply.size)
    }

    func testHeadersAndPayloadsOutsideTheirTypeAreRejected() throws {
        XCTAssertThrowsError(try DirectControlFrame.header(Data([0xee, 0, 0, 1]))) {
            XCTAssertEqual($0 as? DirectControlError, .malformed)
        }
        for (kind, length) in [(0x10, 0), (0x10, DirectControlFrame.maximumInput + 1), (0x20, 1025),
                               (0x30, 9), (0x03, 2), (0x01, 65), (0x04, 0), (0x04, 2)] {
            let header = Data([UInt8(kind), UInt8(length >> 16), UInt8(length >> 8 & 255), UInt8(length & 255)])
            XCTAssertThrowsError(try DirectControlFrame.header(header)) {
                XCTAssertEqual($0 as? DirectControlError, .oversized)
            }
        }
        // A future client is refused explicitly rather than misread.
        var future = request.wire
        future[0] = 2
        XCTAssertThrowsError(try DirectControlFrame.decode(.launch, future)) {
            XCTAssertEqual($0 as? DirectRefusal, .unsupportedVersion)
        }
        XCTAssertThrowsError(try DirectControlFrame.decode(.play, Data([1])))
        var flags = request.wire
        flags[1] = 8
        XCTAssertThrowsError(try DirectControlFrame.decode(.launch, flags))
        XCTAssertThrowsError(try DirectControlFrame.decode(.launch, request.wire.dropLast()))
        var odd = try reply().wire
        odd[4] = 1 // 3841 pixels wide cannot be encoded
        XCTAssertThrowsError(try DirectControlFrame.decode(.launched, odd))
        var codec = try reply().wire
        codec[1] = 9
        XCTAssertThrowsError(try DirectControlFrame.decode(.launched, codec))
        XCTAssertThrowsError(try DirectControlFrame.decode(.refused, Data([0])))
        XCTAssertThrowsError(try DirectControlFrame.decode(.end, Data([99])))
    }

    func testOrderedDeliveryRoundTripMeasurementAndGracefulEnd() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { host.stop(); client.stop() }
        let queue = DispatchQueue(label: "test.direct.control")
        let hostChannel = DirectControlChannel(connection: host.connection, queue: queue)
        let clientChannel = DirectControlChannel(connection: client.connection, queue: queue)
        let received = OSAllocatedUnfairLock(initialState: [DirectControlMessage]())
        let ending = expectation(description: "The host saw the client's ending")
        let lost = expectation(description: "The host saw the connection close")
        hostChannel.start(keepAlive: .milliseconds(40), timeout: .seconds(5)) { result in
            switch result {
            case .success(let message):
                received.withLock { $0.append(message) }
                if case .end = message { ending.fulfill() }
            case .failure: lost.fulfill()
            }
        }
        let replies = expectation(description: "Client receives the host's reply")
        clientChannel.start(keepAlive: .milliseconds(40), timeout: .seconds(5)) { result in
            if case .success(.launched) = result { replies.fulfill() }
        }
        clientChannel.send(.launch(request))
        let inputs = (0..<200).map { DirectControlMessage.input(Data([UInt8($0 & 255), 1, 2, 3, 4, 5, 6, 7, 8])) }
        inputs.forEach { clientChannel.send($0) }
        hostChannel.send(.launched(try reply()))
        await fulfillment(of: [replies], timeout: 3)
        // Both sides answer pings without delivering them to the owner.
        let deadline = ContinuousClock.now + .seconds(3)
        while hostChannel.estimatedRTT == nil || clientChannel.estimatedRTT == nil {
            guard ContinuousClock.now < deadline else { return XCTFail("No round trip measured") }
            try await Task.sleep(for: .milliseconds(20))
        }
        clientChannel.finish(.end(.disconnected))
        await fulfillment(of: [ending], timeout: 3)
        XCTAssertEqual(received.withLock { $0 }, [.launch(request)] + inputs + [.end(.disconnected)])
        // The owner stops the connection after an ending; the peer then fails its read.
        client.stop()
        await fulfillment(of: [lost], timeout: 3)
        let rejected = expectation(description: "A finished channel refuses new writes")
        clientChannel.send(.input(Data([1]))) { error in
            XCTAssertEqual(error as? DirectControlError, .closed)
            rejected.fulfill()
        }
        await fulfillment(of: [rejected], timeout: 1)
    }

    func testSilentPeerTimesOutAndMalformedHeaderEndsDelivery() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { host.stop(); client.stop() }
        let queue = DispatchQueue(label: "test.direct.silence")
        // The client never reads, so the host's pings go unanswered.
        let silent = DirectControlChannel(connection: host.connection, queue: queue)
        let timedOut = expectation(description: "Silence beyond the timeout ends delivery")
        silent.start(keepAlive: .milliseconds(50), timeout: .milliseconds(300)) { result in
            if case .failure(let error) = result {
                XCTAssertEqual(error as? DirectEndReason, .timedOut)
                timedOut.fulfill()
            }
        }
        await fulfillment(of: [timedOut], timeout: 3)

        let (other, sender) = try await DirectLoopbackPeers().connect()
        defer { other.stop(); sender.stop() }
        let strict = DirectControlChannel(connection: other.connection, queue: queue)
        let malformed = expectation(description: "An unknown type ends delivery before any payload is read")
        strict.start(keepAlive: .zero) { result in
            if case .failure(let error) = result {
                XCTAssertEqual(error as? DirectControlError, .malformed)
                malformed.fulfill()
            } else { XCTFail("Delivered \(result)") }
        }
        sender.connection.send(content: Data([0xee, 0, 0, 1, 0]), completion: .idempotent)
        await fulfillment(of: [malformed], timeout: 3)
    }
}
