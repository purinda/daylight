import CMoonlight
import Foundation

/// Sends one encoded GameStream input payload on a session's own control
/// channel. Returns false if the session did not accept it.
public typealias RemoteInputPayloadSender = @MainActor (Data) -> Bool

extension RemoteEvent {
    /// The GameStream input payload (control type 0x0206) for this event,
    /// byte for byte as moonlight-common-c sends it to a Sunshine-compatible
    /// host: a big-endian length that excludes itself, a little-endian
    /// discriminator, then the event's fields. Nil when the protocol sends
    /// nothing, as for a zero scroll.
    var gameStreamPayload: Data? {
        switch self {
        case let .key(key, down, modifiers):
            // A Sunshine host receives the flags unchanged, including the
            // extended-key extension, and the normalized key in little-endian order.
            let code = UInt16(bitPattern: key.vk | Int16.min)
            let flags = UInt8(bitPattern: modifiers | (key.extended ? CChar(MODIFIER_EXTENDED) : 0))
            return Self.packet(down ? 0x03 : 0x04, [0, UInt8(truncatingIfNeeded: code), UInt8(code >> 8), flags, 0, 0])
        case let .move(position):
            // The client subtracts one from each reference extent.
            var body = Self.big(position.x) + Self.big(position.y) + [0, 0]
            body += Self.big(position.width &- 1) + Self.big(position.height &- 1)
            return Self.packet(0x05, body)
        case let .button(button, down):
            return Self.packet(down ? 0x08 : 0x09, [UInt8(truncatingIfNeeded: button)])
        case let .vertical(units):
            guard units != 0 else { return nil }
            return Self.packet(0x0a, Self.big(units) + Self.big(units) + [0, 0])
        case let .horizontal(units):
            guard units != 0 else { return nil }
            return Self.packet(0x5500_0001, Self.big(units))
        }
    }

    private static func packet(_ magic: UInt32, _ body: [UInt8]) -> Data {
        var data = Data(capacity: 8 + body.count)
        withUnsafeBytes(of: UInt32(4 + body.count).bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: magic.littleEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: body)
        return data
    }

    private static func big(_ value: Int16) -> [UInt8] {
        let bits = UInt16(bitPattern: value)
        return [UInt8(bits >> 8), UInt8(truncatingIfNeeded: bits)]
    }
}

extension RemoteInput {
    /// Encodes every event for a session that carries input on its own
    /// channel instead of moonlight-common-c's.
    convenience init(payloads send: @escaping RemoteInputPayloadSender) {
        self.init { event in event.gameStreamPayload.map(send) ?? true }
    }
}
