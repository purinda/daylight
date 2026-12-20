import CDaylightHost
import Foundation

/// One instance per serial encoder output. Reuse the host's GameStream
/// packet layout, frame numbering and parity, inside QUIC's encryption.
final class DirectVideoSender {
    private static let rtpHeader = 16
    /// As video.rs lays packets out: every packet starts with RTP, its
    /// extension and the video header, and a picture's first data also
    /// carries the frame header.
    private static let packetHeader = 32
    private static let frameHeader = 8
    /// The packetizer gives a picture parity only when it fits in four
    /// blocks of 212 data packets. A larger one goes out as data alone.
    static let protectedDataPackets = 4 * 212
    let stride: Int
    private let packetizer: OpaquePointer

    /// The stride is the whole RTP packet, header included. The parity
    /// encoder accepts multiples of 16 from 528 to 1424 bytes.
    init(codec: HostVideoCodec, stride: Int = DirectMediaDatagram.videoStride) throws {
        guard (528...1424).contains(stride), stride % 16 == 0,
              let handle = dl_video_create_fec_for_format(UInt32(stride - Self.rtpHeader), codec.rawValue,
                                                          dl_fec_encode) else {
            throw DirectError.unavailable
        }
        self.stride = stride
        packetizer = handle
    }

    deinit { dl_video_destroy(packetizer) }

    /// The largest picture the packetizer gives parity. Any loss among the
    /// packets of a larger one loses it.
    var protectedPictureBytes: Int {
        Self.protectedDataPackets * (stride - Self.packetHeader) - Self.frameHeader
    }

    /// The packetizer's frame number. Every packet of a picture carries it.
    static func frame(of packet: UnsafeRawBufferPointer) -> UInt32? {
        guard packet.count >= 24 else { return nil }
        return UInt32(littleEndian: packet.loadUnaligned(fromByteOffset: 20, as: UInt32.self))
    }

    /// Whether a packet's block has parity, by the parity percentage in its
    /// video header. All of a picture's blocks have it, or none has.
    static func hasParity(_ packet: UnsafeRawBufferPointer) -> Bool {
        guard packet.count >= packetHeader else { return false }
        let info = UInt32(littleEndian: packet.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
        return (info >> 4) & 255 != 0
    }

    /// Hand each packet, in transmission order, to `emit` while borrowing it.
    /// A false return interrupts this picture. After any failure the next
    /// picture must be a keyframe.
    func packetize(_ bytes: Data, keyframe: Bool, ticks: UInt32,
                   _ emit: (UnsafeRawBufferPointer) -> Bool) throws {
        let emitted = withoutActuallyEscaping(emit) { emit -> Bool in
            var emission = Emission(limit: stride, emit: emit)
            return withUnsafeMutablePointer(to: &emission) { context in
                bytes.withUnsafeBytes { raw in
                    dl_video_packetize(packetizer, raw.bindMemory(to: UInt8.self).baseAddress, raw.count,
                                       keyframe, ticks, context) { context, data, length, _ in
                        guard let context, let data else { return false }
                        let emission = context.assumingMemoryBound(to: Emission.self).pointee
                        guard (33...emission.limit).contains(length) else { return false }
                        return emission.emit(UnsafeRawBufferPointer(start: data, count: length))
                    }
                }
            }
        }
        guard emitted else { throw DirectError.invalidResponse }
    }

    private struct Emission {
        let limit: Int
        let emit: (UnsafeRawBufferPointer) -> Bool
    }

    func packets(_ bytes: Data, keyframe: Bool, ticks: UInt32) throws -> [Data] {
        var result = [Data]()
        try packetize(bytes, keyframe: keyframe, ticks: ticks) {
            result.append(Data($0))
            return true
        }
        return result
    }
}
