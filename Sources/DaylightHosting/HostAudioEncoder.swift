import CDaylightHost
import Foundation

/// Owned by the serial media queue for exactly one negotiated stream.
final class HostAudioEncoder {
    enum Failure: Error { case configuration, unavailable, encoding(Int32) }

    let durationMs: Int
    private let encoder: OpaquePointer
    private var samples: [Float]
    private var bytes = [UInt8](repeating: 0, count: 240)

    init(durationMs: Int) throws {
        guard durationMs == 5 || durationMs == 10 else { throw Failure.configuration }
        guard let encoder = dl_opus_create() else { throw Failure.unavailable }
        self.durationMs = durationMs
        self.encoder = encoder
        samples = [Float](repeating: 0, count: durationMs * 48 * 2)
    }

    deinit { dl_opus_destroy(encoder) }

    /// Each missed poll represents a whole Opus packet. Limit catch-up
    /// to the 30 ms of headroom in the client playback queue.
    func packetsDue(elapsedTicks: UInt) -> UInt {
        min(elapsedTicks, UInt(30 / durationMs))
    }

    #if DAYLIGHT_HOST_METRICS
    private(set) var compact = false

    func setCompact(_ enabled: Bool) throws {
        guard enabled != compact else { return }
        guard durationMs == 5, dl_opus_set_compact(encoder, enabled) else { throw Failure.configuration }
        compact = enabled
    }
    #endif

    func packet(from source: HostMediaSource?) throws -> Data {
        let capacity = bytes.count
        return try samples.withUnsafeMutableBufferPointer { pcm in
            pcm.update(repeating: 0)
            source?.drainStereo(into: pcm)
            #if DAYLIGHT_HOST_METRICS
            let encode = compact ? dl_opus_encode_compact : dl_opus_encode
            #else
            let encode = dl_opus_encode
            #endif
            let count = encode(encoder, pcm.baseAddress, pcm.count, &bytes, capacity)
            guard count > 0, count <= capacity else { throw Failure.encoding(count) }
            return Data(bytes.prefix(Int(count)))
        }
    }
}
