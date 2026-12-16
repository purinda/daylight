import AppKit
import SwiftUI

@MainActor
struct ComputerPicker: View {
    @ObservedObject var library: ComputerLibrary
    @ObservedObject var session: SessionModel
    @Binding var adding: Bool
    @State private var pendingRemoval: SavedComputer?
    @State private var rePair = false

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            Group {
                if let message = library.loadError {
                    ContentUnavailableView {
                        Label("Can't Open Computers", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Retry") { library.load() }
                    }
                } else if let computer = library.selected {
                    details(for: computer)
                } else if library.computers.isEmpty {
                    welcome
                } else {
                    ContentUnavailableView("Select a Computer", systemImage: "desktopcomputer")
                }
            }
            .frame(minWidth: 540, maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
        }
        .frame(minHeight: 550)
        .ignoresSafeArea(.container, edges: .top)
        .alert("Forget Computer?", isPresented: isRemoving, presenting: pendingRemoval) { computer in
            Button("Cancel", role: .cancel) {}
            Button("Forget", role: .destructive) {
                session.forget(computer, from: library)
            }
        } message: { computer in
            Text("Remove \(computer.name), its pairing credentials and its clipboard settings from this Mac? The device list in Sunshine will stay unchanged.")
        }
        .alert("Pair Again?", isPresented: $rePair, presenting: library.selected) { computer in
            Button("Cancel", role: .cancel) {}
            Button("Pair Again") { session.pair(computer) }
        } message: { computer in
            Text("Verify that \(computer.endpoint.displayAddress) is your Sunshine computer before replacing the saved pairing.")
        }
        .task(id: library.selection) {
            if let computer = library.selected { await session.refreshPairing(for: computer) }
        }
    }

    private var isRemoving: Binding<Bool> {
        Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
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

            List(library.computers, selection: $library.selection) { computer in
                Label(computer.name, systemImage: "desktopcomputer")
                    .lineLimit(1).font(.system(size: 15, weight: .medium))
                    .padding(.vertical, 9)
                    .help(computer.endpoint.displayAddress)
                    .contextMenu {
                        Button("Forget Computer…") { pendingRemoval = computer }
                    }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            Button { adding = true } label: {
                Label("Add Computer", systemImage: "plus.circle").font(.system(size: 14))
            }
            .buttonStyle(.plain)
            .disabled(library.loadError != nil)
            .padding(22)
        }
        .frame(width: 244)
        .background(PanelStyle.background)
    }

    private var welcome: some View {
        VStack(spacing: 0) {
            landscape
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
        let paired = session.pairing[computer.id]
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
            landscape

            HStack {
                detailLabel("Pairing", icon: paired == true ? "lock" : "lock.open")
                Spacer()
                if let paired {
                    Text(paired ? "Paired" : "Not paired").foregroundStyle(PanelStyle.detail)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            Divider()
            HStack {
                detailLabel("Desktop", icon: "display")
                Spacer()
                Picker("Stream quality", selection: $session.mode) {
                    ForEach(DesktopMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden().fixedSize()
            }
            Spacer(minLength: 0)
            Divider()
            HStack {
                if paired == true {
                    Picker("Video", selection: $session.preferHEVC) {
                        Text("Automatic").tag(true)
                        Text("H.264 only").tag(false)
                    }
                    .fixedSize()
                    .help("Automatic uses HEVC when the Mac and Sunshine support it. Choose H.264 only for compatibility.")
                } else {
                    Text("Pair using a PIN in Sunshine.").foregroundStyle(PanelStyle.detail).font(.system(size: 13))
                }
                Spacer()
                Button {
                    if paired == true { session.connect(computer) }
                    else if paired == false { session.pair(computer) }
                } label: {
                    Text(paired == true ? "Connect" : "Pair").frame(minWidth: 95)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(paired == nil)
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

    private var landscape: some View {
        Color.clear
            .frame(minHeight: 160, idealHeight: 248, maxHeight: 300)
            .overlay {
                Image(nsImage: NSImage(named: "alpine-dawn") ?? NSImage())
                    .resizable().scaledToFill()
            }
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .accessibilityHidden(true)
    }
}
