import AppKit
import Combine
import CryptoKit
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

    @Published private(set) var starting = false
    @Published private(set) var run: HostRun?
    @Published private(set) var session: HostActivity.Session?
    @Published private(set) var access = HostAccess()
    @Published private(set) var verifying: HostPairingRequest?
    @Published private(set) var devices = [HostDevice]()
    @Published private(set) var permissions = [Data: HostAccess]()
    @Published private(set) var reviewingBeforeStart = false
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
    let name: String
    let hostname: String
    let sharing: HostSharingModel

    private let host: EmbeddedHost?
    private let configuration: HostConfigurationSource
    private let identity: HostIdentityStore
    private let desktop: DesktopFactory
    private let controls = HostLocalControls()
    private var lifetime: Task<Void, Never>?
    private var revision = 0
    private var blockedAttempt: UUID?

    package convenience init(host: EmbeddedHost?) {
        let computer = SCDynamicStoreCopyComputerName(nil, nil) as String?
        let local = SCDynamicStoreCopyLocalHostName(nil) as String?
        self.init(host: host, configuration: .live, identity: HostIdentityStore(storage: HostKeychainStorage()),
                  name: computer ?? "Daylight Mac", hostname: local.map { "\($0).local" } ?? "") { display, access, gate in
            .display(display, systemAudio: access.audio, remoteInput: access.input, gate: gate)
        }
    }

    init(host: EmbeddedHost?, configuration: HostConfigurationSource, identity: HostIdentityStore,
         name: String, hostname: String, sharing: HostSharingModel? = nil, desktop: @escaping DesktopFactory) {
        self.sharing = sharing ?? HostSharingModel()
        self.host = host
        self.configuration = configuration
        self.identity = identity
        self.desktop = desktop
        self.hostname = hostname
        var label = name.components(separatedBy: .controlCharacters).joined(separator: " ")
        while label.utf8.count > 63 { label.removeLast() }
        label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = label.isEmpty ? "Daylight Mac" : label
    }

    deinit { lifetime?.cancel() }

    package var hosting: Bool { run != nil }
    package var requestingPairing: Bool {
        if case .pair = sheet { return true }
        return false
    }
    package var connected: Bool {
        if case .streaming = session?.phase { return true }
        return false
    }

    var display: HostDisplayChoice? { displays.first { $0.id == displayID } }
    var network: HostNetworkChoice? { networks.first { $0.id == networkID } }
    var address: String { peer.trimmingCharacters(in: .whitespacesAndNewlines) }
    var allowedAddress: String { address.isEmpty ? "Any IP address" : address }
    var sessionAddress: String { session?.address ?? allowedAddress }
    var deviceName: String { selectedDevice?.name ?? "Device" }
    var canStart: Bool {
        !starting && !hosting && !managing && host != nil && display != nil && network?.route(peer: address) != nil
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
        return "\(who) can request pairing on this network.\nAllowed devices can reconnect without asking while hosting is on."
    }

    func observeChoices() async {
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
        if (hosting || starting || reviewingBeforeStart), !choices.contains(where: { $0.id == displayID }) {
            stop()
            issue = "The selected display disconnected. Select a display and start hosting again."
        }
        displays = choices
        if display == nil { displayID = choices.first?.id }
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
        guard canStart, sheet == nil, let host, let display, let route = network?.route(peer: address) else { return }
        issue = nil
        permission = nil
        guard configuration.screenAccess() || configuration.requestScreenAccess() else {
            issue = "Allow Screen Recording in System Settings, then try again."
            permission = .screenRecording
            return
        }
        // The input gate belongs to the hosting run, including every
        // reconnect. Remote events must never operate the local settings.
        guard let gate = controls.begin() else {
            issue = "Couldn’t protect the local controls. Reopen Daylight and try again."
            return
        }
        let policy = HostRuntime.SavedHosting(inputReady: configuration.inputAccess()) { [desktop] access in
            desktop(display.id, access, access.input ? gate : nil)
        }
        starting = true
        lifetime = Task { [weak self, name, identity, advertise] in
            do {
                try Task.checkCancellation()
                let run = try await host.start(name: name, on: route, streaming: true, sharing: true,
                                               advertise: advertise, allowHEVC: true, lanStore: identity,
                                               savedHosting: policy)
                let initial = await run.activity()
                guard !Task.isCancelled else { return }
                guard let initial else { throw CancellationError() }
                self?.run = run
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
                starting = false
                switch error {
                case HostRuntime.SetupRequired.review(let list):
                    loadDevices(list)
                    reviewingBeforeStart = true
                    deviceIssue = nil
                    sheet = .devices
                case HostRuntime.SetupRequired.inputPermission:
                    permission = .accessibility
                    issue = "Allow keyboard and mouse control in System Settings or turn it off in Paired Devices."
                default:
                    issue = Self.startFailure(error)
                }
            }
        }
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
        lifetime?.cancel()
        lifetime = nil
        host?.stop()
        controls.end()
        clearAccess()
        run = nil
        starting = false
        verifying = nil
        sheet = nil
        issue = nil
        permission = nil
        selectedDevice = nil
        devices = []
        permissions = [:]
        blockedAttempt = nil
        reviewingBeforeStart = false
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

    private func canEnableInput(_ access: HostAccess) -> Bool {
        !access.connections || !access.input || configuration.inputAccess() || configuration.requestInputAccess()
    }

    func decide(_ request: HostPairingRequest, pin: String?, access: HostAccess = .all) {
        guard let run, sheet == .pair(request) else { return }
        if let pin {
            guard pin.utf8.count == 4, pin.utf8.allSatisfy({ (48...57).contains($0) }) else { return }
            guard canEnableInput(access) else {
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
        reviewingBeforeStart = false
        deviceIssue = nil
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
            guard access.connections && access.input else { return false }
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
            let shouldStart = reviewingBeforeStart
            cancelDevices()
            if shouldStart { start() }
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
