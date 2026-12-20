import XCTest
@testable import DaylightHosting

final class DirectVideoSenderTests: XCTestCase {
    func testDirectFramesIncludeParityAndFitTheEncryptedTransport() throws {
        let sender = try DirectVideoSender(codec: .h264)
        let delta = Data([0, 0, 0, 1, 0x41, 0x81])
        XCTAssertThrowsError(try sender.packets(delta, keyframe: false, ticks: 0))
        let picture = Data([0, 0, 0, 1, 0x67, 0, 0, 0, 1, 0x68, 0, 0, 0, 1, 0x65]) +
            Data(repeating: 12, count: 16_384)
        let packets = try sender.packets(picture, keyframe: true, ticks: 0)
        XCTAssertTrue(packets.allSatisfy { (33...1152).contains($0.count) })
        XCTAssertEqual(packets.count, 18) // 15 data and 3 recovery packets
        let next = try sender.packets(delta, keyframe: false, ticks: 1500)
        XCTAssertEqual(next.count, 3)
        XCTAssertEqual(next[0][20], 2)
        XCTAssertEqual(next[0].suffix(delta.count), delta)
        XCTAssertThrowsError(try sender.packets(Data(), keyframe: true, ticks: 3000))
    }
}
