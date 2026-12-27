import Foundation
import dnssd

// Keep numeric transport codes only. Never display raw error strings, URLs or server messages.
enum SessionError: LocalizedError, Equatable {
    case busy, missingPairing, pairingRejected, wrongPIN, pairingBusy
    case changedHost, changedCertificate, invalidResponse, unauthorized
    case keychain, crypto, unavailable(Int), timedOut, pinExpired, tls
    case connectionLost, localNetworkDenied, nameLookup(DNSServiceErrorType), network(POSIXErrorCode)
    case unsupportedMode, noDesktop, otherApp, noH264, launchFailed
    case rejected(Int)

    // A hostname's parent path can stay satisfied while every resolved address
    // is temporarily unreachable. A fresh connection can reevaluate those paths.
    var transientLookupFailure: Bool {
        switch self {
        case .connectionLost, .timedOut, .network(.ENETDOWN), .network(.ENETUNREACH),
             .network(.EHOSTDOWN), .network(.EHOSTUNREACH), .network(.EAGAIN):
            return true
        case .nameLookup(let code):
            return code == kDNSServiceErr_Transient || code == kDNSServiceErr_Timeout
                || code == kDNSServiceErr_DefunctConnection
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .busy: return "Wait for the current connection attempt to finish, or cancel it first."
        case .missingPairing: return "Pair this computer with Daylight before connecting."
        case .pairingRejected: return "Sunshine declined the pairing request. Try pairing again with a new PIN."
        case .wrongPIN: return "That PIN didn’t match. Pair again and enter the new PIN in Sunshine."
        case .pairingBusy: return "Sunshine is already pairing. Dismiss the pending request there and try again."
        case .changedHost: return "The computer ID has changed. Verify the Sunshine computer and its address."
        case .changedCertificate: return "The Sunshine certificate has changed. Verify the computer before pairing again."
        case .invalidResponse: return "Sunshine returned an unexpected response. Check the address and version."
        case .unauthorized: return "Sunshine no longer accepts this pairing. Enable Daylight in Sunshine or pair again."
        case .keychain: return "Couldn’t access the pairing in Keychain. Check that your login keychain is unlocked."
        case .crypto: return "Couldn’t verify the pairing credentials. Try pairing again."
        case .network(.ECONNREFUSED): return "The computer refused the connection. Check that Sunshine is running and the port is correct."
        case .network(.EACCES), .network(.EPERM):
            return "Access was denied. Check Daylight’s Local Network permission and your firewall settings."
        case .network where transientLookupFailure:
            return "No route to Sunshine was available. Check the computer’s network connection and Daylight in System Settings → Privacy & Security → Local Network."
        case .unavailable, .network: return "Couldn’t reach Sunshine. Check the computer, network and port."
        case .localNetworkDenied: return "macOS blocked local network access. Allow Daylight in System Settings → Privacy & Security → Local Network, then try again."
        case .nameLookup: return "Couldn’t find the saved computer. Check its name and your network connection."
        case .connectionLost: return "The connection to Sunshine closed unexpectedly. Check the network and try again."
        case .timedOut: return "Sunshine didn’t respond in time. Check the connection and try again."
        case .pinExpired: return "The pairing PIN expired. Pair again to get a new PIN."
        case .tls: return "Couldn’t establish a secure connection. Check that Sunshine still allows Daylight."
        case .unsupportedMode: return "Choose a supported stream size, frame rate and bitrate."
        case .noDesktop: return "Sunshine must have one application named Desktop. Check its Applications settings."
        case .otherApp: return "Another application is running in Sunshine. Close it on the computer before starting Desktop."
        case .noH264: return "This computer doesn’t advertise H.264 video. Check Sunshine’s encoder settings."
        case .launchFailed: return "Sunshine couldn’t start Desktop. Check the host display and Sunshine log."
        case .rejected(let code): return "Sunshine declined the request (code \(code)). Check its settings and try again."
        }
    }
}

