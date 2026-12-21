import AppKit
import CryptoKit
import Foundation
import XCTest
@testable import DaylightDiscovery

/// Keeps held answers back until the test opens it.
final class AppleGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var pending: [() -> Void] = []

    func open() {
        let answers = lock.withLock {
            isOpen = true
            defer { pending.removeAll() }
            return pending
        }
        answers.forEach { $0() }
    }

    fileprivate func whenOpen(_ answer: @escaping () -> Void) {
        let now = lock.withLock {
            if !isOpen { pending.append(answer) }
            return isOpen
        }
        if now { answer() }
    }
}

/// A coordinator that keeps the Apple account contract in memory: single-use
/// states and tickets bound to the challenge that began each sign-in, and
/// bearer sessions with a fixed expiry. It is reached through
/// `AppleCoordinatorProtocol` at its own HTTPS host. Tests may script or hold
/// the answers to an endpoint such as `"GET /v1/auth/session"`.
///
/// It checks challenges with its own SHA-256, not the app's.
final class FakeAppleCoordinator: @unchecked Sendable {
    enum Answer {
        case reply(Int, headers: [String: String], body: Data)
        case failure(URLError.Code)
        case redirect(Int, to: URL)

        static func json(_ status: Int, _ object: Any) -> Answer {
            let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return .reply(status, headers: ["Content-Type": "application/json", "Cache-Control": "no-store"],
                          body: body)
        }

        static func status(_ status: Int) -> Answer {
            .reply(status, headers: ["Cache-Control": "no-store"], body: Data())
        }
    }

    let host = "coordinator-\(UUID().uuidString.lowercased()).example"
    let clientID = "app.daylight.signin"
    private let lock = NSLock()
    private let clock: @Sendable () -> Date
    private var lifetime: Int64 = 30 * 24 * 60 * 60
    private var states: [String: String] = [:]
    private var tickets: [String: String] = [:]
    private var sessions: [String: Int64] = [:]
    private var log: [StubDirectory.Received] = []
    private var scripts: [String: [Answer]] = [:]
    private var gates: [String: AppleGate] = [:]

    init(clock: @escaping @Sendable () -> Date) {
        self.clock = clock
    }

    var origin: URL { URL(string: "https://\(host)")! }
    var serializedOrigin: String { "https://\(host)" }
    var requests: [StubDirectory.Received] { lock.withLock { log } }
    var liveTokens: Set<String> { lock.withLock { Set(sessions.keys) } }

    /// Sessions issued from now on last `seconds`, however long that is.
    func issue(lifetime seconds: Int64) { lock.withLock { lifetime = seconds } }
    /// Answers the endpoint's next requests from this script, in order.
    func script(_ endpoint: String, _ answers: Answer...) {
        lock.withLock { scripts[endpoint, default: []] += answers }
    }
    /// Holds every answer to the endpoint until `gate` opens.
    func hold(_ endpoint: String, until gate: AppleGate) { lock.withLock { gates[endpoint] = gate } }
    /// Ends every session, as deleting an account would.
    func endAllSessions() { lock.withLock { sessions.removeAll() } }

    /// Plays Apple and the coordinator's callback once the person approves:
    /// the browser returns to the app with a ticket bound to the challenge
    /// that began this sign-in. Each state is honoured once.
    func approve(_ page: URL) -> URL {
        lock.withLock {
            let state = URLComponents(url: page, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "state" }?.value
            guard let state, let challenge = states.removeValue(forKey: state) else {
                return URL(string: "app.daylight.mac://auth/apple?error=failed")!
            }
            let ticket = Self.random()
            tickets[ticket] = challenge
            return URL(string: "app.daylight.mac://auth/apple?ticket=\(ticket)")!
        }
    }

