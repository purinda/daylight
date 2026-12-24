import CDaylightHost
import XCTest
@testable import DaylightHosting

final class AudioRecoveryTests: XCTestCase {
    func testBothDurationsProduceGameStreamParityOverOnlyThePayload() throws {
        for (duration, stride) in [(5, 128), (10, 256)] {
            let codec = try XCTUnwrap(dl_audio_recovery_create(UInt32(duration), dl_audio_fec_encode))
            defer { dl_audio_recovery_destroy(codec) }
            var out = [UInt8](repeating: 0, count: 560)
            let capacity = out.count
            for i in 0..<4 {
                var packet: [UInt8] = [0x80, 97, 0, UInt8(i), 0, 0, 0, UInt8(i * duration), 0, 0, 0, 1]
                // A repeating identity matrix makes each parity byte depend on
                // exactly one data row, independently of RTP headers.
                packet += (0..<stride).map { $0 % 4 == i ? 1 : 0 }
                let written = dl_audio_recovery_push(codec, packet, packet.count, &out, capacity)
                XCTAssertEqual(written, i == 3 ? Int32(stride + 24) : 0)
            }
            let expected: [[UInt8]] = [[0x77, 0x40, 0x38, 0x0e], [0xc7, 0xa7, 0x0d, 0x6c]]
            for index in 0..<2 {
                let start = index * (stride + 24)
                XCTAssertEqual(out[start + 1], 127)
                XCTAssertEqual(out[start + 12], UInt8(index))
                XCTAssertEqual(out[start + 13], 97)
                let payload = out[(start + 24)..<(start + 24 + stride)]
                XCTAssertEqual(Array(payload), (0..<stride).map { expected[index][$0 % 4] })
            }
        }
    }

    /// The example block in `audio-repair-v1.json`, which other clients' tests
    /// share. Its repair was worked out apart from this code, by the
    /// arithmetic in docs/direct-connections.md.
    func testTheDocumentedBlockIsWhatTheHostSendsAndRepairsAnyTwoLosses() throws {
        struct Block: Decodable { let opusLengths: [Int], data, repair: [String] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "audio-repair-v1", withExtension: "json",
                                                  subdirectory: "Fixtures"))
        let block = try JSONDecoder().decode(Block.self, from: Data(contentsOf: url))
        func bytes(_ text: String) -> [UInt8] {
            let digits = Array(text)
            return stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(digits[$0...$0 + 1]), radix: 16) }
        }
        let data = block.data.map(bytes), repair = block.repair.map(bytes)
        XCTAssertEqual(data.map { DirectAudioPacket.opus(fromPayload: Data($0.dropFirst(12)))?.count }, block.opusLengths)

        let codec = try XCTUnwrap(dl_audio_recovery_create(5, dl_audio_fec_encode))
        defer { dl_audio_recovery_destroy(codec) }
        var out = [UInt8](repeating: 0, count: 304)
        for (index, packet) in data.enumerated() {
            XCTAssertEqual(dl_audio_recovery_push(codec, packet, packet.count, &out, 304), index == 3 ? 152 : 0)
        }
        XCTAssertEqual(out, repair.flatMap { $0 })

        let whole = data.flatMap { $0.dropFirst(12) } + repair.flatMap { $0.dropFirst(24) }
        for first in 0..<6 {
            for second in first..<6 {
                var shards = whole
                var missing = [UInt8](repeating: 0, count: 6)
                for lost in [first, second] {
                    missing[lost] = 1
                    shards.replaceSubrange((lost * 128)..<((lost + 1) * 128), with: repeatElement(0, count: 128))
                }
                XCTAssertTrue(dl_audio_fec_reconstruct(&shards, shards.count, missing, 6))
                XCTAssertEqual(shards.prefix(512), whole.prefix(512), "Lost \(first) and \(second)")
            }
        }
    }

    func testInvalidSizesAndMissingEncoderCannotWriteResults() throws {
        XCTAssertNil(dl_audio_recovery_create(5, nil))
        XCTAssertNil(dl_audio_recovery_create(20, dl_audio_fec_encode))
        let codec = try XCTUnwrap(dl_audio_recovery_create(5, dl_audio_fec_encode))
        defer { dl_audio_recovery_destroy(codec) }
        var out = [UInt8](repeating: 7, count: 560)
        let packet = [UInt8(0x80), 97] + [UInt8](repeating: 0, count: 138)
        XCTAssertEqual(dl_audio_recovery_push(codec, packet, 140, &out, 303), -1)
        XCTAssertEqual(dl_audio_recovery_push(codec, packet, 139, &out, 560), -1)
        XCTAssertEqual(dl_audio_recovery_push(codec, nil, 140, &out, 560), -1)
        XCTAssertFalse(dl_audio_fec_encode(&out, 560))
        XCTAssertTrue(out.allSatisfy { $0 == 7 })
    }
}
