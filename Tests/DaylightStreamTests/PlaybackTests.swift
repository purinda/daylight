import CMoonlight
import XCTest

final class PlaybackTests: XCTestCase {
    // Synthetic 5 ms sawtooth, encoded with libopus 1.6.1 at 64 kbps stereo.
    private let packet: [UInt8] = [
        0xEC, 0x9F, 0xE9, 0x16, 0x92, 0xD1, 0x39, 0x94, 0xA3, 0x25,
        0xC5, 0x00, 0xF1, 0x62, 0xDF, 0xA9, 0x0E, 0xD1, 0xE2, 0xFA,
        0x0C, 0x02, 0x31, 0x8F, 0xA2, 0x44, 0x1E, 0x73, 0x8D, 0xE7,
        0xB0, 0x93, 0x81, 0x59, 0x21, 0xFB, 0xDC, 0x0F, 0x10, 0xB1
    ]

    private var stereo: OPUS_MULTISTREAM_CONFIGURATION {
        OPUS_MULTISTREAM_CONFIGURATION(sampleRate: 48_000, channelCount: 2, streams: 1,
            coupledStreams: 1, samplesPerFrame: 240, mapping: (0, 1, 0, 0, 0, 0, 0, 0))
    }

    func testPrerollDecodeConcealmentAndUnderrun() throws {
        var config = stereo
        let audio = try XCTUnwrap(DLPlaybackCreate(&config))
        defer { DLPlaybackDestroy(audio) }
        var samples = [Int16](repeating: 123, count: 1024)
        DLPlaybackDecode(audio, packet, Int32(packet.count))
        XCTAssertEqual(DLPlaybackRead(audio, &samples, 512), 0)
        XCTAssertTrue(samples.allSatisfy { $0 == 0 })

        DLPlaybackDecode(audio, nil, 0)
        XCTAssertEqual(DLPlaybackRead(audio, &samples, 512), 480)
        XCTAssertTrue(samples.prefix(480).contains { $0 != 0 })
        XCTAssertTrue(samples.suffix(64).allSatisfy { $0 == 0 })
        XCTAssertEqual(DLPlaybackRead(audio, &samples, 512), 0)
        XCTAssertTrue(samples.allSatisfy { $0 == 0 })
    }

    func testWrapAndBoundedBacklog() throws {
        var config = stereo
        let audio = try XCTUnwrap(DLPlaybackCreate(&config))
        defer { DLPlaybackDestroy(audio) }
        var samples = [Int16](repeating: 0, count: 960)
        for _ in 0..<100 {
            for _ in 0..<2 { DLPlaybackDecode(audio, packet, Int32(packet.count)) }
            XCTAssertEqual(DLPlaybackRead(audio, &samples, 480), 480)
        }
        for _ in 0..<100 { DLPlaybackDecode(audio, packet, Int32(packet.count)) }
        XCTAssertEqual(DLPlaybackRead(audio, &samples, 480), 480)
        XCTAssertEqual(DLPlaybackRead(audio, &samples, 480), 480)
        XCTAssertEqual(DLPlaybackRead(audio, &samples, 480), 0)
    }

    func testRejectsInvalidConfigurationAndHandlesMissingPlayback() {
        var config = stereo
        config.samplesPerFrame = 0
        XCTAssertNil(DLPlaybackCreate(&config))
        XCTAssertNil(DLPlaybackCreate(nil))
        DLPlaybackDecode(nil, nil, 0)
        var samples: [Int16] = [1, 1]
        XCTAssertEqual(DLPlaybackRead(nil, &samples, 1), 0)
        XCTAssertEqual(samples, [0, 0])
        DLPlaybackDestroy(nil)
    }
}
