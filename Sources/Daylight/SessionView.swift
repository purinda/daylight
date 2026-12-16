import AppKit
import DaylightClipboard
import DaylightDesktop
import SwiftUI

@MainActor
struct SessionView: View {
    @ObservedObject var session: SessionModel
    let desktop: DesktopView
    let host: SavedComputer
    @ObservedObject var sizing: StreamSizing
    @StateObject private var controls = StreamControls()
    @State private var showStats = false
    @State private var showSharpening = false
    @State private var waitingForPicture = false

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
                            .panelBackground(in: Capsule())
                            .padding(.bottom, 24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if waitingForPicture {
                    Text("Waiting for video. Check the remote display and Sunshine’s encoder, or reconnect with H.264 only.")
                        .padding().frame(maxWidth: 380)
                        .panelBackground(in: RoundedRectangle(cornerRadius: 12))
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if showStats && session.phase == .playing {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        SessionStatistics(size: desktop.frameSize, fps: desktop.presentedFPS, rtt: session.roundTrip)
                    }
                    .onTapGesture { showStats = false }
                    .padding(.top, controls.revealed ? controls.topInset + StreamControls.height : 0)
                    .padding(14)
                }
            }
            .overlay(alignment: .bottom) {
                if let link = session.clipboard as? SharedClipboard, session.phase == .playing {
                    ClipboardStatus(link: link, session: session)
                        .padding(.bottom, session.captured ? 26 : 85)
                }
            }
            GeometryReader { area in
                ZStack(alignment: .top) {
                    if controls.revealed {
                        toolbar(width: area.size.width)
                            .disabled(session.phase != .playing)
                            .padding(.top, controls.topInset)
                    }
                    if area.size.width >= 300 || !controls.revealed || controls.fullScreen {
                        handle.padding(.top, controls.handleInset)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .frame(minWidth: sizing.minimum.width, minHeight: sizing.minimum.height)
        .background(StreamWindowObserver(controls: controls))
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: session.phase, initial: true) { _, phase in
            controls.setActive(phase == .playing)
        }
        .onDisappear {
            controls.setActive(false)
            sizing.end()
        }
        .onChange(of: showSharpening) { _, showing in
            if !showing { controls.hold(.sharpening, false) }
        }
        .onChange(of: controls.revealed) { _, revealed in
            if !revealed { showSharpening = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            if let window = event.object as? NSWindow, window === desktop.window {
                session.disconnect()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            session.cancelClipboard()
        }
        .task(id: session.phase) {
            guard session.phase == .playing else { return }
            if desktop.window?.isKeyWindow == true {
                if session.captured { desktop.focus() }
            } else {
                session.releaseInput()
            }
            let deadline = ContinuousClock.now + .seconds(8)
            // Observe the decoder's actual dimensions without adding work to
            // the input, video submission or display-link callbacks.
            do {
                while !Task.isCancelled {
                    let size = desktop.frameSize
                    if let window = desktop.window, size != .zero {
                        sizing.receive(size, in: window)
                        if waitingForPicture { waitingForPicture = false }
                    } else if !waitingForPicture && ContinuousClock.now >= deadline {
                        waitingForPicture = true
                    }
                    try await Task.sleep(for: .milliseconds(size == .zero ? 80 : 250))
                }
            } catch { /* The stream closed. */ }
        }
    }

    private var handle: some View {
        ControlBackdrop(controls: controls, handle: true)
            .frame(width: StreamControls.handleWidth,
                   height: controls.revealed && !controls.fullScreen ? StreamControls.height : StreamControls.handleHeight)
            .overlay {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(Capsule().fill(.white.opacity(controls.revealed ? 0.30 : 0.68)))
                    .overlay(Capsule().strokeBorder(.black.opacity(0.32), lineWidth: 0.7))
                    .frame(width: 46, height: 5)
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                    .offset(y: controls.revealed && !controls.fullScreen ? 0 : -4)
                    .allowsHitTesting(false)
            }
            .help(controls.fullScreen ? "Show session controls" : "Click to show controls or drag to move the window.")
    }

    private func profileMenu(compact: Bool) -> some View {
        Menu {
            Picker("Keyboard profile", selection: $session.terminal) {
                Text("Editor    Ctrl+C / Ctrl+V").tag(false)
                Text("Terminal    Ctrl+Shift+C / Ctrl+Shift+V").tag(true)
            }
            .pickerStyle(.inline)
            Divider()
            Text("Physical Ctrl+C still interrupts.")
        } label: {
            HStack(spacing: 5) {
                Image(systemName: session.terminal ? "terminal" : "keyboard")
                if !compact { Text(session.terminal ? "Terminal" : "Editor") }
            }
            .foregroundStyle(.white)
            .fixedSize()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        // AppKit draws the borderless menu label. Limit its appearance to
        // this control so the adjacent popover follows the system instead.
        .environment(\.colorScheme, .dark)
        .fixedSize()
        .padding(.horizontal, 5)
        .accessibilityLabel("Keyboard profile")
        .accessibilityValue(session.terminal ? "Terminal" : "Editor")
        .help("Shortcuts use Ctrl+C/V in Editor and Ctrl+Shift+C/V in Terminal. Physical Ctrl+C still interrupts.")
    }

    private var sharpeningControl: some View {
        tool("Adjust sharpening", icon: "slider.horizontal.3", active: showSharpening) {
            session.releaseInput()
            controls.hold(.sharpening, true)
            showSharpening = true
        }
        .popover(isPresented: $showSharpening, arrowEdge: .bottom) {
            SharpeningSlider(percent: Binding(
                get: { session.video[host].sharpeningPercent },
                set: { session.setSharpening($0, for: host) }
            ))
            .padding(16).frame(width: 268)
            .presentationBackground(PanelStyle.background)
        }
    }

    private func toolbar(width: CGFloat) -> some View {
        let compact = width < StreamControls.compactBelow
        let narrow = width < 480
        return HStack(spacing: 3) {
            if !narrow || width >= 360 {
                Text(host.name)
                    .foregroundStyle(.white)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: width / 2 - (controls.fullScreen ? 52 : 124) - (compact && !narrow ? 80 : 0), alignment: .leading)
                    .allowsHitTesting(false)
            }
            if compact && !narrow {
                profileMenu(compact: true)
                sharpeningControl
            }
            Spacer(minLength: 0)
            if !compact { profileMenu(compact: false) }
            if let link = session.clipboard as? SharedClipboard {
                ClipboardControls(link: link, session: session, host: host, controls: controls)
            }
            if !compact || narrow { sharpeningControl }
            if narrow {
                Menu {
                    profileMenu(compact: false)
                    Button(session.captured ? "Release Input" : "Capture Input", action: toggleInput)
                    Toggle("Session Statistics", isOn: $showStats)
                    Button(controls.fullScreen ? "Exit Full Screen" : "Full Screen") { sizing.toggleFullScreen(in: desktop.window) }
                    Divider()
                    Button("Disconnect") { session.disconnect() }
                } label: {
                    Label("Session controls", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                        .foregroundStyle(.white)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .environment(\.colorScheme, .dark)
            } else {
                divider
                tool(session.captured ? "Release input (⌃⌥Esc)" : "Capture input",
                     icon: session.captured ? "cursorarrow" : "cursorarrow.click", action: toggleInput)
                tool("Session statistics", icon: "chart.bar", active: showStats) { showStats.toggle() }
                tool(controls.fullScreen ? "Exit full screen" : "Full screen",
                     icon: controls.fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                    sizing.toggleFullScreen(in: desktop.window)
                }
                divider
                tool("Disconnect and leave the desktop running", icon: "power") { session.disconnect() }
            }
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.leading, controls.fullScreen ? 12 : 84)
        .padding(.trailing, 8)
        .frame(height: StreamControls.height)
        // The Linux panel can have its own white clock and status icons here.
        // A stable backing keeps those pixels out of the Mac controls.
        .background(LinearGradient(colors: [
            Color(red: 0.16, green: 0.17, blue: 0.19),
            Color(red: 0.115, green: 0.125, blue: 0.145)
        ], startPoint: .top, endPoint: .bottom))
        .overlay(alignment: .bottom) { Color.white.opacity(0.16).frame(height: 0.5).allowsHitTesting(false) }
        .background(ControlBackdrop(controls: controls))
    }

    private func toggleInput() {
        if session.captured { session.releaseInput() } else { session.captureInput() }
    }

    private var divider: some View {
        Color.white.opacity(0.2).frame(width: 1, height: 14).padding(.horizontal, 3)
            .allowsHitTesting(false)
    }

    private func tool(_ name: String, icon: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 24)
        }
        .buttonStyle(StreamButtonStyle(active: active))
        .accessibilityLabel(name)
        .help(name)
    }
}

struct StreamButtonStyle: ButtonStyle {
    var active = false
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .contentShape(Rectangle())
            .background(.white.opacity(configuration.isPressed ? 0.26 : (hovered || active ? 0.16 : 0)),
                        in: RoundedRectangle(cornerRadius: 6))
            .onHover { hovered = $0 }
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
        .panelBackground(in: RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
    }

    private func row(_ name: String, _ value: String?) -> some View {
        GridRow {
            Text(name).foregroundStyle(PanelStyle.detail)
            Text(value ?? "Unavailable").fontWeight(.medium).monospacedDigit().gridColumnAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}
