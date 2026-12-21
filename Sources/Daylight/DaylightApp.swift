import AppKit
import DaylightClipboard
import DaylightDesktop
import DaylightDiscovery
#if arch(arm64)
import DaylightHosting
#endif
import DaylightPairing
import SwiftUI

@MainActor
final class DaylightDelegate: NSObject, NSApplicationDelegate {
    let session: SessionModel
    private let client: SunshineSessionClient
    private(set) var directory: AccountDiscovery?
    /// The hosts on this device's account, refreshed while the picker shows them.
    let accountHosts = AccountHostList()
    #if arch(arm64)
    private(set) var account: MacAccount?
    private var localID: UUID?
    let coordinator: DirectEndpoint?
    let host = EmbeddedHost(workspace: NSWorkspace.shared.notificationCenter)
    lazy var hosting: HostPanelModel = {
        let model = HostPanelModel(host: host)
        model.configureDirectory(directory, coordinator: coordinator)
        return model
    }()
    #endif

    override convenience init() {
        self.init(info: Bundle.main.infoDictionary ?? [:])
    }

    init(info: [String: Any]) {
        // Connect and the internet route share one pairing client, so
        // forgetting or pairing again also ends a direct attempt.
        client = SunshineSessionClient()
        session = SessionModel(client: client, clipboard: SharedClipboard(), preferences: .standard,
                               workspace: NSWorkspace.shared.notificationCenter)
        let environment = ProcessInfo.processInfo.environment
        #if arch(arm64)
        let endpoints = AccountEndpoints(info: info)
        directory = endpoints == nil ? Self.developmentDirectory(in: environment) : nil
        coordinator = endpoints?.rendezvous ?? (directory == nil ? nil : Self.developmentCoordinator(in: environment))
        #else
        directory = Self.developmentDirectory(in: environment)
        #endif
        super.init()
        #if arch(arm64)
        if let endpoints, let service = try? AppleAccount(origin: endpoints.origin) {
            configureAccount(service, origin: endpoints.origin)
        }
        updateRoute()
        #endif
    }

    #if arch(arm64)
    func configureAccount(_ service: any MacAccountService, origin: URL) {
        account = MacAccount(service: service, origin: origin) { [weak self] discovery in
            guard let self else { return }
            directory = discovery
            refreshHosts(ownID: hosting.hostedID)
            hosting.configureDirectory(discovery, coordinator: coordinator)
            updateRoute()
        }
    }

    func refreshHosts(ownID: UUID?) {
        // Keep filtering this Mac during a pending withdrawal.
        if let ownID { localID = ownID }
        accountHosts.configure(discovery: directory, ownID: localID)
    }

    private func updateRoute() {
        guard let directory, let coordinator else {
            session.internet = nil
            return
        }
        session.internet = AccountInternetRoute(
            hosts: accountHosts,
            desktops: DirectDesktopConnector(client: client, directory: directory, coordinator: coordinator)
        )
    }
    #endif

    private static func developmentDirectory(in environment: [String: String]) -> AccountDiscovery? {
        #if DEBUG
        guard let url = environment["DAYLIGHT_DISCOVERY_URL"].flatMap(URL.init(string:)),
              let token = environment["DAYLIGHT_DEVICE_TOKEN"] else { return nil }
        return try? AccountDiscovery(baseURL: url, token: token)
        #else
        return nil
        #endif
    }

    #if arch(arm64)
    private static func developmentCoordinator(in environment: [String: String]) -> DirectEndpoint? {
        #if DEBUG
        return DirectEndpoint.configured(in: environment)
        #else
        return nil
        #endif
    }
    #endif

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        prepareToTerminate { sender.reply(toApplicationShouldTerminate: true) }
    }

    func prepareToTerminate(reply: @escaping @MainActor () -> Void) -> NSApplication.TerminateReply {
        #if arch(arm64)
        if directory != nil { hosting.withdrawPresence() }
        let hostCleanup = host?.stopForTermination()
        #else
        let hostCleanup: Task<Void, Never>? = nil
        #endif
        guard session.busy || hostCleanup != nil else { return .terminateNow }
        if session.busy { session.disconnect() }
        Task {
            await session.operation?.value
            await hostCleanup?.value
            reply()
        }
        return .terminateLater
    }
}

@main
@MainActor
struct DaylightApp: App {
    @NSApplicationDelegateAdaptor(DaylightDelegate.self) private var delegate
    @StateObject private var library = ComputerLibrary()
    @State private var adding = false

    var body: some Scene {
        Window("Daylight", id: "computers") {
            DaylightWindow(library: library, session: delegate.session, accountHosts: delegate.accountHosts,
                           adding: $adding, delegate: delegate)
                #if arch(arm64)
                .environmentObject(delegate.hosting)
                .onAppear { delegate.account?.restore() }
                .onDisappear { delegate.hosting.stop() }
                #endif
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 944, height: 650)
        .windowResizability(.contentMinSize)
        .commands {
            ComputerCommands(library: library, session: delegate.session, adding: $adding)
        }
        Settings {
            ClipboardSettings(library: library, session: delegate.session)
        }
    }
}

