#if DAYLIGHT_HOST_METRICS
import CMoonlight
import XCTest
@testable import DaylightHosting

final class CompactAudioTests: XCTestCase {
    func testModeChangesKeepSequenceTimestampsAndCompleteRepairBlocks() throws {
        let sender = try DirectAudioSender()
        let tones = DirectMediaToneSource()
        for index in 0..<12 {
            if index == 1 { sender.compact = true }
            if index == 6 { sender.compact = false }
            let packets = try sender.next(from: tones)
            let first = try XCTUnwrap(packets.first)
            let compact = (4..<8).contains(index)
            XCTAssertEqual(first[1], compact ? DirectAudioPacket.compactType : DirectAudioPacket.dataType)
            XCTAssertEqual(Array(first[2..<8]), [0, UInt8(index), 0, 0, 0, UInt8(index * 5)])
            XCTAssertEqual(packets.count, !compact && index % 4 == 3 ? 3 : 1)
            if compact {
                XCTAssertTrue((1...40).contains(first.count - DirectAudioPacket.rtpHeader))
            } else {
                XCTAssertEqual(DirectAudioPacket.opus(fromPayload: first.dropFirst(12))?.count, 120)
                XCTAssertTrue(packets.dropFirst().allSatisfy { $0[1] == DirectAudioPacket.parityType })
            }
        }
        XCTAssertEqual(tones.frames, 12 * DirectAudioPacket.frames)
    }

    func testCompactSilenceAndStereoStayUnderOneHundredKbpsIncludingEnvelope() throws {
        for source in [nil, DirectMediaToneSource()] {
            let sender = try DirectAudioSender()
            sender.compact = true
            var config = OPUS_MULTISTREAM_CONFIGURATION(sampleRate: 48_000, channelCount: 2, streams: 1,
                coupledStreams: 1, samplesPerFrame: Int32(DirectAudioPacket.frames), mapping: (0, 1, 0, 0, 0, 0, 0, 0))
            let playback = try XCTUnwrap(DLPlaybackCreate(&config))
            defer { DLPlaybackDestroy(playback) }
            var bytes = 0
            var decoded = [Int16]()
            for i in 0..<200 {
                let datagrams = try sender.next(from: source)
                XCTAssertEqual(datagrams.count, 1)
                let packet = try XCTUnwrap(datagrams.first)
                bytes += packet.count + DirectMediaDatagram.headerSize
                XCTAssertEqual(packet[1], DirectAudioPacket.compactType)
                let opus = packet.dropFirst(DirectAudioPacket.rtpHeader)
                opus.withUnsafeBytes {
                    DLPlaybackDecode(playback, $0.bindMemory(to: UInt8.self).baseAddress, Int32($0.count))
                }
                guard i % 2 == 1 else { continue }
                var samples = [Int16](repeating: 0, count: 480 * 2)
                XCTAssertEqual(DLPlaybackRead(playback, &samples, 480), 480)
                if i >= 20 { decoded += samples }
            }
            XCTAssertLessThan(bytes * 8, 100_000)
            if source == nil {
                XCTAssertTrue(decoded.allSatisfy { abs(Int($0)) < 8 })
            } else {
                for channel in 0...1 {
                    let frequency = 1000 * (channel + 1)
                    XCTAssertGreaterThan(StereoSignal.magnitude(decoded, channel: channel, frequency: frequency), 4_000)
                }
            }
        }
    }
}
#endif
