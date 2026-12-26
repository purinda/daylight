import SwiftUI

@MainActor
struct HostSheet: View {
    @ObservedObject var model: HostPanelModel
    let sheet: HostPanelSheet

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch sheet {
            case .pair(let request):
                PairingSheet(model: model, request: request)
            case .devices:
                PairedDevicesSheet(model: model)
            case .details(let id):
                HostSessionDetails(model: model, sharing: model.sharing, id: id)
            }
        }
        .padding(24)
        .frame(width: width)
        .background(Color.primary.opacity(0.04))
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var width: CGFloat {
        switch sheet {
        case .pair: 682
        case .devices: model.devices.isEmpty ? 476 : 682
        case .details: 476
        }
    }
}

@MainActor
private struct PairingSheet: View {
    @ObservedObject var model: HostPanelModel
    let request: HostPairingRequest
    @State private var pin = ""
    @State private var choices: HostAccess
    @FocusState private var editingPIN: Bool

    init(model: HostPanelModel, request: HostPairingRequest) {
        self.model = model
        self.request = request
        _choices = State(initialValue: model.newDeviceAccess)
    }

    private var name: String { HostDevice.name(for: request.fingerprint) }

    /// Pairing the same certificate again cannot reset earlier restrictions.
    private var saved: HostAccess? {
        guard let known = model.devices.first(where: { $0.fingerprint == request.fingerprint }) else { return nil }
        return model.permissions[known.id] ?? .review
    }

    private var notice: String {
        if saved != nil { return "This device is already paired. Its settings will stay the same. Change access in Paired Devices." }
        if choices.connections {
            return "\(name) can see your screen whenever you start hosting, without asking again. Change access in Paired Devices."
        }
        return "\(name) will be paired. Turn on Allow Connections in Paired Devices before it can see your screen."
    }

    var body: some View {
        let access = saved ?? choices
        Text("Pair \(name)?").font(.title2.bold())
        HStack(alignment: .top, spacing: 22) {
            requester.frame(width: 188, alignment: .leading)
                .padding(.trailing, 16)
                .frame(maxHeight: .infinity, alignment: .top)
                .overlay(alignment: .trailing) { Divider() }
            VStack(alignment: .leading, spacing: 14) {
                Text(notice)
                    .foregroundStyle(Color.hostDetail)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                HostAccessOptions(name: name, access: saved.map(Binding.constant) ?? $choices,
                                  inputAvailable: model.newDeviceAccess.input)
                    .disabled(saved != nil)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        if let issue = model.issue { AccessIssue(model: model, message: issue) }
        Divider()
        HStack {
            Text("Expires in").foregroundStyle(Color.hostDetail)
            HostCountdown(deadline: request.expires)
            Spacer()
            Button("Decline") { model.decide(request, pin: nil) }.keyboardShortcut(.cancelAction)
            Button(access.connections ? "Pair & Allow" : "Pair Only") {
                model.decide(request, pin: pin, access: access)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(pin.utf8.count != 4)
        }
    }

    private var requester: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "laptopcomputer").font(.title).foregroundStyle(.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.headline)
                    Text(request.address).foregroundStyle(Color.hostDetail)
                }
            }
            HostCertificate(fingerprint: request.fingerprint, compact: true)
            Text("Enter the four-digit PIN shown on \(name).")
                .fontWeight(.medium)
                .lineSpacing(2)
                .padding(.top, 12)
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Pairing PIN", text: $pin, prompt: Text("– – – –"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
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
            Text("Only pair a device you recognise.")
                .font(.callout).foregroundStyle(Color.hostDetail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor
struct AccessIssue: View {
    @ObservedObject var model: HostPanelModel
    let message: String

    var body: some View {
        HStack {
            Label(message, systemImage: "exclamationmark.circle")
                .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            if model.permission != nil {
                Spacer()
                Button("Open System Settings…", action: model.openSettings)
            }
        }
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
        row("Display", "display", model.sharedDisplay?.title ?? "")
        row("Keyboard and mouse", "keyboard", model.access.input ? "On" : "Off")
        row("System audio", "speaker.wave.2", model.access.audio ? "On" : "Off")
        let clipboard = sharing.permissions.direction(.sendText, .receiveText)
        let automatic = !sharing.permissions.isDisjoint(with: [.sendText, .receiveText])
        row("Clipboard", "list.clipboard", automatic ? "Automatic · \(clipboard)" : clipboard)
        row("Files", "folder", sharing.permissions.direction(.sendFiles, .receiveFiles))
        Text("Change saved access in Paired Devices. Stop Sharing pauses sharing until the next connection.")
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
