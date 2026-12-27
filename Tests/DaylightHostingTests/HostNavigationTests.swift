@testable import DaylightDiscovery
import DaylightHosts
import AuthenticationServices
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

    private func signInButton(in view: NSView) -> ASAuthorizationAppleIDButton? {
        if let button = view as? ASAuthorizationAppleIDButton { return button }
        for child in view.subviews {
            if let button = signInButton(in: child) { return button }
        }
        return nil
    }

    private func sidebar(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = sidebar(in: child) { return table }
        }
        return nil
    }
}

extension HostNavigationTests {
    func testAccountSidebarKeepsDiscoverySeparateFromSavedPairings() async throws {
        let fixture = try HostPanelFixture()
        let model = await fixture.makeModel()
        defer { model.stop() }
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(component: "Computers.json")
        let library = ComputerLibrary(file: file)
        for name in ["Harbor", "Studio", "Atlas"] {
            try library.add(ServerInfo(id: UUID().uuidString, name: name), at: HostEndpoint(host: "\(name).local", port: 47989))
        }
        let saved = library.computers[0]
        let incoming = UUID()
        let data = try JSONEncoder().encode([
            ["id": saved.id.uuidString, "name": "Untrusted display name"],
            ["id": incoming.uuidString, "name": "Juniper"]
        ])
        let rows = try JSONDecoder().decode([AccountHost].self, from: data)
        let directory = try AccountDiscovery(baseURL: XCTUnwrap(URL(string: "https://example.org")),
                                             token: String(repeating: "a", count: 64))
        var response: Result<[AccountHost], Error> = .success(rows)
        let list = AccountHostList(fetch: { _ in try response.get() }, sleep: { try await Task.sleep(for: $0) })
        defer { list.stop() }
        list.configure(discovery: directory)
        list.start()
        try await fixture.wait { list.state == .ready(rows) }
        let pairings = IsolatedPairings()
        let credentials = try ClientCredentials.generate()
        let pin = try ClientCredentials.certificateDER(credentials.certificate)
        pairings.save(.init(client: credentials, serverDER: pin, daylight: true), for: saved.id)
        let cache = LastScreenCache(folder: folder.appending(component: "LastScreens"))
        let session = SessionModel(client: SunshineSessionClient(store: pairings), screenCache: cache)
        library.destination = .computer(saved.id)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let wallpaper = try XCTUnwrap(NSImage(contentsOf: root.appending(path: "docs/mockups/alpine-dawn.png")))
        let icon = try XCTUnwrap(NSImage(contentsOf: root.appending(path: "Packaging/Daylight.icns")))
        let original = NSApp.applicationIconImage
        NSApp.applicationIconImage = icon
        let registered = wallpaper.setName("alpine-dawn")
        defer {
            NSApp.applicationIconImage = original
            if registered { wallpaper.setName(nil) }
        }
        var adding = false
        let addComputer = Binding(get: { adding }, set: { adding = $0 })
        let login = TestMacLogin()
        login.saved = login.session()
        let account = MacAccount(service: login, origin: login.origin) { directory in
            list.configure(discovery: directory)
        }
        account.restore()
        try await fixture.wait { account.phase == .signedIn && list.state == .ready(rows) }
        let computers = ComputerPicker(library: library, session: session, adding: addComputer,
                                       accountHosts: list, account: account)
        let picker = computers.environmentObject(model).frame(width: 944, height: 650)
        let host = NSHostingView(rootView: picker)
        let bounds = CGRect(x: 0, y: 0, width: 944, height: 650)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = host
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(sidebar(in: host))
        try await fixture.wait { table.selectedRow == 0 && session.pairing[saved.id] == .daylight }
        XCTAssertEqual(table.numberOfRows, 8) // three saved, Add Computer, heading, Juniper, divider and hosting
        let addRow = library.computers.count
        let accountRow = addRow + 2
        // Add Computer is an action, never a navigation destination.
        computers.addComputer()
        XCTAssertTrue(adding)
        adding = false
        XCTAssertEqual(table.selectedRow, 0)
        XCTAssertEqual(library.destination, .computer(saved.id))
        XCTAssertEqual(library.selected?.name, "Harbor")
        try renderHostView(picker, named: "account-saved", width: 944, maxHeight: 650)

        // Use only the repository's fictional desktop. The same native picker
        // renders with the last picture, then returns to Alpine Dawn on opt-out.
        let mock = try XCTUnwrap(NSImage(contentsOf: root.appending(path: "docs/mockups/02-desktop.png")))
        let frame = NSImage(size: NSSize(width: 800, height: 450), flipped: false) { bounds in
            let size = mock.size
            mock.draw(in: bounds, from: NSRect(x: size.width * 0.05, y: size.height * 0.15,
                                               width: size.width * 0.9, height: size.height * 0.68),
                      operation: .copy, fraction: 1)
            return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(frame.tiffRepresentation)))
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        await session.lastScreens.save(jpeg, for: saved.id)
        XCTAssertNotNil(session.lastScreens.image(for: saved.id))
        try renderHostView(picker, named: "last-screen", width: 944, maxHeight: 650)
        await session.lastScreens.setEnabled(false, for: saved.id)
        XCTAssertNil(session.lastScreens.image(for: saved.id))
        XCTAssertEqual(library.selected, saved)
        XCTAssertEqual(session.pairing[saved.id], .daylight)

