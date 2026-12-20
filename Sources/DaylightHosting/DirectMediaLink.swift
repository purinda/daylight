import Foundation
import Network

/// The direct connection's unreliable datagram flow, as the media path uses
/// it. DirectTransport conforms. Tests substitute in-memory links that lose,
/// reorder and duplicate datagrams without a network.
protocol DirectDatagramLink: AnyObject, Sendable {
    /// The largest datagram `sendDatagram` accepts.
    var maximumDatagramLength: Int { get }
    /// Completion means the stack consumed the datagram. The peer may still lose it.
    func sendDatagram(_ data: Data, completion: @escaping @Sendable (NWError?) -> Void)
    /// Deliver one whole datagram. The consumer requests the next one when ready.
    func receiveDatagram(_ completion: @escaping @Sendable (Data?, NWError?) -> Void)
}

extension DirectTransport: DirectDatagramLink {
    var maximumDatagramLength: Int { Self.maximumDatagramSize }
}

/// Why a direct media sender or receiver stopped by itself.
enum DirectMediaError: Error, Equatable {
    /// The desktop source failed or lost its permission.
    case capture
    /// The hardware encoder failed.
    case encoder
    /// The datagram flow closed or kept refusing datagrams.
    case link
    /// No media arrived for longer than the receiver allows.
    case timedOut
    /// Media kept arriving, but no picture decoded for longer than the
    /// receiver allows, though it asked the host for keyframes.
    case noVideo
    /// The peer kept sending datagrams this version cannot use.
    case malformed
}

/// Version 1 of the direct media datagram. A fixed envelope precedes one
/// unchanged GameStream payload:
///
///     0      version (1)
///     1      channel: 1 video, 2 audio
///     2..<6  sequence, counting every media datagram this sender releases
///     6..<10 sender clock in microseconds when the pacer released it
///
/// Fields use network byte order. QUIC authenticates and encrypts every
/// datagram, so the payloads carry no media encryption of their own. Both
/// endpoints must agree on this version before any media flows.
enum DirectMediaProtocol {
    static let version: UInt8 = 1
}

struct DirectMediaDatagram {
    enum Channel: UInt8, Sendable {
        case video = 1, audio = 2
    }

    static let headerSize = 10
    /// The largest GameStream video packet, RTP header included, that fits
    /// beside the envelope. Video parity requires a multiple of 16 bytes.
    static let videoStride = (DirectTransport.maximumDatagramSize - headerSize) / 16 * 16

    let channel: Channel
    let sequence: UInt32
    let sent: UInt32
    /// A slice of the received datagram. Indices follow the original buffer.
    let payload: Data

    /// Reserve the envelope ahead of the payload. The pacer stamps the
    /// sequence and release time in place when the datagram leaves.
    static func unsent(_ channel: Channel, _ payload: UnsafeRawBufferPointer) -> Data {
        var datagram = Data(capacity: headerSize + payload.count)
        datagram.append(contentsOf: [DirectMediaProtocol.version, channel.rawValue, 0, 0, 0, 0, 0, 0, 0, 0])
        datagram.append(contentsOf: payload)
        return datagram
    }

    static func unsent(_ channel: Channel, _ payload: Data) -> Data {
        payload.withUnsafeBytes { unsent(channel, $0) }
    }

    static func stamp(_ datagram: inout Data, sequence: UInt32, sent: UInt32) {
        precondition(datagram.count > headerSize, "Media datagram without a payload")
        datagram.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: sequence.bigEndian, toByteOffset: 2, as: UInt32.self)
            raw.storeBytes(of: sent.bigEndian, toByteOffset: 6, as: UInt32.self)
        }
    }

    /// Unknown versions and channels are rejected, never guessed at.
    init(_ datagram: Data) throws {
        guard datagram.count > Self.headerSize else { throw DirectError.invalidResponse }
        let header = datagram.withUnsafeBytes { raw in
            (version: raw[0], channel: raw[1],
             sequence: UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 2, as: UInt32.self)),
             sent: UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 6, as: UInt32.self)))
        }
        guard header.version == DirectMediaProtocol.version,
              let channel = Channel(rawValue: header.channel) else { throw DirectError.invalidResponse }
        self.channel = channel
        sequence = header.sequence
        sent = header.sent
        payload = datagram.dropFirst(Self.headerSize)
    }
}
