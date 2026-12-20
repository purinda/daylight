import CommonCrypto
import CryptoKit
import DaylightPairing
import Foundation
import Security

/// A public certificate fingerprint is informational until the PIN exchange
/// and final TLS proof succeed. The request ID is local and single use.
struct HostPairingRequest: Sendable, Equatable {
    let id: UUID
    let fingerprint: Data
    let expires: ContinuousClock.Instant
    var source: HostSource = .loopback

    var address: String { source.literal }
}

/// One locally approved pairing at a time, confined to the control queue.
/// No request parameter is accepted as evidence of a trusted peer.
final class HostPairing {
    enum Failure: Error {
        case invalid, expired, busy, rateLimited, denied, crypto
    }

    private struct Client {
        let id: String
        let der: Data
        let key: SecKey
        let signature: Data
    }

    /// Each step retains only the material needed for subsequent exchanges.
    private enum Step {
        case approved(pin: Data)
        case certificate(Client, key: Data)
        case challenge(Client, key: Data, challenge: Data, secret: Data)
        case proof(Client, challenge: Data, digest: Data)
        case confirmTLS(Client)

        var client: Client? {
            switch self {
            case .approved: nil
            case .certificate(let client, _), .challenge(let client, _, _, _),
                 .proof(let client, _, _), .confirmTLS(let client): client
            }
        }
    }

    let id: UUID
    let identity: SecIdentity
    private let certificatePEM: Data
    private let signature: Data
    private let now: () -> ContinuousClock.Instant
    private struct Waiting {
        let request: HostPairingRequest
        let client: Client
        let salt: Data
        let reply: (String) -> Void
    }
    private var waiting: Waiting?
    // Retain the local ID through the exchange so failure of the initial
    // HTTP reply can withdraw the challenge even after a valid PIN.
    private var decisionID: UUID?
    private var pendingAccess: HostAccess?
    private var source: HostSource?
    private(set) var lastPairedRequest: UUID?

    var verifying: UUID? {
        expire(at: now())
        return waiting == nil ? decisionID : nil
    }
    private var step: Step?
    private var deadline: ContinuousClock.Instant?
    private var attempts = [ContinuousClock.Instant]()
    private let store: HostIdentityStore?
    private var record: HostIdentityRecord

    init(store: HostIdentityStore? = nil, now: @escaping () -> ContinuousClock.Instant = { .now }) throws {
        self.store = store
        record = try store?.loadOrCreate() ?? HostIdentityRecord(credentials: .generate(), trusted: [])
        let credentials = record.credentials
        self.id = credentials.id
        self.identity = try credentials.identity()
        self.certificatePEM = credentials.certificate
        self.signature = try Self.parse(credentials.certificate, id: "").signature
        self.now = now
    }

    var accessList: HostAccessList { record.accessList }
    var pairedCertificates: [Data] { accessList.certificates }

    func updateAccess(_ permissions: [Data: HostAccess], expected: HostAccessList) throws -> HostAccessList {
        var proposed = record
        try proposed.updateAccess(permissions, expected: expected)
        try store?.save(proposed)
        record = proposed
        return accessList
    }

    var pending: HostPairingRequest? {
        expire(at: now())
        return waiting?.request
    }

