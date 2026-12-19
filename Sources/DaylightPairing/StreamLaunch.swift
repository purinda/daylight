import DaylightHosts
import Foundation

/// Authenticated session parameters for one call to LiStartConnection.
/// The input key, IV and session URL must stay out of diagnostics and saved settings.
public struct StreamLaunch: Sendable {
    public let host: String
    /// The paired Daylight control address for this launch only. Never persist it.
    package let daylightEndpoint: HostEndpoint?
    public let appVersion: String
    public let gfeVersion: String?
    public let codecSupport: UInt32
    public let sessionURL: String?
    public let inputKey: Data
    public let inputIV: Data
    public let width: Int
    public let height: Int
    public let fps: Int
    public let bitrateKbps: Int
}
