import DaylightClipboard
import SwiftUI

/// Reserve the same space on each side of the stationary hit target. The
/// window buttons belong to AppKit and must have their own clear area.
struct SessionBarLayout {
    let narrow: Bool
    let width: CGFloat

    init(available: CGFloat, fullScreen: Bool) {
        let allowance: CGFloat = fullScreen ? 0 : 2 * 84
        narrow = available < 316 + allowance
        width = narrow ? 164 : 316
    }
}

@MainActor
struct SessionControlBar: View {
    @ObservedObject var session: SessionModel
    let host: SavedComputer
    @ObservedObject var controls: StreamControls
    @Binding var showStats: Bool
    let toggleFullScreen: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSharpening = false
    @FocusState private var keyboardFocus: Bool
    @AccessibilityFocusState private var accessibilityFocus: Bool

    var body: some View {
        GeometryReader { area in
            let layout = SessionBarLayout(available: area.size.width, fullScreen: controls.fullScreen)
            ZStack(alignment: .top) {
                toolbar(layout)
                    .modifier(BarExpansion(controls: controls, progress: controls.revealed ? 1 : 0))
                    .animation(reduceMotion ? nil : expansion, value: controls.revealed)
                handle
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .background(alignment: .topLeading) {
                if !controls.fullScreen && controls.revealed {
                    Capsule().fill(Color(white: 0.15))
                        .frame(width: 76, height: StreamControls.height)
                        .allowsHitTesting(false)
                }
            }
            .padding(.top, controls.topInset)
        }
        .focused($keyboardFocus)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Session controls for \(host.name)")
        .accessibilityFocused($accessibilityFocus)
        .onChange(of: keyboardFocus || accessibilityFocus) { _, focused in
            controls.hold(.focus, focused)
        }
        .onKeyPress(.escape) {
            guard !session.captured, controls.revealed, !showSharpening else { return .ignored }
            controls.reset()
            return .handled
        }
        .onChange(of: showSharpening) { _, showing in
            if !showing { controls.hold(.sharpening, false) }
        }
        .onChange(of: controls.revealed) { _, revealed in
            if !revealed { showSharpening = false }
        }
    }

    private var expansion: Animation {
        controls.revealed ? .timingCurve(0.17, 0.76, 0.18, 1, duration: 0.21).delay(0.13)
                          : .easeInOut(duration: 0.16)
    }

    private var handle: some View {
        ControlBackdrop(controls: controls, handle: true)
            .frame(width: StreamControls.handleWidth, height: StreamControls.handleHeight)
            .overlay(alignment: .top) {
                SessionGrip(phase: controls.phase, reduceMotion: reduceMotion)
                    .allowsHitTesting(false)
            }
            .focusable(!session.captured, interactions: .activate)
            .onKeyPress(keys: [.return, .space]) { _ in
                guard !session.captured else { return .ignored }
                controls.reveal()
                return .handled
            }
    }

    private func toolbar(_ layout: SessionBarLayout) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                if !layout.narrow { keyboardProfile }
#if arch(arm64)
                if let sharing = session.sharing {
                    NativeSharingControls(sharing: sharing, session: session, host: host, controls: controls)
                }
#endif
                if session.surface?.macHost != true, let link = session.clipboard as? SharedClipboard {
                    ClipboardControls(link: link, session: session, host: host, controls: controls)
                }
                if !layout.narrow {
                    sharpeningControl
                    let label = session.captured ? "Release input (⌃⌥Esc)" : "Capture input"
                    tool(session.inputAllowed ? label : "View only",
                         icon: session.captured ? "cursorarrow" : "cursorarrow.click", action: toggleInput)
                        .disabled(!session.inputAllowed)
                        .opacity(session.inputAllowed ? 1 : 0.5)
                }
            }
            .frame(maxWidth: .infinity)
            Color.clear.frame(width: StreamControls.handleWidth).allowsHitTesting(false)
            HStack(spacing: 0) {
                if layout.narrow {
                    sharpeningControl
                    overflow
                } else {
                    tool("Session statistics", icon: "chart.bar", active: showStats, width: 34) { showStats.toggle() }
                    tool(controls.fullScreen ? "Exit full screen" : "Full screen",
                         icon: controls.fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                         width: 34, action: toggleFullScreen)
                    divider
                    tool("Disconnect and leave the desktop running", icon: "power", width: 34) { session.disconnect() }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .font(.system(size: 12, weight: .medium))
        .frame(width: layout.width, height: StreamControls.height)
    }

    private var overflow: some View {
        Menu {
            keyboardProfile
            let label = session.captured ? "Release Input" : "Capture Input"
            Button(session.inputAllowed ? label : "View Only", action: toggleInput)
                .disabled(!session.inputAllowed)
            Toggle("Session Statistics", isOn: $showStats)
            Button(controls.fullScreen ? "Exit Full Screen" : "Full Screen", action: toggleFullScreen)
            Divider()
            Button("Disconnect") { session.disconnect() }
        } label: {
            Label("Session controls", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                .foregroundStyle(.white)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .environment(\.colorScheme, .dark)
        .frame(width: 25, height: 24)
    }

    private var keyboardProfile: some View {
        Menu {
            Picker("Keyboard profile", selection: $session.terminal) {
                Text("Editor    Ctrl+C / Ctrl+V").tag(false)
                Text("Terminal    Ctrl+Shift+C / Ctrl+Shift+V").tag(true)
            }
            .pickerStyle(.inline)
            Divider()
            Text("Physical Ctrl+C still interrupts.")
        } label: {
            Image(systemName: session.terminal ? "terminal" : "keyboard")
                .foregroundStyle(.white)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        // AppKit draws the borderless menu label. Limit its appearance to
        // this control so the adjacent popover follows the system instead.
        .environment(\.colorScheme, .dark)
        .fixedSize()
        .frame(width: 26, height: 24)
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

    private func toggleInput() {
        if session.captured { session.releaseInput() } else { session.captureInput() }
    }

    private var divider: some View {
        Color.white.opacity(0.2).frame(width: 1, height: 14).padding(.horizontal, 3)
            .allowsHitTesting(false)
    }

    private func tool(_ name: String, icon: String, active: Bool = false, width: CGFloat = 25,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .frame(width: width, height: 24)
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

private struct SessionGrip: View {
    let phase: StreamControls.Phase
    let reduceMotion: Bool

    private var movement: Animation {
        switch phase {
        case .hidden: .easeInOut(duration: 0.2)
        case .hovering: .timingCurve(0.22, 1.75, 0.32, 1, duration: 0.24)
        case .revealed: .easeOut(duration: 0.15)
        }
    }

    var body: some View {
        let open = phase == .revealed
        let tug = phase == .hovering && !reduceMotion
        UnevenRoundedRectangle(topLeadingRadius: open ? 7 : 0, bottomLeadingRadius: 7,
                               bottomTrailingRadius: 7, topTrailingRadius: open ? 7 : 0)
            .fill(LinearGradient(colors: [.white, Color(white: 0.89)], startPoint: .top, endPoint: .bottom))
            .frame(width: 46, height: open ? 5 : (tug ? 10 : 7))
            .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
            .offset(y: open ? 13.5 : 0)
            .animation(reduceMotion ? nil : movement, value: phase)
    }
}

/// Keep the final bounds available to pointer tracking during the pull-down.
/// Only fully exposed buttons can take input or appear in accessibility navigation.
private struct BarExpansion: AnimatableModifier {
    let controls: StreamControls
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let exposed = progress >= 1 && controls.revealed
        content
            .background(Capsule().fill(LinearGradient(colors: [Color(white: 0.24), Color(white: 0.13)],
                                                      startPoint: .top, endPoint: .bottom)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.27), lineWidth: 0.7))
            .mask { Capsule().scaleEffect(x: progress, y: 1) }
            .opacity(min(1, progress * 4))
            .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
            .disabled(!exposed)
            .allowsHitTesting(exposed)
            .accessibilityHidden(!exposed)
            .background(ControlBackdrop(controls: controls, interactive: exposed))
    }
}
