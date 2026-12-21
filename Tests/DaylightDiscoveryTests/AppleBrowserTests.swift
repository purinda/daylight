import AppKit
import AuthenticationServices
import XCTest
@testable import DaylightDiscovery

/// Stands in for the system sheet. Each test decides how it ends.
@MainActor
private final class FakeWebSession: AppleWebSession {
    var presentationContextProvider: (any ASWebAuthenticationPresentationContextProviding)?
    var prefersEphemeralWebBrowserSession = false
    let page: URL
    let scheme: String
    let complete: AppleWebBrowser.Completion
    let starts: Bool
    private(set) var started = 0
    private(set) var cancelled = 0

    init(page: URL, scheme: String, starts: Bool, complete: @escaping AppleWebBrowser.Completion) {
        self.page = page
        self.scheme = scheme
        self.starts = starts
        self.complete = complete
    }

    func start() -> Bool {
        started += 1
        return starts
    }

    func cancel() {
        cancelled += 1
    }
}

@MainActor
private final class SheetProbe {
    var sessions: [FakeWebSession] = []
    var starts = true

    static func window() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: .titled,
                 backing: .buffered, defer: true)
    }

    /// Opens `page` from a task the test can cancel, as a sign-in would.
    func open(_ page: URL, over window: NSWindow? = nil) -> Task<URL, Error> {
        let window = window ?? Self.window()
        let browser = AppleWebBrowser { page, scheme, complete in
            let session = FakeWebSession(page: page, scheme: scheme, starts: self.starts, complete: complete)
            self.sessions.append(session)
            return session
        }
        return Task { try await browser.open(page, callbackScheme: "app.daylight.mac", over: window) }
    }

    func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

final class AppleBrowserTests: XCTestCase {
    private let page = URL(string: "https://appleid.apple.com/auth/authorize?state=s")!
    private let callback = URL(string: "app.daylight.mac://auth/apple?error=cancelled")!

    @MainActor
    func testShowsAnEphemeralSheetOverTheWindowAndReturnsTheCallback() async throws {
        let probe = SheetProbe()
        let window = SheetProbe.window()
        let opened = probe.open(page, over: window)
        try await probe.wait { probe.sessions.first?.started == 1 }

        let session = try XCTUnwrap(probe.sessions.first)
        XCTAssertEqual(session.page, page)
        XCTAssertEqual(session.scheme, "app.daylight.mac")
        XCTAssertTrue(session.prefersEphemeralWebBrowserSession)
        let anchor = try XCTUnwrap(session.presentationContextProvider)
        let system = ASWebAuthenticationSession(url: page, callbackURLScheme: "app.daylight.mac") { _, _ in }
        XCTAssertTrue(anchor.presentationAnchor(for: system) === window)

        session.complete(callback, nil)
        let returned = try await opened.value
        XCTAssertEqual(returned, callback)
        XCTAssertEqual(session.cancelled, 0)
    }

    @MainActor
    func testClosingTheSheetIsCancellation() async throws {
        let probe = SheetProbe()
        let opened = probe.open(page)
        try await probe.wait { probe.sessions.first?.started == 1 }
        probe.sessions[0].complete(nil, ASWebAuthenticationSessionError(.canceledLogin))
        await expectCancellation(opened)
    }

    @MainActor
    func testASheetThatCannotBeShownOrEndsWithoutACallbackIsUnavailable() async throws {
        let probe = SheetProbe()
        probe.starts = false
        await expectUnavailable(probe.open(page))
        XCTAssertEqual(probe.sessions.first?.cancelled, 1)

        probe.starts = true
        for error in [ASWebAuthenticationSessionError(.presentationContextInvalid),
                      ASWebAuthenticationSessionError(.presentationContextNotProvided), nil] as [(any Error)?] {
            let count = probe.sessions.count
            let opened = probe.open(page)
            try await probe.wait { probe.sessions.count == count + 1 && probe.sessions[count].started == 1 }
            probe.sessions[count].complete(nil, error)
            await expectUnavailable(opened)
        }
    }

    @MainActor
    func testCancellingTheWaitingTaskClosesTheSheetOnce() async throws {
        let probe = SheetProbe()
        let opened = probe.open(page)
        try await probe.wait { probe.sessions.first?.started == 1 }
        opened.cancel()
        await expectCancellation(opened)
        let session = probe.sessions[0]
        XCTAssertEqual(session.cancelled, 1)

        // The system may still report the closed sheet. Nothing changes.
        session.complete(callback, nil)
        session.complete(nil, ASWebAuthenticationSessionError(.canceledLogin))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(session.cancelled, 1)
    }

    @MainActor
    func testACancelledCallerNeverShowsTheSheet() async throws {
        let probe = SheetProbe()
        let opened = probe.open(page)
        opened.cancel()
        await expectCancellation(opened)
        XCTAssertTrue(probe.sessions.isEmpty)
    }

    // MARK: - Helpers

    @MainActor
    private func expectCancellation(_ task: Task<URL, Error>, file: StaticString = #filePath,
                                    line: UInt = #line) async {
        do {
            _ = try await task.value
            XCTFail("Unexpected success", file: file, line: line)
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }

    @MainActor
    private func expectUnavailable(_ task: Task<URL, Error>, file: StaticString = #filePath,
                                   line: UInt = #line) async {
        do {
            _ = try await task.value
            XCTFail("Unexpected success", file: file, line: line)
        } catch is AppleBrowserUnavailable {
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }
}