    fileprivate func answer(_ request: StubDirectory.Received) -> (Answer, AppleGate?) {
        lock.withLock {
            log.append(request)
            let endpoint = "\(request.method) \(request.url.path)"
            if var script = scripts[endpoint], !script.isEmpty {
                let answer = script.removeFirst()
                scripts[endpoint] = script
                return (answer, gates[endpoint])
            }
            return (handle(endpoint, request), gates[endpoint])
        }
    }

    private func handle(_ endpoint: String, _ request: StubDirectory.Received) -> Answer {
        // Secrets never travel in a URL, so no endpoint takes a query.
        guard request.url.query == nil else { return .status(400) }
        let now = Int64(clock().timeIntervalSince1970)
        switch endpoint {
        case "POST /v1/auth/apple/start":
            guard let body = fields(request), body.count == 1, let challenge = body["challenge"],
                  Self.isSecret(challenge) else { return .status(400) }
            let state = Self.random()
            states[state] = challenge
            return .json(200, ["authorization_url": page(state: state, nonce: Self.random())])
        case "POST /v1/auth/apple/exchange":
            guard let body = fields(request), body.count == 2, let ticket = body["ticket"],
                  let verifier = body["verifier"], let challenge = tickets.removeValue(forKey: ticket),
                  Self.isSecret(verifier), Self.digest(verifier) == challenge else { return .status(400) }
            let token = Self.random()
            sessions[token] = now + lifetime
            return .json(200, ["token": token, "expires_at": now + lifetime])
        case "GET /v1/auth/session":
            guard let token = bearer(request), let expiresAt = sessions[token], expiresAt > now
            else { return .status(401) }
            return .json(200, ["expires_at": expiresAt])
        case "DELETE /v1/auth/session":
            guard let token = bearer(request), sessions.removeValue(forKey: token) != nil else { return .status(401) }
            return .status(204)
        default:
            return .status(404)
        }
    }

    /// Encoded as a server's form encoder would.
    private func page(state: String, nonce: String) -> String {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz" +
                                          "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let query = [("client_id", clientID), ("redirect_uri", "https://\(host)/v1/auth/apple/callback"),
                     ("response_type", "code"), ("response_mode", "form_post"), ("state", state), ("nonce", nonce)]
            .map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")" }
        return "https://appleid.apple.com/auth/authorize?" + query.joined(separator: "&")
    }

    private func fields(_ request: StubDirectory.Received) -> [String: String]? {
        guard request.headers["Content-Type"] == "application/json" else { return nil }
        return (try? JSONSerialization.jsonObject(with: request.body)) as? [String: String]
    }

    private func bearer(_ request: StubDirectory.Received) -> String? {
        guard let value = request.headers["Authorization"], value.hasPrefix("Bearer ") else { return nil }
        let token = String(value.dropFirst("Bearer ".count))
        return Self.isSecret(token) ? token : nil
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func isSecret(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { "0123456789abcdef".contains($0) }
    }

    private static func random() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}

/// Serves each registered fake coordinator at its host for the calling test.
final class AppleCoordinatorProtocol: URLProtocol {
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var coordinators: [String: FakeAppleCoordinator] = [:]

