import DaylightPairing
import Foundation
import Security

/// A paired client's signed request to one host. The checks are the same
/// however a request arrives.
protocol DirectSignedRequest: Sendable {
    static var purpose: DirectPeerIdentity.Purpose { get }
    /// The pairing that the request says it was signed with.
    var pairID: Data { get }
    var host: UUID { get }
    /// Different for every request, so each is accepted once.
    var nonce: Data { get }
    /// Kept exactly as signed. A floating-point date would not round-trip.
    var issuedMilliseconds: UInt64 { get }
    var body: Data { get }
    var signature: Data { get }
}

extension DirectSignedRequest {
    static func milliseconds(_ date: Date) -> UInt64 {
        UInt64(max(0, (date.timeIntervalSince1970 * 1000).rounded(.down)))
    }

    var issued: Date { Date(timeIntervalSince1970: TimeInterval(issuedMilliseconds) / 1000) }

    /// The checks that need no pairing record or key: the host the request
    /// names and its window. They cost nothing, so they run before any
    /// pairing lookup or signature check.
    func precheck(host expected: UUID, now: Date) throws {
        guard host == expected else { throw DirectWakeRequest.Failure.otherHost }
        guard abs(issued.timeIntervalSince(now)) <= DirectWakeRequest.window
        else { throw DirectWakeRequest.Failure.expired }
    }

    /// Accept only a fresh request for this host, signed by the paired client
    /// its pair ID names, whose signatures `signer` checks. Replays are
    /// refused separately.
    func verify(host expected: UUID, now: Date, signer: DirectPeerVerifier) throws {
        try precheck(host: expected, now: now)
        guard signer.pairID == pairID else { throw DirectWakeRequest.Failure.unknownPeer }
        do { try signer.verify(body, signature: signature, for: Self.purpose) }
        catch { throw DirectWakeRequest.Failure.untrusted }
    }
}

/// A paired client's signed request, sent on the host's own network, that the
/// host open a direct connection for it. Only the host's own pairing record
/// can verify it, and verifying it grants nothing but an attempt to connect
/// with that already paired, allowed device.
///
///     0..<4      "DLW1"
///     4..<36     pair ID, from both pairing certificates
///     36..<100   signed body:
///                  0..<16   host ID
///                  16..<32  random nonce
///                  32..<40  issue time, Unix milliseconds, big-endian
///                  40..<64  zero
///     100..<356  RSA-PSS signature over the body by the client's pairing key
struct DirectWakeRequest: Equatable, DirectSignedRequest {
    enum Failure: Error, Equatable {
        case malformed, otherHost, expired, unknownPeer, untrusted, replayed, overloaded
    }

    static let size = 356
    static let purpose = DirectPeerIdentity.Purpose.wake
    private static let magic = Data("DLW1".utf8)
    /// Generous enough for the directory's 30-second hold and modest clock skew.
    static let window: TimeInterval = 60

    let pairID: Data
    let host: UUID
    let nonce: Data
    let issuedMilliseconds: UInt64
    let signature: Data

    /// The client's request, ready to send.
    static func make(by identity: DirectPeerIdentity, for host: UUID, at now: Date = Date()) throws -> Data {
        guard identity.role == .client else { throw Failure.untrusted }
        var nonce = Data(count: 16)
        let status = nonce.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Failure.untrusted }
        let milliseconds = Self.milliseconds(now)
        let body = Self.body(host: host, nonce: nonce, issued: milliseconds)
        return Self.magic + identity.pairID + body + (try identity.sign(body, for: purpose))
    }

    /// Checks structure only. A parsed request is not yet authenticated.
    init(wire bytes: Data) throws {
        let data = Data(bytes)
        guard data.count == Self.size, data.prefix(4) == Self.magic,
              data[76..<100].allSatisfy({ $0 == 0 }) else { throw Failure.malformed }
        pairID = Data(data[4..<36])
        host = data[36..<52].withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        nonce = Data(data[52..<68])
        issuedMilliseconds = data[68..<76].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        signature = Data(data[100..<356])
    }

    var body: Data { Self.body(host: host, nonce: nonce, issued: issuedMilliseconds) }

    private static func body(host: UUID, nonce: Data, issued milliseconds: UInt64) -> Data {
        var body = withUnsafeBytes(of: host.uuid) { Data($0) }
        body.append(nonce)
        withUnsafeBytes(of: milliseconds.bigEndian) { body.append(contentsOf: $0) }
        body.append(Data(count: 24))
        return body
    }
}

/// Remembers authenticated nonces until their requests could no longer be
/// accepted. Only verified requests enter, so unauthenticated traffic cannot
/// fill it. When full it refuses rather than forgets, and each device holds
/// only a few places, so one device cannot crowd out the others.
struct DirectWakeReplay {
    static let capacity = 1024
    /// Far more than one person pressing Connect within a request's window.
    static let perPair = 16
    private var seen = [Data: (pair: Data, expiry: Date)]()

    /// Whether `request` was accepted before and could still be replayed.
    /// It only reads, so it can run before the request is authenticated.
    func contains(_ request: some DirectSignedRequest, now: Date) -> Bool {
        guard let entry = seen[request.pairID + request.nonce] else { return false }
        return entry.expiry > now
    }

    mutating func admit(_ request: some DirectSignedRequest, now: Date) throws {
        seen = seen.filter { $0.value.expiry > now }
        let key = request.pairID + request.nonce
        guard seen[key] == nil else { throw DirectWakeRequest.Failure.replayed }
        guard seen.count < Self.capacity,
              seen.values.lazy.filter({ $0.pair == request.pairID }).count < Self.perPair
        else { throw DirectWakeRequest.Failure.overloaded }
        // Kept a second past the last instant verification accepts the
        // request, so it cannot be replayed at the edge of its window.
        seen[key] = (request.pairID, request.issued.addingTimeInterval(DirectWakeRequest.window + 1))
    }
}
