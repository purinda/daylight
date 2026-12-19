import SwiftUI
import XCTest
@testable import DaylightHosting

@MainActor
extension XCTestCase {
    func renderHostView(_ view: some View, named name: String, width: CGFloat, maxHeight: CGFloat) throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            let content = view.environment(\.colorScheme, dark ? .dark : .light)
                #if compiler(>=6.0)
                .environment(\.appearsActive, true)
                #else
                .environment(\.controlActiveState, .key)
                #endif
            let host = NSHostingView(rootView: content)
            let bounds = NSRect(origin: .zero, size: host.fittingSize)
            XCTAssertEqual(bounds.width, width, accuracy: 1)
            XCTAssertLessThanOrEqual(bounds.height, maxHeight)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            defer { window.contentView = nil }
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            host.frame = bounds
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: bounds))
            host.cacheDisplay(in: bounds, to: image)
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(image.colorAt(x: 4, y: 4)?.alphaComponent, 1)
            if let path = ProcessInfo.processInfo.environment["DAYLIGHT_HOST_RENDERS"] {
                let output = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                let filename = name + (dark ? "-dark.png" : ".png")
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try png.write(to: output.appending(component: filename))
            }
        }
    }
}

extension LoopbackStreamTests {
    func testNativeHostViewsWithRealPairingAndSession() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let wallpaper = try XCTUnwrap(NSImage(contentsOf: root.appending(path: "docs/mockups/alpine-dawn.png")))
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }

        @MainActor func panel(_ name: String, width: CGFloat = 699, height: CGFloat = 650) throws {
            let view = HostPanel(model: model, wallpaper: wallpaper)
                .frame(width: width, height: height)
                .background(Color(nsColor: .textBackgroundColor))
            try renderHostView(view, named: name, width: width, maxHeight: height)
        }

        @MainActor func sheet(_ name: String) throws {
            let sheet = try XCTUnwrap(model.sheet)
            try renderHostView(HostSheet(model: model, sheet: sheet), named: name, width: 476, maxHeight: 620)
        }

        try panel("01-setup")
        await model.showDevices()
        try sheet("01-empty")
        model.sheet = nil
        fixture.screenAccess = false
        model.start()
        try panel("01-denied", width: 540, height: 550)
        fixture.screenAccess = true
        model.checkSettings()
        model.start()
        try panel("02-starting")
        try await fixture.wait { model.hosting }
        try panel("02-pair")
        let (client, endpoint) = try await fixture.pair(model) { _ in try sheet("03-pin") }
        await model.showDevices()
        try sheet("04-devices")
        model.sheet = nil
        let device = try XCTUnwrap(model.selectedDevice)
        model.beginApproval()
        try sheet("05-allow")
        model.allow(device, access: HostAccess(input: true))
        try sheet("05-denied")
        model.allow(device, access: HostAccess())
        try await fixture.wait { model.session != nil }
        try panel("06-waiting")
        let launch = try await client.launchDesktop(id: XCTUnwrap(model.run?.id), endpoint: endpoint, width: 1280,
                                                   height: 720, fps: 60, bitrateKbps: 15_000)
        try await receivePictures(launch, from: fixture.host) {
            try await fixture.wait { model.connected }
            try panel("07-connected")
            try panel("07-compact", width: 540, height: 550)
            model.sheet = .details(try XCTUnwrap(model.session?.id))
            try sheet("07-details")
        }
    }
}
