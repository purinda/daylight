import XCTest
@testable import DaylightHosting

final class DirectVideoSenderTests: XCTestCase {
    func testDirectFramesIncludeParityAndFitBesideTheMediaEnvelope() throws {
        let sender = try DirectVideoSender(codec: .h264)
        XCTAssertEqual(sender.stride, DirectMediaDatagram.videoStride)
        let delta = Data([0, 0, 0, 1, 0x41, 0x81])
        XCTAssertThrowsError(try sender.packets(delta, keyframe: false, ticks: 0))
        let picture = Data([0, 0, 0, 1, 0x67, 0, 0, 0, 1, 0x68, 0, 0, 0, 1, 0x65]) +
            Data(repeating: 12, count: 16_384)
        let packets = try sender.packets(picture, keyframe: true, ticks: 0)
        XCTAssertTrue(packets.allSatisfy { (33...DirectMediaDatagram.videoStride).contains($0.count) })
        XCTAssertEqual(packets.count, 18) // 15 data and 3 recovery packets
        let next = try sender.packets(delta, keyframe: false, ticks: 1500)
        XCTAssertEqual(next.count, 3)
        XCTAssertEqual(next[0][20], 2)
        XCTAssertEqual(next[0].suffix(delta.count), delta)
        XCTAssertThrowsError(try sender.packets(Data(), keyframe: true, ticks: 3000))
    }

    func testPicturesKeepParityUpToTheProtectedSizeAndNoFurther() throws {
        let sender = try DirectVideoSender(codec: .h264)
        XCTAssertEqual(sender.protectedPictureBytes, 936_184)
        XCTAssertEqual(try DirectVideoSender(codec: .hevc, stride: 528).protectedPictureBytes, 848 * 496 - 8)
        let prefix = Data([0, 0, 0, 1, 0x67, 0, 0, 0, 1, 0x68, 0, 0, 0, 1, 0x65])
        func packets(_ bytes: Int) throws -> [Data] {
            try sender.packets(prefix + Data(repeating: 7, count: bytes - prefix.count), keyframe: true, ticks: 0)
        }
        let largest = try packets(sender.protectedPictureBytes)
        // Four blocks of 212 data packets, each with 43 parity packets.
        XCTAssertEqual(largest.count, 848 + 4 * 43)
        XCTAssertTrue(largest.allSatisfy { $0.withUnsafeBytes(DirectVideoSender.hasParity) })
        let larger = try packets(sender.protectedPictureBytes + 1)
        XCTAssertEqual(larger.count, 849)
        XCTAssertFalse(larger.contains { $0.withUnsafeBytes(DirectVideoSender.hasParity) })
        XCTAssertFalse(Data(count: 31).withUnsafeBytes(DirectVideoSender.hasParity))
    }

    func testStrideMustSuitTheParityEncoder() throws {
        for stride in [512, 527, 1136 + 8, 1440] {
            XCTAssertThrowsError(try DirectVideoSender(codec: .hevc, stride: stride), "stride \(stride)")
        }
        // The packetizer stops at the first packet the caller refuses.
        let sender = try DirectVideoSender(codec: .h264, stride: 528)
        let picture = Data([0, 0, 0, 1, 0x67, 0, 0, 0, 1, 0x68, 0, 0, 0, 1, 0x65]) +
            Data(repeating: 1, count: 4_000)
        var offered = 0
        XCTAssertThrowsError(try sender.packetize(picture, keyframe: true, ticks: 0) { packet in
            offered += 1
            XCTAssertEqual(DirectVideoSender.frame(of: packet), 1)
            return offered < 3
        })
        XCTAssertEqual(offered, 3)
        let packets = try sender.packets(picture, keyframe: true, ticks: 0)
        // Nine data packets and two parity packets: any nine rebuild the picture.
        XCTAssertEqual(packets.count, 11)
        for packet in packets {
            XCTAssertLessThanOrEqual(packet.count, 528)
            XCTAssertEqual(packet.withUnsafeBytes { DirectVideoSender.frame(of: $0) }, 2)
        }
        let receiver = DirectVideoReceiver(codec: .h264, stride: 528)
        XCTAssertEqual(try packets.dropFirst(2).compactMap { try receiver.receive($0) }.first?.bytes, picture)
        XCTAssertEqual(receiver.recoveredPackets, 2)
        XCTAssertNil(DirectVideoSender.frame(of: UnsafeRawBufferPointer(start: nil, count: 0)))
    }
}
