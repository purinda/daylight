import Foundation

public struct SunshineClient: Sendable {
    public init() {}

    /// Fetches public GameStream metadata without pairing or identifying the client.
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
        return try await Self.lookup { try await Self.fetch(request) }
    }

    // Add Computer may be the app's first local network request. Give the
    // system time to establish connectivity, then allow one fresh session.
    static func lookup(_ load: () async throws -> ServerInfo) async throws -> ServerInfo {
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                let result = try await load()
                try Task.checkCancellation()
                return result
            } catch {
                try Task.checkCancellation()
                if let error = error as? HostError { throw error }
                guard let error = error as? URLError else { throw HostError.unreachable }
                switch error.code {
                case .appTransportSecurityRequiresSecureConnection: throw HostError.insecureConnection
                case .cancelled, .userAuthenticationRequired, .userCancelledAuthentication:
                    // A rejected auth challenge can cancel the load without cancelling the task.
                    throw HostError.invalidResponse
                default: break
                }
                guard attempt == 1, isTransient(error) else {
                    throw HostError.lookup(error.code.rawValue, attempt: attempt)
                }
                attempt += 1
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private static func isTransient(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost: break
        default: return false
        }
        if let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError, cause.domain == NSPOSIXErrorDomain {
            guard let raw = Int32(exactly: cause.code), let code = POSIXErrorCode(rawValue: raw) else { return false }
            return [.ENETDOWN, .ENETUNREACH, .EHOSTDOWN, .EHOSTUNREACH, .EAGAIN, .ECONNRESET, .ETIMEDOUT].contains(code)
        }
        return error.code == .timedOut || error.code == .networkConnectionLost
    }

    private static func fetch(_ request: URLRequest) async throws -> ServerInfo {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8

        let session = URLSession(configuration: configuration, delegate: RequestDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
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
