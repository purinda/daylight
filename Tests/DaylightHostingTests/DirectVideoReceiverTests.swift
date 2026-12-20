import XCTest
@testable import DaylightHosting

final class DirectVideoReceiverTests: XCTestCase {
    private let idr = Data([0, 0, 0, 1, 0x67, 0, 0, 0, 1, 0x68, 0, 0, 0, 1, 0x65])
    private let delta = Data([0, 0, 1, 0x41, 0x35])
    /// Payload bytes in each full packet after the 32-byte video headers.
    private let capacity = DirectMediaDatagram.videoStride - 32
    private let stride = DirectMediaDatagram.videoStride

    func testTwoParityShardsRecoverBothMissingDataPacketsIncludingShortTail() throws {
        let sender = try DirectVideoSender(codec: .h264)
        let receiver = DirectVideoReceiver(codec: .h264)
        let bytes = idr + Data(repeating: 0x5a, count: capacity - 8 - idr.count + 17)
        let packets = try sender.packets(bytes, keyframe: true, ticks: 0x12345678)
        XCTAssertEqual(packets.map(\.count), [stride, 49, stride, stride])
        XCTAssertNil(try receiver.receive(packets[3]))
        XCTAssertNil(try receiver.receive(packets[3]))
        let picture = try XCTUnwrap(receiver.receive(packets[2]))
        XCTAssertEqual(picture.frame, 1)
        XCTAssertEqual(receiver.recoveredPackets, 2)
        let wrongCodec = DirectVideoReceiver(codec: .hevc)
        XCTAssertNil(try wrongCodec.receive(packets[0]))
        XCTAssertThrowsError(try wrongCodec.receive(packets[1]))
        XCTAssertEqual(picture.ticks, 0x12345678)
        XCTAssertTrue(picture.keyframe)
        XCTAssertEqual(picture.bytes, bytes)
        for packet in packets { XCTAssertNil(try receiver.receive(packet)) }
    }

    func testHEVCReorderedBlocksRecoverOneLostShardInEach() throws {
        let sender = try DirectVideoSender(codec: .hevc)
        let receiver = DirectVideoReceiver(codec: .hevc)
        let prefix = Data([0, 0, 1, 64, 1, 0, 0, 1, 66, 1, 0, 0, 1, 68, 1, 0, 0, 1, 38, 1])
        let bytes = prefix + Data(repeating: 0x55, count: 212 * capacity)
        let packets = try sender.packets(bytes, keyframe: true, ticks: .max)
        // 213 data packets, balanced into blocks of 107 and 106.
        let second = packets.filter { $0[27] == 0x50 }
        let first = packets.filter { $0[27] == 0x40 }
        let incoming = Array(second.prefix(105).reversed()) + [second[106]] + first.dropFirst().prefix(107)
        let pictures = try incoming.compactMap { try receiver.receive($0) }
        XCTAssertEqual(pictures.count, 1)
        XCTAssertEqual(pictures.first?.bytes, bytes)
        XCTAssertEqual(pictures.first?.ticks, .max)
    }

    func testDataOnlyFallbackWithFullFirstBlockAndSingleByteTail() throws {
        let sender = try DirectVideoSender(codec: .h264)
        let receiver = DirectVideoReceiver(codec: .h264)
        let bytes = idr + Data(repeating: 0x2a, count: 1023 * capacity + 1 - 8 - idr.count)
        let packets = try sender.packets(bytes, keyframe: true, ticks: 7)
        XCTAssertEqual(packets.count, 1024)
        XCTAssertEqual(packets.last?.count, 33)
        let pictures = try packets.reversed().compactMap { try receiver.receive($0) }
        XCTAssertEqual(pictures.count, 1)
        XCTAssertEqual(pictures.first?.bytes, bytes)
    }

    func testInterleavedPicturesWaitForTheirReferenceAndDrainInOrder() throws {
        let sender = try DirectVideoSender(codec: .h264)
        let receiver = DirectVideoReceiver(codec: .h264)
        let first = try sender.packets(idr, keyframe: true, ticks: 1)
        let second = try sender.packets(delta, keyframe: false, ticks: 2)
        let third = try sender.packets(delta, keyframe: false, ticks: 3)
        let sliced = (Data([0xff]) + first[0]).dropFirst()
        XCTAssertEqual(try receiver.receive(sliced)?.frame, 1)
        XCTAssertNil(try receiver.receive(third[0]))
        XCTAssertNil(receiver.takeReady())
        XCTAssertEqual(try receiver.receive(second[0])?.frame, 2)
        let buffered = try XCTUnwrap(receiver.takeReady())
        XCTAssertEqual(buffered.frame, 3)
        XCTAssertFalse(buffered.keyframe)
        XCTAssertEqual(buffered.bytes, delta)
        XCTAssertNil(receiver.takeReady())
    }

