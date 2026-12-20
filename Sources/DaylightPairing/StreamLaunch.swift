import DaylightHosts
import Foundation

/// Retain only this context for optional sharing. A resume on the same
/// certificate and address still belongs to a different desktop.
package struct SharingRequest: Sendable {
    let hostID: UUID
    package let endpoint: HostEndpoint
    let launchID: UUID
}

/// Authenticated session parameters for one call to LiStartConnection.
/// The input key, IV and session URL must stay out of diagnostics and saved settings.
public struct StreamLaunch: Sendable {
    public let host: String
    /// Only issued for a verified Daylight launch. Never persist it.
    package let sharingRequest: SharingRequest?
    /// A view-only session must leave keyboard and pointer control local.
    package let inputAllowed: Bool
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
