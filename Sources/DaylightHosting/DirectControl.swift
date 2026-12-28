import Foundation

/// Versioned messages on the direct connection's ordered, reliable stream.
/// Media datagrams never carry launch, input or sharing data, and nothing on
/// this stream can widen what the host's saved access already allows.
enum DirectControlMessage: Equatable, Sendable {
    case launch(DirectLaunchRequest)
    case launched(DirectLaunchReply)
    case refused(DirectRefusal)
    /// The client is ready to present. The host opens capture only after this,
    /// so the first picture is never sent to a receiver that is not reading.
    case play
    /// One GameStream input payload (control type 0x0206). The host parses it
    /// with the same decoder as a LAN stream before any native event.
    case input(Data)
    /// Opaque to this layer. The media pipeline defines its contents.
    case media(Data)
    case ping(UInt64)
    case pong(UInt64)
    case end(DirectEndReason)
}

/// Why a host declined a launch. Sent once, then the host closes the link.
enum DirectRefusal: UInt8, Error, Equatable, Sendable {
    case unsupportedVersion = 1, blocked, busy, invalidRequest, unavailable
}

/// Why either endpoint ended a running direct desktop.
enum DirectEndReason: UInt8, Error, Equatable, Sendable {
    case disconnected = 1, endedByHost, revoked, hostStopped, mediaFailed, protocolError, timedOut
}

enum DirectControlError: Error, Equatable {
    case malformed, oversized, closed, backlog
}

/// A client's request. The host treats every field as a preference and
/// answers with the configuration it actually uses.
struct DirectLaunchRequest: Equatable, Sendable {
    #if DAYLIGHT_REFERENCE_STREAM
    // A diagnostic phone must not launch a real desktop (or vice versa).
    // DaylightKit requires this version in both the request and reply.
    static let version: UInt8 = 0xf2
    #else
    static let version: UInt8 = 1
    #endif
    static let size = 18

    /// Part of the version 1 format. A host ends a device's earlier desktop
    /// as soon as that device's new link arrives, so it starts every direct
    /// launch afresh whatever this says.
    var resume: Bool
    var width: Int
    var height: Int
    var fps: Int
    /// The client can decode HEVC in hardware and the user allows it.
    var hevc: Bool
    var audio: Bool
    var startBitrateKbps: Int
    var maximumBitrateKbps: Int
    /// The client's own directions. The host intersects them with saved access.
    var sharing: SharingPermissions

    var wire: Data {
        var data = Data([Self.version, (resume ? 1 : 0) | (hevc ? 2 : 0) | (audio ? 4 : 0)])
        data.appendBig(UInt16(clamping: width))
        data.appendBig(UInt16(clamping: height))
        data.appendBig(UInt16(clamping: fps))
        data.appendBig(UInt32(clamping: startBitrateKbps))
        data.appendBig(UInt32(clamping: maximumBitrateKbps))
        data.append(contentsOf: [sharing.rawValue, 0])
        return data
    }

    /// A different version is refused, never guessed at.
    init(wire bytes: Data) throws {
        let data = Data(bytes)
        guard let version = data.first else { throw DirectControlError.malformed }
        guard version == Self.version else { throw DirectRefusal.unsupportedVersion }
        guard data.count == Self.size, data[1] & ~7 == 0, data[16] & ~15 == 0, data[17] == 0 else {
            throw DirectControlError.malformed
        }
        self.init(resume: data[1] & 1 != 0, width: Int(data.big(UInt16.self, at: 2)),
                  height: Int(data.big(UInt16.self, at: 4)), fps: Int(data.big(UInt16.self, at: 6)),
                  hevc: data[1] & 2 != 0, audio: data[1] & 4 != 0,
                  startBitrateKbps: Int(data.big(UInt32.self, at: 8)),
                  maximumBitrateKbps: Int(data.big(UInt32.self, at: 12)),
                  sharing: SharingPermissions(rawValue: data[16]))
    }

    init(resume: Bool, width: Int, height: Int, fps: Int, hevc: Bool, audio: Bool,
         startBitrateKbps: Int, maximumBitrateKbps: Int, sharing: SharingPermissions) {
        self.resume = resume
        self.width = width
        self.height = height
        self.fps = fps
        self.hevc = hevc
        self.audio = audio
        self.startBitrateKbps = startBitrateKbps
        self.maximumBitrateKbps = maximumBitrateKbps
        self.sharing = sharing
    }
}

/// The configuration a host committed to for this launch.
struct DirectLaunchReply: Equatable, Sendable {
    static let size = 18

    let media: DirectMediaConfiguration
    let inputAllowed: Bool
    /// The host's own directions. Sharing binds only the directions both endpoints allow.
    let sharing: SharingPermissions

    var wire: Data {
        var data = Data([DirectLaunchRequest.version, UInt8(media.codec.rawValue),
                         (inputAllowed ? 1 : 0) | (media.audio ? 2 : 0)])
        data.appendBig(UInt16(media.width))
        data.appendBig(UInt16(media.height))
        data.appendBig(UInt16(media.fps))
        data.appendBig(UInt32(media.startBitrateKbps))
        data.appendBig(UInt32(media.maximumBitrateKbps))
        data.append(sharing.rawValue)
        return data
    }

