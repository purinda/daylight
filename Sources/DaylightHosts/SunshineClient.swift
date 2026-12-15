import Foundation

public struct SunshineClient: Sendable {
    public init() {}

    /// Fetches public GameStream metadata once, without pairing or identifying the client.
    public func serverInfo(at endpoint: HostEndpoint) async throws -> ServerInfo {
        try Task.checkCancellation()
        var components = URLComponents()
        components.scheme = "http"
        components.host = endpoint.urlHost
        components.port = endpoint.port
        components.path = "/serverinfo"
        guard let url = components.url else { throw HostError.invalidAddress }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8

        let session = URLSession(configuration: configuration, delegate: RequestDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw HostError.invalidResponse
            }
            guard response.expectedContentLength <= ServerInfo.maximumBytes else {
                throw HostError.responseTooLarge
            }

            // Content-Length can be missing or misleading. Bound the actual body too.
            var data = Data()
            for try await byte in bytes {
                guard data.count < ServerInfo.maximumBytes else { throw HostError.responseTooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            return try ServerInfo.parse(data)
        } catch {
            try Task.checkCancellation()
            if let error = error as? HostError { throw error }
            switch (error as? URLError)?.code {
            case .timedOut: throw HostError.timedOut
            case .appTransportSecurityRequiresSecureConnection: throw HostError.insecureConnection
            // Refusing a challenge can cancel the URL load without cancelling our Task.
            case .cancelled, .userAuthenticationRequired, .userCancelledAuthentication:
                throw HostError.invalidResponse
            default: throw HostError.unreachable
            }
        }
    }
}

private final class RequestDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        (.cancelAuthenticationChallenge, nil)
    }
}
