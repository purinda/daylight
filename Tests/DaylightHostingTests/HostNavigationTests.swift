import DaylightHosts
import SwiftUI
import XCTest
@testable import Daylight
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class HostNavigationTests: LoopbackTestCase {
    func testHostSidebarSelectionKeepsTheRunWhileNavigatingAndAddingComputers() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let wallpaper = try XCTUnwrap(NSImage(contentsOf: root.appending(path: "docs/mockups/alpine-dawn.png")))
        let icon = try XCTUnwrap(NSImage(contentsOf: root.appending(path: "Packaging/Daylight.icns")))
        let applicationIcon = NSApp.applicationIconImage
        NSApp.applicationIconImage = icon
        let registered = wallpaper.setName("alpine-dawn")
        defer {
            NSApp.applicationIconImage = applicationIcon
            if registered { wallpaper.setName(nil) }
        }

        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = ComputerLibrary(file: folder.appending(component: "Computers.json"))
        for name in ["Studio", "Orchid", "Harbor"] {
            try library.add(ServerInfo(id: UUID().uuidString, name: name), at: HostEndpoint(host: "\(name).local", port: 47989))
        }
        let saved = library.selection
        let pairings = IsolatedPairings()
        let credentials = try ClientCredentials.generate()
        let pin = try ClientCredentials.certificateDER(credentials.certificate)
        let id = try XCTUnwrap(saved)
        pairings.save(.init(client: credentials, serverDER: pin, daylight: true), for: id)
        let session = SessionModel(client: SunshineSessionClient(store: pairings))
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }

        let picker = ComputerPicker(library: library, session: session, adding: .constant(false))
            .environmentObject(model).frame(width: 944, height: 650)
        let host = NSHostingView(rootView: picker)
        let bounds = CGRect(x: 0, y: 0, width: 944, height: 650)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = host
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        let list = try XCTUnwrap(sidebar(in: host))
        try await fixture.wait { list.selectedRow == 2 }
        try await fixture.wait { session.pairing[id] == .daylight }
        let detail = picker.frame(width: 700, alignment: .trailing).clipped()
        try renderHostView(detail, named: "00-saved-client", width: 700, maxHeight: 650)
        XCTAssertFalse(library.destination == .hosting)
        XCTAssertGreaterThan(list.numberOfRows, 3)
        let hostRow = list.numberOfRows - 1
        list.selectRowIndexes(IndexSet(integer: hostRow), byExtendingSelection: false)
        try await fixture.wait { library.destination == .hosting }
        XCTAssertEqual(library.selection, saved)
        XCTAssertFalse(model.hosting)
        XCTAssertNil(try fixture.storage.read())
        try renderHostView(picker, named: "00-host-this-mac", width: 944, maxHeight: 650)
        model.start()
        try await fixture.wait { model.hosting }
        let hostID = try XCTUnwrap(model.run?.id)
        list.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try await fixture.wait { library.destination != .hosting && library.selected?.name == "Studio" }
        XCTAssertTrue(model.hosting)
        list.selectRowIndexes(IndexSet(integer: hostRow), byExtendingSelection: false)
        try await fixture.wait { library.destination == .hosting }
        try library.add(ServerInfo(id: UUID().uuidString, name: "River"), at: HostEndpoint(host: "river.local", port: 47989))
        try await fixture.wait { library.destination != .hosting && list.selectedRow == 3 }
        XCTAssertEqual(library.selected?.name, "River")
        XCTAssertEqual(model.run?.id, hostID)
        XCTAssertFalse(window.isVisible)
    }

    private func sidebar(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = sidebar(in: child) { return table }
        }
        return nil
    }
}
