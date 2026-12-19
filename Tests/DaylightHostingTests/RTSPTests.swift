import DaylightHosts
import CryptoKit
import Foundation
import Network
import XCTest
import os
@testable import DaylightHosting

final class RTSPTests: XCTestCase {
    private let endpoints = StreamEndpoints(audio: 49160, video: 49161, control: 49162,
                                            audioPing: "0123456789abcdef", videoPing: "fedcba9876543210",
                                            connectData: 4_000_000_000)
    private let options = "OPTIONS rtspenc://127.0.0.1:49159"

    private func launch() -> MediaLaunch {
        let key = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        return MediaLaunch(width: 1280, height: 720, fps: 60, key: key, iv: Data(count: 16))
    }

    // Construct records independently of the host codec for the seven exchanges.
    private func request(_ launch: MediaLaunch, _ number: UInt8, _ line: String,
                         headers: [String] = [], body: String = "") throws -> Data {
        let start = ["\(line) RTSP/1.0", "CSeq: \(number)", "X-GS-ClientVersion: 14", "Host: 127.0.0.1"]
        let message = Data(((start + headers).joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
        let nonce = try AES.GCM.Nonce(data: Data([number, 0, 0, 0, 0, 0, 0, 0, 0, 0, 67, 82]))
        let box = try AES.GCM.seal(message, using: SymmetricKey(data: launch.key), nonce: nonce)
        return Data([128, 0, UInt8(message.count >> 8), UInt8(truncatingIfNeeded: message.count),
                     0, 0, 0, number]) + box.tag + box.ciphertext
    }

    private static func decrypt(_ response: Data, _ number: UInt8, _ launch: MediaLaunch) throws -> String {
        let length = response.count - 24
        guard (1...65535).contains(length) else { throw RTSPFailure.framing }
        XCTAssertEqual(response.prefix(8), Data([128, 0, UInt8(length >> 8), UInt8(truncatingIfNeeded: length),
                                                0, 0, 0, number]))
        let nonce = try AES.GCM.Nonce(data: Data([number, 0, 0, 0, 0, 0, 0, 0, 0, 0, 72, 82]))
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: response.dropFirst(24),
                                        tag: response.dropFirst(8).prefix(16))
        let data = try AES.GCM.open(box, using: SymmetricKey(data: launch.key))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("RTSP/1.0 200 OK\r\nCSeq: \(number)\r\n"))
        return text
    }

    private func setup(_ host: RTSPHandshake, _ launch: MediaLaunch, hevc: HEVCOffer? = nil) throws -> String {
        let initial = try request(launch, 1, options)
        _ = try Self.decrypt(host.respond(to: initial), 1, launch)
        XCTAssertThrowsError(try host.respond(to: initial))
        let describe = try request(launch, 2, "DESCRIBE rtspenc://127.0.0.1:49159",
                                   headers: ["Accept: application/sdp"])
        let sdp = try Self.decrypt(host.respond(to: describe), 2, launch)
        XCTAssertTrue(sdp.contains("a=x-ss-general.encryptionRequested:7\r\n"))
        XCTAssertTrue(sdp.contains("H264/90000"))
        if let hevc {
            XCTAssertTrue(sdp.contains("a=fmtp:96 sprop-parameter-sets=\(hevc.parameter)\r\n"))
        } else {
            XCTAssertFalse(sdp.contains("sprop-parameter-sets"))
        }
        XCTAssertTrue(sdp.contains("opus/48000/2"))
        let transport = "Transport: unicast;X-GS-ClientPort=50000-50001"
        let audio = try request(launch, 3, "SETUP streamid=audio/0/0", headers: [transport])
        let reply = try Self.decrypt(host.respond(to: audio), 3, launch)
        XCTAssertTrue(reply.contains("server_port=49160"))
        XCTAssertTrue(reply.contains("X-SS-Ping-Payload: 0123456789abcdef"))
        let session = try XCTUnwrap(reply.components(separatedBy: "\r\n").first { $0.hasPrefix("Session: ") })
        let video = try request(launch, 4, "SETUP streamid=video/0/0", headers: [transport, session])
        let videoReply = try Self.decrypt(host.respond(to: video), 4, launch)
        XCTAssertTrue(videoReply.contains("server_port=49161"))
        XCTAssertTrue(videoReply.contains("X-SS-Ping-Payload: fedcba9876543210"))
        let control = try request(launch, 5, "SETUP streamid=control/13/0", headers: [transport, session])
        let controlReply = try Self.decrypt(host.respond(to: control), 5, launch)
        XCTAssertTrue(controlReply.contains("server_port=49162"))
        XCTAssertTrue(controlReply.contains("X-SS-Connect-Data: 4000000000"))
        return session
    }

