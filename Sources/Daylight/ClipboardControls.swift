import DaylightClipboard
import SwiftUI

/// A transport issue does not mean both directions are unavailable.
struct ClipboardAvailability {
    let enabled: Bool
    let ready: Bool
    let busy: Bool
    let status: String
    let sunshinePaste: Bool

    var canSend: Bool { ready || sunshinePaste }
    var issue: Bool { enabled && !ready && !busy }
    var outbound: String { ready ? "Shared clipboard" : (sunshinePaste ? "Sunshine keys" : "Off") }
    var inbound: String { ready ? "Shared clipboard" : "Requires SSH" }
    var help: String {
        var lines = ["Mac → Linux · \(outbound)", "Linux → Mac · \(inbound)"]
        if enabled { lines.append(status) }
        return lines.joined(separator: "\n")
    }
}

struct ClipboardGlyph: View {
    let state: ClipboardAvailability

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "clipboard").font(.system(size: 14, weight: .medium))
            VStack(spacing: 0) {
                arrow(active: state.canSend)
                arrow(active: state.ready).scaleEffect(x: -1, y: 1)
            }
            if state.issue {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10)).foregroundStyle(.orange)
            } else if state.busy && !state.ready {
                Image(systemName: "clock").font(.system(size: 10))
            }
        }
        .padding(.horizontal, 5).frame(height: 24)
    }

    private func arrow(active: Bool) -> some View {
        Path { path in
            path.move(to: CGPoint(x: 1, y: 4.5))
            if !active {
                path.addLine(to: CGPoint(x: 2, y: 4.5))
                path.move(to: CGPoint(x: 5, y: 4.5))
                path.addLine(to: CGPoint(x: 6, y: 4.5))
                path.move(to: CGPoint(x: 9, y: 4.5))
            }
            path.addLine(to: CGPoint(x: 12, y: 4.5))
            path.move(to: CGPoint(x: 9, y: 1.5))
            path.addLine(to: CGPoint(x: 12, y: 4.5))
            path.addLine(to: CGPoint(x: 9, y: 7.5))
        }
        .stroke(active ? Color.mint : Color.white.opacity(0.55),
                style: StrokeStyle(lineWidth: active ? 1.6 : 1.1, lineCap: .round, lineJoin: .round))
        .frame(width: 13, height: 9)
    }
}

@MainActor
struct ClipboardControls: View {
    @ObservedObject var link: SharedClipboard
    @ObservedObject var session: SessionModel
    let host: SavedComputer
    let controls: StreamControls
    let panelScheme: ColorScheme
    @Binding var username: String
    @Binding var attemptedUser: String?
    @State private var showing = false

    var body: some View {
        let state = ClipboardAvailability(enabled: link.enabled, ready: link.ready, busy: link.busy,
                                          status: link.status, sunshinePaste: session.sunshinePaste)
        Button {
            session.releaseInput()
            controls.hold(.popover, true)
            showing = true
        } label: {
            ClipboardGlyph(state: state)
        }
        .buttonStyle(StreamButtonStyle(active: showing))
        .help(state.help)
        .accessibilityLabel("Clipboard")
        .accessibilityValue(state.help)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            ClipboardPanel(state: state, host: host.endpoint.host, attemptedUser: attemptedUser, username: $username,
                           sunshinePaste: $session.sunshinePaste, close: { showing = false },
                           connect: {
                               attemptedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
                               session.enableClipboard(user: username)
                           },
                           disable: session.disableClipboard, fetch: link.fetch)
                .foregroundStyle(.primary)
                .environment(\.colorScheme, panelScheme)
        }
        .onChange(of: showing) { _, visible in
            if !visible {
                controls.hold(.popover, false)
                session.cancelClipboard()
            }
        }
    }
}

struct ClipboardPanel: View {
    let state: ClipboardAvailability
    let host: String
    let attemptedUser: String?
    @Binding var username: String
    @Binding var sunshinePaste: Bool
    let close: () -> Void
    let connect: () -> Void
    let disable: () -> Void
    let fetch: () -> Void
    @State private var showingSetup = false

