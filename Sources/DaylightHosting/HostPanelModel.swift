import AppKit
import Combine
import CryptoKit
import Network
import SystemConfiguration

struct HostAccess: Equatable {
    var input = false
    var audio = false
    var sharing: SharingPermissions = []
}

struct HostDevice: Identifiable, Equatable {
    let id: Data
    let fingerprint: Data

    init(_ certificate: Data) {
        id = certificate
        fingerprint = Data(SHA256.hash(data: certificate))
    }

    // A GameStream client does not provide an authenticated display name.
    // Always bind the decision to the complete certificate, never this label.
    var name: String { "Device " + fingerprint.prefix(4).map { String(format: "%02X", $0) }.joined() }
}

enum HostPanelSheet: Identifiable, Equatable {
    case devices
    case pair(HostPairingRequest)
    case access(HostDevice)
    case details(UUID)

    var id: String {
        switch self {
        case .devices: "devices"
        case .pair(let request): request.id.uuidString
        case .access(let device): device.fingerprint.base64EncodedString()
        case .details(let session): session.uuidString
        }
    }
}

/// The app owns this model, so switching sidebar items never drops an active
/// stream. Only the operator can start a run, pair a peer or grant a launch.
@MainActor
package final class HostPanelModel: ObservableObject {
    typealias DesktopFactory = (CGDirectDisplayID, HostAccess, HostInputGate?) -> HostDesktop

    @Published private(set) var starting = false
    @Published private(set) var run: HostRun?
    @Published private(set) var session: HostActivity.Session?
    @Published private(set) var access = HostAccess()
    @Published private(set) var verifying: HostPairingRequest?
    @Published private(set) var devices = [HostDevice]()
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
    @Published var selectedDevice: HostDevice?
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
    @Published private(set) var authorizing = false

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
        return "\(who) can request pairing on this network.\nEnter a PIN to pair. Approve each session separately."
    }

    func observeChoices() async {
        refreshDisplays()
        for await choices in configuration.networks() {
            guard !Task.isCancelled else { return }
            discovering = false
            let lost = (hosting || starting) && !choices.contains(where: { $0.id == networkID })
            if lost { stop() }
            networks = choices
            if network == nil { networkID = choices.first?.id }
            if lost { issue = "Network disconnected. Check the connection and start hosting again." }
        }
    }

    func refreshDisplays() {
        let choices = configuration.displays()
        if (hosting || starting), !choices.contains(where: { $0.id == displayID }) {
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
        }
    }

    func openSettings() {
        guard let permission else { return }
        if !configuration.openSettings(permission) {
            issue = "Open Privacy & Security in System Settings to review Daylight’s access."
        }
    }

    func start() {
        guard canStart, let host, let route = network?.route(peer: address) else { return }
        issue = nil
        permission = nil
        guard configuration.screenAccess() || configuration.requestScreenAccess() else {
            issue = "Allow Screen Recording in System Settings, then try again."
            permission = .screenRecording
            return
        }
        starting = true
        lifetime = Task { [weak self, name, identity, advertise] in
            do {
                try Task.checkCancellation()
                let run = try await host.start(name: name, on: route, streaming: true, sharing: true,
                                               advertise: advertise, allowHEVC: true, lanStore: identity)
                guard !Task.isCancelled else { return }
                self?.run = run
                self?.starting = false
                while !Task.isCancelled, let revision = self?.revision {
                    let status = await run.activity()
                    guard !Task.isCancelled else { return }
                    if self?.revision == revision {
                        guard let status else {
                            self?.stop()
                            self?.issue = "Hosting stopped. Check the display and network, then start hosting again."
                            return
                        }
                        self?.apply(status)
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.starting = false
                self?.issue = Self.startFailure(error)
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
        clearAccess()
        run = nil
        starting = false
        verifying = nil
        sheet = nil
        issue = nil
        permission = nil
        selectedDevice = nil
        devices = []
        revision += 1
    }

    private func clearAccess() {
        controls.end()
        sharing.detach()
        session = nil
        authorizing = false
        access = HostAccess()
        if case .details = sheet { sheet = nil }
    }

    private func updateDevices(_ certificates: [Data]) {
        guard devices.map(\.id) != certificates else { return }
        devices = certificates.map(HostDevice.init)
        if selectedDevice.map(devices.contains) != true {
            selectedDevice = devices.count == 1 ? devices.first : nil
        }
    }

    private func apply(_ status: HostActivity) {
        updateDevices(status.certificates)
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
            authorizing = false
            if session != current { session = current }
            sharing.attach(status.sharing)
        } else if session != nil || authorizing {
            switch session?.phase {
            case .approved: issue = "Approval expired or the launch failed. Allow a new session to try again."
            case .starting, nil: issue = "Couldn’t start the stream. Check Screen Recording and allow a new session."
            case .streaming: issue = nil
            }
            clearAccess()
        }
    }

    func decide(_ request: HostPairingRequest, pin: String?) {
        guard let run, sheet == .pair(request) else { return }
        if let pin, !(pin.utf8.count == 4 && pin.utf8.allSatisfy({ (48...57).contains($0) })) { return }
        revision += 1
        sheet = nil
        do {
            try run.decidePairing(request.id, pin)
            if pin == nil { issue = "Pairing declined. No device was added." }
            else { verifying = request }
        } catch {
            issue = "Pairing expired. Request a new PIN on the other device."
        }
    }

    func beginApproval() {
        guard hosting, session == nil, !authorizing, verifying == nil, sheet == nil,
              let device = selectedDevice, devices.contains(device) else { return }
        permission = nil
        issue = nil
        sheet = .access(device)
    }

    func allow(_ device: HostDevice, access requested: HostAccess) {
        guard let run, sheet == .access(device), device == selectedDevice, devices.contains(device),
              session == nil, !authorizing, let display else { return }
        permission = nil
        issue = nil
        guard configuration.screenAccess() else {
            sheet = nil
            stop()
            permission = .screenRecording
            issue = "Allow Screen Recording in System Settings, then start hosting again."
            return
        }
        if requested.input && !configuration.inputAccess() && !configuration.requestInputAccess() {
            permission = .accessibility
            issue = "macOS hasn’t allowed keyboard and mouse control. Review Privacy & Security or turn off keyboard and mouse to continue."
            return
        }
        let gate = requested.input ? controls.begin() : nil
        guard !requested.input || gate != nil else {
            issue = "Keyboard and mouse control is unavailable. Turn it off to continue."
            return
        }
        revision += 1
        do {
            try run.authorize(device.id, desktop(display.id, requested, gate), requested.sharing)
            access = requested
            authorizing = true
            sheet = nil
        } catch {
            controls.end()
            issue = "Couldn’t allow this session. Check the paired device and try again."
        }
    }

    func cancelAccess() {
        if case .access = sheet {
            sheet = nil
            permission = nil
            issue = nil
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
        guard !starting, !managing, sheet == nil else { return }
        deviceIssue = nil
        sheet = .devices
        if !hosting { await manageDevices() }
    }

    func manageDevices(removing peer: HostDevice? = nil) async {
        guard !managing, !starting, sheet == .devices else { return }
        managing = true
        defer { managing = false }
        deviceIssue = nil
        let operation = revision
        do {
            let certificates = try await Task.detached { [run, identity] in
                if let run {
                    if let peer { try run.revoke(peer.id) }
                    return run.pairedCertificates()
                }
                return try identity.devices(removing: peer?.id)
            }.value
            guard revision == operation else { return }
            revision += 1
            if let peer, session?.peer == peer.id { clearAccess() }
            updateDevices(certificates)
        } catch {
            let message = peer == nil ? "Couldn’t read paired devices. Check Daylight’s Keychain access." :
                "Couldn’t save the change. Check Keychain access and forget the device again before quitting."
            if hosting { stop() }
            if sheet == .devices { deviceIssue = message }
            else { issue = message }
        }
    }
}