/// Only locally defined stages and errors can appear in a connection alert.
package struct StartupFailure: LocalizedError {
    enum Step: String {
        case lookup = "Checking Sunshine"
        case verify = "Verifying the saved pairing"
        case applications = "Reading Sunshine’s application list"
        case launch = "Starting Desktop"
        case resume = "Resuming Desktop"

        var path: String {
            switch self {
            case .lookup, .verify: return "/serverinfo"
            case .applications: return "/applist"
            case .launch: return "/launch"
            case .resume: return "/resume"
            }
        }

        var code: String {
            switch self {
            case .lookup: return "LOOKUP"
            case .verify: return "VERIFY"
            case .applications: return "APPS"
            case .launch: return "LAUNCH"
            case .resume: return "RESUME"
            }
        }
    }

    let step: Step
    let cause: SessionError
    var attempt = 1
    var verifiedDaylight = false
    /// The saved pairing supports direct connections. A picker label learned
    /// on a previous LAN launch is insufficient.
    var pairedForDirect = false

    package var invalidatesLastScreen: Bool {
        switch cause {
        case .unauthorized, .changedCertificate, .changedHost, .missingPairing: return true
        case .rejected(403): return verifiedDaylight
        default: return false
        }
    }

    /// Only a failed anonymous reachability check can offer another route.
    /// A later request may have launched a desktop, or rejected this client.
    /// The caller must separately check pairing and current account presence.
    package var permitsInternetRetry: Bool {
        guard step == .lookup, pairedForDirect else { return false }
        switch cause {
        case .timedOut, .connectionLost,
             .network(.ECONNREFUSED), .network(.ENETDOWN), .network(.ENETUNREACH),
             .network(.EHOSTDOWN), .network(.EHOSTUNREACH):
            return true
        case .nameLookup(let code):
            return code == kDNSServiceErr_NoSuchName || code == kDNSServiceErr_NoSuchRecord
                || code == kDNSServiceErr_Timeout || code == kDNSServiceErr_Transient
        default: return false
        }
    }

    /// An offline picker label can suggest starting the host. Only a
    /// previously verified launch endpoint can report a policy rejection.
    package func daylightRecovery(on name: String, pairing: PairingStatus?) -> String? {
        if step == .lookup, pairing == .daylight {
            switch cause {
            case .network(.ECONNREFUSED):
                return "Start hosting in Daylight on \(name) and try again."
            case .connectionLost, .timedOut, .unavailable:
                return "Check that Daylight is hosting on \(name), then check the network and allowed IP address."
            default: return nil
            }
        }
        guard verifiedDaylight else { return nil }
        switch (step, cause) {
        case (.launch, .rejected(403)), (.resume, .rejected(403)):
            return "Check Paired Devices and the allowed IP address on \(name)."
        case (.launch, .rejected(409)):
            return "Another device is connected. Wait for it to disconnect and try again."
        case (.resume, .rejected(409)):
            return "The session changed or another device is connected. Try connecting again when the desktop is available."
        default: return nil
        }
    }

    // Allowlisted codes stay useful in a screenshot without exposing request
    // URLs, addresses, credentials, or server-provided messages.
    private var code: String {
        let reason: String
        switch cause {
        case .localNetworkDenied: reason = "LAN"
        case .nameLookup(let code): reason = "DNS\(code)"
        case .network(let code): reason = "POSIX-\(code.rawValue)"
        case .unavailable(let code): reason = "NET-\(code)"
        case .connectionLost: reason = "LOST"
        case .timedOut: reason = "TIMEOUT"
        case .tls: reason = "TLS"
        case .invalidResponse: reason = "REPLY"
        case .rejected(let status): reason = String(status)
        default: return step.code
        }
        return "\(step.code)-\(reason)"
    }

    package var errorDescription: String? {
        let detail: String
        switch (step, cause) {
        case (.resume, .rejected(503)):
            detail = "Desktop may have closed or video capture failed (503). Check the Linux display, then choose Connect to check the session again."
        case (.launch, .rejected(503)):
            detail = "Sunshine couldn’t start Desktop (503). Check the Linux display and Sunshine’s video encoder."
        case (.launch, .rejected(400)):
            detail = "Sunshine declined the launch (400). Check which application is running, then choose Connect to refresh its status."
        case (.launch, .timedOut), (.resume, .timedOut), (.launch, .connectionLost), (.resume, .connectionLost):
            detail = "No confirmation arrived. Desktop may already be running. Choose Connect to check Sunshine’s current session."
        default:
            detail = cause.errorDescription ?? "Check Sunshine and try again."
        }
        let diagnostic = step == .lookup ? "\(code), attempt \(attempt)" : code
        return "\(step.rawValue) failed (\(diagnostic)). \(detail)"
    }
}
