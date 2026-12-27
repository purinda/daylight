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
        /// An alert that answers by trying the internet route, beside Cancel.
        enum Offer {
            case tryOverInternet, retryOverInternet

            var label: String {
                switch self {
                case .tryOverInternet: "Try Over the Internet"
                case .retryOverInternet: "Retry Over the Internet"
                }
            }
        }

        let id = UUID()
        let title: String
        let message: String
        var offer: Offer?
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
    /// The current attempt or desktop goes over the internet.
    @Published private(set) var overInternet = false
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

    let lastScreens: LastScreens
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
    /// Absent unless the build has an account directory.
    var internet: (any InternetRoute)?
    /// A direct desktop carries input on its own link, encoded as on LAN.
    var makeDirectSurface: @MainActor (@escaping RemoteInputPayloadSender) -> any SessionSurface = {
        DesktopView(frame: .zero, sendInput: $0)
    }
    /// What the alert offering the internet route would open, until the user
    /// answers it or another operation begins.
    private struct InternetOffer {
        let prompt: Failure.ID
        let computer: SavedComputer
        let mode: DesktopMode
        let preferHEVC: Bool
    }
    private var internetOffer: InternetOffer?
    private struct InternetUnavailable: Error {}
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
        screenCache: LastScreenCache? = nil,
        workspace: NotificationCenter? = nil,
        makeSurface: @escaping @MainActor () -> any SessionSurface = { DesktopView(frame: .zero) }
    ) {
        self.client = client
        self.clipboard = clipboard
        self.preferences = preferences
        lastScreens = LastScreens(defaults: preferences, cache: screenCache)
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
        let local = await client.localPairing(id: computer.id)
        guard !Task.isCancelled, statusRequest == request else { return }
        await lastScreens.restore(computer.id, pairing: local?.clientID)
        guard !Task.isCancelled, statusRequest == request else { return }
        pairing[computer.id] = local?.status ?? .unpaired
    }

    /// Only look up credentials for other rows that actually have saved images.
    func restoreSidebar(_ ids: [UUID]) async {
        let request = statusRequest
        for id in await lastScreens.pending(ids) {
            guard !busy, !Task.isCancelled, request == statusRequest else { return }
            let local = await client.localPairing(id: id)
            guard !busy, !Task.isCancelled, request == statusRequest else { return }
            await lastScreens.restore(id, pairing: local?.clientID)
        }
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
            } catch {
                pin = nil
                report("Couldn’t pair with \(computer.name)", error)
            }
            // A cancelled re-pair may still have valid existing credentials.
            let local = await client.localPairing(id: computer.id)
            await lastScreens.restore(computer.id, pairing: local?.clientID)
            pairing[computer.id] = local?.status ?? .unpaired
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
                await lastScreens.forget(computer.id)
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
                view.keepsLastFrame = lastScreens.canCapture(computer.id)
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
                if (error as? StartupFailure)?.invalidatesLastScreen == true {
                    await lastScreens.clear(computer.id)
                }
                if !Task.isCancelled, let prompt = offerInternet(after: error, to: computer, mode: requested,
                                                                 preferHEVC: settings.preferHEVC) {
                    self.failure = prompt
                } else if !Task.isCancelled, let failure = error as? StartupFailure,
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
                        guard let self, try await self.firstPicture(of: id) else { return nil }
                        return try await self.sharingInvitation()
                    }
                }
#endif
            }
        }
    }