    init(media: DirectMediaConfiguration, inputAllowed: Bool, sharing: SharingPermissions) {
        self.media = media
        self.inputAllowed = inputAllowed
        self.sharing = sharing
    }

    init(wire bytes: Data) throws {
        let data = Data(bytes)
        guard data.count == Self.size, data[0] == DirectLaunchRequest.version,
              let codec = HostVideoCodec(rawValue: UInt32(data[1])), data[2] & ~3 == 0, data[17] & ~15 == 0,
              let media = DirectMediaConfiguration(
                width: Int(data.big(UInt16.self, at: 3)), height: Int(data.big(UInt16.self, at: 5)),
                fps: Int(data.big(UInt16.self, at: 7)), codec: codec,
                startBitrateKbps: Int(data.big(UInt32.self, at: 9)),
                maximumBitrateKbps: Int(data.big(UInt32.self, at: 13)), audio: data[2] & 2 != 0)
        else { throw DirectControlError.malformed }
        self.init(media: media, inputAllowed: data[2] & 1 != 0, sharing: SharingPermissions(rawValue: data[17]))
    }
}

/// One type byte and a 24-bit big-endian length precede every payload.
/// Lengths are checked against the type before any payload is read.
enum DirectControlFrame {
    static let headerSize = 4
    static let maximumInput = 256
    static let maximumMedia = 1024

    enum Kind: UInt8 {
        case launch = 0x01, launched = 0x02, refused = 0x03, play = 0x04
        case input = 0x10, media = 0x20, ping = 0x30, pong = 0x31, end = 0x7f

        var payload: ClosedRange<Int> {
            switch self {
            // Any version byte is accepted here so it can be refused explicitly.
            case .launch: 1...64
            case .launched: DirectLaunchReply.size...DirectLaunchReply.size
            case .refused, .end, .play: 1...1
            case .input: 1...DirectControlFrame.maximumInput
            case .media: 1...DirectControlFrame.maximumMedia
            case .ping, .pong: 8...8
            }
        }
    }

    static func encode(_ message: DirectControlMessage) -> Data {
        let (kind, payload): (Kind, Data) = switch message {
        case .launch(let request): (.launch, request.wire)
        case .launched(let reply): (.launched, reply.wire)
        case .refused(let reason): (.refused, Data([reason.rawValue]))
        case .play: (.play, Data([0]))
        case .input(let payload): (.input, payload)
        case .media(let payload): (.media, payload)
        case .ping(let nonce): (.ping, Data(bigEndian: nonce))
        case .pong(let nonce): (.pong, Data(bigEndian: nonce))
        case .end(let reason): (.end, Data([reason.rawValue]))
        }
        precondition(kind.payload.contains(payload.count), "Direct control payload out of range")
        var frame = Data([kind.rawValue])
        frame.append(contentsOf: [UInt8(payload.count >> 16), UInt8(truncatingIfNeeded: payload.count >> 8),
                                  UInt8(truncatingIfNeeded: payload.count)])
        frame.append(payload)
        return frame
    }

    /// Returns the payload length a valid header announces.
    static func header(_ bytes: Data) throws -> (Kind, Int) {
        let data = Data(bytes)
        guard data.count == headerSize, let kind = Kind(rawValue: data[0]) else { throw DirectControlError.malformed }
        let length = Int(data[1]) << 16 | Int(data[2]) << 8 | Int(data[3])
        guard kind.payload.contains(length) else { throw DirectControlError.oversized }
        return (kind, length)
    }

    static func decode(_ kind: Kind, _ bytes: Data) throws -> DirectControlMessage {
        let payload = Data(bytes)
        guard kind.payload.contains(payload.count) else { throw DirectControlError.malformed }
        switch kind {
        case .launch: return .launch(try DirectLaunchRequest(wire: payload))
        case .launched: return .launched(try DirectLaunchReply(wire: payload))
        case .refused:
            guard let reason = DirectRefusal(rawValue: payload[0]) else { throw DirectControlError.malformed }
            return .refused(reason)
        case .end:
            guard let reason = DirectEndReason(rawValue: payload[0]) else { throw DirectControlError.malformed }
            return .end(reason)
        case .play:
            // Reserved for a later version. Version 1 sends zero.
            guard payload[0] == 0 else { throw DirectControlError.malformed }
            return .play
        case .input: return .input(payload)
        case .media: return .media(payload)
        case .ping: return .ping(payload.big(UInt64.self, at: 0))
        case .pong: return .pong(payload.big(UInt64.self, at: 0))
        }
    }
}

fileprivate extension Data {
    init<T: FixedWidthInteger>(bigEndian value: T) {
        self = Swift.withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    mutating func appendBig<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    /// Callers check the length first. Indices are relative to startIndex.
    func big<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        let start = startIndex + offset
        return self[start..<(start + MemoryLayout<T>.size)].reduce(T.zero) { $0 << 8 | T($1) }
    }
}
