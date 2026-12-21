#if arch(arm64)
import AppKit
import SwiftUI
import XCTest
@testable import Daylight
@testable import DaylightDiscovery
@testable import DaylightHosting

@MainActor
final class TestMacLogin: MacAccountService {
    let origin = URL(string: "https://account.example.org")!
    var saved: AppleSession?
    var check: Result<Bool, Error> = .success(true)
    var delay: CheckedContinuation<Bool, Never>?
    var blockCheck = false
    var pending = false
    var restores = 0
    var forgets = 0
    var revocations = 0
    var offline = false
    var failed = false

    func session(seconds: Double = 3600) -> AppleSession {
        AppleSession(token: String(repeating: "a", count: 64),
                     expiresAt: Int64(Date().timeIntervalSince1970 + seconds), origin: origin.absoluteString)
    }

    func restore() async throws -> AppleSession? {
        restores += 1
        return saved
    }

    func validate(_ session: AppleSession) async throws -> Bool {
        if blockCheck { return await withCheckedContinuation { delay = $0 } }
        return try check.get()
    }

    func signIn(window: NSWindow) async throws -> AppleSession {
        if pending { try await Task.sleep(for: .seconds(60)) }
        if failed { throw AppleAccount.Failure.signInFailed }
        return session()
    }

    func signOut(_ session: AppleSession) async throws {
        revocations += 1
        if offline { throw AppleAccount.Failure.notRevoked }
    }

    func forget() async throws { forgets += 1 }
}

@MainActor
final class MacAccountTests: XCTestCase {
    private func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Account state did not settle", line: line)
    }

    func testAccountChangesUpdateHostingAndClientRoutesTogether() async throws {
        _ = NSApplication.shared
        let login = TestMacLogin()
        let delegate = DaylightDelegate(info: ["DaylightAccountOrigin": login.origin.absoluteString,
                                               "DaylightRendezvous": "1.2.3.4:47990"])
        XCTAssertNotNil(delegate.account)
        XCTAssertNil(delegate.directory)
        XCTAssertNil(delegate.session.internet)
        XCTAssertFalse(delegate.hosting.internetConnections)
        delegate.configureAccount(login, origin: login.origin)
        let account = try XCTUnwrap(delegate.account)
        login.saved = login.session()
        account.restore()
        try await wait { account.phase == .signedIn }
        XCTAssertNotNil(delegate.directory)
        XCTAssertNotNil(delegate.session.internet)
        XCTAssertTrue(delegate.hosting.internetConnections)
        account.signOut()
        XCTAssertNil(delegate.directory)
        XCTAssertNil(delegate.session.internet)
        XCTAssertFalse(delegate.hosting.internetConnections)
        try await wait { account.phase == .signedOut }
    }

    func testOfflineRestorePreservesSessionUntilExplicitSignOut() async throws {
        let login = TestMacLogin()
        login.saved = login.session()
        login.check = .failure(URLError(.notConnectedToInternet))
        login.offline = true
        var changes = [Bool]()
        let account = MacAccount(service: login, origin: login.origin) { changes.append($0 != nil) }
        account.restore()
        account.restore()
        try await wait { account.phase == .signedIn }
        XCTAssertEqual(login.restores, 1)
        XCTAssertNil(account.notice)
        account.signOut()
        XCTAssertEqual(changes, [true, false])
        try await wait { account.phase == .signedOut }
        XCTAssertEqual(account.notice, .offlineSignOut)
        XCTAssertEqual(login.revocations, 1)
    }

    func testInvalidatedCredentialWithdrawsPresenceAndForgetsToken() async throws {
        let login = TestMacLogin()
        login.saved = login.session()
        login.check = .success(false)
        var changes = [Bool]()
        let account = MacAccount(service: login, origin: login.origin) { changes.append($0 != nil) }
        account.restore()
        try await wait { account.phase == .signedOut }
        XCTAssertEqual(changes, [true, false])
        XCTAssertEqual(account.notice, .expired)
        XCTAssertEqual(login.forgets, 1)
        XCTAssertEqual(login.revocations, 0)
    }

    func testExpiredSessionWithdrawsEvenWhenHostIsIdle() async throws {
        let login = TestMacLogin()
        login.saved = login.session(seconds: 1.1)
        var changes = [Bool]()
        let account = MacAccount(service: login, origin: login.origin) { changes.append($0 != nil) }
        account.restore()
        try await wait { account.notice == .expired }
        XCTAssertEqual(changes, [true, false])
        XCTAssertEqual(login.forgets, 1)
    }

    func testLateValidationCannotEndReplacementSession() async throws {
        _ = NSApplication.shared
        let login = TestMacLogin()
        login.saved = login.session()
        login.blockCheck = true
        var changes = [Bool]()
        let account = MacAccount(service: login, origin: login.origin) { changes.append($0 != nil) }
        account.restore()
        try await wait { login.delay != nil }
        account.signOut()
        try await wait { account.phase == .signedOut }
        account.signIn(window: NSWindow())
        try await wait { account.phase == .signedIn }
        login.delay?.resume(returning: false)
        login.delay = nil
        await Task.yield()
        XCTAssertEqual(changes, [true, false, true])
        XCTAssertEqual(login.forgets, 0)
    }

    func testFailedLoginPresentsAnAlertUnderTheSessionAlertModifier() async throws {
        _ = NSApplication.shared
        let login = TestMacLogin()
        login.failed = true
        let account = MacAccount(service: login, origin: login.origin) { _ in XCTFail("Unexpected route") }
        let footer = AccountFooter(account: account)
            .frame(width: 244, height: 80)
            .alert(item: Binding<SessionModel.Failure?>.constant(nil)) { _ in Alert(title: Text("Session")) }
        let bounds = NSRect(x: 0, y: 0, width: 520, height: 300)
        let window = NSWindow(contentRect: bounds, styleMask: .titled, backing: .buffered, defer: false)
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: footer)
        window.orderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil)
            window.contentView = nil
        }
        account.restore()
        try await wait { account.phase == .signedOut }
        account.signIn(window: window)
        try await wait { window.attachedSheet != nil }
        XCTAssertEqual(account.notice, .failed)
    }

    func testCancellationAndFailureLeaveLocalModeAvailable() async throws {
        _ = NSApplication.shared
        let login = TestMacLogin()
        let account = MacAccount(service: login, origin: login.origin) { _ in XCTFail("Unexpected route") }
        account.restore()
        try await wait { account.phase == .signedOut }
        login.pending = true
        account.signIn(window: NSWindow())
        account.cancel()
        try await wait { account.phase == .signedOut }
        XCTAssertNil(account.notice)
        login.pending = false
        login.failed = true
        account.signIn(window: NSWindow())
        try await wait { account.phase == .signedOut }
        XCTAssertEqual(account.notice, .failed)
    }
}
#endif
