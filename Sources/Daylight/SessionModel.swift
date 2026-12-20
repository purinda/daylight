import AppKit
import Combine
import DaylightDesktop
#if arch(arm64)
import DaylightHosting
#endif
import DaylightPairing
import DaylightStream
import Foundation

@MainActor
final class SessionModel: ObservableObject {
    enum Phase {
        case idle, pairing, forgetting, launching, starting, playing, stopping
    }

    struct Failure: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    struct PasteNotice: Identifiable {
        let id = UUID()
        let message: String
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var host: SavedComputer?
    @Published private(set) var pin: String?
    @Published private(set) var pairing: [UUID: PairingStatus] = [:]
    @Published private(set) var captured = false
    @Published private(set) var inputAllowed = true
    @Published private(set) var pasteNotice: PasteNotice?
    @Published private(set) var clipboardAccounts: ClipboardPreferences
    @Published private(set) var clipboardUser: String?
    @Published var sunshinePaste: Bool {
        didSet {
            guard oldValue != sunshinePaste else { return }
            cancelClipboard()
            preferences?.set(sunshinePaste, forKey: Self.pasteKey)
        }
    }
    @Published private(set) var video: VideoPreferences
    @Published var failure: Failure?
    @Published var terminal = false {
        didSet {
            guard oldValue != terminal else { return }
            cancelClipboard()
            if captured { surface?.releaseInput() }
            surface?.terminalProfile = terminal
            if captured { captureInput() }
        }
    }

    private let client: any HostSessions
    private static let pasteKey = "sunshinePaste"
    private let preferences: UserDefaults?
    let clipboard: (any ClipboardLink)?
    private var inputGeneration = UUID()
    private var pendingTextGeneration: UUID?
    private let makeSurface: @MainActor () -> any SessionSurface
    private let worker = DispatchQueue(label: "app.daylight.stream", qos: .userInitiated)
    private var control: (any StreamControl)?
    private var playingMode: DesktopMode?
    private var invite: PreparedStream.Invite?
    private var invitationTask: Task<SharingInvitation, Error>?
#if arch(arm64)
    @Published private(set) var sharing: ClientSharing?
    var makeSharing: @MainActor () -> ClientSharing? = { ClientSharing() }
#endif
    private var powerEvents: AnyCancellable?
    private var statusRequest: UUID?
    private var attempt: UUID?
    private(set) var surface: (any SessionSurface)?
    private(set) var operation: Task<Void, Never>?

    var busy: Bool { phase != .idle }
    var roundTrip: Int? { phase == .playing ? control?.estimatedRTT : nil }

    init(
        client: any HostSessions = SunshineSessionClient(),
        clipboard: (any ClipboardLink)? = nil,
        preferences: UserDefaults? = nil,
        workspace: NotificationCenter? = nil,
        makeSurface: @escaping @MainActor () -> any SessionSurface = { DesktopView(frame: .zero) }
    ) {
        self.client = client
        self.clipboard = clipboard
        self.preferences = preferences
        clipboardAccounts = ClipboardPreferences(preferences)
        video = VideoPreferences(preferences)
        sunshinePaste = preferences?.object(forKey: Self.pasteKey) as? Bool ?? true
        self.makeSurface = makeSurface
        // Observe before a desktop surface exists. Sleep can race pairing,
        // the initial status request, or the blocking stream startup.
        if let workspace {
            powerEvents = Publishers.Merge3(
                workspace.publisher(for: NSWorkspace.willSleepNotification),
                workspace.publisher(for: NSWorkspace.screensDidSleepNotification),
                workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification)
            ).sink { [weak self] event in
                guard let self else { return }
                if event.name == NSWorkspace.willSleepNotification ||
                    self.phase == .launching || self.phase == .starting {
                    // A suspended transport can look alive after wake. Leave
                    // Desktop running on Linux. Also cancel an unfinished start
                    // so it can't capture input while the display is asleep.
                    self.disconnect()
                } else if self.phase == .playing {
                    self.releaseInput()
                    self.stopClipboard()
#if arch(arm64)
                    self.sharing?.stop()
#endif
                }
            }
        }
    }

    func refreshPairing(for computer: SavedComputer) async {
        guard !busy else { return }
        let request = UUID()
        statusRequest = request
        let paired = await client.pairingStatus(id: computer.id)
        guard !Task.isCancelled, statusRequest == request else { return }
        pairing[computer.id] = paired
    }

