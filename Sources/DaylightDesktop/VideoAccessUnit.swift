import CoreMedia
import Foundation

/// One Sunshine picture, possibly split into multiple slices. Parameter sets
/// belong in the format description, not in the length-prefixed sample.
struct VideoAccessUnit {
    private(set) var vps: Data?
    private(set) var sps: Data?
    private(set) var pps: Data?
    private(set) var isRandomAccess = false
    let block: CMBlockBuffer

    enum ParseError: Error { case malformed }

    init(annexB data: Data, codec: CMVideoCodecType = kCMVideoCodecType_H264) throws {
        guard codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC else {
            throw ParseError.malformed
        }
        let hevc = codec == kCMVideoCodecType_HEVC
        guard data.count <= 32 * 1024 * 1024 else { throw ParseError.malformed }
        var slices: [Range<Int>] = []
        var length = 0
        var picture = false
        var video: Data?
        var sequence: Data?
        var parameters: Data?
        var randomAccess = false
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
                let type: UInt8
                if hevc {
                    // Single-layer HEVC has a two-byte header and a nonzero temporal_id_plus1.
                    guard end - start >= 3, bytes[start] & 1 == 0, bytes[start + 1] & 0xf8 == 0,
                          bytes[start + 1] & 7 != 0 else { throw ParseError.malformed }
                    type = bytes[start] >> 1
                } else {
                    type = bytes[start] & 0x1f
                }
                switch (hevc, type) {
                case (false, 7...8), (true, 32...34):
                    guard !picture, end - start <= UInt16.max else { throw ParseError.malformed }
                    let set = Data(bytes: base + start, count: end - start)
                    if type == 32 { video = set }
                    else if type == 7 || type == 33 { sequence = set }
                    else { parameters = set }
                case (false, 1), (false, 5), (true, 0...9), (true, 16...21):
                    let key = hevc ? type >= 16 : type == 5
                    guard !picture || randomAccess == key else { throw ParseError.malformed }
                    picture = true
                    randomAccess = key
                    slices.append(start..<end)
                    length += 4 + (end - start)
                case (false, 6), (true, 39...40): // SEI
                    slices.append(start..<end)
                    length += 4 + (end - start)
                case (false, 9...12), (true, 35...38): break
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
        vps = video
        sps = sequence
        pps = parameters
        isRandomAccess = randomAccess
    }
}
