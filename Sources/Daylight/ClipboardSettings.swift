import SwiftUI

@MainActor
struct ClipboardSettings: View {
    @ObservedObject var library: ComputerLibrary
    @ObservedObject var session: SessionModel
    @State private var selection: UUID?

    private var computer: SavedComputer? {
        library.computers.first { $0.id == selection } ?? library.selected ?? library.computers.first
    }

    var body: some View {
        Form {
            Section("Clipboard") {
                Toggle("Type Mac text when SSH is unavailable", isOn: $session.sunshinePaste)
                    .help("Use Sunshine to type short US keyboard text into the focused Linux app with ⌘V.")
            }
            if let computer {
                Section("Two-way sharing over SSH") {
                    Picker("Computer", selection: Binding(get: { computer.id }, set: { selection = $0 })) {
                        ForEach(library.computers) { host in
                            Text(verbatim: host.name).tag(host.id)
                        }
                    }
                    LabeledContent("Address", value: computer.endpoint.host)
                    ClipboardAccountEditor(session: session, computer: computer)
                        .id(computer.id)
                }
            } else {
                ContentUnavailableView("No Saved Computers", systemImage: "desktopcomputer",
                    description: Text("Add a computer in Daylight to set up two-way clipboard sharing."))
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 452)
        .onAppear { selection = session.host?.id ?? library.selection }
    }
}

@MainActor
private struct ClipboardAccountEditor: View {
    @ObservedObject var session: SessionModel
    let computer: SavedComputer
    @State private var username = ""
    @State private var automatic = false

    var body: some View {
        let saved = session.clipboardAccounts[computer]
        let user = ClipboardAccount.validUser(username, host: computer.endpoint.host)
        let changed = saved?.user != user || saved?.autoConnect != automatic
        TextField("Linux username", text: $username, prompt: Text("Desktop account"))
            .autocorrectionDisabled()
        Toggle("Connect automatically", isOn: $automatic)
        VStack(alignment: .leading, spacing: 12) {
            if !username.isEmpty && user == nil {
                Label("Enter just the Linux username, without spaces or a host.", systemImage: "exclamationmark.triangle")
            } else {
                Text("Connect to this account whenever you stream this computer. Text moves only when you copy or paste.")
                    .foregroundStyle(PanelStyle.detail)
                Text("Requires SSH key login and Python 3.8 or later. Use a trusted network the first time. Daylight remembers the first host key and blocks changes.")
                    .foregroundStyle(PanelStyle.detail)
            }
            HStack {
                if saved != nil {
                    Button("Forget Account") {
                        session.forgetClipboardAccount(for: computer)
                    }
                    .help("Stop sharing and remove the saved username. The SSH host key is kept.")
                }
                Spacer()
                if saved != nil && !changed {
                    Label("Saved", systemImage: "checkmark")
                        .foregroundStyle(PanelStyle.detail)
                }
                Button("Save") {
                    session.saveClipboardAccount(for: computer, user: username, autoConnect: automatic)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!changed || user == nil)
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: saved, initial: true) { _, account in
            username = account?.user ?? ""
            automatic = account?.autoConnect ?? false
        }
    }
}
