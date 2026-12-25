import Foundation

/// Media feedback carried as opaque payloads on the direct control stream.
/// Each message starts with the media protocol version and a kind byte,
/// followed by fixed fields in network byte order. A receiver ignores
/// unknown versions, unknown kinds and trailing bytes, so feedback can never
/// end a session. Senders keep each kind to a few messages per second, except
/// the pointer's place, which has its own limit.
enum DirectMediaControl: Equatable, Sendable {
    /// Client to host: decoding needs a random access picture. The frame
    /// number is the newest the client has seen, or the one after a picture
    /// its decoder refused if that is newer. The host skips the request when
    /// its newest keyframe is at or after that number: it is still arriving.
    case keyframeRequest(newestFrame: UInt32?)
    /// Client to host, every report interval.
    case report(DirectReceiverReport)
    /// Host to client: the encoder's current target after an adjustment.
    case bitrate(kbps: Int)
    /// Client to host: begin or stop saying where the host's pointer is. A
    /// host sends no places until it is asked.
    case pointerPlaces(wanted: Bool)
    /// Host to client: where the pointer is in the picture.
    case pointerPlace(HostPointerPlace)

    private enum Kind: UInt8 {
        case keyframeRequest = 1, report = 2, bitrate = 3, pointerPlaces = 4, pointerPlace = 5
    }

    var wire: Data {
        switch self {
        case .keyframeRequest(let newest):
            var data = header(.keyframeRequest)
            data.append(newest == nil ? 0 : 1)
            data.appendBig(newest ?? 0)
            return data
        case .report(let report):
            var data = header(.report)
            data.appendBig(report.highestSequence)
            data.appendBig(report.receivedDatagrams)
            data.appendBig(report.receivedBytes)
            data.appendBig(UInt16(clamping: report.queueDelayMilliseconds))
            data.appendBig(UInt16(clamping: report.intervalMilliseconds))
            data.appendBig(report.skippedPictures)
            data.appendBig(report.recoveredPackets)
            data.appendBig(report.concealedAudio)
            return data
        case .bitrate(let kbps):
            var data = header(.bitrate)
            data.appendBig(UInt32(clamping: kbps))
            return data
        case .pointerPlaces(let wanted):
            return header(.pointerPlaces) + [wanted ? 1 : 0]
        case .pointerPlace(let place):
            var data = header(.pointerPlace)
            switch place {
            case .shown(let x, let y):
                data.append(1)
                data.appendBig(x)
                data.appendBig(y)
            case .elsewhere:
                data.append(contentsOf: [0, 0, 0, 0, 0])
            }
            return data
        }
    }

    private func header(_ kind: Kind) -> Data { Data([DirectMediaProtocol.version, kind.rawValue]) }

    /// Nil for anything this version does not understand.
    init?(wire bytes: Data) {
        let data = Data(bytes)
        guard data.count >= 2, data[0] == DirectMediaProtocol.version, let kind = Kind(rawValue: data[1]) else {
            return nil
        }
        switch kind {
        case .keyframeRequest:
            guard data.count >= 7, data[2] <= 1 else { return nil }
            self = .keyframeRequest(newestFrame: data[2] == 1 ? data.big(UInt32.self, at: 3) : nil)
        case .report:
            guard data.count >= DirectReceiverReport.wireSize else { return nil }
            self = .report(DirectReceiverReport(
                highestSequence: data.big(UInt32.self, at: 2), receivedDatagrams: data.big(UInt32.self, at: 6),
                receivedBytes: data.big(UInt32.self, at: 10),
                queueDelayMilliseconds: Int(data.big(UInt16.self, at: 14)),
                intervalMilliseconds: Int(data.big(UInt16.self, at: 16)),
                skippedPictures: data.big(UInt32.self, at: 18), recoveredPackets: data.big(UInt32.self, at: 22),
                concealedAudio: data.big(UInt32.self, at: 26)))
        case .bitrate:
            guard data.count >= 6 else { return nil }
            self = .bitrate(kbps: Int(data.big(UInt32.self, at: 2)))
        case .pointerPlaces:
            guard data.count >= 3, data[2] <= 1 else { return nil }
            self = .pointerPlaces(wanted: data[2] == 1)
        case .pointerPlace:
            guard data.count >= 7, data[2] <= 1 else { return nil }
            self = .pointerPlace(data[2] == 0 ? .elsewhere
                : .shown(x: data.big(UInt16.self, at: 3), y: data.big(UInt16.self, at: 5)))
        }
    }
}

extension HostCursor {
    /// A client sends this optional media message immediately before PLAY.
    /// A host that ignores it continues to draw its cursor in the pictures.
    static let request = Data([DirectMediaProtocol.version, 6])

    /// The same hot spot as pointerPlace, followed by the standard shape,
    /// count of ordered input messages and the display size in Mac points.
    /// Bit 0 means on display, bit 1 visible. Omit the shape off-display.
    func wire(acknowledging inputs: UInt32) -> Data {
        var data = Data([DirectMediaProtocol.version, 7])
        switch place {
        case .shown(let x, let y):
            data.append(appearance.visible ? 3 : 1)
            data.appendBig(x)
            data.appendBig(y)
            data.append(appearance.shape.rawValue)
        case .elsewhere:
            data.append(contentsOf: [0, 0, 0, 0, 0, 0])
        }
        data.appendBig(inputs)
        data.appendBig(UInt16(display.width))
        data.appendBig(UInt16(display.height))
        return data
    }
}

/// Cumulative counters let the host compare any two reports, even after a
/// delay. Counters wrap, and the host compares them with modular arithmetic.
struct DirectReceiverReport: Equatable, Sendable {
    static let wireSize = 30

    /// The newest envelope sequence received so far.
    var highestSequence: UInt32
    /// Distinct media datagrams received, duplicates excluded. Cumulative and wrapping.
    var receivedDatagrams: UInt32
    /// Bytes of those datagrams, envelopes included. Cumulative and wrapping.
    var receivedBytes: UInt32
    /// The standing queue: how far the least one-way delay since the
    /// previous report sits above the least of the last ten seconds.
    var queueDelayMilliseconds: Int
    /// Time covered since the previous report.
    var intervalMilliseconds: Int
    /// Pictures the client never decoded, including ones lost beyond parity.
    var skippedPictures: UInt32
    /// Video packets rebuilt from parity.
    var recoveredPackets: UInt32
    /// Audio packets replaced by loss concealment.
    var concealedAudio: UInt32
}

fileprivate extension Data {
    mutating func appendBig<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    /// Callers check the length first. Indices are relative to startIndex.
    func big<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        let start = startIndex + offset
        return self[start..<(start + MemoryLayout<T>.size)].reduce(T.zero) { $0 << 8 | T($1) }
    }
}