    func pair(_ computer: SavedComputer) {
        guard !busy else { return }
        let id = begin(.pairing, computer)
        operation = Task { [self] in
            defer { finish() }
            do {
                try Task.checkCancellation()
                try await client.pair(id: computer.id, endpoint: computer.endpoint) { [weak self] pin in
                    Task { @MainActor in
                        guard let self, self.attempt == id, self.phase == .pairing else { return }
                        self.pin = pin
                    }
                }
                // A replacement pairing must not inherit the old SSH account.
                if pairing[computer.id]?.isPaired == true { clipboardAccounts[computer] = nil }
                try Task.checkCancellation()
                pairing[computer.id] = await client.pairingStatus(id: computer.id)
            } catch {
                pin = nil
                report("Couldn’t pair with \(computer.name)", error)
                // A cancelled re-pair may still have valid existing credentials.
                pairing[computer.id] = await client.pairingStatus(id: computer.id)
            }
        }
    }

    func forget(_ computer: SavedComputer, from library: ComputerLibrary) {
        guard !busy, library.computers.contains(computer) else { return }
        _ = begin(.forgetting, computer)
        operation = Task {
            defer { finish() }
            do {
                // Keep the entry visible if removing its credentials fails, so the user can retry.
                try await client.forget(id: computer.id)
                clipboardAccounts[computer] = nil
                pairing[computer.id] = .unpaired
                try library.forget(computer)
                video.remove(computer)
                pairing.removeValue(forKey: computer.id)
            } catch {
                report("Couldn’t forget \(computer.name)", error)
            }
        }
    }

    func saveVideo(_ settings: VideoSettings, for computer: SavedComputer) {
        guard !busy else { return }
        video[computer] = settings
    }

    func setSharpening(_ percent: Int, for computer: SavedComputer) {
        guard phase == .playing, host == computer, (0...100).contains(percent),
              video[computer].sharpeningPercent != percent else { return }
        surface?.sharpening = Double(percent) / 100
        video[computer].sharpeningPercent = percent
    }

    func connect(_ computer: SavedComputer, displayPixels: CGSize = .zero) {
        guard !busy, pairing[computer.id]?.isPaired == true else { return }
        guard let requested = video.mode(for: computer, displayPixels: displayPixels) else {
            failure = Failure(title: "Choose a resolution",
                              message: "The display size is unavailable. Choose another resolution in Picture settings.")
            return
        }
        let settings = video[computer]
        let id = begin(.launching, computer)
        operation = Task { [self] in
            do {
                try Task.checkCancellation()
                let stream = try await client.prepare(computer, mode: requested, preferHEVC: settings.preferHEVC)
                try Task.checkCancellation()
                let view = makeSurface()
                inputAllowed = stream.inputAllowed
                view.macHost = stream.invite != nil
                view.sharpening = Double(settings.sharpeningPercent) / 100
                view.terminalProfile = terminal
                view.onReleaseInput = { [weak self] in
                    guard let self, self.attempt == id else { return }
                    self.releaseInput()
                }
                view.onClipboardShortcut = { [weak self] paste in
                    guard let self, self.attempt == id else { return false }
                    return self.requestClipboard(paste: paste)
                }
                view.onClipboardTextInterrupted = { [weak self, weak view] in
                    guard let self, self.attempt == id, let view, self.surface === view,
                          self.phase == .playing, self.captured,
                          self.pendingTextGeneration == self.inputGeneration else { return }
                    self.pendingTextGeneration = nil
                    self.pasteNotice = PasteNotice(message: "Paste stopped. Check the text before retrying.")
                }
                control = stream.control
                surface = view
                phase = .starting
                try await start(stream, surface: view, id: id)
                invite = stream.invite
            } catch {
                if !Task.isCancelled, let failure = error as? StartupFailure,
                   let hint = failure.daylightRecovery(on: computer.name, pairing: pairing[computer.id]) {
                    self.failure = Failure(title: "Couldn’t connect to \(computer.name)", message: hint)
                } else {
                    report("Couldn’t connect to Sunshine", error)
                }
                finish()
                return
            }

            // Interruption can race a successful return. Only a successful start needs stop.
            if Task.isCancelled {
                await stopStream()
            } else {
                playingMode = requested
                phase = .playing
                operation = nil
                captureInput()
#if arch(arm64)
                if invite != nil, let sharing = makeSharing() {
                    self.sharing = sharing
                    sharing.start { [weak self] in
                        // A successful launch can precede video. The host only
                        // accepts tickets once the stream is actually running.
                        let deadline = ContinuousClock.now + .seconds(8)
                        while let self, self.attempt == id, self.phase == .playing,
                              self.surface?.frameSize == .zero {
                            guard ContinuousClock.now < deadline else { return nil }
                            try await Task.sleep(for: .milliseconds(50))
                        }
                        guard let self, self.attempt == id else { return nil }
                        return try await self.sharingInvitation()
                    }
                }
#endif
            }
        }
    }

