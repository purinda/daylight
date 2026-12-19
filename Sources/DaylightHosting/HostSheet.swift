import SwiftUI

@MainActor
struct HostSheet: View {
    @ObservedObject var model: HostPanelModel
    let sheet: HostPanelSheet
    @State private var forgetting: HostDevice?
    @State private var pin = ""
    @State private var access = HostAccess()
    @FocusState private var editingPIN: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch sheet {
            case .pair(let request): pairing(request)
            case .access(let device): approval(device)
            case .devices: devices
            case .details(let id): HostSessionDetails(model: model, sharing: model.sharing, id: id)
            }
        }
        .padding(24)
        .frame(width: 476)
        .background(Color.primary.opacity(0.04))
        .background(Color(nsColor: .windowBackgroundColor))
        .alert("Forget \(forgetting?.name ?? "Device")?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
        ), presenting: forgetting) { device in
            Button("Cancel", role: .cancel) {}
            Button("Forget Device", role: .destructive) {
                Task { await model.manageDevices(removing: device) }
            }
        } message: { _ in
            Text("This ends any active session with this device and removes pairing. The device will need to pair again.")
        }
    }

    private func fingerprint(_ bytes: Data) -> some View {
        let hex = bytes.map { String(format: "%02X", $0) }
        return VStack(alignment: .leading, spacing: 6) {
            Text("Certificate fingerprint").font(.headline)
            Text(verbatim: hex.prefix(16).joined(separator: " ") + "\n" + hex.suffix(16).joined(separator: " "))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color.hostDetail)
                .lineSpacing(4)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private func pairing(_ request: HostPairingRequest) -> some View {
        Text("Pair a Device").font(.title2.bold())
        Text("Enter the four-digit PIN shown on the device at **\(request.address)**. Only pair a device you recognise.")
            .fixedSize(horizontal: false, vertical: true)
        fingerprint(request.fingerprint)
        HStack {
            Text("Pairing PIN")
            Spacer()
            SecureField("Pairing PIN", text: $pin, prompt: Text("– – – –"))
                .labelsHidden().textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.center)
                .font(.system(size: 22).monospacedDigit())
                .frame(width: 150)
                .privacySensitive()
                .focused($editingPIN)
                .onAppear { editingPIN = true }
                .onChange(of: pin) { _, value in
                    pin = String(value.filter { $0.isASCII && $0.isNumber }.prefix(4))
                }
                .onDisappear { pin = "" }
        }
        Text("Pairing saves this device. You’ll approve screen access separately for each session.")
            .foregroundStyle(Color.hostDetail).fixedSize(horizontal: false, vertical: true)
        HStack {
            Text("Expires in").foregroundStyle(Color.hostDetail)
            HostCountdown(deadline: request.expires)
            Spacer()
            Button("Decline") {
                pin = ""
                model.decide(request, pin: nil)
            }.keyboardShortcut(.cancelAction)
            Button("Pair") {
                let code = pin
                pin = ""
                model.decide(request, pin: code)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(pin.utf8.count != 4)
        }
    }

    @ViewBuilder private var devices: some View {
        Text("Paired Devices").font(.title2.bold())
        if model.managing {
            HStack { ProgressView().controlSize(.small); Text("Checking paired devices…") }
        } else if let issue = model.deviceIssue {
            Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.red)
            Button("Retry") { Task { await model.manageDevices() } }
        } else if model.devices.isEmpty {
            Text("No paired devices. Start hosting and request pairing from another device on the same network.")
                .foregroundStyle(Color.hostDetail).fixedSize(horizontal: false, vertical: true)
        } else {
            ScrollView {
                VStack(spacing: 20) {
                    ForEach(model.devices) { device in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Image(systemName: "laptopcomputer").font(.title).foregroundStyle(.tint)
                                VStack(alignment: .leading) {
                                    Text(device.name).font(.headline)
                                    Text(device.id == model.session?.peer && model.connected ? "Connected now" : "Paired")
                                        .foregroundStyle(Color.hostDetail)
                                }
                                Spacer()
                                if model.hosting && model.session == nil && model.devices.count > 1 {
                                    Button("Use Device") {
                                        model.selectedDevice = device
                                        model.sheet = nil
                                    }.disabled(model.authorizing || model.verifying != nil)
                                }
                                Button("Forget…") { forgetting = device }
                            }
                            fingerprint(device.fingerprint)
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: model.devices.count > 1 ? 305 : 138)
            Text("Pairing allows this device to request a session. Every connection needs your approval.")
                .foregroundStyle(Color.hostDetail).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Spacer()
            Button("Done") { model.sheet = nil }.keyboardShortcut(.defaultAction).disabled(model.managing)
        }
    }

    @ViewBuilder private func approval(_ device: HostDevice) -> some View {
        Text("Allow a Session").font(.title2.bold())
        HostIdentityCard(name: device.name, address: model.allowedAddress, state: "Paired")
        Text("\(device.name) can see everything on **\(model.display?.title ?? "this display")**, including notifications. Allow access only if you’re ready to share.")
            .fixedSize(horizontal: false, vertical: true)
        Divider()
        Toggle(isOn: $access.input) {
            Label("Keyboard and mouse", systemImage: "keyboard").frame(maxWidth: .infinity, alignment: .leading)
        }.toggleStyle(.switch)
        Toggle(isOn: $access.audio) {
            Label("System audio", systemImage: "speaker.wave.2").frame(maxWidth: .infinity, alignment: .leading)
        }.toggleStyle(.switch)
        Divider()
        Grid(horizontalSpacing: 16, verticalSpacing: 13) {
            GridRow {
                Text("Sharing").fontWeight(.semibold)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Mac → Device")
                Text("Device → Mac")
            }
            .foregroundStyle(Color.hostDetail)
            grant("Clipboard", "list.clipboard", .sendText, .receiveText)
            grant("Files", "folder", .sendFiles, .receiveFiles)
        }
        Text("Newly copied text syncs automatically. Incoming files save to Downloads/Daylight and stay closed.")
            .foregroundStyle(Color.hostDetail).font(.callout)
        if let issue = model.issue {
            Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            if model.permission != nil { Button("Open System Settings…", action: model.openSettings) }
        }
        HStack {
            Text("Valid for one connection within 60 seconds.").font(.callout).foregroundStyle(Color.hostDetail)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Cancel", action: model.cancelAccess).keyboardShortcut(.cancelAction)
            Button("Allow Once") { model.allow(device, access: access) }.keyboardShortcut(.defaultAction)
        }
    }

    private func grant(_ title: String, _ symbol: String,
                       _ send: SharingPermissions, _ receive: SharingPermissions) -> some View {
        GridRow {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity, alignment: .leading)
            Toggle("Send \(title) to device", isOn: permission(send)).labelsHidden()
            Toggle("Receive \(title) from device", isOn: permission(receive)).labelsHidden()
        }
        .toggleStyle(.checkbox)
    }

    private func permission(_ direction: SharingPermissions) -> Binding<Bool> {
        Binding(get: { access.sharing.contains(direction) }, set: { enabled in
            if enabled { access.sharing.insert(direction) } else { access.sharing.remove(direction) }
        })
    }
}

