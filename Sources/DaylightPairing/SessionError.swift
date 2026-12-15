import Foundation

// Never surface transport errors, request URLs or server-supplied messages.
enum SessionError: LocalizedError, Equatable {
    case busy, missingPairing, pairingRejected, wrongPIN, pairingBusy
    case changedHost, changedCertificate, invalidResponse, unauthorized
    case keychain, crypto, unavailable, timedOut, pinExpired, tls
    case unsupportedMode, noDesktop, otherApp, noH264, launchFailed
    case rejected(Int)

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
        case .unavailable: return "Couldn’t reach Sunshine. Check the computer, network and port."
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
