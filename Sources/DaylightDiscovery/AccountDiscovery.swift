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
        guard rawID.utf8.count == 36, let id = UUID(uuidString: rawID),
              Self.valid(id: id), Self.valid(name: name)
        else { throw AccountDiscovery.Failure.invalidHost }
        self.id = id
        self.name = name
    }

    fileprivate static func valid(id: UUID) -> Bool {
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
        case invalidOrigin, invalidCredential, invalidHost
        case invalidResponse, responseTooLarge, httpStatus(Int), transport(URLError.Code)
    }

    private struct Directory: Decodable { let hosts: [AccountHost] }
    private static let maximumBytes = 16 * 1024
    private let endpoint: URL
    private let token: String
    private let session: URLSession

    package init(baseURL: URL, token: String) throws {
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

        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        session = URLSession(configuration: configuration, delegate: DiscoveryDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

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
        try Task.checkCancellation()
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.url == request.url
            else { throw Failure.invalidResponse }
            guard http.statusCode == status else { throw Failure.httpStatus(http.statusCode) }
            guard status == 200 else { return Data() }
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
            guard http.mimeType == "application/json", encoding == nil || encoding == "identity"
            else { throw Failure.invalidResponse }
            guard http.expectedContentLength <= Self.maximumBytes else { throw Failure.responseTooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.maximumBytes else { throw Failure.responseTooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            return data
        } catch let failure as Failure {
            throw failure
        } catch {
            try Task.checkCancellation()
            // Expose only a code, never a failed request or its headers.
            throw Failure.transport((error as? URLError)?.code ?? .unknown)
        }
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
