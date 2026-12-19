import CommonCrypto
import CryptoKit
import Foundation

/// Per-launch transport contexts. Never start a second stream with the same key.
final class MediaCipher {
    enum Failure: Error { case malformed, exhausted, encryption }
    private let key: SymmetricKey
    private let keyID: UInt32
    private var videoSequence: UInt64 = 0
    private var lastControl: UInt32?
    private var seen: UInt64 = 0
    private var terminationSealed = false

    init(_ launch: MediaLaunch) {
        key = SymmetricKey(data: launch.key)
        keyID = launch.iv.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    func video(_ rtp: UnsafeRawBufferPointer, frame: UInt32) throws -> Data {
        guard videoSequence < UInt64.max else { throw Failure.exhausted }
        videoSequence += 1
        var nonce = withUnsafeBytes(of: videoSequence.littleEndian) { Data($0) }
        nonce.append(contentsOf: [0, 0, 0x48, 0x56]) // Host video domain
        let box = try AES.GCM.seal(Data(rtp), using: key, nonce: AES.GCM.Nonce(data: nonce))
        var datagram = nonce
        withUnsafeBytes(of: frame.littleEndian) { datagram.append(contentsOf: $0) }
        datagram.append(box.tag)
        datagram.append(box.ciphertext)
        return datagram
    }

    /// Authenticate before advancing the replay window. ENet can deliver
    /// neighbouring sequence numbers on different channels out of order.
    func control(_ packet: Data) throws -> (type: UInt16, payload: Data) {
        guard packet.count >= 28, packet.le16(0) == 1, packet.le16(2) == packet.count - 4
        else { throw Failure.malformed }
        let sequence = UInt32(packet.le16(4)) | UInt32(packet.le16(6)) << 16
        var nonce = Data(packet.dropFirst(4).prefix(4))
        nonce.append(contentsOf: [0, 0, 0, 0, 0, 0, 0x43, 0x43])
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                                       ciphertext: packet.dropFirst(24), tag: packet.dropFirst(8).prefix(16))
        let plain = try AES.GCM.open(box, using: key)
        guard plain.count >= 4, plain.le16(2) == plain.count - 4 else { throw Failure.malformed }
        let highest = lastControl ?? sequence
        if sequence > highest {
            seen <<= Int(sequence - highest)
        }
        let age = Int(max(sequence, highest) - sequence)
        guard age < 64, seen & (1 << age) == 0 else { throw Failure.malformed }
        seen |= 1 << age
        lastControl = max(highest, sequence)
        return (plain.le16(0), Data(plain.dropFirst(4)))
    }

    /// The only outbound control record for this launch. Sequence one in
    /// the host control domain is independent of client control and video.
    func termination() throws -> Data {
        guard !terminationSealed else { throw Failure.exhausted }
        terminationSealed = true
        let sequence = Data([1, 0, 0, 0])
        let nonce = sequence + Data([0, 0, 0, 0, 0, 0, 0x48, 0x43])
        // Control v2 uses a little-endian type and length. The extended
        // SERVER_TERMINATED_CLOSED reason is in network byte order.
        let message = Data([0x09, 0x01, 4, 0, 0x80, 0x03, 0x00, 0x23])
        let box = try AES.GCM.seal(message, using: key, nonce: AES.GCM.Nonce(data: nonce))
        let length = sequence.count + box.tag.count + box.ciphertext.count
        return Data([1, 0, UInt8(length), 0]) + sequence + box.tag + box.ciphertext
    }

    /// The protocol uses CBC with a per-packet IV for stereo Opus.
    func audio(_ opus: Data, sequence: UInt16, timestamp: UInt32) throws -> Data {
        let number = keyID &+ UInt32(sequence)
        let iv = withUnsafeBytes(of: number.bigEndian) { Data($0) } + Data(count: 12)
        var encrypted = [UInt8](repeating: 0, count: opus.count + kCCBlockSizeAES128)
        let capacity = encrypted.count
        var written = 0
        let status = key.withUnsafeBytes { rawKey in
            iv.withUnsafeBytes { rawIV in
                opus.withUnsafeBytes { rawOpus in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            rawKey.baseAddress, rawKey.count, rawIV.baseAddress, rawOpus.baseAddress, rawOpus.count,
                            &encrypted, capacity, &written)
                }
            }
        }
        guard status == kCCSuccess else { throw Failure.encryption }
        var packet = Data([0x80, 97])
        withUnsafeBytes(of: sequence.bigEndian) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: timestamp.bigEndian) { packet.append(contentsOf: $0) }
        packet.append(contentsOf: [0, 0, 0, 0])
        packet.append(contentsOf: encrypted.prefix(written))
        return packet
    }
}

private extension Data {
    func le16(_ index: Int) -> UInt16 {
        UInt16(self[startIndex + index]) | UInt16(self[startIndex + index + 1]) << 8
    }
}
