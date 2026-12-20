import CDaylightHost
import Foundation
import Network
import os

/// One instance per serial encoder output. Reuse the host's GameStream
/// packet layout, frame numbering and parity, inside QUIC's encryption.
final class DirectVideoSender {
    private let packetizer: OpaquePointer

    init(codec: HostVideoCodec) throws {
        let size = UInt32(DirectTransport.maximumDatagramSize - 16) // RTP header
        guard let handle = dl_video_create_fec_for_format(size, codec.rawValue, dl_fec_encode) else {
            throw DirectError.unavailable
        }
        packetizer = handle
    }

    deinit { dl_video_destroy(packetizer) }

    func packets(_ bytes: Data, keyframe: Bool, ticks: UInt32) throws -> [Data] {
        var result = [Data]()
        let emitted = withUnsafeMutablePointer(to: &result) { buffer in
            bytes.withUnsafeBytes { raw in
                dl_video_packetize(packetizer, raw.bindMemory(to: UInt8.self).baseAddress,
                                   raw.count, keyframe, ticks, buffer) { context, data, length, _ in
                    guard let context, let data,
                          (33...DirectTransport.maximumDatagramSize).contains(length) else { return false }
                    context.assumingMemoryBound(to: [Data].self).pointee.append(Data(bytes: data, count: length))
                    return true
                }
            }
        }
        guard emitted else { throw DirectError.invalidResponse }
        return result
    }

    /// Never enqueue a whole keyframe into Network.framework at once.
    /// Await each batch before submitting more or allowing a new frame.
    func send(_ bytes: Data, keyframe: Bool, ticks: UInt32, over transport: DirectTransport) async throws {
        try Task.checkCancellation()
        let packets = try packets(bytes, keyframe: keyframe, ticks: ticks)
        let window = 12
        for offset in stride(from: 0, to: packets.count, by: window) {
            try Task.checkCancellation()
            let batch = packets[offset...].prefix(window)
            let pending = OSAllocatedUnfairLock(initialState: (count: batch.count, failure: NWError?.none))
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                for packet in batch {
                    transport.sendDatagram(packet) { error in
                        pending.withLock { state in
                            if state.failure == nil { state.failure = error }
                            state.count -= 1
                            guard state.count == 0 else { return }
                            if let failure = state.failure { done.resume(throwing: failure) }
                            else { done.resume() }
                        }
                    }
                }
            }
        }
    }
}
