import CoreMedia
import Foundation

/// One Sunshine picture, possibly split into multiple slices. Parameter sets
/// belong in the format description, not in the length-prefixed sample.
struct H264AccessUnit {
    private(set) var sps: Data?
    private(set) var pps: Data?
    private(set) var isIDR = false
    let block: CMBlockBuffer

    enum ParseError: Error { case malformed }

    init(annexB data: Data) throws {
        guard data.count <= 32 * 1024 * 1024 else { throw ParseError.malformed }
        var slices: [Range<Int>] = []
        var length = 0
        var picture = false
        var sequence: Data?
        var parameters: Data?
        var idr = false
        block = try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { throw ParseError.malformed }

            // Search only for the 01 terminator. An escaped 00 00 03 01 is payload.
            func nextStart(from offset: Int) -> Int? {
                var index = offset
                while index < bytes.count,
                      let one = memchr(base + index, 1, bytes.count - index) {
                    index = base.distance(to: one)
                    if index >= 2, bytes[index - 1] == 0, bytes[index - 2] == 0 {
                        return index + 1
                    }
                    index += 1
                }
                return nil
            }

            guard var start = nextStart(from: 2), bytes[..<(start - 1)].allSatisfy({ $0 == 0 })
            else { throw ParseError.malformed }
            var count = 0
            while true {
                count += 1
                let next = nextStart(from: start + 2)
                var end = next.map { $0 - 3 } ?? bytes.count
                // Discard the optional fourth start-code byte and trailing_zero_8bits.
                while end > start, bytes[end - 1] == 0 { end -= 1 }
                guard count <= 4096, end - start >= 2, bytes[start] & 0x80 == 0 else {
                    throw ParseError.malformed
                }
                let type = bytes[start] & 0x1F
                switch type {
                case 7, 8:
                    guard end - start <= UInt16.max else { throw ParseError.malformed }
                    let set = Data(bytes: base + start, count: end - start)
                    if type == 7 { sequence = set } else { parameters = set }
                case 1, 5, 6:
                    if type != 6 {
                        guard !picture || idr == (type == 5) else { throw ParseError.malformed }
                        picture = true
                        idr = type == 5
                    }
                    slices.append(start..<end)
                    length += 4 + (end - start)
                case 9...12: break // delimiter, end of sequence/stream or filler
                default: throw ParseError.malformed
                }
                guard let next else { break }
                start = next
            }
            guard picture else { throw ParseError.malformed }

            // Core Media owns the bytes from here, including during asynchronous decode.
            let buffer = try CMBlockBuffer(length: length, flags: .assureMemoryNow)
            try buffer.withUnsafeMutableBytes { destination in
                var offset = 0
                for slice in slices {
                    destination.storeBytes(of: UInt32(slice.count).bigEndian, toByteOffset: offset, as: UInt32.self)
                    offset += 4
                    destination[offset..<(offset + slice.count)].copyBytes(from: bytes[slice])
                    offset += slice.count
                }
            }
            return buffer
        }
        sps = sequence
        pps = parameters
        isIDR = idr
    }
}
