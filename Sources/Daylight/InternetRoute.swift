#if arch(arm64)
import DaylightDiscovery
import DaylightHosting
import Foundation
import VideoToolbox

/// Reaches a paired Daylight Mac over the internet when it does not answer
/// on the local network. Only a development build configured with an account
/// directory and a rendezvous endpoint has one, and Connect never uses it
/// without the user's explicit choice.
@MainActor
protocol InternetRoute: AnyObject {
    /// Whether this device's account lists the host online now. The list
    /// refreshes only while the computer picker shows it.
    func lists(_ host: UUID) -> Bool
    /// Wakes the host and returns once it has committed to a desktop. Throws
    /// `DirectDesktopFailure`, a pairing error or `CancellationError`.
    func open(_ host: UUID, _ request: DirectDesktopRequest) async throws -> any DirectDesktopSession
}

/// The account's host list decides who is online. A listing is only a hint:
/// the saved pairing authenticates both Macs and the host applies this
/// device's saved access.
@MainActor
final class AccountInternetRoute: InternetRoute {
    private let hosts: AccountHostList
    private let desktops: DirectDesktopConnector

    init(hosts: AccountHostList, desktops: DirectDesktopConnector) {
        self.hosts = hosts
        self.desktops = desktops
    }

    func lists(_ host: UUID) -> Bool { hosts.host(id: host) != nil }

    func open(_ host: UUID, _ request: DirectDesktopRequest) async throws -> any DirectDesktopSession {
        try await desktops.open(host, request)
    }
}

/// One desktop opened over the internet. It lasts only while its owner holds
/// it, and `stop()` never waits for a picture still being decoded.
protocol DirectDesktopSession: StreamControl {
    var inputAllowed: Bool { get }
    /// Throws `DirectDesktopEnding` if the desktop ended before it played.
    /// `ended` reports, once and on another queue, an ending this Mac did not
    /// ask for.
    func play(video: @escaping PreparedStream.Video,
              ended: @escaping @Sendable (DirectDesktopEnding) -> Void) throws
    func send(input payload: Data) -> Bool
    /// Share on the desktop's own connection once `ready` confirms that its
    /// picture plays.
    @MainActor func share(_ sharing: ClientSharing, when ready: @escaping @MainActor () async throws -> Bool)
}

extension DirectDesktop: DirectDesktopSession {
    /// Starting a direct desktop never blocks, so stopping it is enough.
    func interrupt() { stop() }

    func share(_ sharing: ClientSharing, when ready: @escaping @MainActor () async throws -> Bool) {
        sharing.start(direct: self, when: ready)
    }
}

extension DirectDesktopRequest {
    /// The size and bitrate resolved when the user chose Connect. HEVC only
    /// where this Mac can decode it in hardware, as on the local network.
    init(_ mode: DesktopMode, preferHEVC: Bool) {
        self.init(width: mode.width, height: mode.height, fps: mode.fps,
                  hevc: preferHEVC && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
                  bitrateKbps: mode.bitrateKbps)
    }
}

extension DirectDesktopEnding {
    /// Shown under "Stream ended". No ending offers to retry by itself: the
    /// user chooses Connect again, which tries the local network first.
    func explanation(on name: String) -> String {
        switch self {
        case .endedByHost: "\(name) ended the session. Choose Connect to open Desktop again."
        case .revoked: "Check Paired Devices and the allowed IP address on \(name)."
        case .hostStopped: "Check that Daylight is hosting on \(name), then check the network and allowed IP address."
        case .mediaFailed, .lost: "Check that \(name) is still hosting. If the problem continues, try another network."
        }
    }
}
#endif
