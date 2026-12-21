import Foundation
import os

/// The coordinator's Apple account endpoints. Requests keep no cookies, cache
/// or credentials, follow no redirect and cap every body. Secrets travel only
/// in JSON bodies or the Authorization header, never in a URL, and errors keep
/// only a status or URL error code, never a request.
final class AppleAccountAPI: Sendable {
    typealias Failure = AppleAccount.Failure

    /// What a redeemed ticket returns: a bearer token and its absolute expiry.
    struct Issued: Equatable, Sendable {
        let token: String
        let expiresAt: Int64
    }

    static let maximumBytes = 8 * 1024
    static let requestTimeout: TimeInterval = 10
    static let resourceTimeout: TimeInterval = 20
    let origin: AppleOrigin
    private let startURL: URL
    private let exchangeURL: URL
    private let sessionURL: URL
    private let session: URLSession

    /// Tests supply URL protocols. They change neither the origin nor any check.
    init(origin: AppleOrigin, protocols: [AnyClass] = []) throws {
        guard let startURL = origin.url(path: "/v1/auth/apple/start"),
              let exchangeURL = origin.url(path: "/v1/auth/apple/exchange"),
              let sessionURL = origin.url(path: "/v1/auth/session")
        else { throw Failure.invalidOrigin }
        self.origin = origin
        self.startURL = startURL
        self.exchangeURL = exchangeURL
        self.sessionURL = sessionURL
        session = URLSession(configuration: Self.configuration(protocols: protocols),
                             delegate: AppleTransportDelegate(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    private static func configuration(protocols: [AnyClass]) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        if !protocols.isEmpty {
            configuration.protocolClasses = protocols + (configuration.protocolClasses ?? [])
        }
        return configuration
    }

    /// Starts a sign-in bound to `challenge` and returns Apple's page for it.
    func begin(challenge: String) async throws -> URL {
        let reply = try await send(post(startURL, ["challenge": challenge]), accepting: [200])
        guard let started = try? JSONDecoder().decode(Started.self, from: reply.body)
        else { throw Failure.invalidResponse }
        guard let page = AppleAuthorization.page(started.authorizationURL, for: origin)
        else { throw Failure.untrustedAuthorization }
        return page
    }

    /// Redeems a callback's ticket with the verifier whose digest began the
    /// sign-in. Each success is a new session.
    func redeem(ticket: String, verifier: String) async throws -> Issued {
        let reply = try await send(post(exchangeURL, ["ticket": ticket, "verifier": verifier]), accepting: [200])
        guard let issued = try? JSONDecoder().decode(IssuedBody.self, from: reply.body),
              AppleHex.isSecret(issued.token), issued.expiresAt > 0
        else { throw Failure.invalidResponse }
        return Issued(token: issued.token, expiresAt: issued.expiresAt)
    }

    /// The session's expiry while the coordinator accepts its token, or nil
    /// once the coordinator refuses it.
    func expiry(of token: String) async throws -> Int64? {
        let reply = try await send(authorized(URLRequest(url: sessionURL), token), accepting: [200, 401])
        guard reply.status == 200 else { return nil }
        guard let current = try? JSONDecoder().decode(Current.self, from: reply.body), current.expiresAt > 0
        else { throw Failure.invalidResponse }
        return current.expiresAt
    }

    /// Ends the session. A session the coordinator no longer accepts has ended already.
    func revoke(_ token: String) async throws {
        var request = URLRequest(url: sessionURL)
        request.httpMethod = "DELETE"
        _ = try await send(authorized(request, token), accepting: [204, 401])
    }

    private struct Started: Decodable {
        let authorizationURL: String
        private enum CodingKeys: String, CodingKey { case authorizationURL = "authorization_url" }
    }

    private struct IssuedBody: Decodable {
        let token: String
        let expiresAt: Int64
        private enum CodingKeys: String, CodingKey { case token, expiresAt = "expires_at" }
    }

    private struct Current: Decodable {
        let expiresAt: Int64
        private enum CodingKeys: String, CodingKey { case expiresAt = "expires_at" }
    }

    private func post(_ url: URL, _ fields: [String: String]) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        request.httpBody = try encoder.encode(fields)
        return request
    }

    private func authorized(_ request: URLRequest, _ token: String) -> URLRequest {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// One attempt. A status outside `statuses` throws `httpStatus`, a 3xx
    /// included, and only a 200 carries a body: JSON, uncompressed and capped.
    private func send(_ request: URLRequest, accepting statuses: Set<Int>) async throws -> (status: Int, body: Data) {
        try Task.checkCancellation()
        var request = request
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.url == request.url
            else { throw Failure.invalidResponse }
            guard statuses.contains(http.statusCode) else { throw Failure.httpStatus(http.statusCode) }
            guard http.statusCode == 200 else { return (http.statusCode, Data()) }
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
            guard http.mimeType == "application/json", encoding == nil || encoding == "identity"
            else { throw Failure.invalidResponse }
            guard http.expectedContentLength <= Self.maximumBytes else { throw Failure.responseTooLarge }
            var body = Data()
            for try await byte in bytes {
                guard body.count < Self.maximumBytes else { throw Failure.responseTooLarge }
                body.append(byte)
            }
            return (http.statusCode, body)
        } catch let failure as Failure {
            throw failure
        } catch {
            try Task.checkCancellation()
            // Keep only the code: a URL error carries the request it failed.
            throw Failure.transport((error as? URLError)?.code ?? .unknown)
        }
    }
}

/// Refuses every redirect, so a credential never follows one to another
/// address, and every authentication challenge but the server's own TLS trust.
private final class AppleTransportDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            return (.performDefaultHandling, nil)
        }
        return (.rejectProtectionSpace, nil)
    }
}

/// Gives one exchange's outcome to its caller or, if the caller was cancelled
/// first, back to the exchange to undo. One lock decides which, so an issued
/// session is either returned or revoked, never both and never neither.
final class AppleHandoff<Value: Sendable>: Sendable {
    private enum State: Sendable {
        /// No outcome yet. Holds the caller once it waits.
        case pending(CheckedContinuation<Value, Error>?)
        /// The outcome came before the caller waited. It is the caller's.
        case ready(Result<Value, Error>)
        /// The caller was cancelled first.
        case abandoned
        case settled
    }

    private let state = OSAllocatedUnfairLock(initialState: State.pending(nil))

    /// The caller waits here once.
    func value() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let outcome: Result<Value, Error>? = state.withLock { state in
                switch state {
                case .pending:
                    state = .pending(continuation)
                    return nil
                case .ready(let outcome):
                    state = .settled
                    return outcome
                case .abandoned, .settled:
                    return .failure(CancellationError())
                }
            }
            if let outcome { continuation.resume(with: outcome) }
        }
    }

    func abandon() {
        let waiting: CheckedContinuation<Value, Error>? = state.withLock { state in
            guard case .pending(let waiting) = state else { return nil }
            state = .abandoned
            return waiting
        }
        waiting?.resume(throwing: CancellationError())
    }

    /// The exchange's outcome, delivered once. True if the caller had already
    /// gone, so a value is the exchange's to undo.
    func deliver(_ outcome: Result<Value, Error>) -> Bool {
        let (abandoned, waiting): (Bool, CheckedContinuation<Value, Error>?) = state.withLock { state in
            switch state {
            case .pending(nil):
                state = .ready(outcome)
                return (false, nil)
            case .pending(let waiting?):
                state = .settled
                return (false, waiting)
            case .abandoned:
                state = .settled
                return (true, nil)
            case .ready, .settled:
                return (false, nil)
            }
        }
        waiting?.resume(with: outcome)
        return abandoned
    }
}
