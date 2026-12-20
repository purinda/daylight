import AppKit
import DaylightClipboard
import DaylightDesktop
import DaylightDiscovery
#if arch(arm64)
import DaylightHosting
#endif
import SwiftUI

@MainActor
final class DaylightDelegate: NSObject, NSApplicationDelegate {
    let session = SessionModel(clipboard: SharedClipboard(), preferences: .standard,
                               workspace: NSWorkspace.shared.notificationCenter)
    // Until sign-in is available, only explicitly configured development
    // builds can publish this computer's name to a directory.
    let directory: AccountDiscovery? = {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        guard let url = environment["DAYLIGHT_DISCOVERY_URL"].flatMap(URL.init(string:)),
              let token = environment["DAYLIGHT_DEVICE_TOKEN"] else { return nil }
        return try? AccountDiscovery(baseURL: url, token: token)
        #else
        return nil
        #endif
    }()
    #if arch(arm64)
    let host = EmbeddedHost(workspace: NSWorkspace.shared.notificationCenter)
    lazy var hosting: HostPanelModel = {
        let model = HostPanelModel(host: host)
        model.configureDirectory(directory)
        return model
    }()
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
            DaylightWindow(library: library, session: delegate.session, adding: $adding, directory: delegate.directory)
                #if arch(arm64)
                .environmentObject(delegate.hosting)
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
    @Binding var adding: Bool
    let directory: AccountDiscovery?
    @StateObject private var accountHosts = AccountHostList()
    #if arch(arm64)
    @EnvironmentObject private var hosting: HostPanelModel
    @State private var localID: UUID?
    #endif
    @StateObject private var sizing = StreamSizing()

    var body: some View {
        ZStack {
            if let desktop = session.surface as? DesktopView, let host = session.host {
                SessionView(session: session, desktop: desktop, host: host, sizing: sizing)
            } else {
                ComputerPicker(library: library, session: session, adding: $adding, accountHosts: accountHosts)
                    #if arch(arm64)
                    .onChange(of: hosting.hostedID, initial: true) { _, id in
                        // Keep filtering this Mac during a pending withdrawal.
                        if let id { localID = id }
                        accountHosts.configure(discovery: directory, ownID: id ?? localID)
                    }
                    #else
                    .onAppear { accountHosts.configure(discovery: directory) }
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
            Alert(title: Text(failure.title), message: Text(failure.message))
        }
        .onDisappear { session.disconnect() }
    }
}

@MainActor
struct SessionProgress: View {
    @ObservedObject var session: SessionModel
    let host: SavedComputer

    private var title: String {
        switch session.phase {
        case .pairing: "Pair with \(host.name)"
        case .forgetting: "Forgetting \(host.name)…"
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
