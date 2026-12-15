import DaylightClipboard
import SwiftUI

@MainActor
struct ClipboardControls: View {
    @ObservedObject var link: SharedClipboard
    let session: SessionModel
    let host: SavedComputer
    let controls: FullScreenControls
    @Binding var username: String
    @State private var showing = false

    private var icon: String {
        if link.ready { return "checkmark.circle.fill" }
        if link.enabled && !link.busy { return "exclamationmark.triangle" }
        return "doc.on.clipboard"
    }

    var body: some View {
        Button {
            // Editing an SSH username must use macOS text editing, including ⌘C/V.
            session.releaseInput()
            controls.hold(.popover, true)
            showing = true
        } label: {
            Label(link.ready ? "Sharing" : "Clipboard", systemImage: icon)
                .fixedSize()
        }
        .buttonStyle(.borderless)
        .foregroundStyle(link.ready ? Color.accentColor : .primary)
        .help("Shared Clipboard · \(link.enabled ? link.status : "Off")")
        .accessibilityLabel("Shared Clipboard")
        .accessibilityValue(link.enabled ? link.status : "Off")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            panel
        }
        .onChange(of: showing) { _, visible in
            if !visible {
                controls.hold(.popover, false)
                session.cancelClipboard()
            }
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Shared Clipboard").font(.headline)
                Spacer()
                Button("Done") { showing = false }.keyboardShortcut(.cancelAction)
            }
            Text("⌘C copies selected Linux text to this Mac. ⌘V pastes text from this Mac into Linux. Sharing lasts for this session only.")
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                GridRow {
                    Text("Computer").foregroundStyle(.secondary)
                    Text(host.endpoint.host).fixedSize(horizontal: false, vertical: true)
                }
                if !link.ready {
                    GridRow {
                        Text("Linux username").foregroundStyle(.secondary)
                        TextField("Linux username", text: $username)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .disabled(link.busy)
                    }
                }
            }
            if !link.ready {
                Text("Use your Linux desktop account. First verify the SSH host key in Terminal and check that key-based login works without a password. The helper needs Python 3.8 or later.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if link.enabled {
                HStack {
                    if link.busy { ProgressView().controlSize(.small) }
                    Text(link.status)
                        .foregroundStyle(link.ready || link.busy ? Color.primary : .orange)
                }
            }
            Text("Plain text only, up to 32 KiB. Clipboard history on either computer may keep sensitive text.")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            HStack {
                if link.enabled {
                    Button("Disable") { session.disableClipboard() }
                }
                Spacer()
                if link.ready {
                    Button("Get Linux Clipboard") { link.fetch() }
                        .disabled(link.busy)
                        .help("Bring the current Linux clipboard to this Mac once.")
                } else {
                    Button(link.enabled ? "Retry" : "Enable for This Session") {
                        session.enableClipboard(user: username)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(link.busy || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 340)
        .padding(18)
    }
}

@MainActor
struct ClipboardStatus: View {
    @ObservedObject var link: SharedClipboard
    let reminder: UUID
    @State private var message: String?

    private struct Notice: Equatable {
        let status: String
        let busy: Bool
        let reminder: UUID
    }

    var body: some View {
        ZStack {
            if let message {
                Label(message, systemImage: "doc.on.clipboard")
                    .font(.callout.weight(.medium))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.2), radius: 8)
            }
        }
        .frame(maxWidth: 420)
        .allowsHitTesting(false)
        .task(id: Notice(status: link.status, busy: link.busy, reminder: reminder)) {
            message = nil
            guard link.enabled, !link.status.isEmpty else { return }
            if link.busy {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            message = link.status
            do { try await Task.sleep(for: .seconds(link.ready ? 3 : 6)) } catch { return }
            message = nil
        }
    }
}
