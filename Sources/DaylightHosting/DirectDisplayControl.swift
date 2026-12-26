import Foundation

/// Optional messages on the existing authenticated media control stream.
/// Clients ask after PLAY. Legacy peers never receive a display list.
enum DirectDisplayControl: Equatable {
    struct Choice: Equatable, Sendable {
        let token: UInt8
        let serial: UInt32

        func result(firstFrame: UInt32?) -> Data {
            var data = Data([DirectMediaProtocol.version, 13, token])
            withUnsafeBytes(of: serial.bigEndian) { data.append(contentsOf: $0) }
            data.append(firstFrame == nil ? 0 : 1)
            withUnsafeBytes(of: (firstFrame ?? 0).bigEndian) { data.append(contentsOf: $0) }
            return data
        }
    }

    case list
    case select(Choice)
    case displayed(Choice)

    init?(_ bytes: Data) {
        guard bytes.first == DirectMediaProtocol.version else { return nil }
        if bytes.count == 2 && bytes.last == 10 { self = .list; return }
        guard bytes.count == 7 else { return nil }
        let kind = bytes[bytes.startIndex + 1], token = bytes[bytes.startIndex + 2]
        let serial = bytes.suffix(4).reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
        guard token != 0, serial != 0 else { return nil }
        let choice = Choice(token: token, serial: serial)
        switch kind {
        case 12: self = .select(choice)
        case 14: self = .displayed(choice)
        default: return nil
        }
    }

    static func list(_ entries: [HostDisplays.Entry], active: UInt8) -> Data? {
        guard (1...10).contains(entries.count), entries.contains(where: { $0.token == active }) else { return nil }
        var bytes = Data([DirectMediaProtocol.version, 11, active, UInt8(entries.count)])
        for entry in entries {
            var title = entry.display.title.components(separatedBy: .controlCharacters).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty || title.utf8.count > 96 { title = "Display \(entry.token)" }
            bytes.append(entry.token)
            bytes.append(UInt8(title.utf8.count))
            bytes.append(contentsOf: title.utf8)
        }
        return bytes
    }
}
