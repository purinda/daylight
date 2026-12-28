import SwiftUI

extension SharingPermissions {
    func direction(_ send: Self, _ receive: Self) -> String {
        if contains(send) { return contains(receive) ? "Both directions" : "Send only" }
        return contains(receive) ? "Receive only" : "Off"
    }

    func hint(for deviceName: String) -> String {
        var hints: [String] = []
        if !isDisjoint(with: [.sendText, .receiveText]) {
            hints.append("Newly copied text syncs automatically.")
        }
        if contains(.receiveFiles) { hints.append("Incoming files save to Downloads/Daylight and stay closed.") }
        else if contains(.sendFiles) { hints.append("Choose a file to send to \(deviceName).") }
        return hints.joined(separator: " ")
    }
}

@MainActor
struct HostSharingControls: View {
    @ObservedObject var model: HostSharingModel
    let deviceName: String

    private var syncsText: Bool {
        !model.permissions.isDisjoint(with: [.sendText, .receiveText])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Clipboard", icon: "list.clipboard") {
                let direction = model.permissions.direction(.sendText, .receiveText)
                Text(syncsText ? "Automatic · \(direction)" : direction)
                    .foregroundStyle(.secondary)
            }
            Divider()
            row("Files", icon: "folder") {
                Text(model.permissions.direction(.sendFiles, .receiveFiles))
                    .foregroundStyle(.secondary)
                if model.permissions.contains(.sendFiles) {
                    Button { model.chooseFile() } label: { Text("Send File…").frame(minWidth: 85) }
                        .disabled(!model.canSendFile)
                        .padding(.leading, 8)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                if let file = model.incoming { SharingTransferRow(model: model, file: file, deviceName: deviceName) }
                if let file = model.outgoing { SharingTransferRow(model: model, file: file, deviceName: deviceName) }
                if case .error(let message) = model.notice {
                    Label(message, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                } else if model.incoming == nil && model.outgoing == nil {
                    Text(hint).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 8)
        }
    }

    private var hint: String {
        let grants = model.permissions
        if grants.isEmpty { return "Both devices must use compatible versions of Daylight and allow sharing." }
        return grants.hint(for: deviceName)
    }

    private func row(_ title: String, icon: String, @ViewBuilder controls: () -> some View) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 19)
                .accessibilityHidden(true)
            Text(title)
            Spacer()
            controls()
        }
        .font(.body)
        .frame(minHeight: 52)
    }
}

extension SharingDestination {
    var folderPath: String {
        switch self {
        case .macDownloads: "Finder › Downloads › Daylight"
        case .iPhoneReceived: "Files › Browse › On My iPhone › Daylight › Received"
        case .iPadReceived: "Files › Browse › On My iPad › Daylight › Received"
        }
    }

    fileprivate var deviceSymbol: String {
        switch self {
        case .macDownloads: "desktopcomputer"
        case .iPhoneReceived: "iphone"
        case .iPadReceived: "ipad"
        }
    }
}

@MainActor
struct SharingTransferRow: View {
    @ObservedObject var model: HostSharingModel
    let file: HostFileTransfer
    let deviceName: String

    private var status: String {
        switch file.state {
        case .active: file.id.direction == .incoming ? "Receiving" : "Sending"
        case .saved: "Saved to Downloads/Daylight"
        case .sent: "Sent to \(deviceName)"
        case .declined: "Declined"
        case .cancelled: "Cancelled"
        }
    }

    private var progress: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            ProgressView(value: model.progress(for: file))
                .accessibilityLabel("File progress")
        }
    }

    var body: some View {
        let title = Text(verbatim: file.displayName).fontWeight(.semibold).truncationMode(.middle).lineLimit(1)
        let detail = Text(verbatim: status).foregroundStyle(.secondary).lineLimit(2)
        HStack(spacing: 10) {
            Image(systemName: file.state == .saved || file.state == .sent ? "checkmark.circle" : "doc.text")
                .foregroundStyle(Color.accentColor)
                .font(.title2)
                .accessibilityHidden(true)
            if file.state == .active {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) { title; detail }
                            .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
                        progress.frame(width: 136)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        title
                        let size = ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)
                        Text(verbatim: "\(status) · \(size)").foregroundStyle(.secondary)
                        progress
                    }
                }
                .help(file.displayName)
                Button("Cancel") { model.cancel(file.id) }
                    .accessibilityLabel("Cancel transfer of \(file.displayName)")
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { title; detail }.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 2) { title; detail }
                    }
                    let destinations = file.sentDestinations
                    if destinations.count > 1 {
                        Text("Find it on the receiving device")
                            .font(.callout.weight(.medium))
                            .padding(.top, 3)
                    }
                    ForEach(destinations, id: \.self) { destination in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: destinations.count > 1 ? destination.deviceSymbol : "folder")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 16)
                                .accessibilityHidden(true)
                            Text(verbatim: destination.folderPath)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel(destination.folderPath.replacingOccurrences(of: " › ", with: ", "))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(file.displayName)
                Button("Dismiss", systemImage: "xmark") { model.dismissTransfer(file.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss \(file.displayName)")
                    .help("Dismiss")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }
}
