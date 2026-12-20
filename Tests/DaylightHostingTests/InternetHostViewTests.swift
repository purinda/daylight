import AppKit
import DaylightDiscovery
import SwiftUI
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

extension LoopbackStreamTests {
    /// While devices can also connect over the internet, the panel says how
    /// the connected device reached this Mac. A local session shows the
    /// address it connected from. An internet session has none to show.
    func testNativeHostViewsForInternetConnections() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let wallpaper = try XCTUnwrap(NSImage(contentsOf: root.appending(path: "docs/mockups/alpine-dawn.png")))
        let standIn = InternetStandIn()
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel(internet: standIn.source)
        defer { model.stop() }
        try model.configureDirectory(AccountDiscovery(baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:47996")),
                                                      token: String(repeating: "0", count: 64)),
                                     coordinator: DirectEndpoint(.loopback, 47_995))

        @MainActor func panel(_ name: String) throws {
            let view = HostPanel(model: model, wallpaper: wallpaper)
                .frame(width: 699, height: 650)
                .background(Color(nsColor: .textBackgroundColor))
            try renderHostView(view, named: name, width: 699, maxHeight: 650)
        }

        try panel("08-internet-setup")
        model.start()
        try await fixture.wait { model.hosting }
        let (client, endpoint) = try await fixture.pair(model)
        try panel("08-internet-ready")
        let host = try XCTUnwrap(model.run?.id)
        let device = try XCTUnwrap(model.selectedDevice)
        await model.showDevices()
        await model.saveDevices([device.id: .review])
        XCTAssertEqual(model.permissions[device.id]?.connections, false)
        try panel("08-internet-blocked")
        await model.showDevices()
        await model.saveDevices([device.id: .all])

        let launch = try await client.launchDesktop(id: host, endpoint: endpoint, width: 1280, height: 720, fps: 60,
                                                   bitrateKbps: 15_000)
        let termination = LoopbackTermination()
        try await receivePictures(launch, from: fixture.host, termination: termination) {
            try await fixture.wait { model.connected }
            let local = try XCTUnwrap(model.session)
            XCTAssertFalse(model.connectedOverInternet)
            XCTAssertEqual(model.sessionAddress, "127.0.0.1")
            try panel("08-internet-local-connected")
            model.endSession(local.id)
            try await termination.expect()
        }

        let request = DirectLaunchRequest(resume: false, width: 1280, height: 720, fps: 60, hevc: false, audio: false,
                                          startBitrateKbps: 10_000, maximumBitrateKbps: 10_000, sharing: [])
        let remote = try await standIn.connector(client, media: FakeClientMediaFactory().factory)
            .open(host, request: request)
        defer { remote.stop() }
        try remote.play(video: { _, _ in true }) { _ in }
        try await fixture.wait { model.connected }
        let internet = try XCTUnwrap(model.session)
        XCTAssertNil(internet.address)
        XCTAssertTrue(model.connectedOverInternet)
        XCTAssertEqual(model.sessionAddress, "Direct internet connection")
        try panel("08-internet-connected")
        model.sheet = .details(internet.id)
        try renderHostView(HostSheet(model: model, sheet: .details(internet.id)), named: "08-internet-details",
                           width: 476, maxHeight: 620)
    }
}
