import SwiftUI

extension ClientSharing {
    package var summary: String {
        switch state {
        case .connecting: "Checking sharing permissions…"
        case .connected:
            "Clipboard · \(model.permissions.direction(.sendText, .receiveText))\nFiles · \(model.permissions.direction(.sendFiles, .receiveFiles))"
        case .denied: "Sharing is off for this Mac."
        case .unavailable: "Couldn’t reach sharing. Try again."
        case .ended: "Sharing stopped. Reconnect to share again."
        }
    }
}

@MainActor
package struct ClientSharingPanel: View {
    @ObservedObject private var sharing: ClientSharing
    @ObservedObject private var model: HostSharingModel
    @Environment(\.colorScheme) private var appearance
    private let host: String
    private let window: NSWindow?
    private let close: () -> Void
    @State private var confirmingStop = false

    package init(sharing: ClientSharing, host: String, window: NSWindow?, close: @escaping () -> Void) {
        self.sharing = sharing
        model = sharing.model
        self.host = host
        self.window = window
        self.close = close
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 7) {
                Text("Clipboard & Files").font(.system(size: 15, weight: .semibold))
                    .fixedSize()
                Spacer()
                if sharing.state == .connected {
                    Circle().fill(.green).frame(width: 8, height: 8).accessibilityHidden(true)
                    Text(verbatim: host).foregroundStyle(Color.hostDetail)
                        .lineLimit(1).truncationMode(.middle).help(host)
                }
                Button(action: close) { Image(systemName: "xmark").frame(width: 20, height: 20) }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel("Close")
            }
            content.fixedSize(horizontal: false, vertical: true)
            if sharing.state == .connected {
                HStack {
                    Label("Saved on \(host)", systemImage: "lock").foregroundStyle(Color.hostDetail)
                        .lineLimit(1).truncationMode(.middle).help(host)
                    Spacer()
                    Button("Stop Sharing…") { confirmingStop = true }.fixedSize()
                }
            }
        }
        .font(.system(size: 12))
        .padding(16)
        .frame(width: 362)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
        .alert("Stop Sharing with \(host)?", isPresented: $confirmingStop) {
            Button("Cancel", role: .cancel) {}
            Button("Stop Sharing", role: .destructive) { sharing.stop() }
        } message: {
            Text("This cancels unfinished transfers. Your desktop stays connected. Your saved settings apply next time you connect.")
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 11) {
            switch sharing.state {
            case .connecting:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Checking permissions with \(host)…")
                    Spacer()
                    Button("Cancel", action: sharing.stop)
                }
            case .unavailable:
                Text("Couldn’t reach sharing on \(host). Check the connection and try again. Your desktop is still connected.")
                Button("Try Again", action: sharing.retry)
            case .denied:
                Text("Sharing is off for this Mac. Change access in Paired Devices on \(host).")
                    .foregroundStyle(Color.hostDetail)
            case .ended:
                Text("Sharing stopped. The desktop stays connected. Your saved settings apply next time you connect.")
                    .foregroundStyle(Color.hostDetail)
            case .connected:
                live
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var live: some View {
        let permissions = model.permissions
        VStack(spacing: 0) {
            row("Clipboard", icon: "list.clipboard", direction: permissions.direction(.sendText, .receiveText)) {
                switch model.notice {
                case .textSent: Text("Sent to \(host)")
                case .textCopied: Text("Copied from \(host)")
                default: EmptyView()
                }
            } action: {
                if !permissions.isDisjoint(with: [.sendText, .receiveText]) {
                    Label("Automatic", systemImage: "checkmark.circle")
                        .foregroundStyle(appearance == .dark ? .green : Color(red: 0.01, green: 0.43, blue: 0.24))
                        .fixedSize()
                }
            }
            Divider()
            row("Files", icon: "folder", direction: permissions.direction(.sendFiles, .receiveFiles)) {
                if permissions.contains(.receiveFiles) { Text("Save to Downloads/Daylight").font(.callout) }
            } action: {
                if permissions.contains(.sendFiles) {
                    Button("Send File…") { model.chooseFile(presenting: window) }
                        .disabled(!model.canSendFile)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
        if let file = model.incoming {
            SharingTransferRow(model: model, file: file, deviceName: host)
            if file.state == .saved && file.displayName != file.name {
                Text("Both copies kept. The original file is unchanged.")
            }
        }
        if let file = model.outgoing { SharingTransferRow(model: model, file: file, deviceName: host) }
        if case .error(let message) = model.notice {
            Label(message, systemImage: "exclamationmark.circle")
        }
        if permissions != HostAccess.all.sharing {
            Text("Change access for this Mac in Paired Devices on \(host).")
                .foregroundStyle(Color.hostDetail)
        }
    }

    private func row(_ name: String, icon: String, direction: String,
                     @ViewBuilder detail: () -> some View, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon).font(.title3).foregroundStyle(Color.accentColor)
                .frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.body.weight(.semibold))
                Text(direction).foregroundStyle(Color.hostDetail)
                detail().foregroundStyle(Color.hostDetail).lineLimit(2)
            }
            Spacer(minLength: 0)
            action()
        }
        .padding(.vertical, 9)
    }
}
