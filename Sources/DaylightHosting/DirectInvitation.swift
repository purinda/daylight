import CryptoKit
import DaylightPairing
import Foundation

/// A paired client's signed request, relayed through the account directory,
/// that one host meet it at its public address. The directory relays it
/// without reading it. Only the host's own pairing record can verify it, and
/// verifying it grants nothing but an attempt to meet that already paired,
/// allowed device.
///
///     0..<4      "DLI1"
///     4..<36     pair ID, from both pairing certificates
///     36..<100   signed body:
///                  0..<16   host ID
///                  16..<24  issue time, Unix milliseconds, big-endian
///                  24..<30  the client's public IPv4 address and UDP port
///                  30..<32  zero
///                  32..<64  SHA-256 of the client's certificate for this attempt
///     100..<356  RSA-PSS signature over the body by the client's pairing key
struct DirectInvitation: Equatable, DirectSignedRequest {
    static let size = 356
    static let purpose = DirectPeerIdentity.Purpose.invitation
    private static let magic = Data("DLI1".utf8)

    let pairID: Data
    let host: UUID
    let issuedMilliseconds: UInt64
    let endpoint: DirectEndpoint
    /// Each attempt makes a new certificate, so this also tells invitations apart.
    let fingerprint: Data
    let signature: Data

    var nonce: Data { fingerprint }

    /// The client's own invitation.
    init(by identity: DirectPeerIdentity, to host: UUID, at endpoint: DirectEndpoint, fingerprint: Data,
         now: Date = Date()) throws {
        guard identity.role == .client, fingerprint.count == 32 else { throw DirectError.untrustedPeer }
        pairID = identity.pairID
        self.host = host
        issuedMilliseconds = Self.milliseconds(now)
        self.endpoint = endpoint
        self.fingerprint = fingerprint
        signature = try identity.sign(Self.body(host, issuedMilliseconds, endpoint, fingerprint), for: Self.purpose)
    }

    /// Checks structure only. A parsed invitation is not yet authenticated.
    init(wire bytes: Data) throws {
        let data = Data(bytes)
        guard data.count == Self.size, data.prefix(4) == Self.magic, data[66] == 0, data[67] == 0,
              let endpoint = try? DirectEndpoint(wire: data[60..<66])
        else { throw DirectWakeRequest.Failure.malformed }
        pairID = Data(data[4..<36])
        host = data[36..<52].withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        issuedMilliseconds = data[52..<60].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        self.endpoint = endpoint
        fingerprint = Data(data[68..<100])
        signature = Data(data[100..<356])
    }

    var wire: Data { Self.magic + pairID + body + signature }
    var body: Data { Self.body(host, issuedMilliseconds, endpoint, fingerprint) }

    private static func body(_ host: UUID, _ milliseconds: UInt64, _ endpoint: DirectEndpoint,
                             _ fingerprint: Data) -> Data {
        var body = withUnsafeBytes(of: host.uuid) { Data($0) }
        withUnsafeBytes(of: milliseconds.bigEndian) { body.append(contentsOf: $0) }
        body.append(endpoint.wire)
        body.append(Data(count: 2))
        body.append(fingerprint)
        return body
    }
}

/// A host's signed reply to one invitation, with its own public address. It
/// names the invitation it answers, so it can't answer another, and needs no
/// clock.
///
///     0..<4     "DLC1"
///     4..<68    signed body:
///                 0..<24   start of the SHA-256 of the invitation's body
///                 24..<30  the host's public IPv4 address and UDP port
///                 30..<32  zero
///                 32..<64  SHA-256 of the host's certificate for this attempt
///     68..<324  RSA-PSS signature over the body by the host's pairing key
struct DirectAcceptance: Equatable, Sendable {
    static let size = 324
    private static let magic = Data("DLC1".utf8)

    let endpoint: DirectEndpoint
    let fingerprint: Data
    let wire: Data
    /// Names the meeting in the packets that open the path. Only the two
    /// devices, the directory and a network that carries those packets know it.
    let meeting: Data

    /// The host's own reply.
    init(of invitation: DirectInvitation, by identity: DirectPeerIdentity, at endpoint: DirectEndpoint,
         fingerprint: Data) throws {
        guard identity.role == .host, identity.pairID == invitation.pairID, fingerprint.count == 32,
              fingerprint != invitation.fingerprint else { throw DirectError.untrustedPeer }
        let body = Self.reference(to: invitation) + endpoint.wire + Data(count: 2) + fingerprint
        self.init(endpoint: endpoint, fingerprint: fingerprint,
                  wire: Self.magic + body + (try identity.sign(body, for: .acceptance)),
                  meeting: Self.meeting(invitation, body))
    }

    /// The reply this client received. Accepts only one that the paired host
    /// signed for `invitation`.
    init(wire bytes: Data, to invitation: DirectInvitation, for identity: DirectPeerIdentity) throws {
        let data = Data(bytes)
        guard data.count == Self.size, data.prefix(4) == Self.magic, data[34] == 0, data[35] == 0
        else { throw DirectError.invalidResponse }
        let body = Data(data[4..<68])
        guard body.prefix(24) == Self.reference(to: invitation) else { throw DirectError.untrustedPeer }
        do { try identity.verify(body, signature: Data(data[68...]), for: .acceptance) }
        catch { throw DirectError.untrustedPeer }
        let fingerprint = Data(body[32...])
        guard fingerprint != invitation.fingerprint else { throw DirectError.untrustedPeer }
        self.init(endpoint: try DirectEndpoint(wire: body[24..<30]), fingerprint: fingerprint, wire: data,
                  meeting: Self.meeting(invitation, body))
    }

    private init(endpoint: DirectEndpoint, fingerprint: Data, wire: Data, meeting: Data) {
        self.endpoint = endpoint
        self.fingerprint = fingerprint
        self.wire = wire
        self.meeting = meeting
    }

    private static func reference(to invitation: DirectInvitation) -> Data {
        Data(SHA256.hash(data: invitation.body).prefix(24))
    }

    private static func meeting(_ invitation: DirectInvitation, _ body: Data) -> Data {
        Data(SHA256.hash(data: invitation.body + body))
    }
}
