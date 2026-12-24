import DaylightPairing
import Foundation
import Network

/// A host's signed answer to a wake request that arrived on its own network:
/// the UDP port where it now listens for that one device. It names the
/// request, so it can't answer another one. It is shorter than the request,
/// so a forged source address gains nothing from it.
///
///     0..<4     "DLA1"
///     4..<68    signed body:
///                 0..<16   host ID
///                 16..<32  the request's nonce
///                 32..<34  UDP port, big-endian
///                 34..<64  zero
///     68..<324  RSA-PSS signature over the body by the host's pairing key
enum LocalWakeAnswer {
    static let size = 324
    static let magic = Data("DLA1".utf8)

    static func make(to request: DirectWakeRequest, port: NWEndpoint.Port,
                     by identity: DirectPeerIdentity) throws -> Data {
        guard identity.role == .host, identity.pairID == request.pairID, port != .any
        else { throw DirectWakeRequest.Failure.untrusted }
        var body = withUnsafeBytes(of: request.host.uuid) { Data($0) }
        body.append(request.nonce)
        withUnsafeBytes(of: port.rawValue.bigEndian) { body.append(contentsOf: $0) }
        body.append(Data(count: 30))
        return magic + body + (try identity.sign(body, for: .answer))
    }
}
