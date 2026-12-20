import SwiftUI

/// Keep edits local to this sheet. Browsing a different device must not
/// change the host's active identity or the rules on the control queue.
@MainActor
struct PairedDevicesSheet: View {
    @ObservedObject var model: HostPanelModel
    @State private var selection: Data?
    @State private var edits = [Data: HostAccess]()
    @State private var forgetting: HostDevice?

    private var selected: HostDevice? {
        let devices = model.devices
        return devices.first { $0.id == selection }
            ?? devices.first { model.permissions[$0.id] == nil }
            ?? devices.first { $0.id == model.session?.peer }
            ?? devices.first
    }

    private func draft(_ id: Data) -> HostAccess {
        edits[id] ?? model.permissions[id] ?? .review
    }

    private var disconnects: Bool {
        guard let active = model.session?.peer else { return false }
        return draft(active) != model.permissions[active]
    }

    private var saveTitle: String {
        if model.reviewingBeforeStart { return "Save & Start Hosting" }
        return disconnects ? "Save & Disconnect" : "Save"
    }

    var body: some View {
        Text(model.reviewingBeforeStart ? "Review Paired Devices" : "Paired Devices").font(.title2.bold())
        if let device = selected {
            HStack(alignment: .top, spacing: 22) {
                sidebar(device)
                    .frame(width: 166)
                    .padding(.trailing, 16)
                    .overlay(alignment: .trailing) { Divider() }
                settings(device)
            }
            .fixedSize(horizontal: false, vertical: true)
            .disabled(model.managing)
            if let issue = model.deviceIssue { AccessIssue(model: model, message: issue) }
            Divider()
            actions
        } else {
            empty
        }
    }

    @ViewBuilder private var empty: some View {
        if model.managing {
            HStack {
                ProgressView().controlSize(.small)
                Text("Checking paired devices…")
            }
        } else if let issue = model.deviceIssue {
            AccessIssue(model: model, message: issue)
            Button("Retry") { Task { await model.manageDevices() } }
        } else {
            Text("No paired devices. Start hosting, then pair from the device you want to allow.")
                .foregroundStyle(Color.hostDetail).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Spacer()
            Button("Done", action: model.cancelDevices)
                .keyboardShortcut(.defaultAction).disabled(model.managing)
        }
    }

    private func status(_ device: HostDevice) -> String {
        if model.permissions[device.id] == nil { return "Needs review" }
        if model.session?.peer == device.id { return "Connected" }
        return draft(device.id).connections ? "Allowed" : "Blocked"
    }

    private func sidebar(_ selected: HostDevice) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(model.devices) { device in
                            deviceRow(device, selected: device == selected)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onAppear {
                    // A connection arriving during an edit must not switch
                    // the device under the operator's pointer.
                    selection = selected.id
                    scroll.scrollTo(selected.id)
                }
            }
            Button("Forget Device…", role: .destructive) { forgetting = selected }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
                .padding(.leading, 6)
                .alert("Forget \(forgetting?.name ?? "Device")?", isPresented: Binding(
                    get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
                ), presenting: forgetting) { device in
                    Button("Cancel", role: .cancel) {}
                    Button("Forget Device", role: .destructive) {
                        Task { await model.manageDevices(removing: device) }
                    }
                } message: { device in
                    let effect = model.session?.peer == device.id ? "This ends the active session and cancels transfers. " : ""
                    Text("\(effect)\(device.name) will need to pair again. Unsaved changes will be discarded.")
                }
        }
    }

    private func deviceRow(_ device: HostDevice, selected: Bool) -> some View {
        Button {
            selection = device.id
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "laptopcomputer").font(.title3).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(device.name).fontWeight(.medium)
                    Text(status(device)).font(.callout).foregroundStyle(selected ? Color.white : Color.hostDetail)
                }
            }
            .foregroundStyle(selected ? Color.white : .primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .background(selected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .id(device.id)
    }

    private func settings(_ device: HostDevice) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(device.name).font(.title3.bold())
                Spacer()
                HostCertificate(fingerprint: device.fingerprint)
            }
            Text(model.permissions[device.id] == nil
                 ? "This device was paired before saved access. Leave connections off to keep it blocked."
                 : "Allow this device to see your screen whenever hosting is on, without asking again.")
                .foregroundStyle(Color.hostDetail)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            HostAccessOptions(name: device.name,
                              access: Binding(get: { draft(device.id) }, set: { edits[device.id] = $0 }))
        }
        .id(device.id)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if model.managing {
                ProgressView().controlSize(.small).accessibilityLabel("Updating paired devices")
            }
            Text(disconnects ? "Saving ends the active session and cancels transfers."
                 : "Settings stay in effect until you change them or forget the device.")
                .foregroundStyle(Color.hostDetail)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Cancel", action: model.cancelDevices).keyboardShortcut(.cancelAction)
            Button(saveTitle) {
                let choices = Dictionary(uniqueKeysWithValues: model.devices.map { ($0.id, draft($0.id)) })
                Task { await model.saveDevices(choices) }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!model.devices.contains { draft($0.id) != model.permissions[$0.id] })
        }
        .disabled(model.managing)
    }
}
