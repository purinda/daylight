import Foundation

enum HostError: LocalizedError {
    case invalidAddress, invalidPort, unreachable, timedOut, insecureConnection
    case invalidResponse, responseTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "Enter a computer name or IP address, such as desktop.local or 192.168.1.10."
        case .invalidPort:
            return "Enter a port number from 1 to 65535."
        case .unreachable:
            return "Couldn’t reach Sunshine. Check that it’s running and that Daylight can access your local network."
        case .timedOut:
            return "Sunshine took too long to respond. Check the connection and try again."
        case .insecureConnection:
            return "macOS blocked this connection. Try the computer’s .local name or local IP address."
        case .invalidResponse:
            return "This computer didn’t return valid Sunshine details. Check the address and GameStream port."
        case .responseTooLarge:
            return "The computer’s response was too large to read safely."
        }
    }
}
