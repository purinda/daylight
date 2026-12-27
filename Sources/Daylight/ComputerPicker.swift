import AppKit
import DaylightDiscovery
#if arch(arm64)
import DaylightHosting
#endif
import SwiftUI

@MainActor
struct ComputerPicker: View {
    @ObservedObject var library: ComputerLibrary
    @ObservedObject var session: SessionModel
    @Binding var adding: Bool
    @ObservedObject var accountHosts = AccountHostList()
    #if arch(arm64)
    @EnvironmentObject private var hosting: HostPanelModel
    var account: MacAccount?
    #endif
    @State private var pendingRemoval: SavedComputer?
    @State private var rePair = false
    @State private var editingPicture: SavedComputer?
    @State private var displayPixels: CGSize = .zero
    @State private var sidebarSelection: ComputerLibrary.Destination?

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            Group {
                #if arch(arm64)
                if library.destination == .hosting {
                    HostPanel(model: hosting, wallpaper: wallpaper)
                } else {
                    clientContent
                }
                #else
                clientContent
                #endif
            }
            .frame(minWidth: 540, maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
        }
        .frame(minHeight: 550)
        .ignoresSafeArea(.container, edges: .top)
        .background(PickerDisplay(pixels: $displayPixels).allowsHitTesting(false))
        .sheet(item: $editingPicture) { computer in
            PictureSettings(computer: computer, displayPixels: displayPixels, video: session.video) {
                session.saveVideo($0, for: computer)
            }
        }
        .alert("Forget Computer?", isPresented: isRemoving, presenting: pendingRemoval) { computer in
            Button("Cancel", role: .cancel) {}
            Button("Forget", role: .destructive) {
                session.forget(computer, from: library)
            }
        } message: { computer in
            Text("Remove \(computer.name), its pairing credentials, picture and clipboard settings from this Mac? The device list in Sunshine will stay unchanged.")
        }
        .alert("Pair Again?", isPresented: $rePair, presenting: library.selected) { computer in
            Button("Cancel", role: .cancel) {}
            Button("Pair Again") { session.pair(computer) }
        } message: { computer in
            Text("Verify that \(computer.endpoint.displayAddress) is your Sunshine computer before replacing the saved pairing.")
        }
        .task(id: library.selection) {
            if let computer = library.selected { await session.refreshPairing(for: computer) }
            await session.restoreSidebar(library.computers.map(\.id).filter { $0 != library.selection })
        }
        #if arch(arm64)
        .onChange(of: hosting.requestingPairing, initial: true) { _, pending in
            if pending { library.destination = .hosting }
        }
        #endif
    }

    @ViewBuilder private var clientContent: some View {
        if let message = library.loadError {
            ContentUnavailableView {
                Label("Can't Open Computers", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry") { library.load() }
            }
        } else if case .accountHost(let id) = library.destination, let host = accountHosts.host(id: id) {
            accountDetails(for: host)
        } else if let computer = library.selected {
            details(for: computer)
        } else if library.computers.isEmpty {
            welcome
        } else {
            ContentUnavailableView("Select a Computer", systemImage: "desktopcomputer")
        }
    }

    private var isRemoving: Binding<Bool> {
        Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
    }

    func addComputer() {
        guard library.loadError == nil, !session.busy else { return }
        adding = true
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 48, height: 48)
                    .accessibilityHidden(true)
                Text("Daylight").font(.system(size: 23, weight: .bold))
            }
            .padding(.leading, 17)
            .padding(.top, 65)
            Text("Computers")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PanelStyle.detail)
                .padding(.leading, 24)
                .padding(.top, 32)
                .padding(.bottom, 6)

            List(selection: $sidebarSelection) {
                ForEach(library.computers) { computer in
                    ComputerSidebarLabel(name: computer.name, online: accountHosts.host(id: computer.id) != nil,
                                         thumbnail: session.lastScreens.image(for: computer.id))
                        .listRowBackground(selectionBackground(.computer(computer.id)))
                        .help(computer.endpoint.displayAddress)
                        .contextMenu {
                            Button("Forget Computer…") { pendingRemoval = computer }
                        }
                        .tag(ComputerLibrary.Destination.computer(computer.id))
                }
                Button(action: addComputer) {
                    Label("Add Computer", systemImage: "plus.circle").font(.system(size: 14))
                        .padding(.vertical, 7)
                }
                .buttonStyle(.plain)
                .disabled(library.loadError != nil)
                .selectionDisabled()
                .accessibilityIdentifier("add-computer")
                accountRows
                #if arch(arm64)
                Divider().padding(.vertical, 4).selectionDisabled()
                HStack {
                    Label("Host This Mac", systemImage: "airplayvideo")
                    Spacer()
                    if hosting.hosting {
                        Circle().fill(hosting.connected ? Color.accentColor : .green)
                            .frame(width: 8, height: 8).accessibilityHidden(true)
                    }
                }
                .font(.system(size: 15, weight: .medium))
                .padding(.vertical, 9)
                .accessibilityValue(hosting.connected ? "Connected" : hosting.hosting ? "Available" : "Off")
                .listRowBackground(selectionBackground(.hosting))
                .accessibilityIdentifier("host-this-mac")
                .tag(ComputerLibrary.Destination.hosting)
                #endif
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            // AppKit can change the selected row during layout. Publish to
            // the library after SwiftUI finishes updating the table.
            .onChange(of: sidebarSelection) { previous, next in
                // Adding a host replaces its account row with a saved row. Give
                // the library's explicit selection priority over a stale event.
                if library.destination == previous { library.destination = next }
            }
            .onChange(of: library.destination, initial: true) { _, next in
                if sidebarSelection != next { sidebarSelection = next }
            }
            .onChange(of: accountHosts.state, initial: true) { _, _ in
                if case .accountHost(let id) = library.destination, accountHosts.host(id: id) == nil {
                    library.destination = nil
                }
            }
            #if arch(arm64)
            if let account { AccountFooter(account: account) }
            #endif
        }
        .frame(width: 244)
        .background(PanelStyle.background)
    }

    private func selectionBackground(_ destination: ComputerLibrary.Destination) -> some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(sidebarSelection == destination ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor) : .clear)
            .padding(.horizontal, 9)
    }

    @ViewBuilder private var accountRows: some View {
        if accountHosts.state != .disabled {
            Text("On your account")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PanelStyle.detail)
                .padding(.top, 14)
                .accessibilityAddTraits(.isHeader)
                .selectionDisabled()
        }
        switch accountHosts.state {
        case .disabled:
            EmptyView()
        case .loading:
            HStack {
                ProgressView().controlSize(.small)
                Text("Looking for hosts…").foregroundStyle(PanelStyle.detail)
            }
            .selectionDisabled()
        case .unavailable:
            VStack(alignment: .leading, spacing: 7) {
                Text("Can’t load account hosts.").foregroundStyle(PanelStyle.detail)
                Button("Retry", systemImage: "arrow.clockwise") { accountHosts.retry() }
                    .buttonStyle(.link)
            }
            .selectionDisabled()
        case .ready(let hosts):
            let unsaved = accountHosts.unsavedHosts(excluding: Set(library.computers.map(\.id)))
            if unsaved.isEmpty {
                Text(hosts.isEmpty ? "No hosts online." : "No other hosts online.")
                    .foregroundStyle(PanelStyle.detail)
                    .selectionDisabled()
            }
            ForEach(unsaved) { host in
                ComputerSidebarLabel(name: host.name, online: true)
                    .listRowBackground(selectionBackground(.accountHost(host.id)))
                    .help(host.name)
                    .tag(ComputerLibrary.Destination.accountHost(host.id))
            }
        }
    }

    private func accountDetails(for host: AccountHost) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(host.name).font(.system(size: 27, weight: .bold)).lineLimit(1)
                Text("On your account").font(.system(size: 14)).foregroundStyle(PanelStyle.detail)
            }
            landscape()
            HStack {
                detailLabel("Pairing", icon: "lock.open")
                Spacer()
                Text("Not paired").foregroundStyle(PanelStyle.detail)
            }
            Text("To connect, pair with \(host.name) first. Make sure both Macs are on the same local network, then select \(host.name) in Add Computer.")
                .foregroundStyle(PanelStyle.detail)
                .lineSpacing(2)
                .frame(maxWidth: 520, alignment: .leading)
            Spacer(minLength: 0)
            Divider()
            HStack {
                Spacer()
                Button("Pair on Local Network…") { adding = true }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .font(.system(size: 15))
        .padding(32)
    }

    private var welcome: some View {
        VStack(spacing: 0) {
            landscape()
            Text("Add your first computer")
                .font(.system(size: 26, weight: .bold))
                .padding(.top, 32)
            Text("Find Sunshine on your local network or enter a computer's address.")
                .font(.system(size: 15))
                .multilineTextAlignment(.center)
                .foregroundStyle(PanelStyle.detail)
                .frame(maxWidth: 400)
                .padding(.top, 9)
            Button { adding = true } label: {
                Label("Add Computer", systemImage: "plus").frame(minWidth: 134)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .padding(.top, 22)
        }
        .padding(32)
    }

    private func details(for computer: SavedComputer) -> some View {
        let status = session.pairing[computer.id]
        let paired = status?.isPaired
        let mode = session.video.mode(for: computer, displayPixels: displayPixels)
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(computer.name).font(.system(size: 27, weight: .bold)).lineLimit(1)
                    Text(computer.endpoint.displayAddress).font(.system(size: 14)).foregroundStyle(PanelStyle.detail)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .help("Computer ID \(computer.id.uuidString.lowercased())")
                }
                Spacer()
                Menu {
                    if paired == true {
                        Toggle("Remember Last Screen", isOn: Binding(
                            get: { session.lastScreens.enabled(for: computer.id) },
                            set: { value in
                                Task { await session.lastScreens.setEnabled(value, for: computer.id) }
                            }
                        ))
                        .help("Save a thumbnail on this Mac after each session. Turn this off to delete it.")
                        Text("Save a thumbnail on this Mac after each session.\nTurn this off to delete it.")
                            .font(.caption)
                        Divider()
                        Button("Pair Again…") { rePair = true }
                        Divider()
                    }
                    Button("Forget Computer…") { pendingRemoval = computer }
                } label: {
                    Image(systemName: "ellipsis.circle").resizable().frame(width: 20, height: 20)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Computer actions")
            }
            landscape(thumbnail: paired == true ? session.lastScreens.image(for: computer.id) : nil)

            HStack {
                detailLabel("Pairing", icon: paired == true ? "lock" : "lock.open")
                Spacer()
                if status == .daylight {
                    Text("Paired · Daylight").foregroundStyle(PanelStyle.detail)
                } else if let paired {
                    Text(paired ? "Paired" : "Not paired").foregroundStyle(PanelStyle.detail)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            Divider()
            HStack {
                detailLabel("Picture", icon: "display")
                Spacer()
                Button { editingPicture = computer } label: {
                    HStack(spacing: 9) {
                        if let mode {
                            let rate = mode.automaticPercent == nil ? mode.rate : "Auto \(mode.rate)"
                            Text("\(mode.dimensions) · \(mode.fps) fps · \(rate)").monospacedDigit()
                        } else {
                            Text("Choose a resolution")
                        }
                        Image(systemName: "slider.horizontal.3")
                    }
                }
                .help("Edit resolution, bitrate and sharpening for this computer")
                .accessibilityHint("Open picture settings")
            }
            Spacer(minLength: 0)
            Divider()
            HStack {
                if paired == true {
                    Picker("Video", selection: Binding(
                        get: { session.video[computer].preferHEVC },
                        set: {
                            var settings = session.video[computer]
                            settings.preferHEVC = $0
                            session.saveVideo(settings, for: computer)
                        }
                    )) {
                        Text("Automatic").tag(true)
                        Text("H.264 only").tag(false)
                    }
                    .fixedSize()
                    .help("Automatic uses HEVC when both computers support it. Choose H.264 only for compatibility.")
                    #if arch(arm64)
                    if status == .daylight {
                        Text("Clipboard and file sharing start automatically where \(computer.name) allows them.")
                            .font(.callout).foregroundStyle(PanelStyle.detail)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    #endif
                } else {
                    Text("Pair using a PIN in Sunshine.").foregroundStyle(PanelStyle.detail).font(.system(size: 13))
                }
                Spacer()
                Button {
                    if paired == true { session.connect(computer, displayPixels: displayPixels) }
                    else if paired == false { session.pair(computer) }
                } label: {
                    Text(paired == true ? "Connect" : "Pair").frame(minWidth: 95)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(paired == nil || (paired == true && mode == nil))
            }
        }
        .font(.system(size: 15))
        .padding(32)
    }

    private func detailLabel(_ title: LocalizedStringKey, icon: String) -> some View {
        HStack {
            Image(systemName: icon).frame(width: 20).foregroundStyle(PanelStyle.detail)
            Text(title)
        }
    }

    private var wallpaper: NSImage { NSImage(named: "alpine-dawn") ?? NSImage() }

    private func landscape(thumbnail: NSImage? = nil) -> some View {
        Color.clear
            .frame(minHeight: 160, idealHeight: 248, maxHeight: 300)
            .overlay {
                Image(nsImage: thumbnail ?? wallpaper)
                    .resizable().scaledToFill().accessibilityHidden(true)
            }
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(alignment: .bottomLeading) {
                if thumbnail != nil {
                    Label("Last session", systemImage: "clock")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11).padding(.vertical, 7)
                        .background(.black.opacity(0.76), in: Capsule())
                        .padding(14)
                }
            }
    }
}

private struct ComputerSidebarLabel: View {
    let name: String
    let online: Bool
    var thumbnail: NSImage?
    @Environment(\.colorScheme) private var appearance

    var body: some View {
        HStack {
            Label {
                Text(name).lineLimit(1)
            } icon: {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable().scaledToFill()
                        .frame(width: 24, height: 19)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "desktopcomputer")
                }
            }
            if online {
                Spacer(minLength: 4)
                HStack(spacing: 5) {
                    Circle().frame(width: 7, height: 7).accessibilityHidden(true)
                    Text("Online").font(.system(size: 12, weight: .medium))
                }
                .fixedSize()
                .foregroundStyle(appearance == .dark ? .green : Color(red: 0.01, green: 0.43, blue: 0.24))
            }
        }
        .font(.system(size: 15, weight: .medium))
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }
}