    private func announce(_ launch: MediaLaunch, _ session: String, mutate: (String) -> String = { $0 }) throws -> Data {
        let attributes = [
            "x-ss-general.encryptionEnabled:7", "x-nv-general.useReliableUdp:13", "x-nv-general.featureFlags:167",
            "x-nv-video[0].clientViewportWd:1280", "x-nv-video[0].clientViewportHt:720", "x-nv-video[0].maxFPS:60",
            "x-nv-vqos[0].bitStreamFormat:0", "x-nv-video[0].dynamicRangeMode:0", "x-ss-video[0].chromaSamplingType:0",
            "x-nv-audio.surround.numChannels:2", "x-nv-video[0].packetSize:992", "x-nv-aqos.packetDuration:5",
            "x-nv-vqos[0].fec.enable:1", "x-nv-vqos[0].fec.minRequiredFecPackets:2",
            "x-ml-video.configuredBitrateKbps:20000"
        ].map { "a=\($0) \r\n" }.joined()
        let sdp = mutate("v=0\r\no=client\r\ns=Desktop\r\n" + attributes + "t=0 0\r\nm=video 49161  \r\n")
        let headers = [session, "Content-type: application/sdp", "Content-length: \(sdp.utf8.count)"]
        return try request(launch, 6, "ANNOUNCE streamid=control/13/0", headers: headers, body: sdp)
    }

    func testOnlyBoundAddressCanBeAdvertisedByTheHandshake() throws {
        let local = try XCTUnwrap(DaylightIPv4("192.168.31.7"))
        for target in ["rtspenc://192.168.31.7:49159", "rtsp://0.0.0.0:49159", "rtspenc://127.0.0.1:49159"] {
            let launch = launch()
            let host = try XCTUnwrap(RTSPHandshake(launch: launch, endpoints: endpoints, port: 49159,
                                                    local: local) { _ in XCTFail("Unexpected PLAY") })
            let initial = try request(launch, 1, "OPTIONS \(target)")
            if target.contains("127.0.0.1") {
                XCTAssertThrowsError(try host.respond(to: initial))
                continue
            }
            _ = try Self.decrypt(host.respond(to: initial), 1, launch)
            // The Host header still names loopback. It cannot change the SDP.
            let describe = try request(launch, 2, "DESCRIBE \(target)", headers: ["Accept: application/sdp"])
            let reply = try Self.decrypt(host.respond(to: describe), 2, launch)
            XCTAssertTrue(reply.contains("o=Daylight 0 1 IN IP4 192.168.31.7\r\n"))
            XCTAssertFalse(reply.contains("127.0.0.1"))
        }
    }

    func testEncryptedNegotiationStartsMediaExactlyOnceAfterPlay() throws {
        let launch = launch()
        var started = [[Int]]()
        let host = try XCTUnwrap(RTSPHandshake(launch: launch, endpoints: endpoints, port: 49159) {
            XCTAssertEqual($0.codec, .h264)
            started.append([$0.packetSize, $0.audioDuration, $0.bitrate])
        })
        let session = try setup(host, launch)
        _ = try Self.decrypt(host.respond(to: announce(launch, session)), 6, launch)
        XCTAssertTrue(started.isEmpty)
        let play = try request(launch, 7, "PLAY /", headers: [session])
        _ = try Self.decrypt(host.respond(to: play), 7, launch)
        XCTAssertTrue(host.finished)
        XCTAssertThrowsError(try host.respond(to: play))
        XCTAssertEqual(started, [[992, 5, 16000]])
    }

