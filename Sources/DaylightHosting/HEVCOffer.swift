import Foundation

/// A successful local probe supplies a real Annex B VPS for GameStream
/// capability detection. The live encoder sends its own complete parameter
/// sets for the negotiated size and frame rate in every IDR.
struct HEVCOffer: Sendable {
    let parameter: String

    init?(keyframe: Data) {
        // The complete VPS and start of the SPS must fit even when the
        // controller selects the smallest supported packet size.
        let prefix = keyframe.prefix(480)
        let vps = Data([0, 0, 0, 1, 64, 1])
        guard prefix.starts(with: vps),
              let next = prefix.dropFirst(vps.count).range(of: Data([0, 0, 0, 1])),
              next.lowerBound > prefix.startIndex + vps.count,
              prefix[next.upperBound...].starts(with: [66, 1]) else { return nil }
        parameter = prefix[..<next.lowerBound].base64EncodedString()
    }

    /// Explicit host startup only. Use a generated surface so no display,
    /// capture authorization or client connection is required.
    static func probe() async -> HEVCOffer? {
        guard !Task.isCancelled else { return nil }
        let (replies, sender) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { sender.finish() }
        do {
            let encoder = try HostVideoEncoder(width: 3840, height: 2160, fps: 60,
                                              bitrateKbps: 48_000, codec: .hevc) { bytes, idr, _ in
                if idr { sender.yield(bytes) }
                sender.finish()
            }
            defer { encoder.stop() }
            let image = try HostVideoEncoder.testPattern(width: 3840, height: 2160)
            try Task.checkCancellation()
            try encoder.encode(image, frame: 0, forceKeyframe: true)
            let timeout = Task {
                try await Task.sleep(for: .seconds(2))
                sender.finish()
            }
            defer { timeout.cancel() }
            for await bytes in replies {
                return Task.isCancelled ? nil : HEVCOffer(keyframe: bytes)
            }
            return nil
        } catch {
            // A host that cannot encode this profile still supports H.264.
            return nil
        }
    }
}