    private var setupCommand: String? {
        SharedClipboard.setupCommand(host: host, user: username.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("Clipboard").font(.headline)
                Spacer()
                Button(action: close) { Image(systemName: "xmark.circle.fill").font(.title3) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction).accessibilityLabel("Close")
            }
            if !showingSetup || state.ready {
                VStack(spacing: 9) {
                    direction("arrow.right", "Mac → Linux", "⌘V", state.outbound, active: state.canSend)
                    direction("arrow.left", "Linux → Mac", "⌘C", state.inbound, active: state.ready)
                }
                .padding(11)
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
            }
            if !state.ready && !showingSetup {
                Toggle("Type Mac text when SSH is unavailable", isOn: $sunshinePaste)
                    .toggleStyle(.switch).controlSize(.small)
                Text(sunshinePaste
                     ? "Types up to 1,024 bytes of printable ASCII using US keys. Use a US layout on Linux. Tabs and line breaks need confirmation."
                     : "⌘C and ⌘V use the Linux clipboard while SSH is unavailable.")
                    .foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Label("Two-way SSH", systemImage: "lock").fontWeight(.semibold)
                Spacer()
                Text(host).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            }
            if !state.ready {
                LabeledContent("Linux username") {
                    TextField("Linux username", text: $username)
                        .labelsHidden().textFieldStyle(.roundedBorder)
                        .disabled(state.busy)
                }
                Text("Use the account logged in to the Linux desktop. SSH key login and Python 3.8 or later are required.")
                    .foregroundStyle(.secondary)
            }
            if state.enabled {
                HStack(alignment: .firstTextBaseline) {
                    if state.busy { ProgressView().controlSize(.small) }
                    if state.issue { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    VStack(alignment: .leading, spacing: 3) {
                        if state.issue, let attemptedUser, !attemptedUser.isEmpty {
                            Text("Last attempt as \(attemptedUser)").fontWeight(.semibold).lineLimit(1)
                        }
                        Text(state.status).fontWeight(.medium)
                    }
                }
            }
            HStack {
                if state.enabled { Button("Disable SSH", action: disable) }
                Spacer()
                if state.ready {
                    Button("Get Linux Clipboard", action: fetch).disabled(state.busy)
                } else {
                    Button(state.enabled ? "Retry" : "Enable for This Session", action: connect)
                        .buttonStyle(.borderedProminent)
                        .disabled(state.busy || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if !state.ready {
                DisclosureGroup("Check SSH in Mac Terminal", isExpanded: $showingSetup) {
                    if let command = setupCommand {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("Run this on your Mac. Compare the fingerprint independently on Linux before trusting a new key. Stop if the key changed.")
                            Text(verbatim: command)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .padding(.top, 5)
                    } else {
                        Text("Check the computer address and enter a valid Linux username.")
                    }
                }
            }
            Text("SSH supports up to 32 KiB of Unicode text. Avoid secrets. Clipboard history may retain text.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .font(.system(size: 12))
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 322)
        .padding(16)
        .onChange(of: state.ready) { _, ready in if ready { showingSetup = false } }
    }

    private func direction(_ icon: String, _ title: String, _ key: String, _ detail: String, active: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).fontWeight(active ? .bold : .regular)
                .foregroundStyle(active ? Color.accentColor : .secondary)
            Text(title).fontWeight(.medium)
            Spacer()
            Text(detail).foregroundStyle(active ? .primary : .secondary)
            Text(key).font(.caption.monospaced()).foregroundStyle(.secondary)
        }
    }
}

@MainActor
struct ClipboardStatus: View {
    @ObservedObject var link: SharedClipboard
    @ObservedObject var session: SessionModel
    @State private var message: String?

    private struct Notice: Equatable {
        let status: String
        let busy: Bool
    }

    var body: some View {
        ZStack {
            if let text = session.pasteNotice?.message ?? message {
                Label(text, systemImage: "clipboard")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(Color.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.22)))
                    .shadow(color: .black.opacity(0.3), radius: 8)
            }
        }
        .frame(maxWidth: 420)
        .allowsHitTesting(false)
        .onChange(of: link.ready) { _, ready in
            if ready { session.dismissPasteNotice() }
        }
        .task(id: session.pasteNotice?.id) {
            guard let notice = session.pasteNotice else { return }
            message = nil
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            if session.pasteNotice?.id == notice.id { session.dismissPasteNotice() }
        }
        .task(id: Notice(status: link.status, busy: link.busy)) {
            message = nil
            guard link.enabled, !link.status.isEmpty else { return }
            if link.busy {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            message = link.status
            do { try await Task.sleep(for: .seconds(link.ready ? 3 : 5)) } catch { return }
            message = nil
        }
    }
}
