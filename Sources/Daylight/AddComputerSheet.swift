import DaylightDiscovery
import SwiftUI

@MainActor
struct AddComputerSheet: View {
    @ObservedObject var library: ComputerLibrary
    @StateObject private var discovery = ComputerDiscovery()
    @StateObject private var model = AddComputerModel()
    @State private var showGuidance = false
    @State private var search = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AddComputerForm(
            model: model, computers: discovery.computers, message: discovery.message,
            showGuidance: showGuidance,
            retry: {
                if model.selected != nil { model.select(nil) }
                discovery.stop()
                showGuidance = false
                search += 1
            },
            cancel: {
                model.cancel()
                dismiss()
            },
            add: { model.add(to: library) { dismiss() } }
        )
        .task(id: search) {
            discovery.start()
            do {
                try await Task.sleep(for: .seconds(6))
                showGuidance = true
            } catch { /* The sheet closed or a new search started. */ }
        }
        .onChange(of: discovery.computers) { _, computers in
            model.discoveryChanged(computers)
        }
        .onDisappear {
            model.cancel()
            discovery.stop()
        }
    }
}

// Kept independent of Bonjour so the form can also render offline.
@MainActor
struct AddComputerForm: View {
    @ObservedObject var model: AddComputerModel
    let computers: [DiscoveredComputer]
    let message: String?
    let showGuidance: Bool
    let retry: () -> Void
    let cancel: () -> Void
    let add: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Computer").font(.system(size: 23, weight: .bold))
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("Sunshine on your network").fontWeight(.semibold)
                    if message == nil && computers.isEmpty && !showGuidance {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                    Button("Retry", systemImage: "arrow.clockwise", action: retry)
                        .buttonStyle(.link)
                        .disabled(model.isChecking)
                }
                nearby
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("Or enter an address").fontWeight(.semibold)
                TextField("Hostname or IP address", text: Binding(
                    get: { model.address }, set: { model.editAddress($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .disabled(model.isChecking)
                Text("Optional port, for example studio.local:47989 or [2001:db8::1]:47989")
                    .font(.callout).foregroundStyle(PanelStyle.detail)
            }

            if let error = model.error {
                Label {
                    Text(error).fontWeight(.medium)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                }
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            }
            Divider()
            HStack(spacing: 12) {
                if model.isChecking {
                    ProgressView().controlSize(.small)
                    Text("Checking server information…")
                } else {
                    Text("Add saves the server’s reported details on this Mac. It doesn’t pair or start a stream.")
                        .foregroundStyle(PanelStyle.detail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canAdd)
            }
        }
        .padding(25)
        .frame(width: 550)
        .background(PanelStyle.background)
        .presentationBackground(PanelStyle.background)
    }

    private var nearby: some View {
        ZStack {
            if computers.isEmpty {
                VStack(spacing: 9) {
                    Image(systemName: "network").font(.system(size: 25)).foregroundStyle(PanelStyle.detail)
                    if let message {
                        Text("Discovery unavailable").font(.headline)
                        Text(message).font(.callout).foregroundStyle(PanelStyle.detail)
                    } else if showGuidance {
                        Text("No computers found").font(.headline)
                        Text("Check that Sunshine is running on the same network. Allow Daylight in System Settings → Privacy & Security → Local Network if shown, or enter an address below.")
                            .font(.callout).foregroundStyle(PanelStyle.detail)
                    } else {
                        Text("Searching for computers…").foregroundStyle(PanelStyle.detail)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            } else {
                List(computers, selection: Binding(
                    get: { model.selected?.id },
                    set: { id in
                        if let row = computers.first(where: { $0.id == id }) {
                            model.select(row)
                        }
                    }
                )) { computer in
                    HStack(spacing: 12) {
                        Image(systemName: "desktopcomputer").font(.title2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(computer.name.isEmpty ? computer.host : computer.name)
                                .fontWeight(.medium).lineLimit(1)
                            Text(advertisedAddress(computer))
                                .foregroundStyle(.secondary).font(.callout)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        if model.selected == computer {
                            Image(systemName: "checkmark").fontWeight(.medium)
                        }
                    }
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                    .tag(computer.id)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .disabled(model.isChecking)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 174)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
    }

    private func advertisedAddress(_ computer: DiscoveredComputer) -> String {
        let host = computer.host.contains(":") ? "[\(computer.host)]" : computer.host
        return "\(host):\(computer.port)"
    }
}
