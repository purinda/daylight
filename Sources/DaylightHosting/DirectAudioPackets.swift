import CDaylightHost
import Foundation

/// Stereo Opus in GameStream's RTP audio layout, inside direct media
/// datagrams on the audio channel. QUIC encrypts the datagrams, so the
/// payload is padded rather than encrypted, PKCS #7 style, to the parity
/// stride. A payload rebuilt from parity therefore states its own length.
///
///     data:   RTP (0x80, 97, sequence, timestamp in ms, SSRC 0) + 128 bytes
///     parity: RTP (0x80, 127, ...) + FEC header (index, 97, base sequence,
///             timestamp, SSRC) + 128 bytes
///
/// Every block of four data packets starts at a sequence divisible by four
/// and is followed by two parity packets from the existing fixed 4+2 matrix.
/// Parity packets reuse the next two data sequence numbers, so receivers
/// tell them apart by payload type.
enum DirectAudioPacket {
    /// Milliseconds of audio per packet. Each block of four spans 20 ms.
    static let duration = 5
    static let stride = 128
    static let rtpHeader = 12
    static let fecHeader = 12
    static let dataLength = rtpHeader + stride
    static let parityLength = rtpHeader + fecHeader + stride
    static let dataType: UInt8 = 97
    static let parityType: UInt8 = 127
    #if DAYLIGHT_HOST_METRICS
    static let compactType: UInt8 = 0x62
    #endif
    /// Interleaved 48 kHz stereo samples per packet.
    static let frames = 48 * duration

    /// Nil when the Opus packet cannot be padded to the stride.
    static func data(_ opus: Data, sequence: UInt16, timestamp: UInt32) -> Data? {
        guard (1..<stride).contains(opus.count) else { return nil }
        let padding = stride - opus.count
        var packet = Data(capacity: dataLength)
        packet.append(contentsOf: [0x80, dataType])
        Swift.withUnsafeBytes(of: sequence.bigEndian) { packet.append(contentsOf: $0) }
        Swift.withUnsafeBytes(of: timestamp.bigEndian) { packet.append(contentsOf: $0) }
        packet.append(contentsOf: [0, 0, 0, 0])
        packet.append(opus)
        packet.append(contentsOf: repeatElement(UInt8(padding), count: padding))
        return packet
    }

    /// The Opus packet inside a padded payload, or nil if the padding is invalid.
    static func opus(fromPayload payload: Data) -> Data? {
        guard payload.count == stride, let last = payload.last else { return nil }
        let padding = Int(last)
        guard (1..<stride).contains(padding),
              payload.suffix(padding).allSatisfy({ $0 == last }) else { return nil }
        return Data(payload.dropLast(padding))
    }
}

/// Owned by the host's media queue for one direct desktop. Encodes each
/// 5 ms of captured stereo and adds two parity packets after every fourth.
final class DirectAudioSender {
    #if DAYLIGHT_HOST_METRICS
    /// The loopback experiment requests a change here. Switch at the boundary
    /// of a whole four-packet repair block, never halfway through one.
    var compact = false
    #endif
    private let encoder: HostAudioEncoder
    private let recovery: OpaquePointer
    private var sequence: UInt16 = 0
    private var timestamp: UInt32 = 0
    private var parity = [UInt8](repeating: 0, count: 2 * DirectAudioPacket.parityLength)

    init() throws {
        encoder = try HostAudioEncoder(durationMs: DirectAudioPacket.duration)
        guard let recovery = dl_audio_recovery_create(UInt32(DirectAudioPacket.duration), dl_audio_fec_encode)
        else { throw DirectMediaError.encoder }
        self.recovery = recovery
    }

    deinit { dl_audio_recovery_destroy(recovery) }

    /// Catch up on missed timer ticks within the client's playback headroom.
    func packetsDue(elapsedTicks: UInt) -> UInt { encoder.packetsDue(elapsedTicks: elapsedTicks) }

    /// The next data packet, followed by the block's parity after every fourth.
    func next(from source: HostMediaSource?) throws -> [Data] {
        #if DAYLIGHT_HOST_METRICS
        if sequence % 4 == 0 { try encoder.setCompact(compact) }
        #endif
        let opus = try encoder.packet(from: source)
        guard let packet = DirectAudioPacket.data(opus, sequence: sequence, timestamp: timestamp) else {
            throw DirectMediaError.encoder
        }
        #if DAYLIGHT_HOST_METRICS
        if encoder.compact {
            // Preserve RTP timing. Only the diagnostic receiver understands
            // this payload type, with no padding or extra repair datagrams.
            var compactPacket = Data(packet.prefix(DirectAudioPacket.rtpHeader + opus.count))
            compactPacket[1] = DirectAudioPacket.compactType
            sequence &+= 1
            timestamp &+= UInt32(DirectAudioPacket.duration)
            return [compactPacket]
        }
        #endif
        let capacity = parity.count
        let size = packet.withUnsafeBytes { raw in
            Int(dl_audio_recovery_push(recovery, raw.bindMemory(to: UInt8.self).baseAddress, raw.count,
                                       &parity, capacity))
        }
        guard size == 0 || size == DirectAudioPacket.parityLength else { throw DirectMediaError.encoder }
        sequence &+= 1
        // GameStream measures audio RTP timestamps in milliseconds.
        timestamp &+= UInt32(DirectAudioPacket.duration)
        guard size > 0 else { return [packet] }
        return [packet, Data(parity[..<size]), Data(parity[size..<(2 * size)])]
    }
}
