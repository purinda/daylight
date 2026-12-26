import DaylightDiscovery
import SwiftUI
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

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
    func testNativeStartingDisplayChoicesNeedNoScreenAccess() async throws {
        let fixture = try HostPanelFixture()
        fixture.screenAccess = false
        fixture.displays = HostDisplayChoice.distinctLabels([.init(id: 41, title: "BenQ MA270U"),
                                                            .init(id: 42, title: "BenQ MA270U")])
        let standIn = InternetStandIn()
        let model = await fixture.makeModel(internet: standIn.source)
        defer { model.stop() }
        try model.configureDirectory(AccountDiscovery(baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:47996")),
                                                      token: String(repeating: "0", count: 64)), stun: .loopback())
        model.peer = ""
        model.advertise = true
        XCTAssertFalse(model.canPreviewDisplays)
        XCTAssertEqual(model.displayID, 41)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let wallpaper = try XCTUnwrap(NSImage(contentsOf: root.appending(path: "docs/mockups/alpine-dawn.png")))
        let first = try XCTUnwrap(wallpaper.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let second = try XCTUnwrap(ImageRenderer(content: ZStack {
            LinearGradient(colors: [.indigo, .teal], startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(alignment: .leading, spacing: 14) {
                Text("Studio · Terminal").frame(maxWidth: .infinity)
                Text("~/Studio    swift test\n\nBuilding for debugging…\nBuild complete!  1.4s")
                Text("✓ 42 tests passed").foregroundStyle(.green)
                Text("~/Studio    ▎")
            }
            .font(.system(size: 14, design: .monospaced))
            .foregroundStyle(.white).padding(16)
            .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 10)).padding(36)
        }.frame(width: 512, height: 288)).cgImage)
        @MainActor func panel(_ name: String, images: [CGDirectDisplayID: CGImage] = [:],
                             width: CGFloat = 699, height: CGFloat = 650) throws {
            let view = HostPanel(model: model, wallpaper: wallpaper, thumbnails: images)
                .frame(width: width, height: height)
                .background(Color(nsColor: .textBackgroundColor))
            try renderHostView(view, named: name, width: width, maxHeight: height)
        }
        try panel("host-numbered")
        model.displayID = 42
        XCTAssertEqual(model.display?.title, "BenQ MA270U (2)")
        try panel("host-start-display", images: [41: first, 42: second])
        try panel("host-compact", images: [41: first, 42: second], width: 540, height: 550)
        fixture.displays = [.init(id: 41, title: "BenQ MA270U")]
        model.refreshDisplays()
        XCTAssertEqual(model.displayID, 41)
        try panel("host-one-display", images: [41: first])
        fixture.displays = []
        model.refreshDisplays()
        XCTAssertNil(model.displayID)
        XCTAssertFalse(model.canStart)
        try panel("host-no-display")
        XCTAssertEqual(fixture.screenRequests, 0)
    }

    func testNativeHostViewsWithRealPairingAndSession() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let wallpaper = try XCTUnwrap(NSImage(contentsOf: root.appending(path: "docs/mockups/alpine-dawn.png")))
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        model.peer = ""
        defer { model.stop() }

        @MainActor func panel(_ name: String, width: CGFloat = 699, height: CGFloat = 650) throws {
            let view = HostPanel(model: model, wallpaper: wallpaper)
                .frame(width: width, height: height)
                .background(Color(nsColor: .textBackgroundColor))
            try renderHostView(view, named: name, width: width, maxHeight: height)
        }

        @MainActor func sheet(_ name: String) throws {
            let sheet = try XCTUnwrap(model.sheet)
            let width: CGFloat
            switch sheet {
            case .pair: width = 682
            case .devices: width = model.devices.isEmpty ? 476 : 682
            case .details: width = 476
            }
            try renderHostView(HostSheet(model: model, sheet: sheet), named: name, width: width, maxHeight: 620)
        }

        try panel("01-setup")
        await model.showDevices()
        try sheet("01-empty")
        model.cancelDevices()
        fixture.screenAccess = false
        model.start()
        try panel("01-denied", width: 540, height: 550)
        fixture.screenAccess = true
        model.checkSettings()
        fixture.canInput = false
        model.start()
        try await fixture.wait { model.canStartWithoutControl }
        try panel("01-input-permission")
        try panel("01-input-compact", width: 540, height: 550)
        model.startWithoutControl()
        try await fixture.wait { model.hosting }
        _ = try await fixture.pair(model, decline: true) { _ in
            try sheet("03-pin-without-control")
        }
        model.stop()
        fixture.canInput = true
        model.start()
        try panel("02-starting")
        try await fixture.wait { model.hosting }
        try panel("02-pair")
        let (client, endpoint) = try await fixture.pair(model) { request in
            try sheet("03-pin")
            fixture.canInput = false
            model.decide(request, pin: "1234")
            XCTAssertEqual(model.permission, .accessibility)
            try sheet("03-input-permission")
            fixture.canInput = true
            model.checkSettings()
        }
        let device = try XCTUnwrap(model.selectedDevice)
        XCTAssertEqual(model.permissions[device.id], .all)
        _ = try await fixture.pair(model, access: .review)
        XCTAssertEqual(model.devices.count, 2)
        let saved = model.permissions
        await model.showDevices()
        try sheet("04-devices")
        await model.saveDevices(saved.mapValues { _ in .review })
        try panel("05-blocked")
        await model.showDevices()
        try sheet("05-blocked-device")
        await model.saveDevices(saved)
        XCTAssertNil(model.sheet)
        XCTAssertNil(model.session)
        try panel("06-waiting")
        let launch = try await client.launchDesktop(id: XCTUnwrap(model.run?.id), endpoint: endpoint, width: 1280,
                                                   height: 720, fps: 60, bitrateKbps: 15_000)
        try await receivePictures(launch, from: fixture.host) {
            try await fixture.wait { model.connected }
            let invitation = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            let remote = try await SharingSession.connect(invitation, grants: HostAccess.all.sharing)
            defer { remote.stop() }
            try await fixture.wait { model.sharing.permissions == HostAccess.all.sharing }
            try panel("07-connected")
            try panel("07-compact", width: 540, height: 550)
            await model.showDevices()
            try sheet("07-active-device")
            model.cancelDevices()
            model.sheet = .details(try XCTUnwrap(model.session?.id))
            try sheet("07-details")
        }
        model.stop()
        fixture.canInput = false
        model.start()
        try await fixture.wait { model.permission == .accessibility }
        XCTAssertFalse(model.canStartWithoutControl)
        try panel("01-input-required")
    }

    func testNativeLegacyDeviceReviewBeforeHosting() async throws {
        let fixture = try HostPanelFixture()
        let store = HostIdentityStore(storage: fixture.storage)
        var existing = try store.loadOrCreate()
        let peer = try ClientCredentials.certificateDER(ClientCredentials.generate().certificate)
        existing.trusted.insert(peer)
        try store.save(existing)
        let model = await fixture.makeModel()
        defer { model.stop() }
        model.start()
        try await fixture.wait { model.sheet == .devices }
        XCTAssertTrue(model.reviewingBeforeStart)
        XCTAssertFalse(model.hosting)
        try renderHostView(HostSheet(model: model, sheet: .devices), named: "04-review", width: 682, maxHeight: 620)
        model.cancelDevices()
        XCTAssertFalse(model.hosting)
        XCTAssertNil(model.permissions[peer])
    }
}