    func testFrameCounterWrapAndFalseKeyframe() throws {
        let sender = try DirectVideoSender(codec: .h264)
        let receiver = DirectVideoReceiver(codec: .h264)
        var first = try sender.packets(idr, keyframe: true, ticks: .max)[0]
        var second = try sender.packets(delta, keyframe: false, ticks: 0)[0]
        for offset in 20...23 {
            first[offset] = .max
            second[offset] = 0
        }
        XCTAssertEqual(try receiver.receive(first)?.frame, UInt32.max)
        XCTAssertEqual(try receiver.receive(second)?.frame, 0)
        XCTAssertNil(try receiver.receive(first))
        second[35] = 2
        XCTAssertThrowsError(try DirectVideoReceiver(codec: .h264).receive(second))
    }

    func testUnrecoverableLossEvictsStaleFramesUntilAnIDR() throws {
        let sender = try DirectVideoSender(codec: .h264)
        let receiver = DirectVideoReceiver(codec: .h264)
        let first = try sender.packets(idr, keyframe: true, ticks: 1)
        XCTAssertNotNil(try receiver.receive(first[0]))
        let lost = try sender.packets(delta + Data(repeating: 4, count: 4000), keyframe: false, ticks: 2)
        for packet in lost.dropLast(3) { XCTAssertNil(try receiver.receive(packet)) }
        for ticks in UInt32(3)...8 {
            let packets = try sender.packets(delta, keyframe: false, ticks: ticks)
            for packet in packets { XCTAssertNil(try receiver.receive(packet)) }
        }
        XCTAssertTrue(receiver.needsKeyframe)
        for packet in lost { XCTAssertNil(try receiver.receive(packet)) }
        for packet in first { XCTAssertNil(try receiver.receive(packet)) }
        XCTAssertEqual(receiver.newest, 8)
        let fresh = try sender.packets(idr, keyframe: true, ticks: 9)
        XCTAssertEqual(try receiver.receive(fresh[0])?.frame, 9)
        XCTAssertFalse(receiver.needsKeyframe)
        // Frames 2 to 8 were never delivered.
        XCTAssertEqual(receiver.skippedPictures, 7)
        let next = try sender.packets(delta, keyframe: false, ticks: 10)
        XCTAssertEqual(try receiver.receive(next[0])?.frame, 10)
    }

    func testRejectsInvalidRouteFlagsFrameHeaderAndLength() throws {
        let sender = try DirectVideoSender(codec: .h264)
        let packet = try sender.packets(idr, keyframe: true, ticks: 1)[0]
        for invalid in [Data(), Data(packet.prefix(32)), packet + Data(count: stride), Data(packet.dropLast())] {
            XCTAssertThrowsError(try DirectVideoReceiver(codec: .h264).receive(invalid))
        }
        for offset in [0, 1, 2, 8, 16, 17, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40] {
            var bad = packet
            bad[offset] ^= 1
            XCTAssertThrowsError(try DirectVideoReceiver(codec: .h264).receive(bad), "Malformed byte \(offset)")
        }
    }

    func testRejectsContradictoryDuplicatesAndInconsistentMetadata() throws {
        let sender = try DirectVideoSender(codec: .h264)
        let packets = try sender.packets(idr + Data(count: 1200), keyframe: true, ticks: 1)
        let receiver = DirectVideoReceiver(codec: .h264)
        XCTAssertNil(try receiver.receive(packets[0]))
        var duplicate = packets[0]
        duplicate[50] ^= 1
        XCTAssertThrowsError(try receiver.receive(duplicate))
        XCTAssertNil(try receiver.receive(packets[0]))
        var changed = packets[1]
        changed[4] ^= 1
        XCTAssertThrowsError(try receiver.receive(changed))
        XCTAssertNil(try receiver.receive(packets[0]))
        XCTAssertThrowsError(try receiver.receive(packets[1].dropLast()))
    }
}
