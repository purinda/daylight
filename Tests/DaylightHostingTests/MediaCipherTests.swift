import CommonCrypto
import CryptoKit
import Foundation
import XCTest
@testable import DaylightHosting

final class MediaCipherTests: XCTestCase {
    private let launch = MediaLaunch(
        width: 1280, height: 720, fps: 60,
        key: SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) },
        iv: Data([0xff, 0xff, 0, 2]) + Data(count: 12)
    )

    /// Build a client-originated control v2 record independently of the host.
    private func control(_ sequence: UInt32, plaintext: [UInt8] = [7, 3, 1, 0, 0]) throws -> Data {
        let number = withUnsafeBytes(of: sequence.littleEndian) { Data($0) }
        let nonce = try AES.GCM.Nonce(data: number + Data([0, 0, 0, 0, 0, 0, 0x43, 0x43]))
        let box = try AES.GCM.seal(Data(plaintext), using: SymmetricKey(data: launch.key), nonce: nonce)
        let header = Data([1, 0, UInt8(20 + plaintext.count), 0]) + number
        return header + box.tag + box.ciphertext
    }

    func testTerminationIsOneAuthenticatedHostControlRecordPerLaunch() throws {
        let cipher = MediaCipher(launch)
        _ = try cipher.control(control(1))
        let close = try cipher.termination()
        XCTAssertEqual(close.count, 32)
        XCTAssertEqual(close.prefix(8), Data([1, 0, 28, 0, 1, 0, 0, 0]))
        let nonce = try AES.GCM.Nonce(data: Data([1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x48, 0x43]))
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: close.dropFirst(24), tag: close[8..<24])
        let payload = try AES.GCM.open(box, using: SymmetricKey(data: launch.key))
        XCTAssertEqual(payload, Data([9, 1, 4, 0, 0x80, 3, 0, 0x23]))
        XCTAssertThrowsError(try cipher.control(close))
        XCTAssertThrowsError(try cipher.termination())
    }

    func testStartAndKeyframeRequestOnDifferentControlChannels() throws {
        let cipher = MediaCipher(launch)
        let startup = try control(0x12345678)
        let idr = try control(0x12345677, plaintext: [2, 3, 2, 0, 0, 0])
        let first = try cipher.control(startup)
        XCTAssertEqual(first.type, 0x0307)
        XCTAssertEqual(first.payload, Data([0]))
        let second = try cipher.control(idr)
        XCTAssertEqual(second.type, 0x0302)
        XCTAssertEqual(second.payload, Data([0, 0]))
        XCTAssertThrowsError(try cipher.control(startup))
        XCTAssertThrowsError(try cipher.control(idr))
    }

    func testControlWindowBoundaryLargeForwardJumpAndNoCounterWrap() throws {
        let cipher = MediaCipher(launch)
        let first = try control(0)
        _ = try cipher.control(first)
        _ = try cipher.control(control(1000))
        let oldest = try control(937)
        _ = try cipher.control(oldest)
        XCTAssertThrowsError(try cipher.control(oldest))
        XCTAssertThrowsError(try cipher.control(control(936)))
        _ = try cipher.control(control(.max))
        XCTAssertThrowsError(try cipher.control(first))
        _ = try cipher.control(control(UInt32.max - 1))
    }

    func testRejectedPacketsCannotAdvanceTheControlWindow() throws {
        let cipher = MediaCipher(launch)
        _ = try cipher.control(control(7))
        let valid = try control(500)
        for index in [0, 2, 4, 8, valid.count - 1] {
            var damaged = valid
            damaged[index] ^= 1
            XCTAssertThrowsError(try cipher.control(damaged))
        }
        XCTAssertThrowsError(try cipher.control(valid.prefix(27)))
        let wrongInnerLength = try control(501, plaintext: [7, 3, 2, 0, 0])
        XCTAssertThrowsError(try cipher.control(wrongInnerLength))
        _ = try cipher.control(control(8))
        _ = try cipher.control(valid)
        XCTAssertThrowsError(try cipher.control(valid))
    }

    func testVideoPreservesRTPAcrossSequenceWrapWithDistinctPacketNonces() throws {
        let cipher = MediaCipher(launch)
        let frame = Data([4, 3, 2, 1])
        for (index, sequence) in [Data([0xff, 0xff]), Data([0, 0])].enumerated() {
            var rtp = Data([0x90, 96]) + sequence + Data([0x11, 0x22, 0x33, 0x44])
            rtp.append(Data(count: 12))
            rtp.append(frame)
            rtp.append(Data(count: 8))
            rtp.append(Data([0, 0, 0, 1, 0x65]))
            let packet = try rtp.withUnsafeBytes { try cipher.video($0, frame: 0x01020304) }
            XCTAssertEqual(packet.count, rtp.count + 32)
            let nonce = Data([UInt8(index + 1)]) + Data(count: 9) + Data([0x48, 0x56])
            XCTAssertEqual(packet.prefix(12), nonce)
            XCTAssertEqual(packet[12..<16], frame)
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                                            ciphertext: packet.dropFirst(32), tag: packet[16..<32])
            let opened = try AES.GCM.open(box, using: SymmetricKey(data: launch.key))
            XCTAssertEqual(opened, rtp)
        }
    }

    func testAudioRTPNetworkOrderAndPerPacketIVAcrossSequenceWrap() throws {
        let cipher = MediaCipher(launch)
        let opus = Data([0xf8, 0xff, 0xfe])
        // The client computes IV words from 0xffff0002 plus the wire sequence.
        let cases: [(UInt16, UInt32, [UInt8], [UInt8])] = [
            (.max, 0xfffffff0, [0xff, 0xff, 0xff, 0xff, 0xff, 0xf0], [0, 0, 0, 1]),
            (0, 0xe0, [0, 0, 0, 0, 0, 0xe0], [0xff, 0xff, 0, 2])
        ]
        for (sequence, timestamp, timing, number) in cases {
            let packet = try cipher.audio(opus, sequence: sequence, timestamp: timestamp)
            XCTAssertEqual(packet.prefix(12), Data([0x80, 97] + timing + [0, 0, 0, 0]))
            let encrypted = packet.dropFirst(12)
            XCTAssertEqual(encrypted.count, kCCBlockSizeAES128)
            let iv = Data(number) + Data(count: 12)
            var opened = [UInt8](repeating: 0, count: encrypted.count)
            var written = 0
            let status = launch.key.withUnsafeBytes { key in
                iv.withUnsafeBytes { iv in
                    encrypted.withUnsafeBytes { bytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                key.baseAddress, key.count, iv.baseAddress, bytes.baseAddress, bytes.count,
                                &opened, encrypted.count, &written)
                    }
                }
            }
            XCTAssertEqual(Int(status), kCCSuccess)
            XCTAssertEqual(Data(opened.prefix(written)), opus)
        }
    }
}