        func add(_ coordinator: FakeAppleCoordinator) { lock.withLock { coordinators[coordinator.host] = coordinator } }
        func remove(_ coordinator: FakeAppleCoordinator) { lock.withLock { coordinators[coordinator.host] = nil } }
        func coordinator(for host: String?) -> FakeAppleCoordinator? {
            lock.withLock { host.flatMap { coordinators[$0] } }
        }
    }

    private static let registry = Registry()
    private let lock = NSLock()
    private var stopped = false

    static func register(_ coordinator: FakeAppleCoordinator, in test: XCTestCase) {
        registry.add(coordinator)
        test.addTeardownBlock { registry.remove(coordinator) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        registry.coordinator(for: request.url?.host) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let coordinator = Self.registry.coordinator(for: url.host) else {
            return client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)) ?? ()
        }
        let received = StubDirectory.Received(method: request.httpMethod ?? "GET", url: url,
                                              headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request))
        let (answer, gate) = coordinator.answer(received)
        guard let gate else { return deliver(answer, for: url) }
        // A held answer still arrives on the loading thread, and only if
        // loading has not stopped by then.
        let loop = CFRunLoopGetCurrent()
        let mode = RunLoop.current.currentMode ?? .default
        gate.whenOpen { [weak self] in
            CFRunLoopPerformBlock(loop, mode.rawValue as CFString) {
                guard let self, !self.lock.withLock({ self.stopped }) else { return }
                self.deliver(answer, for: url)
            }
            CFRunLoopWakeUp(loop)
        }
    }

    override func stopLoading() {
        lock.withLock { stopped = true }
    }

    private func deliver(_ answer: FakeAppleCoordinator.Answer, for url: URL) {
        switch answer {
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .reply(let status, let headers, let body):
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                 headerFields: headers) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let status, let target):
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Location": target.absoluteString]) else { return }
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            // A client that refuses the redirect receives it as the answer.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// Plays the person at Apple's page: each sign-in takes the next step.
@MainActor
final class FakeAppleBrowser: AppleBrowser {
    enum Step {
        case approve
        case cancelAtApple
        case failAtApple
        case closeSheet
        case unavailable
        case answer(URL)
        case waitUntilCancelled
    }

    private let coordinator: FakeAppleCoordinator
    private var steps: [Step]
    private(set) var pages: [URL] = []
    private(set) var schemes: [String] = []
    private(set) var windows: [NSWindow] = []

    init(_ coordinator: FakeAppleCoordinator, steps: [Step]) {
        self.coordinator = coordinator
        self.steps = steps
    }

    func open(_ page: URL, callbackScheme: String, over window: NSWindow) async throws -> URL {
        pages.append(page)
        schemes.append(callbackScheme)
        windows.append(window)
        switch steps.isEmpty ? .closeSheet : steps.removeFirst() {
        case .approve:
            return coordinator.approve(page)
        case .cancelAtApple:
            return URL(string: "app.daylight.mac://auth/apple?error=cancelled")!
        case .failAtApple:
            return URL(string: "app.daylight.mac://auth/apple?error=failed")!
        case .closeSheet:
            throw CancellationError()
        case .unavailable:
            throw AppleBrowserUnavailable()
        case .answer(let url):
            return url
        case .waitUntilCancelled:
            try await Task.sleep(for: .seconds(30))
            throw URLError(.timedOut)
        }
    }
}

/// Keeps records in memory in place of the keychain, and refuses on request.
final class AppleMemoryStorage: AppleSessionStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var refusals: [String: OSStatus] = [:]

    var records: [String: Data] { lock.withLock { items } }

    func put(_ data: Data, account: String) { lock.withLock { items[account] = data } }
    /// Refuses `operation` ("read", "write" or "delete") with `status` until cleared with nil.
    func refuse(_ operation: String, with status: OSStatus?) { lock.withLock { refusals[operation] = status } }

    func read(account: String) throws -> Data? {
        try lock.withLock {
            if let status = refusals["read"] { throw AppleKeychainError(status: status) }
            return items[account]
        }
    }

    func write(_ data: Data, account: String) throws {
        try lock.withLock {
            if let status = refusals["write"] { throw AppleKeychainError(status: status) }
            items[account] = data
        }
    }

    func delete(account: String) throws {
        try lock.withLock {
            if let status = refusals["delete"] { throw AppleKeychainError(status: status) }
            items[account] = nil
        }
    }
}

/// A clock the test moves by hand.
final class AppleTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ now: Date) {
        current = now
    }

    var now: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

/// Polls state the main actor owns until `condition` holds.
@MainActor
func appleWait(timeout: Duration = .seconds(3), file: StaticString = #filePath, line: UInt = #line,
               until condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            XCTFail("Condition not met in time", file: file, line: line)
            throw URLError(.timedOut)
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}
