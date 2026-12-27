import AppKit
import VideoToolbox
import DaylightClipboard
import DaylightDesktop
import DaylightHosts
import DaylightPairing
import DaylightStream

protocol HostSessions: Sendable {
    func localPairing(id: UUID) async -> (status: PairingStatus, clientID: UUID)?
    func pair(id: UUID, endpoint: HostEndpoint, onPIN: @escaping @Sendable (String) -> Void) async throws
    func forget(id: UUID) async throws
    func prepare(_ computer: SavedComputer, mode: DesktopMode, preferHEVC: Bool) async throws -> PreparedStream
}

protocol StreamControl: AnyObject, Sendable {
    func interrupt()
    func stop()
    var estimatedRTT: Int? { get }
    var bitrateAdjustmentPercent: Int { get }
}

extension StreamSession: StreamControl {}

// Keep launch material in the start closure, outside the published UI state.
struct PreparedStream: Sendable {
    typealias Video = @Sendable (Data, CMVideoCodecType) -> Bool
    typealias Termination = @Sendable (Int32) -> Void
    typealias Invite = @Sendable () async throws -> SharingInvitation
    let control: any StreamControl
    let invite: Invite?
    let inputAllowed: Bool
    let start: @Sendable (@escaping Video, @escaping Termination) throws -> Void

    init(control: any StreamControl, invite: Invite? = nil, inputAllowed: Bool = true,
         start: @escaping @Sendable (@escaping Video, @escaping Termination) throws -> Void) {
        self.control = control
        self.invite = invite
        self.inputAllowed = inputAllowed
        self.start = start
    }
}

extension SunshineSessionClient: HostSessions {
    func prepare(_ computer: SavedComputer, mode: DesktopMode, preferHEVC: Bool) async throws -> PreparedStream {
        try await prepare(computer, mode: mode, preferHEVC: preferHEVC, makeStream: { StreamSession() })
    }

    func prepare(_ computer: SavedComputer, mode: DesktopMode, preferHEVC: Bool,
                 makeStream: @Sendable () -> StreamSession) async throws -> PreparedStream {
        let launch = try await launchDesktop(
            id: computer.id, endpoint: computer.endpoint, width: mode.width, height: mode.height,
            fps: mode.fps, bitrateKbps: mode.bitrateKbps
        )
        // Keep only the verified request context for the sharing channel.
        // The media URL, input key and IV stay in start.
        let invite: PreparedStream.Invite?
        if let request = launch.sharingRequest {
            invite = { try await self.sharingInvitation(for: request) }
        } else { invite = nil }
        let stream = makeStream()
        return PreparedStream(control: stream, invite: invite, inputAllowed: launch.inputAllowed) { video, terminated in
            try stream.start(
                host: launch.host, appVersion: launch.appVersion, gfeVersion: launch.gfeVersion,
                codecSupport: launch.codecSupport, sessionURL: launch.sessionURL,
                inputKey: launch.inputKey, inputIV: launch.inputIV, width: launch.width,
                height: launch.height, fps: launch.fps, bitrateKbps: launch.bitrateKbps,
                allowHEVC: preferHEVC && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
                video: video, terminated: terminated
            )
        }
    }
}

@MainActor
protocol SessionSurface: AnyObject, Sendable {
    nonisolated func submit(_ annexB: Data, codec: CMVideoCodecType) -> Bool
    var keepsLastFrame: Bool { get set }
    func takeLastFrameJPEG() -> Task<Data?, Never>?
    var inputEnabled: Bool { get set }
    var macHost: Bool { get set }
    var terminalProfile: Bool { get set }
    var sharpening: Double { get set }
    var onReleaseInput: (() -> Void)? { get set }
    var onClipboardShortcut: ((Bool) -> Bool)? { get set }
    var onClipboardTextInterrupted: (() -> Void)? { get set }
    func sendClipboardShortcut(paste: Bool) -> Bool
    func sendClipboardText(_ text: String) -> Bool
    var frameSize: CGSize { get }
    var presentedFPS: Int { get }
    func releaseInput()
    func shutdown()
    func focus()
}

// Headless surfaces used by transport tests have no presented picture.
extension SessionSurface {
    var keepsLastFrame: Bool {
        get { false }
        set {}
    }
    func takeLastFrameJPEG() -> Task<Data?, Never>? { nil }
}

extension DesktopView: SessionSurface {
    func focus() { window?.makeFirstResponder(self) }
}

@MainActor
protocol ClipboardLink: AnyObject {
    var enabled: Bool { get }
    var ready: Bool { get }
    func connect(host: String, user: String, allowFirstUse: Bool)
    func disconnect()
    func cancelPending()
    func handleShortcut(paste: Bool, send: @escaping @MainActor (Bool) -> Bool) -> Bool
    func pasteViaSunshine(send: @escaping @MainActor (String) -> Bool) -> String
}

extension SharedClipboard: ClipboardLink {}
