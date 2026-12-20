import Foundation

/// The media parameters both endpoints use for one direct launch. The host
/// derives them from the client's request, limited by the controller's saved
/// access and this Mac's codec support, before any capture starts.
struct DirectMediaConfiguration: Equatable, Sendable {
    /// The GameStream launch limits, shared with LAN sessions.
    static let dimensions = 2...4096
    static let frameRates = 1...240
    /// Matches the client's manual range at its widest.
    static let bitrates = 1_000...150_000

    let width: Int
    let height: Int
    let fps: Int
    let codec: HostVideoCodec
    /// The encoder's first target, taken from the existing picture defaults.
    let startBitrateKbps: Int
    /// The user's ceiling: a manual bitrate, or the automatic recommendation.
    let maximumBitrateKbps: Int
    /// Stereo Opus, only when the controller's saved access allows audio.
    let audio: Bool

    init?(width: Int, height: Int, fps: Int, codec: HostVideoCodec,
          startBitrateKbps: Int, maximumBitrateKbps: Int, audio: Bool) {
        guard Self.dimensions.contains(width), Self.dimensions.contains(height),
              width % 2 == 0, height % 2 == 0, Self.frameRates.contains(fps),
              Self.bitrates.contains(startBitrateKbps), Self.bitrates.contains(maximumBitrateKbps),
              startBitrateKbps <= maximumBitrateKbps else { return nil }
        self.width = width
        self.height = height
        self.fps = fps
        self.codec = codec
        self.startBitrateKbps = startBitrateKbps
        self.maximumBitrateKbps = maximumBitrateKbps
        self.audio = audio
    }
}
