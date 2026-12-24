import CMoonlight
import CoreVideo
import XCTest
@testable import DaylightHosting

final class HostAudioEncoderTests: XCTestCase {
    private final class Signal: HostMediaSource {
        let fill: @Sendable (UnsafeMutableBufferPointer<Float>) -> Void

        init(_ fill: @escaping @Sendable (UnsafeMutableBufferPointer<Float>) -> Void) { self.fill = fill }
        func start() async throws {}
        var hasVideo: Bool { false }
        func latestVideo() -> CVPixelBuffer? { nil }
        func drainStereo(into buffer: UnsafeMutableBufferPointer<Float>) { fill(buffer) }
        func stop() {}
    }

    func testCoalescedPollsCatchUpByAtMostThirtyMilliseconds() throws {
        for duration in [5, 10] {
            let encoder = try HostAudioEncoder(durationMs: duration)
            let limit = UInt(30 / duration)
            XCTAssertEqual(encoder.packetsDue(elapsedTicks: 0), 0)
            XCTAssertEqual(encoder.packetsDue(elapsedTicks: 1), 1)
            XCTAssertEqual(encoder.packetsDue(elapsedTicks: 2), 2)
            XCTAssertEqual(encoder.packetsDue(elapsedTicks: limit), limit)
            XCTAssertEqual(encoder.packetsDue(elapsedTicks: .max), limit)
        }
    }

    func testNegotiatedDurationsAndStereoChannelsRoundTripThroughClient() throws {
        for duration in [5, 10] {
            let encoder = try HostAudioEncoder(durationMs: duration)
            let decoder = try playback(duration: duration)
            defer { DLPlaybackDestroy(decoder) }
            let tones = Signal { buffer in
                XCTAssertEqual(buffer.count, duration * 48 * 2)
                // Both tones complete an integer number of cycles every 5 ms.
                for i in 0..<(buffer.count / 2) {
                    buffer[2 * i] = 0.5 * sin(2 * .pi * Float(i) / 48)
                    buffer[2 * i + 1] = 0.5 * sin(2 * .pi * Float(i) / 24)
                }
            }
            // Read in 10 ms quanta to meet the client's initial preroll.
            for block in 0..<6 {
                let samples = try decodeBlock(encoder, from: tones, decoder: decoder, duration: duration)
                if block == 0 { continue } // Encoder lookahead initially contains silence.
                for channel in 0...1 {
                    let wanted = StereoSignal.magnitude(samples, channel: channel, frequency: 1000 * (1 + channel))
                    let other = StereoSignal.magnitude(samples, channel: channel, frequency: 1000 * (2 - channel))
                    XCTAssertGreaterThan(wanted, 5000)
                    XCTAssertGreaterThan(wanted, 5 * other)
                }
            }
        }
    }

    func testSilentStreamAndSourceChangesKeepPacketSizeAndDoNotRepeatPCM() throws {
        for duration in [5, 10] {
            let encoder = try HostAudioEncoder(durationMs: duration)
            let decoder = try playback(duration: duration)
            defer { DLPlaybackDestroy(decoder) }
            let silence = try decodeBlock(encoder, from: nil, decoder: decoder, duration: duration)
            XCTAssertTrue(silence.allSatisfy { abs(Int($0)) < 8 })
            let samples = try decodeBlock(encoder, from: Signal { buffer in
                // Centre each channel independently so the test measures
                // sample reuse without a DC offset ringing through Opus.
                for i in 0..<(buffer.count / 2) {
                    let value = (Float(i % 20) - 9.5) / 20
                    buffer[2 * i] = value
                    buffer[2 * i + 1] = -value
                }
            }, decoder: decoder, duration: duration)
            XCTAssertTrue(samples.contains { abs(Int($0)) > 1000 })
            // Drain one block of codec overlap. Subsequent blocks must
            // remain quiet even when the encoder retains its history.
            _ = try decodeBlock(encoder, from: nil, decoder: decoder, duration: duration)
            for _ in 0..<4 {
                let quiet = try decodeBlock(encoder, from: nil, decoder: decoder, duration: duration)
                XCTAssertTrue(quiet.allSatisfy { abs(Int($0)) < 8 })
            }
        }
    }

    func testRejectsUnnegotiatedDurationsAndInvalidPCM() throws {
        for invalid in [Int.min, -1, 0, 1, 6, 20, Int.max] {
            XCTAssertThrowsError(try HostAudioEncoder(durationMs: invalid))
        }
        let encoder = try HostAudioEncoder(durationMs: 5)
        for invalid in [Float.nan, .infinity, -.infinity] {
            XCTAssertThrowsError(try encoder.packet(from: Signal { $0[0] = invalid }))
        }
        XCTAssertEqual(try encoder.packet(from: nil).count, 120)
    }