    private func start(_ stream: PreparedStream, surface: any SessionSurface, id: UUID) async throws {
        let terminated: PreparedStream.Termination = { [weak self] code in
            Task { @MainActor in
                guard let self, self.attempt == id, self.phase == .starting || self.phase == .playing else { return }
                self.failure = Failure(
                    title: "Stream ended",
                    message: StreamSession.terminationMessage(for: code)
                )
                self.disconnect()
            }
        }
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                continuation.resume(with: Result {
                    try stream.start({ surface.submit($0, codec: $1) }, terminated)
                })
            }
        }
    }

    /// Bind a single outstanding request to the current authenticated launch.
    func sharingInvitation() async throws -> SharingInvitation? {
        guard phase == .playing, let id = attempt, let invite, invitationTask == nil else { return nil }
        try Task.checkCancellation()
        let request = Task { try await invite() }
        invitationTask = request
        defer { if attempt == id { invitationTask = nil } }
        let ticket = try await withTaskCancellationHandler {
            try await request.value
        } onCancel: { request.cancel() }
        try Task.checkCancellation()
        guard phase == .playing, attempt == id else { throw CancellationError() }
        return ticket
    }

    func captureInput() {
        guard phase == .playing, inputAllowed, let surface else { return }
        captured = true
        surface.inputEnabled = true
        surface.focus()
        if invite == nil, let host, clipboard?.enabled == false, let saved = clipboardAccounts[host], saved.autoConnect {
            // Saving from Settings before a stream authorizes first use once.
            // Normal reconnects require a previously trusted host key.
            let firstUse = saved.startup == .firstUse
            if firstUse { clipboardAccounts[host]?.startup = .automatic }
            startClipboard(user: saved.user, allowFirstUse: firstUse)
        }
    }

    func releaseInput() {
        guard captured else { return }
        cancelClipboard()
        captured = false
        surface?.releaseInput()
        surface?.inputEnabled = false
    }

    func enableClipboard(user: String, remember: Bool = false) {
        guard phase == .playing, let host,
              let user = ClipboardAccount.validUser(user, host: host.endpoint.host) else { return }
        if remember {
            clipboardAccounts[host] = ClipboardAccount(endpoint: host.endpoint, user: user, startup: .automatic)
        }
        startClipboard(user: user, allowFirstUse: true)
    }

    func saveClipboardAccount(for computer: SavedComputer, user: String, autoConnect: Bool) {
        guard let user = ClipboardAccount.validUser(user, host: computer.endpoint.host) else { return }
        let active = phase == .playing && host == computer
        let prior = clipboardAccounts[computer]
        let firstUse = !active && prior?.startup != .automatic
        let startup: ClipboardAccount.Startup = autoConnect ? (firstUse ? .firstUse : .automatic) : .manual
        clipboardAccounts[computer] = ClipboardAccount(endpoint: computer.endpoint, user: user, startup: startup)
        guard active else { return }
        if !autoConnect {
            stopClipboard()
        } else if clipboardUser != user || clipboard?.ready != true {
            startClipboard(user: user, allowFirstUse: true)
        }
    }

    func forgetClipboardAccount(for computer: SavedComputer) {
        clipboardAccounts[computer] = nil
        if host == computer { stopClipboard() }
    }

    private func startClipboard(user: String, allowFirstUse: Bool) {
        guard phase == .playing, invite == nil, let host else { return }
        cancelClipboard()
        clipboardUser = user
        clipboard?.connect(host: host.endpoint.host, user: user, allowFirstUse: allowFirstUse)
    }

    func disableClipboard() {
        if let host { clipboardAccounts[host]?.startup = .manual }
        stopClipboard()
    }

    private func stopClipboard() {
        clipboardUser = nil
        inputGeneration = UUID()
        pendingTextGeneration = nil
        pasteNotice = nil
        clipboard?.disconnect()
    }

    func cancelClipboard() {
        inputGeneration = UUID()
        pendingTextGeneration = nil
        pasteNotice = nil
        clipboard?.cancelPending()
    }

    func dismissPasteNotice() { pasteNotice = nil }

    private func requestClipboard(paste: Bool) -> Bool {
        guard invite == nil, let clipboard, phase == .playing, captured, let surface, surface.inputEnabled else { return false }
        let generation = inputGeneration
        let profile = terminal
        var consumed = false
        // Choose exactly one route for this key-down. An ambiguous or failed
        // SSH write must never be followed by a second paste through Sunshine.
        if !clipboard.ready {
            guard paste, sunshinePaste else {
                cancelClipboard()
                return false
            }
            let message = clipboard.pasteViaSunshine { [weak self, weak surface] text in
                guard !consumed else { return false }
                consumed = true
                guard let self, let surface, self.surface === surface, self.sunshinePaste,
                      self.inputGeneration == generation, self.phase == .playing, self.captured,
                      self.terminal == profile, surface.inputEnabled, self.clipboard?.ready == false else { return false }
                let accepted = surface.sendClipboardText(text)
                if self.inputGeneration == generation {
                    self.pendingTextGeneration = accepted ? generation : nil
                }
                return accepted
            }
            // Reading a promised pasteboard item can re-enter the app.
            if generation == inputGeneration, !clipboard.ready {
                pasteNotice = PasteNotice(message: message)
            }
            return true
        }
        pasteNotice = nil
        _ = clipboard.handleShortcut(paste: paste) { [weak self, weak surface] requested in
            // Acknowledgements are single-use. Even release followed by immediate
            // recapture, or switching profiles twice, invalidates the old action.
            guard !consumed else { return false }
            consumed = true
            guard let self, let surface, self.surface === surface,
                  generation == self.inputGeneration, requested == paste, self.terminal == profile,
                  self.phase == .playing, self.captured, surface.inputEnabled,
                  self.clipboard?.enabled == true, self.clipboard?.ready == true else { return false }
            return surface.sendClipboardShortcut(paste: paste)
        }
        return true
    }

    func disconnect() {
        switch phase {
        case .pairing, .launching, .starting:
            let interrupt = phase == .starting
            phase = .stopping
            pin = nil
            operation?.cancel()
            if interrupt { control?.interrupt() }
        case .playing:
            phase = .stopping
#if arch(arm64)
            sharing?.stop()
#endif
            invitationTask?.cancel()
            releaseInput()
            stopClipboard()
            operation = Task { await stopStream() }
        case .idle, .stopping, .forgetting:
            break
        }
    }

    private func stopStream() async {
        if let control {
            await withCheckedContinuation { done in
                worker.async {
                    control.stop()
                    done.resume()
                }
            }
            // The transport retains its final evidence once all callbacks have
            // stopped. Cancelled starts and manual sessions never train Auto.
            if let host, let mode = playingMode, mode.automaticPercent != nil {
                video.record(control.bitrateAdjustmentPercent, for: host, mode: mode)
            }
        }
        // The pairing client serializes requests. Drain a cancelled
        // invitation before making the next connection available.
        if let invitationTask { _ = await invitationTask.result }
#if arch(arm64)
        await sharing?.drain()
#endif
        finish()
    }

    private func begin(_ next: Phase, _ computer: SavedComputer) -> UUID {
        let id = UUID()
        statusRequest = nil
        failure = nil
        attempt = id
        host = computer
        phase = next
        return id
    }

    private func finish() {
        attempt = nil
        playingMode = nil
        inputAllowed = true
        invite = nil
#if arch(arm64)
        sharing = nil
#endif
        invitationTask = nil
        surface?.onReleaseInput = nil
        surface?.onClipboardShortcut = nil
        surface?.onClipboardTextInterrupted = nil
        pendingTextGeneration = nil
        surface?.shutdown()
        surface = nil
        control = nil
        pin = nil
        host = nil
        operation = nil
        phase = .idle
    }

    private func report(_ title: String, _ error: Error) {
        guard !Task.isCancelled else { return }
        // Never display raw network errors, request URLs or pairing payloads.
        let message = (error as? LocalizedError)?.errorDescription
            ?? "Check the saved address and Sunshine on the Linux computer, then try again."
        failure = Failure(title: title, message: message)
    }
}