        // Losing account presence changes the online indicator and the
        // directory section, never the selected computer or its pairing.
        account.signOut()
        try await fixture.wait { account.phase == .signedOut && table.numberOfRows == 6 && table.selectedRow == 0 }
        XCTAssertEqual(library.selected, saved)
        XCTAssertEqual(session.pairing[saved.id], .daylight)
        try renderHostView(picker, named: "account-signed-out", width: 944, maxHeight: 650)
        response = .success([])
        login.pending = true
        try await fixture.wait { self.signInButton(in: host) != nil }
        let button = try XCTUnwrap(signInButton(in: host))
        XCTAssertTrue(button.sendAction(button.action, to: button.target))
        XCTAssertEqual(account.phase, .signingIn)
        try renderHostView(picker, named: "account-signing-in", width: 944, maxHeight: 650)
        account.cancel()
        try await fixture.wait { account.phase == .signedOut }
        login.pending = false
        account.signIn(window: window)
        try await fixture.wait { account.phase == .signedIn }
        try await fixture.wait { list.state == .ready([]) && table.selectedRow == 0 }
        XCTAssertEqual(library.selected, saved)
        try renderHostView(picker, named: "account-offline", width: 944, maxHeight: 650)
        list.stop()
        try await fixture.wait { table.numberOfRows == 6 }
        response = .success(rows)
        list.start()
        try await fixture.wait { list.state == .ready(rows) && table.numberOfRows == 8 }
        try await fixture.wait { table.delegate?.tableView?(table, shouldSelectRow: accountRow) != false }
        host.layoutSubtreeIfNeeded()
        table.selectRowIndexes(IndexSet(integer: accountRow), byExtendingSelection: false)
        try await fixture.wait { library.destination == .accountHost(incoming) }
        XCTAssertNil(library.selected)
        XCTAssertNil(session.pairing[incoming])
        XCTAssertEqual(ComputerLibrary(file: file).computers, library.computers)
        XCTAssertEqual(library.computers.count, 3)
        try renderHostView(picker, named: "account-new", width: 944, maxHeight: 650)

        list.stop()
        try await fixture.wait { library.destination == nil && table.numberOfRows == 6 }
        XCTAssertNil(library.selected)
        library.destination = .hosting
        list.start()
        try await fixture.wait { list.state == .ready(rows) && table.numberOfRows == 8 && table.selectedRow == 7 }
        // The loading indicator and Juniper occupy the same row. Wait for
        // SwiftUI to replace the non-selectable indicator in AppKit.
        try await fixture.wait { table.delegate?.tableView?(table, shouldSelectRow: accountRow) != false }
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(library.destination, .hosting)
        table.selectRowIndexes(IndexSet(integer: accountRow), byExtendingSelection: false)
        try await fixture.wait { library.destination == .accountHost(incoming) }
        try library.add(ServerInfo(id: incoming.uuidString, name: "Juniper"), at: HostEndpoint(host: "juniper.local", port: 47989))
        try await fixture.wait { library.destination == .computer(incoming) && table.selectedRow == 3 }
        XCTAssertEqual(library.selected?.id, incoming)
        XCTAssertEqual(list.unsavedHosts(excluding: Set(library.computers.map(\.id))), [])
        XCTAssertFalse(session.pairing[incoming]?.isPaired == true)
        list.stop()
        try await fixture.wait { table.numberOfRows == 7 }
        XCTAssertEqual(library.destination, .computer(incoming))

        response = .failure(URLError(.notConnectedToInternet))
        list.start()
        XCTAssertEqual(list.state, .loading)
        try renderHostView(picker, named: "account-loading", width: 944, maxHeight: 650)
        try await fixture.wait { list.state == .unavailable }
        try renderHostView(picker, named: "account-error", width: 944, maxHeight: 650)
        response = .success([])
        list.retry()
        try await fixture.wait { list.state == .ready([]) }
        try renderHostView(picker, named: "account-empty", width: 944, maxHeight: 650)
        XCTAssertEqual(library.destination, .computer(incoming))
    }
}
