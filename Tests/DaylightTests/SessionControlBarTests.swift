import AppKit
import DaylightHosts
import SwiftUI
import XCTest
@testable import Daylight
@testable import DaylightClipboard

@MainActor
final class SessionControlBarTests: XCTestCase {
    func testToolbarLeavesRoomForTheNativeButtons() {
        for width: CGFloat in [300, 360, 480, 490, 800, 1280] {
            let layout = SessionBarLayout(available: width, fullScreen: false)
            XCTAssertGreaterThanOrEqual((width - layout.width) / 2, 68)
            XCTAssertEqual(layout.width, width >= 490 ? 316 : 164)
        }
        XCTAssertFalse(SessionBarLayout(available: 480, fullScreen: true).narrow)
    }

    func testNativeWindowedOverlay() async throws {
        try await exercise(width: 1024, fullscreen: false)
    }

    func testNativeFullscreenOverlay() async throws {
        try await exercise(width: 1024, fullscreen: true)
    }

    func testNarrowPortraitWithClipboardWarning() async throws {
        try await exercise(width: 300, fullscreen: false, warning: true)
    }

    private func exercise(width: CGFloat, fullscreen: Bool, warning: Bool = false) async throws {
        _ = NSApplication.shared
        let host = try SavedComputer(info: ServerInfo(id: UUID().uuidString, name: "Studio"),
                                     endpoint: HostEndpoint(parsing: "studio.example"))
        let link = SharedClipboard(board: EmptyBoard()) { _, _, _, _ in
            if warning { throw ClipboardFailure.connection }
            return SampleChannel()
        }
        let session = await playingSession(for: host, clipboard: link)
        XCTAssertEqual(session.phase, .playing)
        session.enableClipboard(user: "alex")
        let controls = StreamControls()
        let bounds = CGRect(x: 0, y: 0, width: width, height: 576)
        let window = FixtureWindow(contentRect: bounds, styleMask: fullscreen ? .borderless :
            [.titled, .fullSizeContentView, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.simulateFullscreen = fullscreen
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        let stream = NSView()
        let view = NSHostingView(rootView: ZStack(alignment: .top) {
            SampleSurface(view: stream)
            SessionControlBar(session: session, host: host, controls: controls, showStats: .constant(false)) {}
        }
        .background(StreamWindowObserver(controls: controls))
        .ignoresSafeArea(.container, edges: .top))
        view.safeAreaRegions = []
        window.contentView = view
        view.frame = bounds
        let frame = try XCTUnwrap(view.superview)
        let output = ProcessInfo.processInfo.environment["DAYLIGHT_CONTROL_RENDERS"]
        if output != nil {
            let sample = try SampleDesktop(size: bounds.size)
            let artwork = NSHostingView(rootView: sample)
            artwork.frame = bounds
            artwork.safeAreaRegions = []
            stream.addSubview(artwork)
        }
        frame.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(link.ready, !warning)
        XCTAssertEqual(controls.fullScreen, fullscreen)
        let observer = try XCTUnwrap(find(StreamWindowObserver.Observer.self, in: view))
        let size = stream.bounds.size
        let inset = controls.topInset
        let grip = CGPoint(x: width / 2, y: bounds.height - inset - 4)
        let side = CGPoint(x: width / 2 + 50, y: bounds.height - inset - 16)
        let remote = CGPoint(x: width / 2 - 60, y: bounds.height - inset - 40)
        let layout = SessionBarLayout(available: width, fullScreen: fullscreen)

        func route(_ point: CGPoint) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            observer.observe(event, buttons: 0)
        }
        func assertDesktop(_ point: CGPoint, line: UInt = #line) {
            let target = frame.hitTest(point)
            XCTAssertTrue(target?.isDescendant(of: stream) == true, "Hit \(String(describing: target))", line: line)
        }
        func verify(_ phase: StreamControls.Phase) throws {
            frame.layoutSubtreeIfNeeded()
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(controls.phase, phase)
            XCTAssertEqual(stream.bounds.size, size)
            XCTAssertEqual(size, bounds.size)
            let handle = try XCTUnwrap(frame.hitTest(grip) as? ControlBackdrop.Backdrop)
            XCTAssertEqual(handle.bounds.size, CGSize(width: 64, height: 20))
            let rect = handle.convert(handle.bounds, to: nil)
            XCTAssertEqual(rect.midX, width / 2, accuracy: 0.5)
            XCTAssertEqual(rect.maxY, bounds.height - inset, accuracy: 0.5)
            assertDesktop(remote)
            let offsets: [CGFloat] = layout.narrow ? [-57, 44, 69] : [-143, -106, -70, -45, 49, 84, 125]
            if phase != .revealed {
                for offset in offsets {
                    assertDesktop(CGPoint(x: width / 2 + offset, y: side.y))
                }
            } else {
                let bar = try XCTUnwrap(find(ControlBackdrop.Backdrop.self, in: view, matching: {
                    $0.bounds.width == layout.width
                }))
                XCTAssertTrue(bar.interactive)
                XCTAssertEqual(bar.bounds.height, 32)
                XCTAssertEqual(bar.convert(bar.bounds, to: nil).midX, width / 2, accuracy: 0.5)
                for offset in offsets {
                    let hit = try XCTUnwrap(frame.hitTest(CGPoint(x: width / 2 + offset, y: side.y)))
                    XCTAssertFalse(hit.isDescendant(of: stream))
                    XCTAssertFalse(hit is ControlBackdrop.Backdrop, "Backdrop intercepted button at offset \(offset)")
                }
            }
            if !fullscreen {
                for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    let button = try XCTUnwrap(window.standardWindowButton(kind))
                    XCTAssertEqual(button.isHidden, phase != .revealed)
                }
            }
            if let output {
                let name = warning ? "portrait" : fullscreen ? "fullscreen" : "windowed"
                let image = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
                frame.cacheDisplay(in: frame.bounds, to: image)
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: output).appending(path: "\(name)-\(phase).png"))
            }
        }

        try verify(.hidden)
        try route(grip)
        try await Task.sleep(for: .milliseconds(300))
        try verify(.hovering)
        try await Task.sleep(for: .milliseconds(650))
        try verify(.revealed)
        try route(side)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(controls.revealed)
        if !fullscreen {
            let button = try XCTUnwrap(window.standardWindowButton(.miniaturizeButton))
            let rect = button.convert(button.bounds, to: nil)
            try route(CGPoint(x: rect.midX, y: rect.midY))
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(controls.revealed)
        }
        try route(remote)
        try await Task.sleep(for: .milliseconds(740))
        XCTAssertEqual(controls.phase, .hidden)
        assertDesktop(side)
        window.contentView = nil
        session.disconnect()
        await session.operation?.value
    }

    private func find<T: NSView>(_ type: T.Type, in parent: NSView, matching: (T) -> Bool = { _ in true }) -> T? {
        if let view = parent as? T, matching(view) { return view }
        for child in parent.subviews {
            if let match = find(type, in: child, matching: matching) { return match }
        }
        return nil
    }
}

