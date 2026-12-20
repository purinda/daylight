import CDaylightHost
import Foundation

/// One serial receiver per authenticated QUIC video stream. Wire layout is
/// defined by daylight-host/src/video.rs. Every packet contains one shard.
final class DirectVideoReceiver {
    struct Picture: Sendable {
        let bytes: Data
        let frame: UInt32
        let keyframe: Bool
        let ticks: UInt32
    }

    private let codec: HostVideoCodec
    private let width: Int

    /// The stride must match the sender's: the whole RTP packet, header included.
    init(codec: HostVideoCodec, stride: Int = DirectMediaDatagram.videoStride) {
        self.codec = codec
        width = stride
    }

    private static let header = 32
    private static let window: UInt32 = 3

    // At most four blocks of 1023 unprotected (or 255 protected) shards
    // per frame. Modular differences also handle wrapping frame counters.
    private var pending = [UInt32: Frame]()
    private(set) var newest: UInt32?
    private var delivered: UInt32?
    private(set) var needsKeyframe = true
    /// Data packets rebuilt from parity.
    private(set) var recoveredPackets = 0
    /// Pictures between two delivered ones that were never delivered.
    private(set) var skippedPictures = 0

    func receive(_ packet: Data) throws -> Picture? {
        let route = try packet.withUnsafeBytes { try Route($0, width: width) }
        let id = route.frame
        if let delivered, Int32(bitPattern: id &- delivered) <= 0 { return takeReady() }
        if let newest, Int32(bitPattern: id &- newest) <= 0 {
            guard newest &- id < Self.window else { return takeReady() }
        } else {
            newest = id
            pending = pending.filter { id &- $0.key < Self.window }
            if let delivered, id &- delivered > Self.window { needsKeyframe = true }
        }

        let frame = pending[id] ?? Frame(route, width: width)
        do {
            recoveredPackets += try frame.insert(packet, route, codec: codec)
            pending[id] = frame
            if let picture = frame.picture, picture.keyframe { return deliver(picture) }
            return takeReady()
        } catch {
            pending[id] = nil
            throw error
        }
    }

    /// Drain completed reordered pictures before awaiting another datagram.
    func takeReady() -> Picture? {
        guard !needsKeyframe, let delivered, let picture = pending[delivered &+ 1]?.picture else { return nil }
        return deliver(picture)
    }

    private func deliver(_ picture: Picture) -> Picture {
        if let delivered { skippedPictures += Int(picture.frame &- delivered &- 1) }
        delivered = picture.frame
        needsKeyframe = false
        pending = pending.filter { Int32(bitPattern: $0.key &- picture.frame) > 0 }
        return picture
    }

    private struct Route {
        let frame, ticks: UInt32
        let blocks, index, data, parity, shard: Int
        let base: UInt16

