import AppKit
import XCTest
@testable import DaylightDiscovery

final class AppleAccountTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let thirtyDays: Int64 = 30 * 24 * 60 * 60
    private let start = "POST /v1/auth/apple/start"
    private let exchange = "POST /v1/auth/apple/exchange"
    private let current = "GET /v1/auth/session"
    private let end = "DELETE /v1/auth/session"

    // MARK: - Signing in

    @MainActor
    func testSignInRedeemsATicketBoundToItsChallengeAndKeepsOnlyTheSession() async throws {
        let (coordinator, storage, browser, account) = try fixture([.approve])
        let window = Self.window()

        let session = try await account.signIn(window: window)

        let requests = coordinator.requests
        XCTAssertEqual(requests.map { "\($0.method) \($0.url.absoluteString)" }, [
            "POST https://\(coordinator.host)/v1/auth/apple/start",
            "POST https://\(coordinator.host)/v1/auth/apple/exchange"
        ])
        let started = try fields(requests[0])
        let redeemed = try fields(requests[1])
        XCTAssertEqual(Set(started.keys), ["challenge"])
        XCTAssertEqual(Set(redeemed.keys), ["ticket", "verifier"])
        let challenge = try XCTUnwrap(started["challenge"])
        let verifier = try XCTUnwrap(redeemed["verifier"])
        XCTAssertTrue(FakeAppleCoordinator.isSecret(verifier))
        XCTAssertEqual(FakeAppleCoordinator.digest(verifier), challenge)
        for request in requests {
            XCTAssertNil(request.headers["Authorization"])
            XCTAssertNil(request.headers["Cookie"])
            XCTAssertEqual(request.headers["Content-Type"], "application/json")
            XCTAssertEqual(request.headers["Accept"], "application/json")
            XCTAssertEqual(request.headers["Cache-Control"], "no-store")
        }

        let page = try XCTUnwrap(browser.pages.first)
        XCTAssertEqual(browser.pages.count, 1)
        XCTAssertEqual(page.host, "appleid.apple.com")
        XCTAssertFalse(page.absoluteString.contains(verifier))
        XCTAssertEqual(browser.schemes, ["app.daylight.mac"])
        XCTAssertTrue(browser.windows.first === window)

        XCTAssertTrue(FakeAppleCoordinator.isSecret(session.token))
        XCTAssertEqual(coordinator.liveTokens, [session.token])
        XCTAssertEqual(session.expiresAt, Self.now.addingTimeInterval(TimeInterval(Self.thirtyDays)))

        // Only the token and expiry are kept, under this coordinator's origin.
        XCTAssertEqual(Array(storage.records.keys), [coordinator.serializedOrigin])
        let record = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(storage.records[coordinator.serializedOrigin])) as? [String: Any])
        XCTAssertEqual(Set(record.keys), ["token", "expires_at"])
        XCTAssertEqual(record["token"] as? String, session.token)
        XCTAssertEqual((record["expires_at"] as? NSNumber)?.int64Value,
                       Int64(Self.now.timeIntervalSince1970) + Self.thirtyDays)
        let restored = try await account.restore()
        XCTAssertEqual(restored, session)
        XCTAssertFalse(UserDefaults.standard.dictionaryRepresentation().values.contains {
            "\($0)".contains(session.token)
        })
    }

    @MainActor
    func testSigningInAgainUsesAFreshProofAndRevokesTheReplacedSession() async throws {
        let (coordinator, _, _, account) = try fixture([.approve, .approve])
        let first = try await account.signIn(window: Self.window())
        let second = try await account.signIn(window: Self.window())

        XCTAssertNotEqual(first.token, second.token)
        try await appleWait { coordinator.liveTokens == [second.token] }
        let challenges = try coordinator.requests.filter { $0.url.path == "/v1/auth/apple/start" }
            .map { try fields($0)["challenge"] }
        XCTAssertEqual(Set(challenges).count, 2)
        let posts = coordinator.requests.filter { $0.method == "POST" }
        XCTAssertTrue(posts.allSatisfy { $0.headers["Authorization"] == nil })
        let revoked = coordinator.requests.filter { $0.method == "DELETE" }.map { $0.headers["Authorization"] }
        XCTAssertEqual(revoked, ["Bearer \(first.token)"])
        let restored = try await account.restore()
        XCTAssertEqual(restored, second)
    }

    @MainActor
    func testLeavingOrFailingAtTheSheetKeepsNothing() async throws {
        let (coordinator, storage, _, account) = try fixture([.closeSheet, .cancelAtApple, .failAtApple, .unavailable])
        await expectCancellation { _ = try await account.signIn(window: Self.window()) }
        await expectCancellation { _ = try await account.signIn(window: Self.window()) }
        await expect(.signInFailed) { _ = try await account.signIn(window: Self.window()) }
        await expect(.browserUnavailable) { _ = try await account.signIn(window: Self.window()) }

        XCTAssertEqual(coordinator.requests.map(\.url.path), Array(repeating: "/v1/auth/apple/start", count: 4))
        XCTAssertTrue(storage.records.isEmpty)
        XCTAssertTrue(coordinator.liveTokens.isEmpty)
    }

    @MainActor
    func testCallbacksToAnyOtherAddressAreRefusedBeforeAnExchange() async throws {
        let ticket = String(repeating: "ab", count: 32)
        let spoofs = [
            "app.daylight.mac://evil/apple?ticket=\(ticket)", "app.daylight.mac://auth/apple?ticket=\(ticket)&next=x",
            "app.daylight.mac://auth/apple?code=\(ticket)", "https://evil.example/auth/apple?ticket=\(ticket)",
            "app.daylight.mac://auth/apple?ticket=\(ticket.uppercased())", "app.daylight.mac://auth/apple"
        ].compactMap(URL.init(string:))
        let (coordinator, storage, _, account) = try fixture(spoofs.map { .answer($0) })
        for _ in spoofs {
            await expect(.invalidCallback) { _ = try await account.signIn(window: Self.window()) }
        }
        XCTAssertEqual(coordinator.requests.map(\.url.path),
                       Array(repeating: "/v1/auth/apple/start", count: spoofs.count))
        XCTAssertTrue(storage.records.isEmpty)
    }

    @MainActor
    func testPagesOtherThanApplesAnonymousSignInAreNeverOpened() async throws {
        let (coordinator, storage, browser, account) = try fixture()
        let apple = "https://appleid.apple.com/auth/authorize?client_id=c"
        let callback = "https://\(coordinator.host)/v1/auth/apple/callback"
        let pages = [
            "https://evil.example/auth/authorize?client_id=c&redirect_uri=\(callback)" +
                "&response_type=code&response_mode=form_post&state=s&nonce=n",
            apple + "&redirect_uri=https://evil.example/v1/auth/apple/callback" +
                "&response_type=code&response_mode=form_post&state=s&nonce=n",
            apple + "&redirect_uri=\(callback)&response_type=code&response_mode=query&state=s&nonce=n",
            apple + "&redirect_uri=\(callback)&response_type=code&response_mode=form_post" +
                "&scope=name%20email&state=s&nonce=n"
        ]
        for page in pages {
            coordinator.script(start, .json(200, ["authorization_url": page]))
            await expect(.untrustedAuthorization) { _ = try await account.signIn(window: Self.window()) }
        }
        coordinator.script(start, .json(200, ["authorization_url": 42]), .json(200, ["page": pages[0]]))
        await expect(.invalidResponse) { _ = try await account.signIn(window: Self.window()) }
        await expect(.invalidResponse) { _ = try await account.signIn(window: Self.window()) }
        XCTAssertTrue(browser.pages.isEmpty)
        XCTAssertTrue(storage.records.isEmpty)
    }

    @MainActor
    func testRefusedOrUnusableExchangesKeepNothingAndRevokeWhatWasIssued() async throws {
        let (coordinator, storage, _, account) = try fixture(Array(repeating: .approve, count: 4))
        // A ticket the coordinator no longer honours.
        coordinator.script(exchange, .status(400))
        await expect(.httpStatus(400)) { _ = try await account.signIn(window: Self.window()) }
        // A session that ended before it arrived.
        coordinator.issue(lifetime: -60)
        await expect(.expired) { _ = try await account.signIn(window: Self.window()) }
        // Longer than the coordinator ever issues.
        coordinator.issue(lifetime: 60 * 24 * 60 * 60)
        await expect(.invalidResponse) { _ = try await account.signIn(window: Self.window()) }
        try await appleWait { coordinator.requests.filter { $0.method == "DELETE" }.count == 2 }
        XCTAssertTrue(coordinator.liveTokens.isEmpty)
        // A malformed token.
        coordinator.script(exchange, .json(200, ["token": "ABC", "expires_at": 1_900_000_000]))
        await expect(.invalidResponse) { _ = try await account.signIn(window: Self.window()) }
        XCTAssertTrue(storage.records.isEmpty)
    }

    @MainActor
    func testCancellingDuringTheExchangeRevokesTheSessionItIssues() async throws {
        let (coordinator, storage, _, account) = try fixture([.approve])
        let gate = AppleGate()
        coordinator.hold(exchange, until: gate)
        let window = Self.window()
        let signIn = Task { try await account.signIn(window: window) }
        // The coordinator has issued a session; its answer is held.
        try await appleWait { coordinator.liveTokens.count == 1 }

        signIn.cancel()
        await expectCancellation { _ = try await signIn.value }
        XCTAssertEqual(coordinator.liveTokens.count, 1)

        gate.open()
        try await appleWait { coordinator.liveTokens.isEmpty }
        XCTAssertTrue(storage.records.isEmpty)
    }

    @MainActor
    func testCancellingWhileTheSheetIsOpenEndsTheSignIn() async throws {
        let (coordinator, storage, browser, account) = try fixture([.waitUntilCancelled])
        let window = Self.window()
        let signIn = Task { try await account.signIn(window: window) }
        try await appleWait { browser.pages.count == 1 }

        signIn.cancel()
        await expectCancellation { _ = try await signIn.value }
        XCTAssertEqual(coordinator.requests.map(\.url.path), ["/v1/auth/apple/start"])
        XCTAssertTrue(storage.records.isEmpty)
    }

    @MainActor
    func testAKeychainRefusalAfterTheExchangeRevokesTheSession() async throws {
        let (coordinator, storage, _, account) = try fixture([.approve])
        storage.refuse("write", with: errSecInteractionNotAllowed)
        await expect(.keychain(errSecInteractionNotAllowed)) { _ = try await account.signIn(window: Self.window()) }
        try await appleWait {
            coordinator.requests.contains { $0.method == "DELETE" } && coordinator.liveTokens.isEmpty
        }
        XCTAssertTrue(storage.records.isEmpty)
    }

    // MARK: - Restoring

    @MainActor
    func testRestoreReadsOnlyTheKeychainAndDropsExpiredOrUnreadableRecords() async throws {
        let clock = AppleTestClock(Self.now)
        let (coordinator, storage, _, account) = try fixture([.approve], clock: clock)
        let none = try await account.restore()
        XCTAssertNil(none)
        let session = try await account.signIn(window: Self.window())
        let asked = coordinator.requests.count
        let restored = try await account.restore()
        XCTAssertEqual(restored, session)

        // A refused read is reported, and the record stays.
        storage.refuse("read", with: errSecInteractionNotAllowed)
        await expect(.keychain(errSecInteractionNotAllowed)) { _ = try await account.restore() }
        storage.refuse("read", with: nil)
        XCTAssertNotNil(storage.records[coordinator.serializedOrigin])

        // Once expired, it is removed.
        clock.now = session.expiresAt
        let expired = try await account.restore()
        XCTAssertNil(expired)
        XCTAssertTrue(storage.records.isEmpty)

        // So is a record this version cannot read.
        for record in ["{", #"{"token":"ABC","expires_at":1900000000}"#,
                       #"{"token":"\#(session.token)"}"#, #"{"token":"\#(session.token)","expires_at":"soon"}"#,
                       String(repeating: " ", count: 2048)] {
            storage.put(Data(record.utf8), account: coordinator.serializedOrigin)
            let unreadable = try await account.restore()
            XCTAssertNil(unreadable, record)
            XCTAssertTrue(storage.records.isEmpty, record)
        }
        XCTAssertEqual(coordinator.requests.count, asked)
    }

    @MainActor
    func testSessionsBelongToTheCoordinatorThatIssuedThem() async throws {
        let (coordinator, storage, _, account) = try fixture([.approve])
        let session = try await account.signIn(window: Self.window())

        // Another coordinator sharing this keychain neither reads nor receives the session.
        let other = FakeAppleCoordinator(clock: { Self.now })
        AppleCoordinatorProtocol.register(other, in: self)
        let elsewhere = try AppleAccount(origin: other.origin, storage: storage,
                                         browser: FakeAppleBrowser(other, steps: []),
                                         protocols: [AppleCoordinatorProtocol.self], now: { Self.now })
        let restored = try await elsewhere.restore()
        XCTAssertNil(restored)
        await expect(.wrongOrigin) { _ = try await elsewhere.validate(session) }
        await expect(.wrongOrigin) { try await elsewhere.signOut(session) }
        XCTAssertTrue(other.requests.isEmpty)
        XCTAssertEqual(Array(storage.records.keys), [coordinator.serializedOrigin])
        XCTAssertEqual(coordinator.liveTokens, [session.token])
        let valid = try await account.validate(session)
        XCTAssertTrue(valid)
    }

    // MARK: - Validating

    @MainActor
    func testValidateSendsOnlyTheBearerTokenAndReportsRefusalAsFalse() async throws {
        let clock = AppleTestClock(Self.now)
        let (coordinator, storage, _, account) = try fixture([.approve], clock: clock)
        let session = try await account.signIn(window: Self.window())
        let valid = try await account.validate(session)
        XCTAssertTrue(valid)
        let check = try XCTUnwrap(coordinator.requests.last)
        XCTAssertEqual("\(check.method) \(check.url.absoluteString)", "GET https://\(coordinator.host)/v1/auth/session")
        XCTAssertEqual(check.headers["Authorization"], "Bearer \(session.token)")
        XCTAssertTrue(check.body.isEmpty)

        // Failures to ask are errors, never a sign-out.
        coordinator.script(current, .failure(.notConnectedToInternet), .failure(.timedOut), .status(500), .status(403),
                           .json(200, ["expires_at": session.expirySeconds + 1]), .json(200, ["expires": 1]))
        await expect(.transport(.notConnectedToInternet)) { _ = try await account.validate(session) }
        await expect(.transport(.timedOut)) { _ = try await account.validate(session) }
        await expect(.httpStatus(500)) { _ = try await account.validate(session) }
        await expect(.httpStatus(403)) { _ = try await account.validate(session) }
        await expect(.invalidResponse) { _ = try await account.validate(session) }
        await expect(.invalidResponse) { _ = try await account.validate(session) }

        // A refused session is invalid, and stays on this Mac until forgotten.
        coordinator.endAllSessions()
        let refused = try await account.validate(session)
        XCTAssertFalse(refused)
        XCTAssertNotNil(storage.records[coordinator.serializedOrigin])

        // An expired session is invalid without asking.
        let asked = coordinator.requests.count
        clock.now = session.expiresAt
        let expired = try await account.validate(session)
        XCTAssertFalse(expired)
        XCTAssertEqual(coordinator.requests.count, asked)
    }

    @MainActor
    func testCancellingAValidationThrowsCancellationError() async throws {
        let (coordinator, _, _, account) = try fixture([.approve])
        let session = try await account.signIn(window: Self.window())
        let gate = AppleGate()
        coordinator.hold(current, until: gate)
        defer { gate.open() }
        let check = Task { try await account.validate(session) }
        try await appleWait { coordinator.requests.last?.method == "GET" }
        check.cancel()
        await expectCancellation { _ = try await check.value }
    }

    @MainActor
    func testRepliesAreBoundedTypedAndNeverRedirected() async throws {
        let (coordinator, _, browser, account) = try fixture([.approve])
        let session = try await account.signIn(window: Self.window())
        let elsewhere = FakeAppleCoordinator(clock: { Self.now })
        AppleCoordinatorProtocol.register(elsewhere, in: self)
        for status in [301, 302, 303, 307, 308] {
            let target = try XCTUnwrap(URL(string: "https://\(elsewhere.host)/v1/auth/session"))
            coordinator.script(current, .redirect(status, to: target))
            await expect(.httpStatus(status)) { _ = try await account.validate(session) }
        }
        // The bearer token never followed a redirect.
        XCTAssertTrue(elsewhere.requests.isEmpty)

        let json = ["Content-Type": "application/json"]
        coordinator.script(
            start,
            .reply(200, headers: json, body: Data(repeating: 0x20, count: AppleAccountAPI.maximumBytes + 1)),
            .reply(200, headers: json.merging(["Content-Length": "100000"]) { $1 }, body: Data("{}".utf8)),
            .reply(200, headers: ["Content-Type": "text/html"], body: Data("{}".utf8)),
            .reply(200, headers: json.merging(["Content-Encoding": "gzip"]) { $1 }, body: Data("{}".utf8)),
            .reply(200, headers: json, body: Data("{".utf8)),
            .status(201)
        )
        await expect(.responseTooLarge) { _ = try await account.signIn(window: Self.window()) }
        await expect(.responseTooLarge) { _ = try await account.signIn(window: Self.window()) }
        await expect(.invalidResponse) { _ = try await account.signIn(window: Self.window()) }
        await expect(.invalidResponse) { _ = try await account.signIn(window: Self.window()) }
        await expect(.invalidResponse) { _ = try await account.signIn(window: Self.window()) }
        await expect(.httpStatus(201)) { _ = try await account.signIn(window: Self.window()) }
        XCTAssertEqual(browser.pages.count, 1)
    }

    // MARK: - Signing out

    @MainActor
    func testSignOutForgetsTheSessionHereEvenWhenTheCoordinatorCannotEndIt() async throws {
        let (coordinator, storage, _, account) = try fixture(Array(repeating: .approve, count: 4))
        let first = try await account.signIn(window: Self.window())
        try await account.signOut(first)
        XCTAssertTrue(storage.records.isEmpty)
        XCTAssertTrue(coordinator.liveTokens.isEmpty)
        let ended = try XCTUnwrap(coordinator.requests.last)
        XCTAssertEqual("\(ended.method) \(ended.url.absoluteString)",
                       "DELETE https://\(coordinator.host)/v1/auth/session")
        XCTAssertEqual(ended.headers["Authorization"], "Bearer \(first.token)")
        // The coordinator has forgotten it already (401), which counts as ended.
        try await account.signOut(first)

        let elsewhere = try XCTUnwrap(URL(string: "https://\(coordinator.host)/elsewhere"))
        for answer in [FakeAppleCoordinator.Answer.failure(.notConnectedToInternet), .status(500),
                       .redirect(307, to: elsewhere)] {
            let session = try await account.signIn(window: Self.window())
            coordinator.script(end, answer)
            await expect(.notRevoked) { try await account.signOut(session) }
            XCTAssertTrue(storage.records.isEmpty)
            XCTAssertTrue(coordinator.liveTokens.contains(session.token))
        }
    }

    @MainActor
    func testAKeychainRefusalAtSignOutIsReportedOnceTheCoordinatorIsAsked() async throws {
        let (coordinator, storage, _, account) = try fixture([.approve])
        let session = try await account.signIn(window: Self.window())
        storage.refuse("delete", with: errSecInteractionNotAllowed)
        await expect(.keychain(errSecInteractionNotAllowed)) { try await account.signOut(session) }
        XCTAssertTrue(coordinator.liveTokens.isEmpty)

        // Both failing reports the keychain, which still holds the session.
        let again = try await account.restore()
        XCTAssertEqual(again, session)
        coordinator.script(end, .failure(.notConnectedToInternet))
        await expect(.keychain(errSecInteractionNotAllowed)) { try await account.signOut(session) }
    }

    @MainActor
    func testSigningOutOfAnExpiredSessionOnlyForgetsIt() async throws {
        let clock = AppleTestClock(Self.now)
        let (coordinator, storage, _, account) = try fixture([.approve], clock: clock)
        let session = try await account.signIn(window: Self.window())
        let asked = coordinator.requests.count
        clock.now = session.expiresAt
        try await account.signOut(session)
        XCTAssertEqual(coordinator.requests.count, asked)
        XCTAssertTrue(storage.records.isEmpty)
    }

    @MainActor
    func testForgetRemovesOnlyThisMacsCopy() async throws {
        let (coordinator, storage, _, account) = try fixture([.approve])
        let session = try await account.signIn(window: Self.window())
        let asked = coordinator.requests.count
        try await account.forget()
        try await account.forget()
        XCTAssertTrue(storage.records.isEmpty)
        XCTAssertEqual(coordinator.requests.count, asked)
        XCTAssertEqual(coordinator.liveTokens, [session.token])

        storage.refuse("delete", with: errSecAuthFailed)
        await expect(.keychain(errSecAuthFailed)) { try await account.forget() }
    }

    // MARK: - Origins and descriptions

    func testOnlyHTTPSOrExplicitLoopbackCoordinatorsAreAccepted() throws {
        for value in ["https://example.org", "https://example.org:8443/", "http://127.0.0.1:54123"] {
            XCTAssertNoThrow(try AppleAccount(origin: XCTUnwrap(URL(string: value))), value)
        }
        for value in ["http://example.org", "http://localhost:54123", "http://127.0.0.1", "https://example.org/v1",
                      "https://user@example.org", "https://example.org/?q", "file:///tmp"] {
            XCTAssertThrowsError(try AppleAccount(origin: XCTUnwrap(URL(string: value))), value) {
                XCTAssertEqual($0 as? AppleAccount.Failure, .invalidOrigin)
            }
        }
    }

    @MainActor
    func testDescriptionsOfASessionNeverIncludeItsToken() async throws {
        let (_, _, _, account) = try fixture([.approve])
        let session = try await account.signIn(window: Self.window())
        var dumped = ""
        dump(session, to: &dumped)
        let children = Mirror(reflecting: session).children.map { "\($0.value)" }.joined()
        for text in [String(describing: session), "\(session)", String(reflecting: session), dumped, children] {
            XCTAssertFalse(text.contains(session.token))
        }
    }

    // MARK: - Helpers

    @MainActor
    private func fixture(_ steps: [FakeAppleBrowser.Step] = [], clock: AppleTestClock? = nil) throws
        -> (FakeAppleCoordinator, AppleMemoryStorage, FakeAppleBrowser, AppleAccount) {
        let clock = clock ?? AppleTestClock(Self.now)
        let coordinator = FakeAppleCoordinator(clock: { clock.now })
        AppleCoordinatorProtocol.register(coordinator, in: self)
        let storage = AppleMemoryStorage()
        let browser = FakeAppleBrowser(coordinator, steps: steps)
        let account = try AppleAccount(origin: coordinator.origin, storage: storage, browser: browser,
                                       protocols: [AppleCoordinatorProtocol.self], now: { clock.now })
        return (coordinator, storage, browser, account)
    }

    @MainActor
    private static func window() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: .titled,
                 backing: .buffered, defer: true)
    }

    private func fields(_ request: StubDirectory.Received) throws -> [String: String] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: String])
    }

    @MainActor
    private func expect(_ failure: AppleAccount.Failure, file: StaticString = #filePath, line: UInt = #line,
                        _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Unexpected success", file: file, line: line)
        } catch let error as AppleAccount.Failure {
            XCTAssertEqual(error, failure, file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }

    @MainActor
    private func expectCancellation(file: StaticString = #filePath, line: UInt = #line,
                                    _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Unexpected success", file: file, line: line)
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }
}
