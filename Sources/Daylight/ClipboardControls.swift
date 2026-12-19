import DaylightClipboard
#if arch(arm64)
import DaylightHosting
#endif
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
    let canSend: Bool
    let canReceive: Bool
    let busy: Bool
    let issue: Bool

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "clipboard").font(.system(size: 14, weight: .medium))
            VStack(spacing: 0) {
                arrow(active: canSend)
                arrow(active: canReceive).scaleEffect(x: -1, y: 1)
            }
            if issue {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10)).foregroundStyle(.orange)
            } else if busy {
                Image(systemName: "clock").font(.system(size: 10))
            }
        }
        .frame(width: 46, height: 24)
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

#if arch(arm64)
@MainActor
struct NativeSharingControls: View {
    @ObservedObject var sharing: ClientSharing
    let session: SessionModel
    let host: SavedComputer
    let controls: StreamControls
    @State private var showing = false

    var body: some View {
        Button {
            session.releaseInput()
            controls.hold(.popover, true)
            showing = true
        } label: {
            ClipboardGlyph(canSend: sharing.canSend, canReceive: sharing.canReceive,
                           busy: sharing.state == .connecting, issue: sharing.state == .unavailable)
        }
        .buttonStyle(StreamButtonStyle(active: showing))
        .help(sharing.summary)
        .accessibilityLabel("Clipboard & Files")
        .accessibilityValue(sharing.summary)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            ClientSharingPanel(sharing: sharing, host: host.name, window: (session.surface as? NSView)?.window) {
                showing = false
            }
            .presentationBackground(PanelStyle.background)
        }
        .onChange(of: showing) { _, visible in
            if !visible { controls.hold(.popover, false) }
        }
    }
}
#endif

@MainActor
struct ClipboardControls: View {
    @ObservedObject var link: SharedClipboard
    @ObservedObject var session: SessionModel
    let host: SavedComputer
    let controls: StreamControls
    @State private var username = ""
    @State private var showing = false

