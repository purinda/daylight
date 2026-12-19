import CDaylightHost
import Foundation

/// Owned by the serial media queue for exactly one negotiated stream.
final class HostAudioEncoder {
    enum Failure: Error { case configuration, unavailable, encoding(Int32) }

    private let encoder: OpaquePointer
    private var samples: [Float]
    private var bytes = [UInt8](repeating: 0, count: 240)

    init(durationMs: Int) throws {
        guard durationMs == 5 || durationMs == 10 else { throw Failure.configuration }
        guard let encoder = dl_opus_create() else { throw Failure.unavailable }
        self.encoder = encoder
        samples = [Float](repeating: 0, count: durationMs * 48 * 2)
    }

    deinit { dl_opus_destroy(encoder) }

    func packet(from source: HostMediaSource?) throws -> Data {
        let capacity = bytes.count
        return try samples.withUnsafeMutableBufferPointer { pcm in
            pcm.update(repeating: 0)
            source?.drainStereo(into: pcm)
            let count = dl_opus_encode(encoder, pcm.baseAddress, pcm.count, &bytes, capacity)
            guard count > 0, count <= capacity else { throw Failure.encoding(count) }
            return Data(bytes.prefix(Int(count)))
        }
    }
}
