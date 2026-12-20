import CDaylightHost
import CMoonlight
import XCTest
@testable import DaylightHosting

final class DirectAudioTests: XCTestCase {
    private static func big16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[data.startIndex + offset]) << 8 | UInt16(data[data.startIndex + offset + 1])
    }

    private static func big32(_ data: Data, _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 << 8 | UInt32(data[data.startIndex + offset + $1]) }
    }

    func testOpusIsPaddedToTheParityStrideAndUnpadded() throws {
        let opus = Data((0..<120).map { UInt8($0) })
        let packet = try XCTUnwrap(DirectAudioPacket.data(opus, sequence: 0x1234, timestamp: 0x89ab_cdef))
        XCTAssertEqual(packet.count, DirectAudioPacket.dataLength)
        XCTAssertEqual(Array(packet.prefix(12)), [0x80, 97, 0x12, 0x34, 0x89, 0xab, 0xcd, 0xef, 0, 0, 0, 0])
        XCTAssertEqual(Array(packet.suffix(8)), Array(repeating: 8, count: 8))
        // A slice keeps its indices, as a datagram payload does.
        XCTAssertEqual(DirectAudioPacket.opus(fromPayload: packet.dropFirst(12)), opus)
        let longest = Data(repeating: 3, count: 127)
        let full = try XCTUnwrap(DirectAudioPacket.data(longest, sequence: 0, timestamp: 0))
        XCTAssertEqual(DirectAudioPacket.opus(fromPayload: full.dropFirst(12)), longest)

        XCTAssertNil(DirectAudioPacket.data(Data(), sequence: 0, timestamp: 0))
        XCTAssertNil(DirectAudioPacket.data(Data(count: 128), sequence: 0, timestamp: 0))
        let payload = Data(packet.dropFirst(12))
        var zero = payload
        zero[zero.count - 1] = 0
        var whole = payload
        whole[whole.count - 1] = 128
        var uneven = payload
        uneven[uneven.count - 3] = 7
        for invalid in [zero, whole, uneven, Data(payload.dropLast()), payload + Data([8])] {
            XCTAssertNil(DirectAudioPacket.opus(fromPayload: invalid))
        }
    }

    func testSenderProtectsEveryFourPacketsWithTheExistingParity() throws {
        let sender = try DirectAudioSender()
        let tones = DirectMediaToneSource()
        var packets = [Data]()
        for _ in 0..<12 { packets += try sender.next(from: tones) }
        XCTAssertEqual(tones.frames, 12 * DirectAudioPacket.frames)
        XCTAssertEqual(packets.count, 18)
        for block in 0..<3 {
            let data = packets[(block * 6)..<(block * 6 + 4)], parity = packets[(block * 6 + 4)..<(block * 6 + 6)]
            for (offset, packet) in data.enumerated() {
                let index = block * 4 + offset
                XCTAssertEqual(packet.count, DirectAudioPacket.dataLength)
                XCTAssertEqual(Array(packet.prefix(2)), [0x80, DirectAudioPacket.dataType])
                XCTAssertEqual(Self.big16(packet, 2), UInt16(index))
                XCTAssertEqual(Self.big32(packet, 4), UInt32(index * DirectAudioPacket.duration))
                XCTAssertEqual(DirectAudioPacket.opus(fromPayload: packet.dropFirst(12))?.count, 120)
            }
            var shards = [UInt8](repeating: 0, count: 6 * DirectAudioPacket.stride)
            for (row, packet) in data.enumerated() {
                shards.replaceSubrange((row * 128)..<((row + 1) * 128), with: packet.dropFirst(12))
            }
            XCTAssertTrue(dl_audio_fec_encode(&shards, shards.count))
            for (row, packet) in parity.enumerated() {
                XCTAssertEqual(packet.count, DirectAudioPacket.parityLength)
                XCTAssertEqual(Array(packet.prefix(2)), [0x80, DirectAudioPacket.parityType])
                // Parity reuses the next data sequence numbers. Receivers sort by type.
                XCTAssertEqual(Self.big16(packet, 2), UInt16(block * 4 + 4 + row))
                XCTAssertEqual(Array(packet[packet.startIndex + 12...packet.startIndex + 13]),
                               [UInt8(row), DirectAudioPacket.dataType])
                XCTAssertEqual(Self.big16(packet, 14), UInt16(block * 4))
                XCTAssertEqual(Self.big32(packet, 16), UInt32(block * 20))
                XCTAssertEqual(Data(packet.dropFirst(24)), Data(shards[((4 + row) * 128)..<((5 + row) * 128)]))
            }
        }

        // The client's decoder hears both tones once the encoder's lookahead passes.
        var config = OPUS_MULTISTREAM_CONFIGURATION(sampleRate: 48_000, channelCount: 2, streams: 1,
            coupledStreams: 1, samplesPerFrame: Int32(DirectAudioPacket.frames), mapping: (0, 1, 0, 0, 0, 0, 0, 0))
        let playback = try XCTUnwrap(DLPlaybackCreate(&config))
        defer { DLPlaybackDestroy(playback) }
        for packet in packets where packet[packet.startIndex + 1] == DirectAudioPacket.dataType {
            let opus = try XCTUnwrap(DirectAudioPacket.opus(fromPayload: packet.dropFirst(12)))
            opus.withUnsafeBytes { DLPlaybackDecode(playback, $0.bindMemory(to: UInt8.self).baseAddress, Int32($0.count)) }
        }
        var samples = [Int16](repeating: 0, count: 480 * 2)
        XCTAssertEqual(DLPlaybackRead(playback, &samples, 480), 480)
        for channel in 0...1 {
            let wanted = StereoSignal.magnitude(samples, channel: channel, frequency: 1000 * (1 + channel))
            let other = StereoSignal.magnitude(samples, channel: channel, frequency: 1000 * (2 - channel))
            XCTAssertGreaterThan(wanted, 5000)
            XCTAssertGreaterThan(wanted, 5 * other)
        }
    }

    func testAudioKeepsItsCadenceThroughAKeyframeTrain() async throws {
        let (host, client) = DirectMediaTestLink.pair()
        let tap = DirectMediaTapLink(client)
        let source = DirectMediaToneSource(video: try DirectMediaNoiseSource(width: 1280, height: 720))
        let session = try DirectMediaTestSession(.test(start: 10_000, audio: true),
                                                 desktop: HostDesktop { _, _, _, _ in source },
                                                 host: host, client: tap)
        defer { session.stop() }
        try await session.start()
        try await eventually { session.decoder.accepted >= 30 }
        session.stop()
        let sent = session.sender.statistics
        let arrivals = tap.arrivals
        let audio = arrivals.filter { $0.channel == .audio && $0.payload[$0.payload.startIndex + 1] == 97 }
        let parity = arrivals.filter { $0.channel == .audio && $0.payload[$0.payload.startIndex + 1] == 127 }
        let keyframe = arrivals.filter { arrival in
            arrival.channel == .video && arrival.payload.withUnsafeBytes { DirectVideoSender.frame(of: $0) } == 1
        }
        // The first picture leaves as a paced train. Audio keeps its 5 ms cadence inside it.
        let start = try XCTUnwrap(keyframe.first?.time), end = try XCTUnwrap(keyframe.last?.time)
        let train = end - start
        let during = audio.filter { (start...end).contains($0.time) }.count
        print("Direct audio keyframeTrainMS=\(String(format: "%.1f", train / .milliseconds(1))) " +
              "keyframeDatagrams=\(keyframe.count) audioDuringTrain=\(during) audio=\(audio.count) " +
              "parity=\(parity.count)")
        XCTAssertGreaterThan(train, .milliseconds(20))
        XCTAssertGreaterThanOrEqual(during, Int(train / .milliseconds(DirectAudioPacket.duration)) - 2)
        let gaps = zip(audio.dropFirst(), audio).map { $0.time - $1.time }
        XCTAssertLessThanOrEqual(gaps.max() ?? .zero, .milliseconds(20))
        // Every data packet arrives once and in order, with parity for each completed block.
        let sequences = audio.map { Self.big16($0.payload, 2) }
        XCTAssertEqual(sequences, (0..<sequences.count).map { UInt16($0) })
        XCTAssertLessThanOrEqual(abs(parity.count / 2 - audio.count / 4), 1)
        XCTAssertLessThanOrEqual(audio.count, sent.audioPackets)
        XCTAssertGreaterThanOrEqual(audio.count, sent.audioPackets - 8)
        session.assertNoFailures()
    }
}
