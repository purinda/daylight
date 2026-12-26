import AppKit
import Combine
import CryptoKit
import DaylightDiscovery
import Network
import SystemConfiguration

struct HostDevice: Identifiable, Equatable {
    let id: Data
    let fingerprint: Data

    init(_ certificate: Data) {
        id = certificate
        fingerprint = Data(SHA256.hash(data: certificate))
    }

    // A GameStream client does not provide an authenticated display name.
    // Always bind the decision to the complete certificate, never this label.
    static func name(for fingerprint: Data) -> String {
        "Device " + fingerprint.prefix(4).map { String(format: "%02X", $0) }.joined()
    }
    var name: String { Self.name(for: fingerprint) }
}

enum HostPanelSheet: Identifiable, Equatable {
    case devices
    case pair(HostPairingRequest)
    case details(UUID)

    var id: String {
        switch self {
        case .devices: "devices"
        case .pair(let request): request.id.uuidString
        case .details(let session): session.uuidString
        }
    }
}

/// The app owns this model, so switching sidebar items never drops an active
/// stream. Only the operator can start a run, pair a peer or edit access.
@MainActor
package final class HostPanelModel: ObservableObject {
    typealias DesktopFactory = @Sendable (CGDirectDisplayID, HostAccess, HostInputGate?) -> HostDesktop
    private enum StartMode { case normal, withoutControl }

    @Published private(set) var starting = false
    @Published private(set) var run: HostRun?
    @Published private(set) var session: HostActivity.Session?
    @Published private(set) var access = HostAccess()
    private(set) var newDeviceAccess = HostAccess.all
    @Published private(set) var verifying: HostPairingRequest?
    @Published private(set) var devices = [HostDevice]()
    @Published private(set) var permissions = [Data: HostAccess]()
    @Published private var startAfterReview: StartMode?
    var reviewingBeforeStart: Bool { startAfterReview != nil }
    @Published private(set) var managing = false
    @Published private(set) var issue: String?
    @Published private(set) var deviceIssue: String?
    @Published private(set) var permission: HostPermission?
    @Published private(set) var displays = [HostDisplayChoice]()
    @Published private(set) var networks = [HostNetworkChoice]()
    @Published private(set) var discovering = true
    @Published var displayID: CGDirectDisplayID?
    // A network change must never silently broaden an explicit restriction.
    @Published var networkID: String?
    @Published var peer = "" {
        didSet { if !hosting && permission == nil { issue = nil } }
    }
    @Published var advertise = false
    @Published private(set) var selectedDevice: HostDevice?
    @Published var sheet: HostPanelSheet?
    /// Paired devices on the account can also connect over the internet: a
    /// directory relays their requests and this Mac's answers.
    @Published private(set) var internetConnections = false
    let name: String
    let hostname: String
    let sharing: HostSharingModel

    private let host: EmbeddedHost?
    private let configuration: HostConfigurationSource
    private let previewEnabled: Bool
    #if DAYLIGHT_REFERENCE_STREAM
    private var referenceOnly = false
    #endif
    private var runDisplays: HostDisplays?
    private var displayChanges: AnyCancellable?
    @Published private var activeDisplay: HostDisplayChoice?
    private let identity: HostIdentityStore
    private let desktop: DesktopFactory
    private let internet: HostInternetSource
    private let controls = HostLocalControls()
    private let presence = AccountPresence()
    private var directory: AccountDiscovery?
    private var stun: StunServer?
    /// Answers the current run's internet requests while both are configured.
    private var answering: DirectWakeService?
    private var lifetime: Task<Void, Never>?
    private var revision = 0
    private var blockedAttempt: UUID?

    package convenience init(host: EmbeddedHost?) {
        let computer = SCDynamicStoreCopyComputerName(nil, nil) as String?
        let local = SCDynamicStoreCopyLocalHostName(nil) as String?
        #if DAYLIGHT_REFERENCE_STREAM
        var configuration = HostConfigurationSource.live
        configuration.displays = { [HostDisplayChoice(id: 0, title: "Reference stream")] }
        self.init(host: host, configuration: configuration, identity: HostIdentityStore(storage: HostKeychainStorage()),
                  name: computer ?? "Daylight Mac", hostname: local.map { "\($0).local" } ?? "") { _, _, _ in
            // A real desktop factory is never available, even on an error.
            HostDesktop { _, _, _, _ in throw HostRuntime.Failure.invalidConfiguration }
        }
        referenceOnly = true
        #else
        self.init(host: host, configuration: .live, identity: HostIdentityStore(storage: HostKeychainStorage()),
                  name: computer ?? "Daylight Mac", hostname: local.map { "\($0).local" } ?? "",
                  previewEnabled: true) { display, access, gate in
            .display(display, systemAudio: access.audio, remoteInput: access.input, gate: gate)
        }
        #endif
    }

    init(host: EmbeddedHost?, configuration: HostConfigurationSource, identity: HostIdentityStore,
         name: String, hostname: String, sharing: HostSharingModel? = nil, internet: HostInternetSource = .live,
         previewEnabled: Bool = false, desktop: @escaping DesktopFactory) {
        self.previewEnabled = previewEnabled
        self.sharing = sharing ?? HostSharingModel()
        self.host = host
        self.configuration = configuration
        self.identity = identity
        self.internet = internet
        self.desktop = desktop
        self.hostname = hostname
        var label = name.components(separatedBy: .controlCharacters).joined(separator: " ")
        while label.utf8.count > 63 { label.removeLast() }
        label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = label.isEmpty ? "Daylight Mac" : label
    }

    deinit { lifetime?.cancel() }

    package var hosting: Bool { run != nil }
    package var hostedID: UUID? { run?.id }

    /// A directory lists this Mac on the account while hosting. With a STUN
    /// server as well, paired devices can also connect over the internet.
    /// A change replaces the listing and the answering of requests, so no
    /// request is served with credentials or a server no longer in use.
    package func configureDirectory(_ directory: AccountDiscovery?, stun: StunServer? = nil) {
        let relisting = directory !== self.directory
        guard relisting || stun != self.stun else { return }
        self.directory = directory
        self.stun = stun
        internetConnections = directory != nil && stun != nil
        if relisting { presence.update(directory: directory, id: run?.id, name: name) }
        answerInternet()
    }

    /// Takes this Mac off the account: no listing and no internet requests.
    /// Used independently of stopping the embedded host during termination.
    package func withdrawPresence() {
        presence.stop()
        answering?.stop()
        answering = nil
    }

    /// Answers the current run's requests while internet connections are
    /// configured. The run also stops it whenever hosting stops, even on
    /// sleep before this model notices.
    private func answerInternet() {
        answering?.stop()
        answering = nil
        guard let run, let directory, let stun else { return }
        answering = internet.answer(run, directory, stun)
    }

    package var requestingPairing: Bool {
        if case .pair = sheet { return true }
        return false
    }
    package var connected: Bool {
        if case .streaming = session?.phase { return true }
        return false
    }

    // With no displays the section explains why hosting is unavailable.
    // A single display is selected automatically, without a capture preflight.
    var showsDisplaySection: Bool { displays.count != 1 }
    var canPreviewDisplays: Bool {
        displays.count > 1 && !starting && !hosting && previewEnabled && configuration.screenAccess()
    }
    var sharedDisplay: HostDisplayChoice? { connected ? activeDisplay ?? display : display }
    var display: HostDisplayChoice? { displays.first { $0.id == displayID } }
    var network: HostNetworkChoice? { networks.first { $0.id == networkID } }
    var address: String { peer.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Once devices can also connect over the internet, the allowed address
    /// limits only the local network, and its label says so.
    var allowedAddressTitle: String { internetConnections ? "Allowed Local IP" : "Allowed Device IP" }
    var allowedAddress: String { address.isEmpty ? "Any IP address" : address }
    /// The connected device reached this Mac over the internet.
    var connectedOverInternet: Bool { session?.overInternet == true }
    /// Where the connected device is: its local address, or a direct internet
    /// connection, which has no address worth showing.
    var sessionAddress: String {
        connectedOverInternet ? "Direct internet connection" : (session?.address ?? allowedAddress)
    }
    var deviceName: String { selectedDevice?.name ?? "Device" }
    var canStart: Bool {
        !starting && !hosting && !managing && host != nil && display != nil && network?.route(peer: address) != nil
    }
    var canStartWithoutControl: Bool {
        !hosting && sheet == nil && permission == .accessibility && !permissions.values.contains(where: \.requiresInput)
    }

    var setupHint: String {
        if host == nil { return "Hosting is unavailable. Reopen Daylight and try again." }
        if discovering { return "Looking for networks…" }
        if display == nil { return "Connect a display to this Mac." }
        if network == nil { return "Join a private Wi-Fi or Ethernet network to start hosting." }
        guard network?.route(peer: address) != nil else {
            return "Enter one IPv4 address for another device or leave blank for any IP."
        }
        let who = address.isEmpty ? "Any IP" : "Only \(address)"
        if internetConnections {
            return "\(who) can pair or connect locally. "
                + "Allowed devices on your account can connect over the internet from any IP address."
        }
        return "\(who) can request pairing on this network.\nAllowed devices can reconnect without asking while hosting is on."
    }

    /// Who can connect while hosting without another approval.
    var savedAccessHint: String {
        if devices.isEmpty { return "No paired devices. You’ll be asked to enter a PIN when the device requests pairing." }
        let allowed = devices.filter { permissions[$0.id]?.connections == true }
        if allowed.isEmpty {
            return internetConnections ? "No paired device has permission to connect." :
                "No paired devices currently meet both access requirements."
        }
        let who = allowed.count <= 2 ? allowed.map(\.name).joined(separator: " and ") : "\(allowed.count) devices"
        // The pairing identifies a device over the internet, whatever its address.
        if internetConnections { return "\(who) can connect over the internet from any IP address." }
        // IP filtering applies to each connection. A saved device can move
        // between addresses, so avoid showing a guessed address by its name.
        if !address.isEmpty {
            return "Allowed devices can connect from \(address) without another approval while hosting is on."
        }
        return "\(who) can connect without another approval while hosting is on."
    }

    func observeChoices() async {
        checkSettings()
        refreshDisplays()
        for await choices in configuration.networks() {
            guard !Task.isCancelled else { return }
            discovering = false
            let lost = (hosting || starting || reviewingBeforeStart) && !choices.contains(where: { $0.id == networkID })
            if lost { stop() }
            networks = choices
            if network == nil { networkID = choices.first?.id }
            if lost { issue = "Network disconnected. Check the connection and start hosting again." }
        }
    }

    func refreshDisplays() {
        let choices = configuration.displays()
        let stillPresent = runDisplays?.retain(choices) ?? choices.contains { $0.id == displayID }
        if (hosting || starting || reviewingBeforeStart), !stillPresent {
            stop()
            issue = choices.count > 1
                ? "The selected display disconnected. Select a display and start hosting again."
                : "The selected display disconnected."
        }
        displays = choices
        if display == nil { displayID = runDisplays?.first.display.id ?? choices.first?.id }
    }

    func checkSettings() {
        if permission == .screenRecording && configuration.screenAccess() ||
            permission == .accessibility && configuration.inputAccess() {
            permission = nil
            issue = nil
            deviceIssue = nil
        }
    }

    func openSettings() {
        guard let permission else { return }
        if !configuration.openSettings(permission) {
            issue = "Open Privacy & Security in System Settings to review Daylight’s access."
        }
    }

    func start() {
        start(.normal)
    }

    func startWithoutControl() {
        guard canStartWithoutControl else { return }
        start(.withoutControl)
    }

    private func start(_ mode: StartMode) {
        guard canStart, sheet == nil, let host, let display, let route = network?.route(peer: address) else { return }
        issue = nil
        permission = nil
        #if DAYLIGHT_REFERENCE_STREAM
        if referenceOnly {
            // No capture or accessibility preflight, previews, input gate,
            // physical screen list, switch observer or sharing listener.
            listen(host, mode: mode, route: route, policy: .referenceHost(), sharing: false)
            return
        }
        #endif
        guard configuration.screenAccess() || configuration.requestScreenAccess() else {
            issue = "Allow Screen Recording in System Settings, then try again."
            permission = .screenRecording
            return
        }
        if mode == .normal && !configuration.inputAccess() && !configuration.requestInputAccess() {
            reviewInputRequirement()
            return
        }
        // The input gate belongs to the hosting run, including every
        // reconnect. Remote events must never operate the local settings.
        guard let gate = controls.begin() else {
            issue = "Couldn’t protect the local controls. Reopen Daylight and try again."
            return
        }
        // Every run can serve an internet desktop, so configuring the account
        // later needs no restart. Only answered requests ever reach it.
        let screens = HostDisplays(choices: displays, first: display)
        runDisplays = screens
        // The hosting session outlives the sidebar view.
        displayChanges = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshDisplays() }
        let policy = HostRuntime.SavedHosting(inputReady: mode == .normal,
                                              directMedia: internet.media) { [desktop] access in
            screens.desktop { desktop($0, access, access.input ? gate : nil) }
        }
        listen(host, mode: mode, route: route, policy: policy, sharing: true)
    }

    private func listen(_ host: EmbeddedHost, mode: StartMode, route: HostRoute,
                        policy: HostRuntime.SavedHosting, sharing: Bool) {
        starting = true
        lifetime = Task { [weak self, name, identity, advertise] in
            do {
                try Task.checkCancellation()
                let run = try await host.start(name: name, on: route, streaming: true, sharing: sharing,
                                               advertise: advertise, allowHEVC: true, lanStore: identity,
                                               savedHosting: policy)
                let initial = await run.activity()
                guard !Task.isCancelled else { return }
                guard let initial else { throw CancellationError() }
                self?.newDeviceAccess.input = policy.inputReady
                self?.run = run
                self?.presence.update(directory: self?.directory, id: run.id, name: name)
                self?.answerInternet()
                self?.starting = false
                self?.apply(initial)
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(250))
                    guard let revision = self?.revision, self?.managing == false else { continue }
                    let status = await run.activity()
                    guard !Task.isCancelled else { return }
                    if self?.revision == revision && self?.managing == false {
                        guard let status else {
                            self?.stop()
                            self?.issue = "Hosting stopped. Check the display and network, then start hosting again."
                            return
                        }
                        self?.apply(status)
                    }
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                controls.end()
                runDisplays = nil
                displayChanges = nil
                starting = false
                switch error {
                case HostRuntime.SetupRequired.review(let list):
                    loadDevices(list)
                    startAfterReview = mode
                    deviceIssue = nil
                    sheet = .devices
                case HostRuntime.SetupRequired.inputPermission(let list):
                    showInputRequirement(list)
                default:
                    issue = Self.startFailure(error)
                }
            }
        }
    }

    // Read saved grants without creating an identity or opening a listener.
    // The runtime checks them again when the operator starts without control.
    private func reviewInputRequirement() {
        starting = true
        lifetime = Task { [weak self, identity] in
            let result = await Task.detached { try identity.accessList() }.result
            guard let self, !Task.isCancelled else { return }
            starting = false
            guard !configuration.inputAccess() else { return }
            switch result {
            case .success(let list): showInputRequirement(list)
            case .failure: issue = "Couldn’t read paired devices. Check Daylight’s Keychain access."
            }
        }
    }

    private func showInputRequirement(_ list: HostAccessList) {
        loadDevices(list)
        permission = .accessibility
        issue = canStartWithoutControl
            ? "Allow keyboard and mouse control in System Settings."
            : "Allow keyboard and mouse control in System Settings or turn it off in Paired Devices."
    }

    private static func startFailure(_ error: Error) -> String {
        switch error {
        case is HostIdentityError:
            "Couldn’t access the host identity. Check Daylight’s Keychain access and try again."
        case is HostDiscovery.Failure:
            "Couldn’t advertise this Mac. Check Local Network access or turn off discovery."
        case NWError.posix(.EADDRINUSE):
            "Port 47989 is in use. Stop the other streaming host and try again."
        case is CancellationError:
            "Hosting stopped. Start hosting again when this Mac is awake."
        default:
            "Couldn’t start hosting. Check Local Network access, the selected network and port 47989."
        }
    }

    package func stop() {
        withdrawPresence()
        lifetime?.cancel()
        lifetime = nil
        host?.stop()
        runDisplays = nil
        activeDisplay = nil
        displayChanges = nil
        controls.end()
        clearAccess()
        run = nil
        newDeviceAccess = .all
        starting = false
        verifying = nil
        sheet = nil
        issue = nil
        permission = nil
        selectedDevice = nil
        devices = []
        permissions = [:]
        blockedAttempt = nil
        startAfterReview = nil
        deviceIssue = nil
        revision += 1
    }

    private func clearAccess() {
        sharing.detach()
        session = nil
        access = HostAccess()
        if case .details = sheet { sheet = nil }
    }

    func loadDevices(_ list: HostAccessList) {
        if permissions != list.permissions { permissions = list.permissions }
        guard devices.map(\.id) != list.certificates else { return }
        devices = list.certificates.map(HostDevice.init)
        if selectedDevice.map(devices.contains) != true {
            selectedDevice = devices.count == 1 ? devices.first : nil
        }
    }

    private func apply(_ status: HostActivity) {
        let active = runDisplays?.active.display
        if activeDisplay != active { activeDisplay = active }
        loadDevices(status.devices)
        if blockedAttempt != status.blockedAttempt {
            blockedAttempt = status.blockedAttempt
            if blockedAttempt != nil && status.session == nil {
                issue = "Connection blocked. Check this device’s access in Paired Devices."
            }
        }
        if let request = verifying, status.verifying != request.id {
            verifying = nil
            if status.pairedRequest == request.id,
               let device = devices.first(where: { $0.fingerprint == request.fingerprint }) {
                selectedDevice = device
                issue = nil
            } else {
                issue = "Couldn’t verify the device. Check the PIN and request pairing again."
            }
        }
        if case .pair(let shown) = sheet, status.request?.id != shown.id {
            sheet = nil
            // Returning from Settings must not clear the expired PIN message.
            permission = nil
            issue = "Pairing expired or was cancelled. Request a new PIN on the other device."
        }
        if let incoming = status.request, sheet == nil, !managing {
            if status.session == nil {
                issue = nil
                sheet = .pair(incoming)
            } else {
                // Do not let a controller interrupt a session with PIN prompts.
                try? run?.decidePairing(incoming.id, nil)
            }
        }

        if let current = status.session {
            if session?.id != current.id {
                clearAccess()
                access = permissions[current.peer] ?? HostAccess()
                #if DAYLIGHT_REFERENCE_STREAM
                // Only the active session changes. Leave saved grants alone.
                if referenceOnly { access = HostAccess(connections: access.connections) }
                #endif
                selectedDevice = devices.first { $0.id == current.peer }
                issue = nil
            }
            if session != current { session = current }
            sharing.attach(status.sharing)
        } else if let session {
            issue = session.phase == .starting ? "Couldn’t start the stream. Check Screen Recording and reconnect." : nil
            clearAccess()
        }
    }

    private static let inputHint =
        "Allow keyboard and mouse control in System Settings or turn it off to continue."

    func decide(_ request: HostPairingRequest, pin: String?, access choices: HostAccess? = nil) {
        guard let run, sheet == .pair(request) else { return }
        var access = choices ?? newDeviceAccess
        if !newDeviceAccess.input { access.input = false }
        if let pin {
            guard pin.utf8.count == 4, pin.utf8.allSatisfy({ (48...57).contains($0) }) else { return }
            // Access can be revoked mid-run. Never trigger a system prompt
            // while the other device is waiting for PIN verification.
            if access.requiresInput && !configuration.inputAccess() {
                permission = .accessibility
                issue = Self.inputHint
                return
            }
        }
        revision += 1
        sheet = nil
        permission = nil
        issue = nil
        do {
            try run.decidePairing(request.id, pin, access: access)
            if pin == nil { issue = "Pairing declined. No device was added." }
            else { verifying = request }
        } catch {
            issue = "Pairing expired. Request a new PIN on the other device."
        }
    }

    func endSession(_ id: UUID) {
        guard session?.id == id else { return }
        revision += 1
        run?.endSession(id)
        clearAccess()
        issue = nil
    }

    func stopSharing(_ id: UUID) {
        guard session?.id == id else { return }
        revision += 1
        run?.stopSharing(id)
        sharing.detach()
        access.sharing = []
    }

    func showDevices() async {
        guard !starting, !managing, sheet == nil, verifying == nil else { return }
        deviceIssue = nil
        sheet = .devices
        if !hosting { await manageDevices() }
    }

    func cancelDevices() {
        guard !managing, sheet == .devices else { return }
        startAfterReview = nil
        deviceIssue = nil
        if !hosting && permission != nil { issue = nil }
        permission = nil
        sheet = nil
    }

    func saveDevices(_ changes: [Data: HostAccess]) async {
        guard !managing, !starting, sheet == .devices else { return }
        let expected = HostAccessList(certificates: devices.map(\.id), permissions: permissions)
        guard Set(changes.keys) == Set(expected.certificates), changes.values.allSatisfy(\.isValid) else {
            deviceIssue = "Paired devices changed. Close this window and review them again."
            return
        }
        // Revoking one device must work even if an unrelated client has
        // input enabled and macOS has since withdrawn that permission.
        let enablesInput = changes.contains { id, access in
            guard access.requiresInput else { return false }
            let previous = permissions[id]
            return reviewingBeforeStart || previous?.connections != true || previous?.input != true
        }
        if enablesInput && !configuration.inputAccess() && !configuration.requestInputAccess() {
            permission = .accessibility
            deviceIssue = Self.inputHint
            return
        }
        managing = true
        deviceIssue = nil
        let operation = revision
        do {
            let list = try await Task.detached { [run, identity] in
                if let run { return try run.updateAccess(changes, expected) }
                return try identity.updateAccess(changes, expected: expected)
            }.value
            managing = false
            guard revision == operation else { return }
            revision += 1
            if let peer = session?.peer, permissions[peer] != list.permissions[peer] { clearAccess() }
            loadDevices(list)
            issue = nil
            let mode = startAfterReview
            cancelDevices()
            if let mode { start(enablesInput ? .normal : mode) }
        } catch {
            managing = false
            guard revision == operation else { return }
            deviceFailure("Couldn’t save access. Check Keychain access and review Paired Devices before starting again.")
        }
    }

    func manageDevices(removing peer: HostDevice? = nil) async {
        guard !managing, !starting, sheet == .devices else { return }
        managing = true
        deviceIssue = nil
        let operation = revision
        do {
            let list = try await Task.detached { [run, identity] in
                if let run {
                    if let peer { try run.revoke(peer.id) }
                    guard let status = await run.activity() else { throw CancellationError() }
                    return status.devices
                }
                return try identity.accessList(removing: peer?.id)
            }.value
            managing = false
            guard revision == operation else { return }
            revision += 1
            if let peer, session?.peer == peer.id { clearAccess() }
            loadDevices(list)
            if peer != nil { cancelDevices() }
        } catch {
            managing = false
            guard revision == operation else { return }
            deviceFailure(peer == nil ? "Couldn’t read paired devices. Check Daylight’s Keychain access." :
                "Couldn’t save the change. Check Keychain access and forget the device again before quitting.")
        }
    }

    private func deviceFailure(_ message: String) {
        if hosting { stop() }
        if sheet == .devices { deviceIssue = message }
        else { issue = message }
    }
}
