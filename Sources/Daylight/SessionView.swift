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
    @State private var waitingForPicture = false

    private func inputNotice(_ title: String) -> some View {
        Text(verbatim: title)
            .font(.headline)
            .lineLimit(1)
            .padding(.horizontal, 18).padding(.vertical, 10)
            .panelBackground(in: Capsule())
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    var body: some View {
        ZStack(alignment: .top) {
            ZStack {
                Color.black
                DesktopSurface(desktop: desktop)
                    .allowsHitTesting(session.captured)
                if session.phase == .playing && !session.captured {
                    if session.inputAllowed {
                        Button(action: session.captureInput) {
                            inputNotice("Click to control \(host.name)").contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        inputNotice("View only · Input is off on \(host.name)")
                            .allowsHitTesting(false)
                    }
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
                if !desktop.macHost, let link = session.clipboard as? SharedClipboard, session.phase == .playing {
                    ClipboardStatus(link: link, session: session)
                        .padding(.bottom, session.captured ? 26 : 85)
                }
            }
            SessionControlBar(session: session, host: host, controls: controls, showStats: $showStats) {
                sizing.toggleFullScreen(in: desktop.window)
            }
            .disabled(session.phase != .playing)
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