    func testHEVCRequiresAnOfferAndConsistentSDRAnnouncement() throws {
        let offer = try XCTUnwrap(HEVCOffer(keyframe: Data([0, 0, 0, 1, 64, 1, 128, 0, 0, 0, 1, 66, 1])))
        let cases: [(HEVCOffer?, String, String, HostVideoCodec?)] = [
            (offer, "0", "0", .h264), (offer, "1", "1", .hevc),
            (nil, "1", "1", nil), (offer, "1", "0", nil), (offer, "0", "1", nil),
            (offer, "2", "1", nil), (offer, "01", "1", nil)
        ]
        for (offered, format, support, expected) in cases {
            let launch = launch()
            var started = [HostVideoCodec]()
            let host = try XCTUnwrap(RTSPHandshake(launch: launch, endpoints: endpoints, port: 49159,
                                                    hevc: offered) { started.append($0.codec) })
            let session = try setup(host, launch, hevc: offered)
            let frame = try announce(launch, session) {
                $0.replacingOccurrences(of: "bitStreamFormat:0",
                                        with: "bitStreamFormat:\(format)\r\na=x-nv-clientSupportHevc:\(support)")
            }
            if let expected {
                _ = try Self.decrypt(host.respond(to: frame), 6, launch)
                XCTAssertTrue(started.isEmpty)
                let play = try request(launch, 7, "PLAY /", headers: [session])
                _ = try Self.decrypt(host.respond(to: play), 7, launch)
                XCTAssertEqual(started, [expected])
            } else {
                XCTAssertThrowsError(try host.respond(to: frame))
                XCTAssertTrue(started.isEmpty)
            }
            XCTAssertTrue(host.finished)
        }
    }

    func testRejectsMalformedOrIncompatibleAnnouncements() throws {
        for (field, replacement) in [("Enabled:7", "Enabled:5"), ("Wd:1280", "Wd:3840"), ("FPS:60", "FPS:30"),
                                     ("numChannels:2", "numChannels:6"), ("packetSize:992", "packetSize:1"),
                                     ("bitStreamFormat:0", "bitStreamFormat:1"), ("packetDuration:5", "packetDuration:20"),
                                     ("dynamicRangeMode:0", "dynamicRangeMode:1"),
                                     ("chromaSamplingType:0", "chromaSamplingType:1"),
                                     ("fec.enable:1", "fec.enable:0"), ("FecPackets:2", "FecPackets:5"),
                                     ("49161", "1"), ("t=0 0", "a=x-nv-video[0].maxFPS:60\r\nt=0 0")] {
            let launch = launch()
            let host = try XCTUnwrap(RTSPHandshake(launch: launch, endpoints: endpoints, port: 49159) { _ in
                XCTFail("Invalid profile started playback")
            })
            let session = try setup(host, launch)
            let malformed = try announce(launch, session) { $0.replacingOccurrences(of: field, with: replacement) }
            XCTAssertThrowsError(try host.respond(to: malformed))
            XCTAssertTrue(host.finished)
        }
    }

    func testRejectsForeignSessionAndAmbiguousHeaders() throws {
        for headers in [["CSeq: 1"], ["Content-Length: 100"], ["Transfer-Encoding: chunked"], ["Session: stale"]] {
            let launch = launch()
            let host = try XCTUnwrap(RTSPHandshake(launch: launch, endpoints: endpoints, port: 49159) { _ in
                XCTFail("Malformed request started playback")
            })
            let frame = try request(launch, 1, options, headers: headers)
            XCTAssertThrowsError(try host.respond(to: frame))
            XCTAssertTrue(host.finished)
        }

        let launch = launch()
        let host = try XCTUnwrap(RTSPHandshake(launch: launch, endpoints: endpoints, port: 49159) { _ in
            XCTFail("Foreign session started playback")
        })
        let session = try setup(host, launch)
        let frame = try announce(launch, session + "other")
        XCTAssertThrowsError(try host.respond(to: frame))
        XCTAssertTrue(host.finished)
    }

