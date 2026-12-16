import AppKit
import VideoToolbox
import DaylightClipboard
import DaylightDesktop
import DaylightHosts
import DaylightPairing
import DaylightStream

enum DesktopMode: CaseIterable {
    case fullHD, hd

    var width: Int { self == .fullHD ? 1920 : 1280 }
    var height: Int { self == .fullHD ? 1080 : 720 }
    var bitrateKbps: Int { self == .fullHD ? 20_000 : 10_000 }
    var fps: Int { 60 }
    var label: String { "\(height)p · \(fps) fps · \(bitrateKbps / 1000) Mbps" }
}

protocol HostSessions: Sendable {
    func isPaired(id: UUID) async -> Bool
    func pair(id: UUID, endpoint: HostEndpoint, onPIN: @escaping @Sendable (String) -> Void) async throws
    func forget(id: UUID) async throws
    func prepare(_ computer: SavedComputer, mode: DesktopMode, preferHEVC: Bool) async throws -> PreparedStream
}

protocol StreamControl: AnyObject, Sendable {
    func interrupt()
    func stop()
    var estimatedRTT: Int? { get }
}

extension StreamSession: StreamControl {}

// Keep launch material in the start closure, outside the published UI state.
struct PreparedStream: Sendable {
    typealias Video = @Sendable (Data, CMVideoCodecType) -> Bool
    typealias Termination = @Sendable (Int32) -> Void
    let control: any StreamControl
    let start: @Sendable (@escaping Video, @escaping Termination) throws -> Void
}

extension SunshineSessionClient: HostSessions {
    func prepare(_ computer: SavedComputer, mode: DesktopMode, preferHEVC: Bool) async throws -> PreparedStream {
        let launch = try await launchDesktop(
            id: computer.id, endpoint: computer.endpoint, width: mode.width, height: mode.height,
            fps: mode.fps, bitrateKbps: mode.bitrateKbps
        )
        let stream = StreamSession()
        return PreparedStream(control: stream) { video, terminated in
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
    var inputEnabled: Bool { get set }
    var terminalProfile: Bool { get set }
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