@MainActor
private struct ComputerCommands: Commands {
    @ObservedObject var library: ComputerLibrary
    @ObservedObject var session: SessionModel
    @Binding var adding: Bool

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Add Computer…") { adding = true }
                .keyboardShortcut("n")
                .disabled(adding || session.busy || library.loadError != nil)
        }
        CommandMenu("Session") {
            Button("Release Input") { session.releaseInput() }
                .keyboardShortcut(.escape, modifiers: [.control, .option])
                .disabled(!session.captured)
            Button("Disconnect") { session.disconnect() }
                .disabled(session.phase != .playing)
        }
    }
}

@MainActor
private struct DaylightWindow: View {
    @ObservedObject var library: ComputerLibrary
    @ObservedObject var session: SessionModel
    /// Shared with the internet route, which offers itself only for a host
    /// this list shows online. It refreshes only while the picker is visible.
    @ObservedObject var accountHosts: AccountHostList
    @Binding var adding: Bool
    let delegate: DaylightDelegate
    #if arch(arm64)
    @EnvironmentObject private var hosting: HostPanelModel
    #endif
    @StateObject private var sizing = StreamSizing()

    private var picker: ComputerPicker {
        #if arch(arm64)
        ComputerPicker(library: library, session: session, adding: $adding, accountHosts: accountHosts,
                       account: delegate.account)
        #else
        ComputerPicker(library: library, session: session, adding: $adding, accountHosts: accountHosts)
        #endif
    }

    var body: some View {
        ZStack {
            if let desktop = session.surface as? DesktopView, let host = session.host {
                SessionView(session: session, desktop: desktop, host: host, sizing: sizing)
            } else {
                picker
                    #if arch(arm64)
                    .onChange(of: hosting.hostedID, initial: true) { _, id in
                        delegate.refreshHosts(ownID: id)
                    }
                    #else
                    .onAppear { accountHosts.configure(discovery: delegate.directory) }
                    #endif
                    .onAppear { accountHosts.start() }
                    .onDisappear { accountHosts.stop() }
                    .background(PickerWindowSnapshot(sizing: sizing, launching: session.phase == .launching).allowsHitTesting(false))
                    .disabled(session.busy)
                    .accessibilityHidden(session.busy)
            }
            if let host = session.host, session.phase != .playing {
                Color.black.opacity(0.2).ignoresSafeArea()
                SessionProgress(session: session, host: host)
            }
        }
        .sheet(isPresented: $adding) { AddComputerSheet(library: library) }
        .alert(item: $session.failure) { failure in
            #if arch(arm64)
            if let offer = failure.offer {
                return Alert(title: Text(failure.title), message: Text(failure.message),
                             primaryButton: .default(Text(offer.label)) { session.connectOverInternet(failure.id) },
                             secondaryButton: .cancel { session.declineInternet(failure.id) })
            }
            #endif
            return Alert(title: Text(failure.title), message: Text(failure.message))
        }
        .onDisappear { session.disconnect() }
    }
}

@MainActor
struct SessionProgress: View {
    @ObservedObject var session: SessionModel
    let host: SavedComputer

    var title: String {
        switch session.phase {
        case .pairing: "Pair with \(host.name)"
        case .forgetting: "Forgetting \(host.name)…"
        case .launching where session.overInternet: "Connecting to \(host.name) over the internet…"
        case .launching: "Opening Desktop on \(host.name)…"
        case .starting: "Starting the stream…"
        default: "Closing the session…"
        }
    }

    var body: some View {
        VStack(spacing: 15) {
            if session.phase == .pairing, let pin = session.pin {
                Image(systemName: "lock.desktopcomputer").font(.system(size: 32)).foregroundStyle(.tint)
                Text(title).font(.title2.bold()).lineLimit(2)
                Text(host.endpoint.displayAddress).foregroundStyle(PanelStyle.detail).lineLimit(2)
                Text(pin)
                    .font(.system(size: 42, weight: .medium, design: .rounded).monospacedDigit())
                    .tracking(7)
                    .privacySensitive()
                Text("On the Linux computer, open the PIN page in Sunshine’s web interface. Enter this code, name this Mac and confirm pairing.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Waiting for Sunshine…").foregroundStyle(PanelStyle.detail)
                }
            } else {
                ProgressView().controlSize(.regular)
                Text(title).font(.headline).lineLimit(2)
            }
            if session.phase != .stopping && session.phase != .forgetting {
                Button("Cancel") { session.disconnect() }.keyboardShortcut(.cancelAction)
            }
        }
        .multilineTextAlignment(.center)
        .padding(28)
        .frame(width: 392)
        .panelBackground(in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 22, y: 9)
    }
}