    private static func validPIN(_ pin: String) throws -> Data {
        guard pin.utf8.count == 4, pin.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw Failure.invalid
        }
        return Data(pin.utf8)
    }

    private static func identifier(_ query: [String: String]) throws -> String {
        guard let id = query["uniqueid"], !id.isEmpty, id.utf8.count <= 128,
              id.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.invalid }
        return id
    }

    private static func initial(_ query: [String: String], id: String) throws -> (Client, Data) {
        guard query["phrase"] == "getservercert", query["clientchallenge"] == nil,
              query["serverchallengeresp"] == nil, query["clientpairingsecret"] == nil,
              let pem = query["clientcert"], (1...16384).contains(pem.utf8.count)
        else { throw Failure.invalid }
        let salt = try decode(query["salt"], bytes: 16)
        return (try parse(decode(pem, bytes: pem.utf8.count / 2), id: id), salt)
    }

    private func reserveAttempt(at instant: ContinuousClock.Instant) throws {
        guard step == nil, waiting == nil else { throw Failure.busy }
        attempts.removeAll { $0.duration(to: instant) >= .seconds(60) }
        guard attempts.count < 5 else { throw Failure.rateLimited }
        attempts.append(instant)
    }

    func approve(pin: String) throws {
        let instant = now()
        expire(at: instant)
        let code = try Self.validPIN(pin)
        try reserveAttempt(at: instant)
        deadline = instant.advanced(by: .seconds(120))
        pendingAccess = .all
        step = .approved(pin: code)
    }

    /// A complete, validated initial request can wait for the local operator.
    /// Bind its certificate and salt before exposing anything to the operator.
    func waitForPIN(_ query: [String: String], queue: DispatchQueue,
                    source: HostSource = .loopback) -> ControlListener.Pending? {
        let instant = now()
        expire(at: instant)
        guard step == nil, waiting == nil,
              let id = try? Self.identifier(query),
              let (client, salt) = try? Self.initial(query, id: id) else { return nil }
        do { try reserveAttempt(at: instant) } catch { return nil }
        let request = HostPairingRequest(id: UUID(), fingerprint: Data(SHA256.hash(data: client.der)),
                                         expires: instant.advanced(by: .seconds(90)), source: source)
        return ControlListener.Pending(start: { [weak self] reply in
            guard let self else { return }
            self.decisionID = request.id
            self.source = source
            self.waiting = Waiting(request: request, client: client, salt: salt, reply: reply)
            self.deadline = request.expires
            queue.asyncAfter(deadline: .now() + 90) { [weak self] in
                guard self?.waiting?.request.id == request.id else { return }
                self?.clearPending()
            }
        }, cancel: { [weak self] in
            guard self?.decisionID == request.id else { return }
            self?.waiting = nil
            self?.clearPending()
        })
    }

    func decide(_ id: UUID, pin: String?, access: HostAccess = .all) throws {
        let instant = now()
        if expire(at: instant) { throw Failure.expired }
        guard let held = waiting, held.request.id == id else { throw Failure.denied }
        guard let pin else { return clearPending() }
        let code = try Self.validPIN(pin)
        guard access.isValid else { throw Failure.invalid }
        waiting = nil
        pendingAccess = access
        deadline = instant.advanced(by: .seconds(30))
        let fields = certificate(for: held.client, salt: held.salt, pin: code)
        held.reply("<root status_code=\"200\"><paired>1</paired>\(fields)</root>")
    }

    private func certificate(for client: Client, salt: Data, pin: Data) -> String {
        let key = Data(SHA256.hash(data: salt + pin).prefix(16))
        step = .certificate(client, key: key)
        return "<plaincert>\(Self.hex(certificatePEM))</plaincert>"
    }

    func handle(_ query: [String: String], peerDER: Data?, source: HostSource = .loopback) throws -> String {
        if expire(at: now()) { throw Failure.expired }
        guard waiting == nil else { throw Failure.busy }
        guard let step else { throw Failure.denied }
        // Do not let an unrelated connection advance or cancel this exchange,
        // even if the two clients use the same GameStream identifier.
        guard self.source == nil || self.source == source else { throw Failure.busy }
        let id = try Self.identifier(query)
        if let client = step.client, id != client.id { throw Failure.busy }
        self.source = source

        // One local approval permits only one exchange. A failed proof,
        // malformed step or unexpected channel consumes that approval.
        do {
            let fields = try advance(step, query, id: id, peerDER: peerDER)
            return "<root status_code=\"200\"><paired>1</paired>\(fields)</root>"
        } catch {
            clearPending()
            throw error
        }
    }

    private func advance(_ current: Step, _ query: [String: String],
                         id: String, peerDER: Data?) throws -> String {
        let commands = ["phrase", "clientchallenge", "serverchallengeresp", "clientpairingsecret"]
        guard commands.filter({ query[$0] != nil }).count == 1 else { throw Failure.invalid }
        if case let .confirmTLS(client) = current {
            guard peerDER == client.der, query["phrase"] == "pairchallenge",
                  let pendingAccess else { throw Failure.denied }
            var proposed = record
            // Pairing the same leaf again cannot reinstate disabled features.
            // Only Paired Devices can change an existing decision.
            if proposed.trusted.insert(client.der).inserted {
                proposed.permissions[client.der] = pendingAccess
            }
            guard proposed.trusted.count <= HostIdentityRecord.maximumPeers else { throw Failure.denied }
            // Never report a completed pairing before durable storage accepts it.
            try store?.save(proposed)
            record = proposed
            lastPairedRequest = decisionID
            clearPending()
            return ""
        }
        guard peerDER == nil else { throw Failure.denied }
        switch current {
        case .approved(let pin):
            let (client, salt) = try Self.initial(query, id: id)
            return certificate(for: client, salt: salt, pin: pin)
        case let .certificate(client, key):
            let request = try Self.decode(query["clientchallenge"], bytes: 16)
            let clientChallenge = try Self.crypt(request, key: key, operation: kCCDecrypt)
            let challenge = try Self.randomBlock()
            let secret = try Self.randomBlock()
            let digest = SHA256.hash(data: clientChallenge + signature + secret)
            let reply = try Self.crypt(Data(digest) + challenge, key: key, operation: kCCEncrypt)
            step = .challenge(client, key: key, challenge: challenge, secret: secret)
            return "<challengeresponse>\(Self.hex(reply))</challengeresponse>"
        case let .challenge(client, key, challenge, secret):
            let request = try Self.decode(query["serverchallengeresp"], bytes: 32)
            let digest = try Self.crypt(request, key: key, operation: kCCDecrypt)
            var privateKey: SecKey?
            guard SecIdentityCopyPrivateKey(identity, &privateKey) == errSecSuccess,
                  let privateKey,
                  let signed = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256,
                                                     secret as CFData, nil) as Data?
            else { throw Failure.crypto }
            step = .proof(client, challenge: challenge, digest: digest)
            return "<pairingsecret>\(Self.hex(secret + signed))</pairingsecret>"
        case let .proof(client, challenge, digest):
            let request = try Self.decode(query["clientpairingsecret"], bytes: 16 + SecKeyGetBlockSize(client.key))
            let secret = request.prefix(16)
            let expected = Data(SHA256.hash(data: challenge + client.signature + secret))
            guard SecKeyVerifySignature(client.key, .rsaSignatureMessagePKCS1v15SHA256,
                                        secret as CFData, request.dropFirst(16) as CFData, nil),
                  expected.withUnsafeBytes({ lhs in
                      digest.withUnsafeBytes { rhs in
                          timingsafe_bcmp(lhs.baseAddress!, rhs.baseAddress!, 32) == 0
                      }
                  }) else { throw Failure.denied }
            step = .confirmTLS(client)
            return ""
        case .confirmTLS: throw Failure.denied
        }
    }

    /// Permitting the TLS handshake only authorises a pending pairing request.
    /// All other protected routes must independently call isTrusted.
    func permitsTLS(_ der: Data) -> Bool {
        expire(at: now())
        if case let .confirmTLS(client) = step, client.der == der { return true }
        return isTrusted(der)
    }

    func isTrusted(_ der: Data) -> Bool { record.trusted.contains(der) }

    func directIdentity(for peer: Data) throws -> DirectPeerIdentity {
        guard isTrusted(peer), record.permissions[peer]?.connections == true else { throw Failure.denied }
        return try DirectPeerIdentity(local: record.credentials, peerDER: peer, role: .host)
    }

    /// The paired device with connection access whose pairing `pairID`
    /// names, and a check of its signatures. Finding it hashes certificates
    /// only: no private key is loaded for a request that may be forged.
    func directSigner(pairID: Data) throws -> (peer: Data, verifier: DirectPeerVerifier) {
        let hostDER = try ClientCredentials.certificateDER(record.credentials.certificate)
        guard let peer = record.trusted.first(where: { peer in
            record.permissions[peer]?.connections == true
                && DirectPeerVerifier.pairID(host: hostDER, client: peer) == pairID
        }) else { throw Failure.denied }
        return (peer, try DirectPeerVerifier(localDER: hostDER, peerDER: peer, role: .host))
    }

    func revoke(_ der: Data) throws {
        if step?.client?.der == der || waiting?.client.der == der { clearPending() }
        guard record.remove(der) else { return }
        // Remove live trust first, including when a locked store rejects the write.
        try store?.save(record)
    }

    func cancelPending(clientID: String, source: HostSource = .loopback) {
        guard source == self.source else { return }
        if step?.client?.id == clientID || waiting?.client.id == clientID { clearPending() }
    }

    func reset() {
        clearPending()
        record.trusted.removeAll()
        record.permissions.removeAll()
    }

    @discardableResult
    private func expire(at instant: ContinuousClock.Instant) -> Bool {
        guard let deadline, instant >= deadline else { return false }
        clearPending()
        return true
    }

    private func clearPending() {
        let held = waiting
        waiting = nil
        decisionID = nil
        pendingAccess = nil
        source = nil
        step = nil
        deadline = nil
        held?.reply(#"<root status_code="200"><paired>0</paired></root>"#)
    }

    private static func parse(_ pem: Data, id: String) throws -> Client {
        // Extract the actual ASN.1 signature via Security. It is part of the
        // challenge hash and need not have the same length as our signature.
        guard let der = try? ClientCredentials.certificateDER(pem),
              let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let key = SecCertificateCopyKey(certificate),
              [256, 384, 512].contains(SecKeyGetBlockSize(key)),
              SecKeyIsAlgorithmSupported(key, .verify, .rsaSignatureMessagePKCS1v15SHA256),
              let fields = SecCertificateCopyValues(certificate, [kSecOIDX509V1Signature] as CFArray,
                                                     nil) as? [String: Any],
              let property = fields[kSecOIDX509V1Signature as String] as? [String: Any],
              let signature = property[kSecPropertyKeyValue as String] as? Data, !signature.isEmpty
        else { throw Failure.invalid }
        return Client(id: id, der: der, key: key, signature: signature)
    }

    private static func randomBlock() throws -> Data {
        var data = Data(count: 16)
        let result = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard result == errSecSuccess else { throw Failure.crypto }
        return data
    }

    // GameStream v7 specifies fixed-length AES-128 blocks without padding for
    // these challenges. This operation is private to the pairing exchange.
    private static func crypt(_ input: Data, key: Data, operation: Int) throws -> Data {
        var output = [UInt8](repeating: 0, count: input.count)
        var written = 0
        let status = key.withUnsafeBytes { rawKey in
            input.withUnsafeBytes { rawInput in
                CCCrypt(CCOperation(operation), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                        rawKey.baseAddress, rawKey.count, nil, rawInput.baseAddress, rawInput.count,
                        &output, input.count, &written)
            }
        }
        guard status == kCCSuccess, written == input.count else { throw Failure.crypto }
        return Data(output)
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func decode(_ hex: String?, bytes: Int) throws -> Data {
        guard let hex, hex.utf8.count == bytes * 2,
              hex.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { throw Failure.invalid }
        var result = Data(capacity: bytes)
        var remaining = hex[...]
        while !remaining.isEmpty {
            guard let byte = UInt8(remaining.prefix(2), radix: 16) else { throw Failure.invalid }
            result.append(byte)
            remaining = remaining.dropFirst(2)
        }
        return result
    }
}