    /// `audio-tone-v1.json` is half a second of sound from this encoder, for
    /// the tests of clients that decode it some other way: 440 Hz on the left
    /// and 1,000 Hz on the right. `DAYLIGHT_WRITE_TONE` names a file to record
    /// it to again. Encoders may differ from one version to the next, so the
    /// recording is played here rather than compared.
    func testTheRecordedToneIsWhatThisEncoderSends() throws {
        struct Tone: Codable {
            let about, commit: String
            let packets: [String]
        }
        if let path = ProcessInfo.processInfo.environment["DAYLIGHT_WRITE_TONE"] {
            let encoder = try HostAudioEncoder(durationMs: 5)
            let source = DirectMediaToneSource(left: 440, right: 1_000)
            let packets = try (0..<100).map { _ in
                try encoder.packet(from: source).map { String(format: "%02x", $0) }.joined()
            }
            XCTAssertEqual(source.frames, 24_000)
            let json = JSONEncoder()
            json.outputFormatting = [.prettyPrinted, .sortedKeys]
            try json.encode(Tone(
                about: "Half a second of 48 kHz stereo from the Mac host's Opus encoder, 5 ms to a packet, in "
                    + "hexadecimal without padding. 440 Hz on the left and 1,000 Hz on the right, both at "
                    + "amplitude 0.5 from phase 0.",
                commit: ProcessInfo.processInfo.environment["DAYLIGHT_WRITE_TONE_COMMIT"] ?? "",
                packets: packets)).write(to: URL(fileURLWithPath: path))
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "audio-tone-v1", withExtension: "json",
                                                  subdirectory: "Fixtures"))
        let tone = try JSONDecoder().decode(Tone.self, from: Data(contentsOf: url))
        XCTAssertEqual(tone.packets.count, 100)
        let decoder = try playback(duration: 5)
        defer { DLPlaybackDestroy(decoder) }
        var heard = [Int16]()
        for (index, text) in tone.packets.enumerated() {
            let digits = Array(text)
            let packet = stride(from: 0, to: digits.count, by: 2).compactMap {
                UInt8(String(digits[$0...$0 + 1]), radix: 16)
            }
            XCTAssertEqual(packet.count, 120)
            DLPlaybackDecode(decoder, packet, Int32(packet.count))
            guard index % 2 == 1 else { continue }
            var samples = [Int16](repeating: 0, count: 480 * 2)
            XCTAssertEqual(DLPlaybackRead(decoder, &samples, 480), 480)
            heard += samples
        }
        // Skip the encoder's lookahead. 400 ms holds whole cycles of both.
        let settled = Array(heard[(4_800 * 2)...].prefix(19_200 * 2))
        XCTAssertEqual(settled.count, 19_200 * 2)
        for (channel, wanted, other) in [(0, 440, 1_000), (1, 1_000, 440)] {
            XCTAssertEqual(StereoSignal.magnitude(settled, channel: channel, frequency: wanted), 8_192, accuracy: 400)
            XCTAssertLessThan(StereoSignal.magnitude(settled, channel: channel, frequency: other), 80)
        }
    }

    private func playback(duration: Int) throws -> OpaquePointer {
        var config = OPUS_MULTISTREAM_CONFIGURATION(sampleRate: 48_000, channelCount: 2, streams: 1,
            coupledStreams: 1, samplesPerFrame: Int32(duration * 48), mapping: (0, 1, 0, 0, 0, 0, 0, 0))
        return try XCTUnwrap(DLPlaybackCreate(&config))
    }

    private func decodeBlock(_ encoder: HostAudioEncoder, from source: HostMediaSource?,
                             decoder: OpaquePointer, duration: Int) throws -> [Int16] {
        for _ in 0..<(10 / duration) {
            let packet = try encoder.packet(from: source)
            XCTAssertEqual(packet.count, duration * 24)
            packet.withUnsafeBytes { bytes in
                DLPlaybackDecode(decoder, bytes.bindMemory(to: UInt8.self).baseAddress, Int32(bytes.count))
            }
        }
        var samples = [Int16](repeating: 0, count: 480 * 2)
        XCTAssertEqual(DLPlaybackRead(decoder, &samples, 480), 480)
        return samples
    }
}

enum StereoSignal {
    // Project onto both phases so the check is independent of codec delay.
    static func magnitude(_ samples: [Int16], channel: Int, frequency: Int) -> Double {
        var real = 0.0, imaginary = 0.0
        let frames = samples.count / 2
        for i in 0..<frames {
            let angle = 2 * Double.pi * Double(i * frequency) / 48_000
            let sample = Double(samples[2 * i + channel])
            real += sample * cos(angle)
            imaginary += sample * sin(angle)
        }
        return hypot(real, imaginary) / Double(frames)
    }
}
