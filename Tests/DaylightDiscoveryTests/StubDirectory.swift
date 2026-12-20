import Foundation
import XCTest
@testable import DaylightDiscovery

/// Answers requests for one test's host name from a script. A request beyond
/// the script stays open, like a long poll, until its task is cancelled.
final class StubDirectory: URLProtocol {
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var failure: URLError.Code?
        /// Answers only once this opens, as a directory that is slow to reply.
        var hold: Hold?

        static func json(_ status: Int, _ object: Any, headers: [String: String] = [:]) -> Reply {
            let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return Reply(status: status, headers: headers.merging(["Content-Type": "application/json"]) { $1 },
                         body: body)
        }

        static func status(_ status: Int, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, headers: headers)
        }

        static func failure(_ code: URLError.Code) -> Reply {
            Reply(failure: code)
        }

        static func held(_ reply: Reply, until hold: Hold) -> Reply {
            var reply = reply
            reply.hold = hold
            return reply
        }
    }

    /// Keeps held replies back until the test opens it.
    final class Hold: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var pending: [() -> Void] = []
        /// Runs on the loading thread as soon as a held reply has been
        /// handed over in full.
        fileprivate let answered: () -> Void

        init(answered: @escaping () -> Void = {}) {
            self.answered = answered
        }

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

    struct Received {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data

        var query: [String: String] {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            return Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
        }
    }

    final class Route: @unchecked Sendable {
        let host = "stub-\(UUID().uuidString.lowercased()).example"
        private let lock = NSLock()
        private var replies: [Reply]
        private var log: [Received] = []

        fileprivate init(_ replies: [Reply]) {
            self.replies = replies
        }

        var requests: [Received] { lock.withLock { log } }

        fileprivate func answer(_ request: Received) -> Reply? {
            lock.withLock {
                log.append(request)
                return replies.isEmpty ? nil : replies.removeFirst()
            }
        }
    }

    private final class Routes: @unchecked Sendable {
        private let lock = NSLock()
        private var routes: [String: Route] = [:]

        func add(_ route: Route) { lock.withLock { routes[route.host] = route } }
        func remove(_ route: Route) { lock.withLock { routes[route.host] = nil } }
        func route(for host: String?) -> Route? { lock.withLock { host.flatMap { routes[$0] } } }
    }

    private static let routes = Routes()

    /// Registers a script for the duration of the calling test.
    static func route(_ replies: [Reply], in test: XCTestCase) -> Route {
        let route = Route(replies)
        routes.add(route)
        test.addTeardownBlock { routes.remove(route) }
        return route
    }

    override class func canInit(with request: URLRequest) -> Bool {
        routes.route(for: request.url?.host) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let route = Self.routes.route(for: url.host) else {
            return client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)) ?? ()
        }
        let received = Received(method: request.httpMethod ?? "GET", url: url,
                                headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request))
        guard let reply = route.answer(received) else { return }
        guard let hold = reply.hold else { return answer(reply, for: url) }
        // A held reply still answers on the loading thread, and only if
        // loading has not stopped by then.
        let loop = CFRunLoopGetCurrent()
        let mode = RunLoop.current.currentMode ?? .default
        hold.whenOpen { [weak self] in
            CFRunLoopPerformBlock(loop, mode.rawValue as CFString) {
                guard let self, !self.lock.withLock({ self.stopped }) else { return }
                self.answer(reply, for: url)
                hold.answered()
            }
            CFRunLoopWakeUp(loop)
        }
    }

    private func answer(_ reply: Reply, for url: URL) {
        if let failure = reply.failure {
            return client?.urlProtocol(self, didFailWithError: URLError(failure)) ?? ()
        }
        guard let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                             headerFields: reply.headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private let lock = NSLock()
    private var stopped = false

    override func stopLoading() {
        lock.withLock { stopped = true }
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

/// Thread-safe log for values produced inside tasks and Sendable closures.
final class Recorder<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [Value] = []

    var values: [Value] { lock.withLock { log } }

    func append(_ value: Value) { lock.withLock { log.append(value) } }
}

func waitUntil(timeout: Duration = .seconds(3), _ message: String = "Condition not met in time",
               file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            XCTFail(message, file: file, line: line)
            throw URLError(.timedOut)
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}

extension AccountDiscovery {
    /// A directory session answered by `route`, with recorded, instant pauses.
    static func stubbed(_ route: StubDirectory.Route, token: String = String(repeating: "ab", count: 32),
                        random: Double = 1, pauses: Recorder<Duration> = Recorder()) throws -> AccountDiscovery {
        try AccountDiscovery(baseURL: XCTUnwrap(URL(string: "https://\(route.host)")), token: token,
                             protocols: [StubDirectory.self],
                             pause: { pauses.append($0); try Task.checkCancellation() },
                             random: { random })
    }
}
