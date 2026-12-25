/// The capture delegate advances this counter when it publishes a surface.
/// Reading it on the media queue must never fetch or prepare the surface.
/// Sources that cannot identify a fresh picture keep the full frame rate.
protocol VersionedVideoSource: HostMediaSource {
    var videoGeneration: UInt64 { get }
}

/// A stationary desktop benefits from a few extra passes after motion stops
/// so the encoder can spend bits refining text. Even with audio off, refresh
/// it well inside the receiver's one-second video stall threshold. Times are
/// uptime nanoseconds, independent of the negotiated capture rate.
struct DirectVideoCadence {
    private static let refinements: [UInt64] = [30_000_000, 60_000_000, 120_000_000]
    private static let keepalive: UInt64 = 250_000_000
    private var generation: UInt64?
    private var refinement = 0
    private var refreshAt: UInt64 = 0

    func shouldSubmit(_ next: UInt64?, forced: Bool, at time: UInt64) -> Bool {
        forced || next == nil || next != generation || time >= refreshAt
    }

    /// A skipped tick or refused submission never consumes a fresh picture.
    mutating func submitted(_ next: UInt64?, forced: Bool, at time: UInt64) {
        if forced || next != generation { refinement = 0 }
        generation = next
        if refinement < Self.refinements.count {
            refreshAt = time + Self.refinements[refinement]
            refinement += 1
        } else {
            refreshAt = time + Self.keepalive
        }
    }
}
