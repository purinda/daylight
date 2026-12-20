import CDaylightHost
import XCTest

final class DirectRecoveryTests: XCTestCase {
    func testEveryLossPatternForThreePacketsAndTwoParityPackets() {
        for stride in [528, 1424] {
            let length = 5 * stride
            var encoded = (0..<length).map { UInt8(truncatingIfNeeded: $0 * 17 + $0 / 19) }
            XCTAssertTrue(dl_fec_encode(&encoded, length, 3, 2, UInt32(stride)))
            for mask in 0..<32 {
                let missing = (0..<5).map { UInt8((mask >> $0) & 1) }
                var received = encoded
                for i in missing.indices where missing[i] == 1 {
                    received.replaceSubrange(i * stride..<(i + 1) * stride,
                                             with: repeatElement(UInt8(0xbc), count: stride))
                }
                let recoverable = mask.nonzeroBitCount <= 2
                var expected = received
                if recoverable {
                    expected[0..<(3 * stride)] = encoded[0..<(3 * stride)]
                }
                let recovered = dl_fec_reconstruct(&received, length, 3, 2, UInt32(stride), missing, 5)
                XCTAssertEqual(recovered, recoverable, "loss mask \(mask)")
                XCTAssertTrue(received == expected, "loss mask \(mask)")
                XCTAssertEqual(missing, (0..<5).map { UInt8((mask >> $0) & 1) })
            }
        }
    }

    func testInvalidBlockOrLossMapLeavesPacketsUntouched() {
        let missing: [UInt8] = [1, 0, 0]
        var block = [UInt8](repeating: 0x55, count: 256 * 528)
        block.withUnsafeMutableBufferPointer { buffer in
            let p = buffer.baseAddress
            XCTAssertFalse(dl_fec_reconstruct(nil, 1056, 1, 1, 528, missing, 2))
            XCTAssertFalse(dl_fec_reconstruct(p, 1056, 1, 1, 528, nil, 2))
            XCTAssertFalse(dl_fec_reconstruct(p, 1056, 1, 1, 528, missing, 1))
            XCTAssertFalse(dl_fec_reconstruct(p, 1056, 1, 1, 528, missing, 3))
            XCTAssertFalse(dl_fec_reconstruct(p, 1056, 1, 1, 528, [0, 2], 2))
            XCTAssertFalse(dl_fec_reconstruct(p, 528, 0, 1, 528, missing, 1))
            XCTAssertFalse(dl_fec_reconstruct(p, 528, 1, 0, 528, missing, 1))
            XCTAssertFalse(dl_fec_reconstruct(p, 1056, .max, 3, 528, missing, 2))
            XCTAssertFalse(dl_fec_reconstruct(p, 1056, 3, .max, 528, missing, 2))
            let marks = [UInt8](repeating: 0, count: 256)
            XCTAssertFalse(dl_fec_reconstruct(p, buffer.count, 255, 1, 528, marks, 256))
            XCTAssertFalse(dl_fec_reconstruct(p, 1055, 1, 1, 528, missing, 2))
            XCTAssertFalse(dl_fec_reconstruct(p, 1057, 1, 1, 528, missing, 2))
            for stride: UInt32 in [0, 512, 529, 1440] {
                XCTAssertFalse(dl_fec_reconstruct(p, 2 * Int(stride), 1, 1, stride, missing, 2))
            }
        }
        XCTAssertTrue(block.allSatisfy { $0 == 0x55 })
    }

    func testEveryAudioLossPatternOfUpToTwoOfSixShardsIsRebuilt() {
        for stride in [128, 256] {
            let length = 6 * stride
            var encoded = (0..<length).map { UInt8(truncatingIfNeeded: $0 * 29 + $0 / 7) }
            XCTAssertTrue(dl_audio_fec_encode(&encoded, length))
            for mask in 0..<64 {
                let missing = (0..<6).map { UInt8((mask >> $0) & 1) }
                var received = encoded
                for i in missing.indices where missing[i] == 1 {
                    received.replaceSubrange(i * stride..<(i + 1) * stride,
                                             with: repeatElement(UInt8(0xbc), count: stride))
                }
                let recoverable = mask.nonzeroBitCount <= 2
                var expected = received
                if recoverable {
                    // The four data shards, byte for byte. Parity stays as received.
                    expected[0..<(4 * stride)] = encoded[0..<(4 * stride)]
                }
                let recovered = dl_audio_fec_reconstruct(&received, length, missing, 6)
                XCTAssertEqual(recovered, recoverable, "stride \(stride) loss mask \(mask)")
                XCTAssertTrue(received == expected, "stride \(stride) loss mask \(mask)")
                XCTAssertEqual(missing, (0..<6).map { UInt8((mask >> $0) & 1) })
            }
        }
    }

    func testInvalidAudioBlockOrLossMapLeavesShardsUntouched() {
        let missing: [UInt8] = [1, 0, 0, 0, 0, 0]
        var block = [UInt8](repeating: 0x55, count: 6 * 256 + 8)
        block.withUnsafeMutableBufferPointer { buffer in
            let p = buffer.baseAddress!
            XCTAssertFalse(dl_audio_fec_reconstruct(nil, 768, missing, 6))
            XCTAssertFalse(dl_audio_fec_reconstruct(p, 768, nil, 6))
            for length in [0, 6 * 128 - 1, 6 * 128 + 1, 6 * 192, 6 * 256 - 1, 6 * 256 + 1, 6 * 512] {
                XCTAssertFalse(dl_audio_fec_reconstruct(p, length, missing, 6), "length \(length)")
            }
            XCTAssertFalse(dl_audio_fec_reconstruct(p, 768, missing, 5))
            XCTAssertFalse(dl_audio_fec_reconstruct(p, 768, missing + [0], 7))
            XCTAssertFalse(dl_audio_fec_reconstruct(p, 768, [2, 0, 0, 0, 0, 0], 6))
            // A map inside the block it describes, at either end.
            XCTAssertFalse(dl_audio_fec_reconstruct(p, 768, p, 6))
            XCTAssertFalse(dl_audio_fec_reconstruct(p + 6, 768, p, 6))
            XCTAssertFalse(dl_audio_fec_reconstruct(p, 768, p + 762, 6))
        }
        XCTAssertTrue(block.allSatisfy { $0 == 0x55 })
    }
}
