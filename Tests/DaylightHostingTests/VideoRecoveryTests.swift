import CDaylightHost
import XCTest

final class VideoRecoveryTests: XCTestCase {
    func testInvalidFECConfigurationAndBuffersAreRejected() {
        XCTAssertNil(dl_video_create_fec(992, nil))
        for size: UInt32 in [0, 496, 513, 1424, .max] {
            XCTAssertNil(dl_video_create_fec(size, dl_fec_encode))
        }

        XCTAssertFalse(dl_fec_encode(nil, 1056, 1, 1, 528))
        var storage = [UInt8](repeating: 0x55, count: 256 * 528)
        storage.withUnsafeMutableBufferPointer { buffer in
            let p = buffer.baseAddress
            XCTAssertFalse(dl_fec_encode(p, 528, 0, 1, 528))
            XCTAssertFalse(dl_fec_encode(p, 528, 1, 0, 528))
            XCTAssertFalse(dl_fec_encode(p, buffer.count, 255, 1, 528))
            XCTAssertFalse(dl_fec_encode(p, 1055, 1, 1, 528))
            XCTAssertFalse(dl_fec_encode(p, 1057, 1, 1, 528))
            for stride: UInt32 in [0, 512, 529, 1440] {
                XCTAssertFalse(dl_fec_encode(p, 2 * Int(stride), 1, 1, stride))
            }
        }
        XCTAssertTrue(storage.allSatisfy { $0 == 0x55 })
    }

    func testGameStreamParityVectorAtBothStrideLimits() {
        // Unit vectors expose the two rows of nanors' GameStream matrix
        // directly. Placing the second marker last also checks the stride.
        for stride in [528, 1424] {
            var block = [UInt8](repeating: 0, count: 4 * stride)
            block[0] = 1
            block[2 * stride - 1] = 1
            var expected = block
            expected[2 * stride] = 142
            expected[3 * stride - 1] = 244
            expected[3 * stride] = 244
            expected[4 * stride - 1] = 142
            XCTAssertTrue(dl_fec_encode(&block, 4 * stride, 2, 2, UInt32(stride)))
            XCTAssertTrue(block == expected)
        }
    }

    private func packetize(_ video: OpaquePointer, tail: Int) -> [[UInt8]] {
        // The 992-byte negotiation leaves 968 bytes after both video headers.
        let prefix: [UInt8] = [0, 0, 1, 0x67, 0, 0, 1, 0x68, 0, 0, 1, 0x65]
        let unit = prefix + [UInt8](repeating: 0x5a, count: 968 + tail - prefix.count)
        var packets: [[UInt8]] = []
        let emitted = withUnsafeMutablePointer(to: &packets) { output in
            dl_video_packetize(video, unit, unit.count, true, 0x12345678, output) { context, bytes, length, frame in
                guard let context, let bytes, length >= 32, length <= 1008 else { return false }
                XCTAssertEqual(UInt32(bytes[20]), frame)
                let packet = Array(UnsafeBufferPointer(start: bytes, count: length))
                context.assumingMemoryBound(to: [[UInt8]].self).pointee.append(packet)
                return true
            }
        }
        XCTAssertTrue(emitted)
        return packets
    }

    func testShortFinalDataPacketIsZeroPaddedOnlyForParity() throws {
        let video = try XCTUnwrap(dl_video_create_fec(992, dl_fec_encode))
        defer { dl_video_destroy(video) }
        // Leave nonzero data in the reusable block before sending a short tail.
        XCTAssertEqual(packetize(video, tail: 976).map(\.count), [1008, 1008, 1008, 1008])
        let packets = packetize(video, tail: 17)
        let lengths = packets.map(\.count)
        XCTAssertEqual(lengths, [1008, 49, 1008, 1008])
        guard lengths == [1008, 49, 1008, 1008] else { return }

        for (i, packet) in packets.enumerated() {
            XCTAssertEqual(Array(packet[0..<8]), [0x90, 96, 0, UInt8(4 + i), 0x12, 0x34, 0x56, 0x78])
            XCTAssertEqual(Array(packet[20..<24]), [2, 0, 0, 0])
            XCTAssertEqual(packet[27], 0)
            // Two data shards, shard index i and 100% parity in little-endian fecInfo.
            XCTAssertEqual(Array(packet[28..<32]), [0x40, 0x06 | UInt8(i << 4), 0x80, 0])
        }
        XCTAssertEqual(packets[0][24], 0x05)
        XCTAssertEqual(packets[1][24], 0x03)
        XCTAssertEqual(Array(packets[0][32..<40]), [1, 0, 0, 2, 17, 0, 0, 0])
        XCTAssertEqual(Array(packets[1][32...]), [UInt8](repeating: 0x5a, count: 17))

        // Recreate the decoder's full-width block from the two transmitted
        // packets, filling absent bytes with zeros. Only routing fields may
        // differ from the raw parity produced by the linked nanors encoder.
        var block = packets[0] + packets[1]
        block += [UInt8](repeating: 0, count: 4 * 1008 - block.count)
        let size = block.count
        XCTAssertTrue(dl_fec_encode(&block, size, 2, 2, 1008))
        for i in 2...3 {
            let parity = block[(i * 1008)..<((i + 1) * 1008)]
            for range in [16..<20, 24..<27, 32..<1008] {
                XCTAssertTrue(packets[i][range].elementsEqual(parity.dropFirst(range.lowerBound).prefix(range.count)))
            }
            XCTAssertTrue(packets[i][32...].contains { $0 != 0 })
        }
    }
}