    func testFramingRejectsPlaintextTamperingAndWrongOrder() throws {
        let launch = launch()
        let host = try XCTUnwrap(RTSPHandshake(launch: launch, endpoints: endpoints, port: 49159) { _ in
            XCTFail("Unauthenticated playback")
        })
        let frame = try request(launch, 1, options)
        let reader = RTSPRecord()
        for byte in frame.dropLast() { XCTAssertNil(try reader.append(Data([byte]))) }
        XCTAssertEqual(try reader.append(frame.suffix(1)), frame)
        XCTAssertThrowsError(try reader.append(Data([0])))
        XCTAssertThrowsError(try RTSPRecord().append(Data("OPTIONS rtsp://".utf8)))
        XCTAssertThrowsError(try RTSPRecord().append(Data([255, 255, 255, 255])))
        for offset in [0, 3, 7, 8, 24, frame.count - 1] {
            var invalid = frame
            invalid[offset] ^= 1
            XCTAssertThrowsError(try host.respond(to: invalid))
        }
        XCTAssertFalse(host.finished)
        _ = try host.respond(to: frame)
        let outOfOrder = try request(launch, 2, "PLAY /")
        XCTAssertThrowsError(try host.respond(to: outOfOrder))
        XCTAssertTrue(host.finished)
    }

    func testInvalidStreamEndpointsReleaseTheReservationDuringConfiguration() async throws {
        let queue = DispatchQueue(label: "test.host.rtsp.configuration")
        let listener = try RTSPListener(queue: queue)
        defer { listener.stop() }
        _ = try await listener.start()
        let invalid = StreamEndpoints(audio: 0, video: endpoints.video, control: endpoints.control,
                                      audioPing: endpoints.audioPing, videoPing: endpoints.videoPing,
                                      connectData: endpoints.connectData)
        queue.sync {
            var failures = 0
            let failure = listener.configure(launch: launch(), endpoints: invalid, failed: { failures += 1 }) { _ in
                XCTFail("Invalid reservation started media")
            }
            XCTAssertNil(failure)
            XCTAssertEqual(failures, 1)
        }
    }

