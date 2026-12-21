import Foundation

/// A short-lived directory hint. Neither field is evidence that a device is paired.
package struct AccountHost: Identifiable, Decodable, Equatable, Sendable {
    package let id: UUID
    package let name: String

    private enum CodingKeys: String, CodingKey { case id, name }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let rawID = try fields.decode(String.self, forKey: .id)
        let name = try fields.decode(String.self, forKey: .name)
        guard let id = Self.parse(id: rawID), Self.valid(name: name)
        else { throw AccountDiscovery.Failure.invalidHost }
        self.id = id
        self.name = name
    }

    /// Accepts only the hyphenated form the coordinator issues.
    static func parse(id raw: String) -> UUID? {
        guard raw.utf8.count == 36, let id = UUID(uuidString: raw), valid(id: id) else { return nil }
        return id
    }

    static func valid(id: UUID) -> Bool {
        let value = id.uuidString
        return value != "00000000-0000-0000-0000-000000000000" &&
            value != "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"
    }

    // Keep the same UTF-8 and Unicode boundaries as the coordinator.
    fileprivate static func valid(name: String) -> Bool {
        let scalars = name.unicodeScalars
        guard (1...128).contains(name.utf8.count),
              scalars.first?.properties.isWhitespace == false,
              scalars.last?.properties.isWhitespace == false else { return false }
        return !scalars.contains {
            $0.properties.generalCategory == .control ||
                (0x2028...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value)
        }
    }
}

