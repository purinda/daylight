import Foundation

enum HostError: LocalizedError, Equatable {
    case invalidAddress, invalidPort, unreachable, insecureConnection
    case lookup(Int, attempt: Int)
    case invalidResponse, responseTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "Enter a computer name or IP address, such as desktop.local or 192.168.1.10."
        case .invalidPort:
            return "Enter a port number from 1 to 65535."
        case .unreachable:
            return "Couldn’t reach Sunshine. Check that it’s running and that Daylight can access your local network."
        case .lookup(let code, let attempt):
            let diagnostic = "(ADD-URL\(code), attempt \(attempt))"
            switch URLError.Code(rawValue: code) {
            case .timedOut: return "Sunshine took too long to respond \(diagnostic). Check the connection and try again."
            case .cannotFindHost, .dnsLookupFailed: return "Couldn’t find the computer \(diagnostic). Check its name and network connection."
            default: return "Couldn’t reach Sunshine \(diagnostic). Check that it’s running and Daylight has Local Network access."
            }
        case .insecureConnection:
            return "macOS blocked this connection. Try the computer’s .local name or local IP address."
        case .invalidResponse:
            return "This computer didn’t return valid Sunshine details. Check the address and GameStream port."
        case .responseTooLarge:
            return "The computer’s response was too large to read safely."
        }
    }
}
