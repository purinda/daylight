#if DAYLIGHT_COORDINATOR_TESTS
import AppKit
import XCTest
@testable import DaylightDiscovery

/// The real Rust API and Swift client agree on the authorization request
/// and cancellation callback. Only the interaction at Apple is simulated.
final class CoordinatorLoginTests: XCTestCase {
    @MainActor
    func testCancelledSignInThroughRustCoordinator() async throws {
        _ = NSApplication.shared
        let env = ProcessInfo.processInfo.environment
        let port = try XCTUnwrap(env["DAYLIGHT_TEST_DISCOVERY_PORT"].flatMap(UInt16.init))
        let origin = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let browser = CancellingBrowser(
            origin: origin, service: try XCTUnwrap(env["DAYLIGHT_TEST_APPLE_SERVICE"]),
            expectedOrigin: try XCTUnwrap(env["DAYLIGHT_TEST_APPLE_ORIGIN"])
        )
        let storage = AppleMemoryStorage()
        let account = try AppleAccount(origin: origin, storage: storage, browser: browser)
        do {
            _ = try await account.signIn(window: NSWindow())
            XCTFail("A cancelled sign-in cannot issue a session")
        } catch is CancellationError {
            XCTAssertTrue(storage.records.isEmpty)
        }
        let unknown = AppleSession(token: String(repeating: "a", count: 64),
                                   expiresAt: Int64(Date().timeIntervalSince1970 + 300),
                                   origin: origin.absoluteString)
        let valid = try await account.validate(unknown)
        XCTAssertFalse(valid)
        try await account.signOut(unknown)
    }
}

private struct CancellingBrowser: AppleBrowser {
    let origin: URL
    let service: String
    let expectedOrigin: String

    @MainActor
    func open(_ page: URL, callbackScheme: String, over window: NSWindow) async throws -> URL {
        let query = try XCTUnwrap(URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems)
        let state = try XCTUnwrap(query.first { $0.name == "state" }?.value)
        let path = "/v1/auth/apple/callback"
        XCTAssertEqual(page.host, "appleid.apple.com")
        XCTAssertEqual(query.first { $0.name == "redirect_uri" }?.value, expectedOrigin + path)
        XCTAssertEqual(query.first { $0.name == "client_id" }?.value, service)
        XCTAssertEqual(callbackScheme, "app.daylight.mac")
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "state", value: state),
                           URLQueryItem(name: "error", value: "user_cancelled_authorize")]
        var request = URLRequest(url: origin.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = try XCTUnwrap(form.percentEncodedQuery?.data(using: .utf8))
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        let (_, response) = try await client.data(for: request, delegate: StopRedirect())
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 303)
        let callback = try XCTUnwrap(http.value(forHTTPHeaderField: "Location"))
        XCTAssertEqual(callback, "app.daylight.mac://auth/apple?error=cancelled")
        return try XCTUnwrap(URL(string: callback))
    }

    private final class StopRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
#endif