    var body: some View {
        let state = ClipboardAvailability(enabled: link.enabled, ready: link.ready, busy: link.busy,
                                          status: link.status, sunshinePaste: session.sunshinePaste)
        let saved = session.clipboardAccounts[host]
        Button {
            session.releaseInput()
            controls.hold(.popover, true)
            username = session.clipboardUser ?? saved?.user ?? NSUserName()
            showing = true
        } label: {
            ClipboardGlyph(canSend: state.canSend, canReceive: state.ready,
                           busy: state.busy && !state.ready, issue: state.issue)
        }
        .buttonStyle(StreamButtonStyle(active: showing))
        .help(state.help)
        .accessibilityLabel("Clipboard")
        .accessibilityValue(state.help)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            ClipboardPanel(state: state, host: host.endpoint.host, attemptedUser: session.clipboardUser,
                           automatic: saved?.autoConnect == true, username: $username,
                           sunshinePaste: $session.sunshinePaste, close: { showing = false },
                           connect: { session.enableClipboard(user: username, remember: $0) },
                           remember: { session.saveClipboardAccount(for: host, user: username, autoConnect: true) },
                           disable: session.disableClipboard, fetch: link.fetch)
                .presentationBackground(PanelStyle.background)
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
    let automatic: Bool
    @Binding var username: String
    @Binding var sunshinePaste: Bool
    let close: () -> Void
    let connect: (Bool) -> Void
    let remember: () -> Void
    let disable: () -> Void
    let fetch: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("Clipboard").font(.headline)
                Spacer()
                Button(action: close) { Image(systemName: "xmark.circle.fill").font(.title3) }
                    .buttonStyle(.plain).foregroundStyle(PanelStyle.detail)
                    .keyboardShortcut(.cancelAction).accessibilityLabel("Close")
            }
            ViewThatFits(in: .vertical) {
                settings.fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    settings.fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            actions
        }
        .font(.system(size: 12))
        .padding(16)
        .frame(minWidth: 300, idealWidth: 354, maxWidth: 354, maxHeight: 540)
        .background(PanelStyle.background)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 11) {
            VStack(spacing: 9) {
                direction("arrow.right", "Mac → Linux", "⌘V", state.outbound, active: state.canSend)
                direction("arrow.left", "Linux → Mac", "⌘C", state.inbound, active: state.ready)
            }
            .padding(11)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
            if !state.ready {
                Toggle("Type Mac text when SSH is unavailable", isOn: $sunshinePaste)
                    .toggleStyle(.switch).controlSize(.small)
                Text(sunshinePaste
                     ? "Types up to 1,024 bytes of printable ASCII using US keys. Use a US layout on Linux. Tabs and line breaks need confirmation."
                     : "⌘C and ⌘V use the Linux clipboard while SSH is unavailable.")
                    .foregroundStyle(PanelStyle.detail)
            }
            Divider()
            HStack(alignment: .firstTextBaseline) {
                Label("Two-way SSH", systemImage: "lock").fontWeight(.semibold)
                Spacer()
                Text(verbatim: host).foregroundStyle(PanelStyle.detail)
                    .multilineTextAlignment(.trailing).textSelection(.enabled)
            }
            if state.ready {
                LabeledContent("Linux username", value: attemptedUser ?? username)
                HStack {
                    Text(automatic ? "Connects automatically." : "Only this session.")
                        .foregroundStyle(PanelStyle.detail)
                    Spacer()
                    if !automatic {
                        Button("Remember", action: remember)
                            .help("Use this account whenever you stream this computer.")
                    }
                }
            } else {
                LabeledContent("Linux username") {
                    if state.busy {
                        Text(verbatim: username).lineLimit(1).truncationMode(.middle)
                    } else {
                        TextField("Linux username", text: $username)
                            .labelsHidden().textFieldStyle(.roundedBorder)
                    }
                }
                if !state.busy && !username.isEmpty && !validAccount {
                    Text("Enter just the Linux username, without spaces or a host.")
                        .foregroundStyle(PanelStyle.detail)
                }
                Text("Use the Linux desktop account with SSH key login and Python 3.8 or later.")
                    .foregroundStyle(PanelStyle.detail)
                Text("Use a trusted network. Daylight remembers the first SSH host key and blocks changes.")
                    .foregroundStyle(PanelStyle.detail)
                    .help("Use a trusted network the first time. Sunshine pairing doesn’t verify the SSH host key.")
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
        }
    }

    private var validAccount: Bool {
        ClipboardAccount.validUser(username, host: host) != nil
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !state.enabled && !automatic {
                Text("Remember the username to connect automatically next time you stream this computer.")
                    .foregroundStyle(PanelStyle.detail)
            }
            HStack {
                if state.enabled || automatic {
                    Button("Disable SSH", action: disable)
                        .help("Disconnect and turn off automatic connections for this computer.")
                } else {
                    Button("Just Once") { connect(false) }.disabled(!validAccount)
                }
                Spacer()
                if state.ready {
                    Button("Get Linux Clipboard", action: fetch).disabled(state.busy)
                } else if !state.busy {
                    Button(state.enabled ? "Retry" : (automatic ? "Connect Now" : "Enable & Remember")) {
                        connect(!state.enabled || automatic)
                    }
                        .buttonStyle(.borderedProminent)
                        .disabled(!validAccount)
                        .accessibilityHint("A new SSH host key is remembered on this Mac for future connections.")
                }
            }
            Text("SSH supports up to 32 KiB of Unicode text. Avoid secrets. Clipboard history may retain text.")
                .font(.caption).foregroundStyle(PanelStyle.detail)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func direction(_ icon: String, _ title: String, _ key: String, _ detail: String, active: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).fontWeight(active ? .bold : .regular)
                .foregroundStyle(active ? Color.accentColor : PanelStyle.detail)
            Text(title).fontWeight(.medium)
            Spacer()
            Text(detail).foregroundStyle(active ? Color.primary : PanelStyle.detail)
            Text(key).font(.caption.monospaced()).foregroundStyle(PanelStyle.detail)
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
                    .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 12))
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