private final class FixtureWindow: NSWindow {
    var simulateFullscreen = false
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override var styleMask: NSWindow.StyleMask {
        get { simulateFullscreen ? super.styleMask.union(.fullScreen) : super.styleMask }
        set { super.styleMask = newValue }
    }
}

private struct EmptyBoard: MacClipboard {
    var changeCount: Int { 0 }
    func readNow(ifUnchanged count: Int) throws -> String { throw ClipboardFailure.connection }
    func read(ifUnchanged count: Int) async throws -> String { throw ClipboardFailure.connection }
    func replace(with text: String, ifUnchanged count: Int) throws { throw ClipboardFailure.connection }
}

private final class SampleChannel: ClipboardChannel {
    func request(_ op: ClipboardOperation, text: String?) async throws -> String? {
        XCTAssertEqual(op, .hello)
        return "wayland"
    }
    func close() {}
}

private struct SampleSurface: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Optional illustration behind the production overlay, using only the
/// remote editor and wallpaper from the repository's original sample desktop.
private struct SampleDesktop: View {
    let size: CGSize
    let wallpaper: NSImage
    let editor: CGImage

    init(size: CGSize) throws {
        self.size = size
        let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "docs/mockups")
        wallpaper = try XCTUnwrap(NSImage(contentsOf: samples.appending(path: "alpine-dawn.png")))
        let image = try XCTUnwrap(NSImage(contentsOf: samples.appending(path: "02-desktop.png")))
        editor = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)?
            .cropping(to: CGRect(x: 276, y: 417, width: 1306, height: 974)))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Image(nsImage: wallpaper).resizable().scaledToFill()
                .frame(width: size.width, height: size.height).clipped()
            HStack(spacing: 8) {
                Capsule().frame(width: 20, height: 6)
                Circle().opacity(0.3).frame(width: 6, height: 6)
                Spacer()
                if size.width > 500 { Text("Wed Dec 16    9:41 AM").padding(.trailing, 8) }
                Image(systemName: "wifi")
                Image(systemName: "speaker.wave.2.fill")
                Image(systemName: "power")
            }
            .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 14).frame(height: 28).background(Color(white: 0.095))
            Image(decorative: editor, scale: 2).resizable().scaledToFit()
                .frame(width: size.width * (size.width < 500 ? 0.9 : 0.55))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.44), radius: 14, y: 6)
                .offset(x: size.width * 0.05, y: 40)
        }
    }
}