#if arch(arm64)
    /// A successful launch can precede video, and a host binds sharing only
    /// to a desktop that is actually running. Waits up to eight seconds.
    private func firstPicture(of id: UUID) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        while attempt == id, phase == .playing, surface?.frameSize == .zero {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(50))
        }
        return attempt == id
    }

    /// Paired through the Daylight handshake, and listed online on this
    /// device's account now. Checked before offering the route and again
    /// before each attempt, since either can change while an alert is open.
    private func reachableOverInternet(_ computer: SavedComputer) -> Bool {
        guard let internet, pairing[computer.id] == .daylight else { return false }
        return internet.lists(computer.id)
    }

    /// Answer the alert that offered the internet route. Only the alert most
    /// recently shown for an idle session can start an attempt.
    func connectOverInternet(_ prompt: Failure.ID) {
        guard !busy, let offer = internetOffer, offer.prompt == prompt else { return }
        let computer = offer.computer
        let sharpening = Double(video[computer].sharpeningPercent) / 100
        let id = begin(.launching, computer)
        overInternet = true
        operation = Task { [self] in
            let desktop: any DirectDesktopSession
            do {
                guard let internet, reachableOverInternet(computer) else { throw InternetUnavailable() }
                desktop = try await internet.open(computer.id, DirectDesktopRequest(offer.mode, preferHEVC: offer.preferHEVC))
                // An attempt cancelled as it opened still returns its desktop.
                guard !Task.isCancelled else {
                    desktop.stop()
                    throw CancellationError()
                }
            } catch {
                if case DirectDesktopFailure.denied = error {
                    await lastScreens.clear(computer.id)
                }
                if !Task.isCancelled { explainInternetFailure(error, offer: offer) }
                finish()
                return
            }

            let view = makeDirectSurface { [weak desktop] payload in desktop?.send(input: payload) ?? false }
            inputAllowed = desktop.inputAllowed
            view.keepsLastFrame = lastScreens.canCapture(computer.id)
            view.macHost = true
            view.sharpening = sharpening
            view.terminalProfile = terminal
            view.onReleaseInput = { [weak self] in
                guard let self, self.attempt == id else { return }
                self.releaseInput()
            }
            control = desktop
            surface = view
            phase = .starting
            do {
                try await play(desktop, on: view, id: id)
            } catch {
                if !Task.isCancelled {
                    let ending = error as? DirectDesktopEnding ?? .mediaFailed
                    if ending == .revoked { await lastScreens.clear(computer.id) }
                    failure = Failure(title: "Stream ended", message: ending.explanation(on: computer.name))
                }
                finish()
                return
            }

            // Interruption can race a successful return. A played desktop needs stop.
            if Task.isCancelled {
                await stopStream()
            } else {
                // Automatic bitrate history stays with the local network, so
                // a slow path elsewhere never lowers the next LAN session.
                phase = .playing
                operation = nil
                captureInput()
                if let sharing = makeSharing() {
                    self.sharing = sharing
                    desktop.share(sharing) { [weak self] in
                        guard let self else { return false }
                        return try await self.firstPicture(of: id)
                    }
                }
            }
        }
    }

    /// The user cancelled the alert that offered the internet route.
    func declineInternet(_ prompt: Failure.ID) {
        if internetOffer?.prompt == prompt { internetOffer = nil }
    }

    private func play(_ desktop: any DirectDesktopSession, on surface: any SessionSurface, id: UUID) async throws {
        let ended: @Sendable (DirectDesktopEnding) -> Void = { [weak self] ending in
            Task { @MainActor in
                guard let self, self.attempt == id, self.phase == .starting || self.phase == .playing,
                      let host = self.host else { return }
                self.failure = Failure(title: "Stream ended", message: ending.explanation(on: host.name))
                // Revocation can arrive while starting or during playback.
                // Stop retaining frames before disconnect can request one.
                if ending == .revoked { self.surface?.keepsLastFrame = false }
                self.disconnect()
                if ending == .revoked { await self.lastScreens.clear(host.id) }
            }
        }
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                continuation.resume(with: Result {
                    try desktop.play(video: { surface.submit($0, codec: $1) }, ended: ended)
                })
            }
        }
    }

    /// Only a failure that can pass, for a host still listed online, offers
    /// to retry. Retrying is always the user's choice.
    private func explainInternetFailure(_ error: Error, offer: InternetOffer) {
        let name = offer.computer.name
        let title = "Couldn’t connect to \(name)"
        let hosting = DirectDesktopEnding.hostStopped.explanation(on: name)
        switch error {
        case DirectDesktopFailure.unreachable where reachableOverInternet(offer.computer):
            let prompt = Failure(title: title, message: DirectDesktopEnding.lost.explanation(on: name),
                                 offer: .retryOverInternet)
            internetOffer = InternetOffer(prompt: prompt.id, computer: offer.computer, mode: offer.mode,
                                          preferHEVC: offer.preferHEVC)
            failure = prompt
        case DirectDesktopFailure.denied:
            failure = Failure(title: title, message: DirectDesktopEnding.revoked.explanation(on: name))
        case DirectDesktopFailure.busy:
            failure = Failure(title: title, message: "Another device is connected. Wait for it to disconnect and try again.")
        case DirectDesktopFailure.unsupported:
            failure = Failure(title: title, message: "Choose a supported stream size, frame rate and bitrate.")
        case DirectDesktopFailure.incompatible:
            failure = Failure(title: title, message: "Update Daylight on both Macs and try again.")
        case DirectDesktopFailure.unreachable, DirectDesktopFailure.unavailable, is InternetUnavailable:
            failure = Failure(title: title, message: hosting)
        default:
            // Pairing and Keychain errors carry their own advice.
            failure = Failure(title: title, message: (error as? LocalizedError)?.errorDescription ?? hosting)
        }
    }
#endif

    /// Offer the internet route only when the local network could not reach
    /// a paired Daylight Mac that this device's account lists online now.
    private func offerInternet(after error: Error, to computer: SavedComputer, mode: DesktopMode,
                               preferHEVC: Bool) -> Failure? {
#if arch(arm64)
        guard let failure = error as? StartupFailure, failure.permitsInternetRetry,
              reachableOverInternet(computer) else { return nil }
        let prompt = Failure(title: "Connect to \(computer.name) over the internet?",
                             message: "\(computer.name) didn’t respond on your local network, but it’s online on your account.",
                             offer: .tryOverInternet)
        internetOffer = InternetOffer(prompt: prompt.id, computer: computer, mode: mode, preferHEVC: preferHEVC)
        return prompt
#else
        return nil
#endif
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

    /// Only a Sunshine desktop uses the SSH clipboard and typed paste. A
    /// Daylight Mac shares through its own channel, locally or over the internet.
    private var sunshineDesktop: Bool { invite == nil && !overInternet }

    func captureInput() {
        guard phase == .playing, inputAllowed, let surface else { return }
        captured = true
        surface.inputEnabled = true
        surface.focus()
        if sunshineDesktop, let host, clipboard?.enabled == false, let saved = clipboardAccounts[host], saved.autoConnect {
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
        guard phase == .playing, sunshineDesktop, let host else { return }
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
        guard sunshineDesktop, let clipboard, phase == .playing, captured, let surface, surface.inputEnabled else { return false }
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
            let frame = surface?.takeLastFrameJPEG()
            operation = Task { await stopStream(frame: frame) }
        case .idle, .stopping, .forgetting:
            break
        }
    }

    private func stopStream(frame: Task<Data?, Never>? = nil) async {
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
        // Encoding overlaps teardown. Keep this attempt active until its one
        // write completes, including when disconnecting to quit the app.
        if let host, let jpeg = await frame?.value {
            await lastScreens.save(jpeg, for: host.id)
        }
        finish()
    }

    private func begin(_ next: Phase, _ computer: SavedComputer) -> UUID {
        let id = UUID()
        statusRequest = nil
        failure = nil
#if arch(arm64)
        // A new operation retires any alert still offering the internet route.
        internetOffer = nil
#endif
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
        overInternet = false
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
