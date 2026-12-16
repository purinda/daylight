import Foundation

enum ClipboardOperation: String, Codable, Sendable {
    case hello, arm, read, fetch, write
}

enum ClipboardFailure: String, Error, Sendable {
    case unavailable, session, timeout, unchanged, not_text, too_large, invalid, failed
    case host, user, resource, trust, auth, connection, protocolError, expired, changed, protected, pasteboard
    case hostKeyChanged, missingTrust, connectionRefused, connectionTimedOut, unreachable, python

    var endsSession: Bool {
        switch self {
        case .unchanged, .timeout, .not_text, .too_large, .invalid, .changed, .protected, .pasteboard: return false
        default: return true
        }
    }

    var message: String {
        switch self {
        case .host: return "Check the Linux computer address."
        case .user: return "Enter the Linux desktop username only, without a host or spaces."
        case .resource: return "Clipboard helper missing. Rebuild the Daylight app."
        case .trust: return "Couldn’t verify or save the SSH key. Check Daylight’s Application Support permissions and retry."
        case .missingTrust: return "No trusted SSH key found. Verify the address on a trusted network, then choose Retry to remember the first key."
        case .hostKeyChanged: return "SSH host key changed or revoked. Stop and verify the computer independently."
        case .auth: return "SSH key login failed. Check the username and the default keys or SSH agent on this Mac."
        case .connectionRefused: return "SSH refused the connection. Check that Linux accepts SSH on port 22."
        case .connectionTimedOut: return "SSH timed out. Check the network and firewall for port 22."
        case .unreachable: return "SSH couldn’t reach the computer. Check its address and network."
        case .python: return "SSH connected but couldn’t find Python 3. Check that python3 is on the SSH login path."
        case .connection: return "SSH connection closed. Check SSH access on port 22 and reconnect."
        case .protocolError: return "Unexpected clipboard reply. Reconnect sharing."
        case .expired: return "Clipboard connection timed out. Reconnect sharing."
        case .unavailable: return "No supported X11 or Wayland clipboard is available."
        case .session: return "SSH connected but can’t access the desktop. Log in to Linux graphically as the same user."
        case .timeout: return "Linux clipboard timed out. Try again."
        case .unchanged: return "No new Linux copy. Select text and try again."
        case .not_text: return "Copy some plain text first."
        case .too_large: return "Select less text. The limit is 32 KiB."
        case .invalid: return "Only plain UTF-8 text is supported."
        case .failed: return "Linux clipboard transfer failed. Try again."
        case .changed: return "Mac clipboard changed. Try again."
        case .protected: return "Protected or temporary clipboard skipped."
        case .pasteboard: return "Couldn’t access the Mac clipboard."
        }
    }
}

enum ClipboardProtocol {
    static let lineLimit = 64 * 1024
    static let textLimit = 32 * 1024

    static func validate(_ text: String) throws {
        guard !text.isEmpty else { throw ClipboardFailure.not_text }
        guard text.utf8.count <= textLimit else { throw ClipboardFailure.too_large }
        guard !text.utf8.contains(0) else { throw ClipboardFailure.invalid }
    }

    private struct Request: Encodable {
        let id: Int
        let op: ClipboardOperation
        let data: String?
    }

    private struct Reply: Decodable {
        let id: Int
        let ok: Bool
        let backend: String?
        let data: String?
        let error: String?
    }

    static func request(_ op: ClipboardOperation, id: Int, text: String?) throws -> Data {
        guard (op == .write) == (text != nil) else { throw ClipboardFailure.invalid }
        if let text { try validate(text) }
        let request = Request(id: id, op: op, data: text.map { Data($0.utf8).base64EncodedString() })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var bytes = try encoder.encode(request)
        bytes.append(10)
        guard bytes.count <= lineLimit else { throw ClipboardFailure.too_large }
        return bytes
    }

    static func reply(_ op: ClipboardOperation, id: Int, bytes: Data) throws -> String? {
        guard bytes.count < lineLimit, !bytes.contains(10), !bytes.contains(0),
              String(data: bytes, encoding: .utf8) != nil,
              let reply = try? JSONDecoder().decode(Reply.self, from: bytes),
              reply.id == id else { throw ClipboardFailure.protocolError }
        if !reply.ok {
            guard reply.data == nil, reply.backend == nil,
                  let code = reply.error, let failure = ClipboardFailure(rawValue: code) else {
                throw ClipboardFailure.protocolError
            }
            switch failure {
            case .unavailable, .session, .timeout, .unchanged, .not_text, .too_large, .invalid, .failed:
                throw failure
            default: throw ClipboardFailure.protocolError
            }
        }
        guard reply.error == nil else { throw ClipboardFailure.protocolError }
        switch op {
        case .hello:
            guard reply.data == nil, reply.backend == "x11" || reply.backend == "wayland" else {
                throw ClipboardFailure.protocolError
            }
            return reply.backend
        case .arm, .write:
            guard reply.data == nil, reply.backend == nil else { throw ClipboardFailure.protocolError }
            return nil
        case .read, .fetch:
            guard reply.backend == nil, let base64 = reply.data,
                  let data = Data(base64Encoded: base64), data.base64EncodedString() == base64,
                  let text = String(data: data, encoding: .utf8) else { throw ClipboardFailure.protocolError }
            try validate(text)
            return text
        }
    }
}

protocol ClipboardChannel: AnyObject, Sendable {
    func request(_ op: ClipboardOperation, text: String?) async throws -> String?
    func close()
}
