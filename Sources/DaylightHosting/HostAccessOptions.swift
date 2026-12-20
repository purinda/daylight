import SwiftUI

/// Pairing and Paired Devices edit the same choices, always from the host's perspective.
struct HostAccessOptions: View {
    let name: String
    @Binding var access: HostAccess
    var inputAvailable = true

    private var note: String {
        if !access.connections { return "This device stays paired. Its settings are kept while access is blocked." }
        if access.sharing.isEmpty { return "Clipboard and file sharing are off for this device." }
        return access.sharing.hint(for: name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            VStack(spacing: 0) {
                option("Allow Connections", "display", $access.connections).fontWeight(.medium)
                Divider()
                VStack(spacing: 0) {
                    option("Keyboard and mouse", "keyboard", $access.input)
                        .disabled(!inputAvailable)
                    Divider()
                    option("System audio", "speaker.wave.2", $access.audio)
                    Divider()
                    Grid(horizontalSpacing: 12, verticalSpacing: 0) {
                        GridRow {
                            Text("Sharing").fontWeight(.semibold).frame(maxWidth: .infinity, alignment: .leading)
                            Text("Mac → Device").font(.callout).foregroundStyle(Color.hostDetail)
                            Text("Device → Mac").font(.callout).foregroundStyle(Color.hostDetail)
                        }
                        .frame(minHeight: 36)
                        directions("Clipboard", "list.clipboard", .sendText, .receiveText)
                        Divider().gridCellUnsizedAxes(.horizontal)
                        directions("Files", "folder", .sendFiles, .receiveFiles)
                    }
                }
                .disabled(!access.connections)
                .foregroundStyle(access.connections ? Color.primary : Color.hostDetail)
            }
            .font(.system(size: 14))
            .padding(.horizontal, 14)
            .padding(.top, 3)
            .padding(.bottom, 9)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            Text(note).font(.callout).foregroundStyle(Color.hostDetail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func option(_ title: String, _ symbol: String, _ value: Binding<Bool>) -> some View {
        Toggle(isOn: value) { label(title, symbol) }
            .toggleStyle(.switch)
            .tint(Color.accentColor)
            .frame(minHeight: 40)
    }

    private func label(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(.tint).accessibilityHidden(true)
            Text(title)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func directions(_ title: String, _ symbol: String,
                            _ send: SharingPermissions, _ receive: SharingPermissions) -> some View {
        GridRow {
            label(title, symbol)
            Toggle("Send \(title) to \(name)", isOn: permission(send)).labelsHidden()
            Toggle("Receive \(title) from \(name)", isOn: permission(receive)).labelsHidden()
        }
        .toggleStyle(.checkbox)
        .frame(minHeight: 36)
    }

    private func permission(_ direction: SharingPermissions) -> Binding<Bool> {
        Binding(get: { access.sharing.contains(direction) }, set: { enabled in
            if enabled { access.sharing.insert(direction) } else { access.sharing.remove(direction) }
        })
    }
}

struct HostCertificate: View {
    let fingerprint: Data
    var compact = false

    var body: some View {
        let hex = fingerprint.map { String(format: "%02X", $0) }
        DisclosureGroup {
            let lines = stride(from: 0, to: hex.count, by: 8).map {
                hex.dropFirst($0).prefix(8).joined(separator: " ")
            }
            Text(verbatim: lines.joined(separator: "\n"))
                .textSelection(.enabled)
                .font(.system(size: 11, design: .monospaced))
                .lineSpacing(3)
                .padding(.top, 4)
        } label: {
            let label = Text("Certificate").font(.callout)
            let prefix = Text(verbatim: hex.prefix(6).joined(separator: " "))
                .font(.system(size: 11, design: .monospaced))
            Group {
                if compact {
                    VStack(alignment: .leading, spacing: 3) { label; prefix }
                } else {
                    HStack(spacing: 5) { label; prefix }
                }
            }
            .foregroundStyle(Color(nsColor: .linkColor))
        }
        .fixedSize()
    }
}