        init(_ bytes: UnsafeRawBufferPointer, width: Int) throws {
            guard (header + 1 ... width).contains(bytes.count), bytes[0] == 0x90, bytes[1] == 96,
                  bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self) == 0, bytes[27] & 15 == 0
            else { throw DirectError.invalidResponse }
            frame = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 20, as: UInt32.self))
            ticks = UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            blocks = Int(bytes[27] >> 6) + 1
            index = Int(bytes[27] >> 4) & 3
            let info = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
            data = Int(info >> 22)
            shard = Int(info >> 12) & 1023
            let percent = Int(info >> 4) & 255
            parity = (data * percent + 99) / 100
            guard index < blocks, info & 15 == 0, data > 0, shard < data + parity,
                  percent == 0 || (data <= 212 && percent == max(20, 200 / data)),
                  bytes.count == width || (index == blocks - 1 && shard == data - 1)
            else { throw DirectError.invalidResponse }
            base = UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: 2, as: UInt16.self)) &- UInt16(shard)
            if shard < data { try validate(bytes, at: shard) }
        }

        // Only these fields survive the sender replacing routing metadata
        // in parity shards. Never interpret recovered RTP headers.
        func validate(_ bytes: UnsafeRawBufferPointer, at i: Int) throws {
            let flags = UInt8(1 | (i == 0 ? 4 : 0) | (i == data - 1 ? 2 : 0))
            let sequence = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 17, as: UInt16.self))
            guard sequence == base &+ UInt16(i), bytes[16] == 0, bytes[24] == flags,
                  bytes[25] == 0, bytes[26] == 0 else { throw DirectError.invalidResponse }
        }
    }

    private final class Block {
        let route: Route
        let width: Int
        var bytes: Data
        var missing: [UInt8]
        var received = 0
        var lastLength: Int?
        var complete: Bool { received == route.data }

        init(_ route: Route, width: Int) {
            self.route = route
            self.width = width
            let count = route.data + route.parity
            bytes = Data(count: count * width)
            missing = [UInt8](repeating: 1, count: count)
        }

        /// Returns the number of data packets rebuilt from parity.
        func insert(_ packet: Data, _ r: Route) throws -> Int {
            guard route.data == r.data, route.parity == r.parity, route.base == r.base
            else { throw DirectError.invalidResponse }
            if complete { return 0 }
            let offset = r.shard * width
            let range = offset ..< offset + packet.count
            if missing[r.shard] == 0 {
                guard (r.shard != r.data - 1 || lastLength == packet.count), bytes[range].elementsEqual(packet)
                else { throw DirectError.invalidResponse }
                return 0
            }
            bytes.replaceSubrange(range, with: packet)
            missing[r.shard] = 0
            received += 1
            if r.shard == r.data - 1 { lastLength = packet.count }
            guard complete, missing.prefix(r.data).contains(1) else { return 0 }

            let recovered = bytes.withUnsafeMutableBytes { buffer in
                dl_fec_reconstruct(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count,
                                   UInt32(r.data), UInt32(r.parity), UInt32(width), missing, missing.count)
            }
            guard recovered else { throw DirectError.invalidResponse }
            let width = width
            try bytes.withUnsafeBytes { buffer in
                for i in 0 ..< r.data where missing[i] == 1 {
                    try r.validate(UnsafeRawBufferPointer(rebasing: buffer[(i * width)...]), at: i)
                }
            }
            return missing.prefix(r.data).filter { $0 == 1 }.count
        }
    }

    private final class Frame {
        let first: Route
        let width: Int
        var blocks: [Block?]
        var picture: Picture?

        init(_ route: Route, width: Int) {
            first = route
            self.width = width
            blocks = Array(repeating: nil, count: route.blocks)
        }

        /// Returns the number of data packets rebuilt from parity.
        func insert(_ packet: Data, _ r: Route, codec: HostVideoCodec) throws -> Int {
            guard r.ticks == first.ticks, r.blocks == first.blocks, (r.parity == 0) == (first.parity == 0)
            else { throw DirectError.invalidResponse }
            if picture != nil { return 0 }
            let block = blocks[r.index] ?? Block(r, width: width)
            let recovered = try block.insert(packet, r)
            blocks[r.index] = block
            guard blocks.allSatisfy({ $0?.complete == true }) else { return recovered }
            picture = try assemble(blocks.compactMap { $0 }, codec: codec)
            blocks.removeAll()
            return recovered
        }

        private func assemble(_ ordered: [Block], codec: HostVideoCodec) throws -> Picture {
            let capacity = width - header
            let count = ordered.reduce(0) { $0 + $1.route.data }
            let protected = first.parity > 0
            let limit = protected ? 212 : 1023
            let start = ordered[0].bytes
            let tail = Int(start[36]) | Int(start[37]) << 8
            let last = ordered[first.blocks - 1]
            guard protected == (count <= 4 * 212), (count + limit - 1) / limit == first.blocks,
                  start[32] == 1, start[33] == 0, start[34] == 0, (1...2).contains(start[35]),
                  start[38] == 0, start[39] == 0, (1...capacity).contains(tail),
                  last.lastLength == nil || last.lastLength == header + tail,
                  count > 1 || tail > 8 else { throw DirectError.invalidResponse }

            var unit = Data()
            unit.reserveCapacity((count - 1) * capacity + tail - 8)
            var stream = Int(start[17]) | Int(start[18]) << 8 | Int(start[19]) << 16
            for (index, block) in ordered.enumerated() {
                let expected = protected ? count / first.blocks + (index < count % first.blocks ? 1 : 0)
                    : min(limit, count - index * limit)
                guard block.route.data == expected, block.route.base == UInt16(truncatingIfNeeded: stream)
                else { throw DirectError.invalidResponse }
                for i in 0 ..< expected {
                    let offset = i * width
                    let begin = offset + header + (index == 0 && i == 0 ? 8 : 0)
                    let final = index == first.blocks - 1 && i == expected - 1
                    let end = offset + header + (final ? tail : capacity)
                    guard block.bytes[offset + 19] == UInt8(truncatingIfNeeded: (stream + i) >> 16),
                          !final || block.bytes[end ..< offset + width].allSatisfy({ $0 == 0 })
                    else { throw DirectError.invalidResponse }
                    unit.append(block.bytes[begin ..< end])
                }
                stream += expected + block.route.parity
            }
            let keyframe = start[35] == 2
            let valid = unit.withUnsafeBytes { raw in
                dl_video_valid_prefix(raw.bindMemory(to: UInt8.self).baseAddress, min(unit.count, capacity - 8),
                                      keyframe, codec.rawValue)
            }
            guard valid else { throw DirectError.invalidResponse }
            return Picture(bytes: unit, frame: first.frame, keyframe: keyframe, ticks: first.ticks)
        }
    }
}
