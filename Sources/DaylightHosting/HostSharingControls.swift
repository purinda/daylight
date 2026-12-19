import SwiftUI

extension SharingPermissions {
    func direction(_ send: Self, _ receive: Self) -> String {
        if contains(send) { return contains(receive) ? "Both directions" : "Send only" }
        return contains(receive) ? "Receive only" : "Off"
    }
}

@MainActor
struct HostSharingControls: View {
    @ObservedObject var model: HostSharingModel
    let deviceName: String

    var body: some View {
        let presented = model.prompt
        VStack(alignment: .leading, spacing: 0) {
            row("Clipboard", icon: "list.clipboard", sending: .sendText, receiving: .receiveText,
                button: "Send Text…", disabled: model.usingClipboard, action: model.previewText)
            Divider()
            row("Files", icon: "folder", sending: .sendFiles, receiving: .receiveFiles,
                button: "Send File…", disabled: model.outgoing?.state == .active, action: model.chooseFile)
            VStack(alignment: .leading, spacing: 6) {
                if let file = model.incoming { transfer(file) }
                if let file = model.outgoing { transfer(file) }
                message.foregroundStyle(.secondary)
            }
            .padding(.top, 8)
        }
        .sheet(item: Binding(get: { model.prompt }, set: { new in
            if new == nil, let presented { model.dismiss(presented) }
        })) { request in
            HostSharingSheet(model: model, deviceName: deviceName, prompt: request)
                .id(request.id)
                .presentationBackground(Color(nsColor: .windowBackgroundColor))
        }
    }

    private func row(_ title: String, icon: String, sending: SharingPermissions, receiving: SharingPermissions,
                     button: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        let send = model.permissions.contains(sending)
        return HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 19)
                .accessibilityHidden(true)
            Text(title)
            Spacer()
            Text(model.permissions.direction(sending, receiving))
                .foregroundStyle(.secondary)
            if send {
                Button(action: action) { Text(button).frame(minWidth: 85) }
                    .disabled(disabled)
                    .padding(.leading, 8)
            }
        }
        .font(.body)
        .frame(minHeight: 52)
    }

    @ViewBuilder private var message: some View {
        switch model.notice {
        case .textSent:
            Text("Text sent to \(deviceName)")
        case .textCopied:
            Text("Copied text from \(deviceName)")
        case .error(let message):
            Label(message, systemImage: "exclamationmark.circle")
        case nil:
            if model.incoming == nil && model.outgoing == nil {
                Text(model.permissions.isEmpty
                     ? "Both devices must use compatible versions of Daylight and allow sharing."
                     : "Only approved directions are available. Nothing is sent automatically.")
            }
        }
    }

    private func status(for file: HostFileTransfer) -> String {
        switch file.state {
        case .active: return file.id.direction == .incoming ? "Receiving" : "Sending"
        case .saved: return file.folder.map { "Saved to \($0.lastPathComponent)" } ?? "Saved"
        case .sent: return "Sent to \(deviceName)"
        case .declined: return "Declined"
        case .cancelled: return "Cancelled"
        case .chooseFolder(let reason): return reason
        }
    }

    private func transfer(_ file: HostFileTransfer) -> some View {
        let title = Text(verbatim: file.name).fontWeight(.semibold).truncationMode(.middle).lineLimit(1)
        let detail = Text(verbatim: status(for: file)).foregroundStyle(.secondary).lineLimit(2)
        return HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .foregroundStyle(Color.accentColor)
                .font(.title2)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { title; detail }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 2) { title; detail }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(file.name)
            switch file.state {
            case .active:
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    ProgressView(value: model.progress(for: file))
                        .accessibilityLabel("File progress")
                }
                .frame(minWidth: 50, idealWidth: 136, maxWidth: 136)
                Button("Cancel") { model.cancel(file.id) }
            case .chooseFolder:
                Button("Cancel") { model.cancel(file.id) }
                Button("Choose Folder…") { model.chooseFolder(for: file.id) }
            default:
                Button("Dismiss", systemImage: "xmark") { model.dismissTransfer(file.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Dismiss")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }
}