    func testOnlyTerminalAuthenticatedFailureAbandonsPendingHandshake() async throws {
        let queue = DispatchQueue(label: "test.host.rtsp.delivery")
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let delayed = OSAllocatedUnfairLock<(@Sendable (Bool) -> Void)?>(initialState: nil)
        let network = HostNetwork(write: { connection, bytes, complete in
            guard bytes[7] == 1 else { return HostNetwork.write(connection, bytes, complete) }
            // Send the real OPTIONS reply but report a write error only
            // after a subsequent DESCRIBE has already succeeded.
            delayed.withLock { $0 = complete }
            HostNetwork.write(connection, bytes) { delivered in
                XCTAssertTrue(delivered)
                connection.cancel()
            }
        })
        let listener = try RTSPListener(queue: queue, network: network)
        defer { listener.stop() }
        let port = try await listener.start()
        let service = try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        let session = launch()
        func configure(_ launch: MediaLaunch, source: HostSource = .loopback) throws -> () -> Void {
            try XCTUnwrap(queue.sync {
                listener.configure(launch: launch, endpoints: endpoints, source: source, failed: {
                    dispatchPrecondition(condition: .onQueue(queue))
                    failures.withLock { $0 += 1 }
                }) { _ in XCTFail("Unexpected PLAY") }
            })
        }
        func exchange(_ frame: Data, reply: UInt8? = nil) async throws {
            let client = try await openLoopbackPeer(port: service, queue: queue)
            defer { client.cancel() }
            let done = expectation(description: "RTSP exchange ended")
            client.send(content: frame, completion: .idempotent)
            client.receive(minimumIncompleteLength: 8192, maximumLength: 8192) { data, _, end, error in
                defer { done.fulfill() }
                XCTAssertTrue(end || error != nil)
                if let reply {
                    do { _ = try Self.decrypt(XCTUnwrap(data), reply, session) }
                    catch { XCTFail("Failed to open encrypted loopback reply") }
                } else {
                    XCTAssertTrue(data?.isEmpty != false)
                }
            }
            await fulfillment(of: [done], timeout: 3)
        }
        let target = "rtspenc://127.0.0.1:\(port)"
        // Simulate an authenticated launch from a different address. Even a
        // correctly formed record on loopback cannot claim that handshake.
        _ = try configure(session, source: XCTUnwrap(HostSource("10.0.0.42")))
        try await exchange(request(session, 1, "OPTIONS \(target)"))
        XCTAssertEqual(failures.withLock { $0 }, 0)
        let unopened = try configure(launch())
        try await exchange(request(launch(), 1, "OPTIONS \(target)"))
        XCTAssertEqual(failures.withLock { $0 }, 0)
        // Unauthenticated traffic must not disarm HTTP cleanup either.
        queue.sync { unopened(); unopened() }
        XCTAssertEqual(failures.withLock { $0 }, 1)
        let opened = try configure(session)
        try await exchange(request(launch(), 1, "OPTIONS \(target)"))
        try await exchange(request(session, 1, "OPTIONS \(target)"), reply: 1)
        queue.sync { opened() }
        try await exchange(request(session, 2, "DESCRIBE \(target)", headers: ["Accept: application/sdp"]), reply: 2)
        let complete = try XCTUnwrap(delayed.withLock { $0 })
        queue.sync { complete(false) }
        XCTAssertEqual(failures.withLock { $0 }, 1)
        // An authenticated but invalid next step consumes its sequence.
        try await exchange(request(session, 3, "PLAY /"))
        XCTAssertEqual(failures.withLock { $0 }, 2)
    }

    func testHostRequestListenerResetAndPlaceholderTarget() async throws {
        let queue = DispatchQueue(label: "test.host.rtsp")
        let listener = try RTSPListener(queue: queue)
        defer { listener.stop() }
        let port = try await listener.start()
        let service = try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        let launch = launch()
        let undelivered = try XCTUnwrap(queue.sync {
            listener.configure(launch: launch, endpoints: endpoints, failed: {
                XCTFail("Unexpected abandonment before reset")
            }) { _ in
                XCTFail("OPTIONS alone started a stream")
            }
        })

        for active in [true, false] {
            if !active { queue.sync { listener.reset(); undelivered() } }
            let client = try await openLoopbackPeer(port: service, queue: queue)
            defer { client.cancel() }
            let done = expectation(description: "RTSP request completed")
            let frame = try request(launch, active ? 1 : 2,
                                    active ? "OPTIONS rtsp://0.0.0.0:\(port)" : "DESCRIBE rtsp://0.0.0.0:\(port)",
                                    headers: active ? [] : ["Accept: application/sdp"])
            client.send(content: frame, completion: .idempotent)
            client.receive(minimumIncompleteLength: 8192, maximumLength: 8192) { data, _, end, error in
                defer { done.fulfill() }
                XCTAssertTrue(end || error != nil)
                if active {
                    do {
                        let reply = try Self.decrypt(XCTUnwrap(data), 1, launch)
                        XCTAssertTrue(reply.contains("Public: OPTIONS"))
                    } catch { XCTFail("Failed to open encrypted loopback reply") }
                } else {
                    XCTAssertTrue(data?.isEmpty != false)
                }
            }
            await fulfillment(of: [done], timeout: 3)
        }
    }
}