private struct HostIdentityCard: View {
    let name: String
    let address: String
    let state: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "laptopcomputer").font(.title).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.headline)
                Text(address).foregroundStyle(Color.hostDetail)
            }
            Spacer()
            Label(state, systemImage: "lock").foregroundStyle(Color.hostDetail)
        }
        .padding(14)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }
}

@MainActor
private struct HostSessionDetails: View {
    @ObservedObject var model: HostPanelModel
    @ObservedObject var sharing: HostSharingModel
    let id: UUID

    var body: some View {
        Text("Session Details").font(.title2.bold())
        HostIdentityCard(name: model.deviceName, address: model.sessionAddress, state: "Connected")
        row("Display", "display", model.display?.title ?? "")
        row("Keyboard and mouse", "keyboard", model.access.input ? "On" : "Off")
        row("System audio", "speaker.wave.2", model.access.audio ? "On" : "Off")
        row("Clipboard", "list.clipboard", sharing.permissions.direction(.sendText, .receiveText))
        row("Files", "folder", sharing.permissions.direction(.sendFiles, .receiveFiles))
        Text("End the session to change permissions. Stopping sharing leaves the desktop connected.")
            .foregroundStyle(Color.hostDetail).fixedSize(horizontal: false, vertical: true)
        HStack {
            if !model.access.sharing.isEmpty {
                Button("Stop Sharing") { model.stopSharing(id) }
            }
            Spacer()
            Button("Done") { model.sheet = nil }.keyboardShortcut(.defaultAction)
        }
    }

    private func row(_ title: String, _ icon: String, _ value: String) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            Text(value).foregroundStyle(Color.hostDetail)
        }
    }

}