/// One credential per device. The server determines account membership.
package final class AccountDiscovery: Sendable {
    package enum Failure: Error, Equatable {
        case invalidOrigin, invalidCredential, invalidHost, invalidRequest, invalidPayload
        case invalidResponse, responseTooLarge, httpStatus(Int), transport(URLError.Code)
    }

    /// An unexpected status and the server's retry hint, before retry
    /// decisions. Public methods report it as `Failure.httpStatus`.
    struct Refusal: Error, Equatable {
        let status: Int
        let retryAfter: Duration?
    }

    private struct Directory: Decodable { let hosts: [AccountHost] }
    static let maximumBytes = 16 * 1024
    /// Outlasts `longestWait`, the longest the directory holds a poll open.
    static let longPollTimeout: TimeInterval = 40
    let endpoint: URL
    private let token: String
    private let onUnauthorized: @Sendable () -> Void
    private let session: URLSession
    let poller: URLSession
    let pause: @Sendable (Duration) async throws -> Void
    let random: @Sendable () -> Double

    package convenience init(baseURL: URL, token: String,
                             onUnauthorized: @escaping @Sendable () -> Void = {}) throws {
        try self.init(baseURL: baseURL, token: token, protocols: [],
                      pause: { try await Task.sleep(for: $0) }, random: { Double.random(in: 0...1) },
                      onUnauthorized: onUnauthorized)
    }

    /// Tests supply URL protocols and a clock. Neither changes origin or credential checks.
    init(baseURL: URL, token: String, protocols: [AnyClass],
         pause: @escaping @Sendable (Duration) async throws -> Void,
         random: @escaping @Sendable () -> Double,
         onUnauthorized: @escaping @Sendable () -> Void = {}) throws {
        guard token.utf8.count == 64,
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw Failure.invalidCredential }
        guard baseURL.baseURL == nil,
              var origin = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let host = origin.percentEncodedHost, !host.isEmpty, !host.contains("%"),
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              origin.percentEncodedPath.isEmpty || origin.percentEncodedPath == "/",
              (1...65535).contains(origin.port ?? 443) else { throw Failure.invalidOrigin }
        if origin.scheme?.lowercased() != "https" {
            // Cleartext is reserved for a coordinator listening on this Mac.
            guard origin.scheme == "http", host == "127.0.0.1",
                  let port = origin.port, port >= 1024 else { throw Failure.invalidOrigin }
        }
        origin.path = "/v1/hosts"
        guard let endpoint = origin.url else { throw Failure.invalidOrigin }
        self.endpoint = endpoint
        self.token = token
        self.onUnauthorized = onUnauthorized
        self.pause = pause
        self.random = random

        session = URLSession(configuration: Self.configuration(request: 5, resource: 8, protocols: protocols),
                             delegate: DiscoveryDelegate(), delegateQueue: nil)
        // A separate pool keeps a waiting poll from delaying presence updates.
        poller = URLSession(configuration: Self.configuration(request: Self.longPollTimeout,
                                                              resource: Self.longPollTimeout + 5,
                                                              protocols: protocols),
                            delegate: DiscoveryDelegate(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
        poller.invalidateAndCancel()
    }

    private static func configuration(request: TimeInterval, resource: TimeInterval,
                                      protocols: [AnyClass]) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = request
        configuration.timeoutIntervalForResource = resource
        if !protocols.isEmpty {
            configuration.protocolClasses = protocols + (configuration.protocolClasses ?? [])
        }
        return configuration
    }

    package func hosts() async throws -> [AccountHost] {
        let data = try await send(URLRequest(url: endpoint), expecting: 200)
        return try Self.decodeHosts(data)
    }

    package func publish(id: UUID, name: String) async throws {
        guard AccountHost.valid(id: id), AccountHost.valid(name: name) else { throw Failure.invalidHost }
        var request = URLRequest(url: endpoint.appending(path: id.uuidString.lowercased()))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["name": name])
        _ = try await send(request, expecting: 204)
    }

    package func withdraw(id: UUID) async throws {
        guard AccountHost.valid(id: id) else { throw Failure.invalidHost }
        var request = URLRequest(url: endpoint.appending(path: id.uuidString.lowercased()))
        request.httpMethod = "DELETE"
        _ = try await send(request, expecting: 204)
    }

    static func decodeHosts(_ data: Data) throws -> [AccountHost] {
        guard data.count <= maximumBytes else { throw Failure.responseTooLarge }
        guard let directory = try? JSONDecoder().decode(Directory.self, from: data),
              directory.hosts.count <= 32,
              Set(directory.hosts.map(\.id)).count == directory.hosts.count
        else { throw Failure.invalidResponse }
        return directory.hosts
    }

    private func send(_ request: URLRequest, expecting status: Int) async throws -> Data {
        do {
            return try await exchange(request, expecting: status)
        } catch {
            throw Self.surfaced(error)
        }
    }

    /// One attempt. Any other status throws `Refusal`; only 200 and 202 carry a body.
    func exchange(_ request: URLRequest, expecting status: Int, over session: URLSession? = nil) async throws -> Data {
        try Task.checkCancellation()
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        do {
            let (bytes, response) = try await (session ?? self.session).bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.url == request.url
            else { throw Failure.invalidResponse }
            guard http.statusCode == status else {
                // A 403 concerns the operation. Only a 401 invalidates this
                // device session, whether it came from the picker or a host poll.
                if http.statusCode == 401 { onUnauthorized() }
                throw Refusal(status: http.statusCode, retryAfter: Self.retryAfter(http))
            }
            guard status == 200 || status == 202 else { return Data() }
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
            guard http.mimeType == "application/json", encoding == nil || encoding == "identity"
            else { throw Failure.invalidResponse }
            guard http.expectedContentLength <= Self.maximumBytes else { throw Failure.responseTooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.maximumBytes else { throw Failure.responseTooLarge }
                data.append(byte)
            }
            // A receipt names a request the directory has queued, and only its
            // id withdraws it, so a cancelled task still returns one.
            if status != 202 { try Task.checkCancellation() }
            return data
        } catch let failure as Failure {
            throw failure
        } catch let refusal as Refusal {
            throw refusal
        } catch {
            try Task.checkCancellation()
            // Expose only a code, never a failed request or its headers.
            throw Failure.transport((error as? URLError)?.code ?? .unknown)
        }
    }

    /// Reports a refusal by its status alone.
    static func surfaced(_ error: Error) -> Error {
        guard let refusal = error as? Refusal else { return error }
        return Failure.httpStatus(refusal.status)
    }

    // Only the delay form, bounded to a day. The coordinator never sends a date.
    private static func retryAfter(_ response: HTTPURLResponse) -> Duration? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After"),
              (1...5).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }),
              let seconds = Int(value), seconds <= 86_400 else { return nil }
        return .seconds(seconds)
    }
}

private final class DiscoveryDelegate: NSObject, URLSessionTaskDelegate {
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
