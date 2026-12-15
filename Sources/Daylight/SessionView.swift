import AppKit
import DaylightClipboard
import DaylightDesktop
import SwiftUI

@MainActor
struct SessionView: View {
    @ObservedObject var session: SessionModel
    let desktop: DesktopView
    let host: SavedComputer
    @StateObject private var controls = FullScreenControls()
    @State private var showStats = false
    @State private var waitingForPicture = false
    @State private var username = NSUserName()

    var body: some View {
        ZStack(alignment: .top) {
            ZStack {
                Color.black
                DesktopSurface(desktop: desktop)
                    .allowsHitTesting(session.captured)
                if session.phase == .playing && !session.captured {
                    Button { session.captureInput() } label: {
                        Text("Click to control \(host.name)")
                            .font(.headline)
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.bottom, 24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if waitingForPicture {
                    Text("Waiting for video. Check the Linux display and Sunshine’s encoder if the picture stays blank.")
                        .padding().frame(maxWidth: 380)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if showStats && session.phase == .playing {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        SessionStatistics(size: desktop.frameSize, fps: desktop.presentedFPS, rtt: session.roundTrip)
                    }
                    .onTapGesture { showStats = false }
                    .padding(.top, controls.revealed ? controls.topInset + FullScreenControls.height : 0)
                    .padding(14)
                }
            }
            .overlay(alignment: .bottom) {
                if let link = session.clipboard as? SharedClipboard, session.phase == .playing {
                    ClipboardStatus(link: link, reminder: session.clipboardReminder)
                        .padding(.bottom, session.captured ? 26 : 85)
                }
            }
            .padding(.top, controls.reservedHeight)
            if !controls.fullScreen || controls.revealed {
                VStack(spacing: 0) {
                    toolbar
                        .disabled(session.phase != .playing)
                        .background(ControlBackdrop())
                    Divider()
                }
                .padding(.top, controls.fullScreen ? controls.topInset : 0)
            }
        }
        .frame(minWidth: 785, minHeight: 490)
        .background(StreamWindowObserver(controls: controls))
        .ignoresSafeArea(.container, edges: .top)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            if let window = event.object as? NSWindow, window === desktop.window {
                session.disconnect()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            session.cancelClipboard()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification),
                   NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification))) { _ in
            session.disableClipboard()
        }
        .task(id: session.phase) {
            guard session.phase == .playing else { return }
            if desktop.window?.isKeyWindow == true {
                if session.captured { desktop.focus() }
            } else {
                session.releaseInput()
            }
            do {
                try await Task.sleep(for: .seconds(8))
                while desktop.frameSize == .zero {
                    waitingForPicture = true
                    try await Task.sleep(for: .seconds(1))
                }
                waitingForPicture = false
            } catch { /* The stream closed. */ }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Text(host.name).font(.headline).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Picker("Keyboard profile", selection: $session.terminal) {
                Text("Editor").tag(false)
                Text("Terminal").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 152)
            .help("⌘C / ⌘V send Ctrl+C / Ctrl+V in Editor and Ctrl+Shift+C / Ctrl+Shift+V in Terminal. Physical Ctrl+C still interrupts.")
            if let link = session.clipboard as? SharedClipboard {
                ClipboardControls(link: link, session: session, host: host, controls: controls, username: $username)
            }
            Button(session.captured ? "Release Input" : "Capture Input") {
                if session.captured { session.releaseInput() } else { session.captureInput() }
            }
            .help("Release input with ⌃⌥Esc. Click the picture to resume.")
            Button {
                showStats.toggle()
            } label: {
                Label("Statistics", systemImage: "chart.bar")
            }
            .buttonStyle(.borderless).labelStyle(.iconOnly)
            .foregroundStyle(showStats ? Color.accentColor : .primary)
            .accessibilityValue(showStats ? "Shown" : "Hidden")
            .help("Session statistics")
            Button {
                desktop.window?.toggleFullScreen(nil)
            } label: {
                Label(controls.fullScreen ? "Exit Full Screen" : "Full Screen",
                      systemImage: controls.fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.borderless).labelStyle(.iconOnly)
            .help("Toggle full screen")
            Button("Disconnect") { session.disconnect() }
                .help("Disconnect and leave Desktop running in Sunshine.")
        }
        .padding(.leading, controls.fullScreen ? 16 : 88).padding(.trailing, 16)
        .frame(height: FullScreenControls.height)
        .background(.bar)
    }
}

private struct DesktopSurface: NSViewRepresentable {
    let desktop: DesktopView

    func makeNSView(context: Context) -> DesktopView { desktop }
    func updateNSView(_ nsView: DesktopView, context: Context) {}
}

struct SessionStatistics: View {
    let size: CGSize
    let fps: Int
    let rtt: Int?

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 9) {
            row("Resolution", size.width > 0 && size.height > 0 ? "\(Int(size.width)) × \(Int(size.height))" : nil)
            row("Frame rate", size == .zero || fps < 0 ? nil : "\(fps) fps")
            row("Network round trip", rtt.map { "\($0) ms" })
        }
        .font(.system(size: 13))
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
    }

    private func row(_ name: String, _ value: String?) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(value ?? "Unavailable").fontWeight(.medium).monospacedDigit().gridColumnAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}
