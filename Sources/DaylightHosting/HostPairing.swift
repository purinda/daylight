import CommonCrypto
import CryptoKit
import DaylightPairing
import Foundation
import Security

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

    func approve(pin: String) throws {
        let instant = now()
        expire(at: instant)
        guard pin.utf8.count == 4, pin.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw Failure.invalid
        }
        guard step == nil else { throw Failure.busy }
        attempts.removeAll { $0.duration(to: instant) >= .seconds(60) }
        guard attempts.count < 5 else { throw Failure.rateLimited }
        attempts.append(instant)
        deadline = instant.advanced(by: .seconds(120))
        step = .approved(pin: Data(pin.utf8))
    }

    func handle(_ query: [String: String], peerDER: Data?) throws -> String {
        if expire(at: now()) { throw Failure.expired }
        guard let step else { throw Failure.denied }
        guard let id = query["uniqueid"], !id.isEmpty, id.utf8.count <= 128,
              id.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.invalid }
        if let client = step.client, id != client.id { throw Failure.busy }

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
            guard peerDER == client.der, query["phrase"] == "pairchallenge" else { throw Failure.denied }
            var proposed = record
            proposed.trusted.insert(client.der)
            guard proposed.trusted.count <= HostIdentityRecord.maximumPeers else { throw Failure.denied }
            // Never report a completed pairing before durable storage accepts it.
            try store?.save(proposed)
            record = proposed
            clearPending()
            return ""
        }
        guard peerDER == nil else { throw Failure.denied }
        switch current {
        case .approved(let pin):
            guard query["phrase"] == "getservercert",
                  let pem = query["clientcert"], (1...16384).contains(pem.utf8.count)
            else { throw Failure.invalid }
            let salt = try Self.decode(query["salt"], bytes: 16)
            let client = try Self.parse(Self.decode(pem, bytes: pem.utf8.count / 2), id: id)
            let key = Data(SHA256.hash(data: salt + pin).prefix(16))
            step = .certificate(client, key: key)
            return "<plaincert>\(Self.hex(certificatePEM))</plaincert>"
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

    func revoke(_ der: Data) throws {
        if step?.client?.der == der { clearPending() }
        guard record.trusted.remove(der) != nil else { return }
        // Remove live trust first, including when a locked store rejects the write.
        try store?.save(record)
    }

    func cancelPending(clientID: String) {
        if step?.client?.id == clientID { clearPending() }
    }

    func reset() {
        clearPending()
        record.trusted.removeAll()
    }

    @discardableResult
    private func expire(at instant: ContinuousClock.Instant) -> Bool {
        guard let deadline, instant >= deadline else { return false }
        clearPending()
        return true
    }

    private func clearPending() {
        step = nil
        deadline = nil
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
