import CryptoKit
import Foundation
import Security

/// Authenticates direct connection messages with the keys from an existing
/// Daylight pairing. The account directory relays them, but cannot choose the
/// verification key or authorise a new device.
package struct DirectPeerIdentity: Sendable {
    package enum Role: UInt8, Sendable {
        case host = 1
        case client = 2

        fileprivate var peer: Self { self == .host ? .client : .host }
    }

    /// Each purpose signs under its own context. A signature made for one
    /// can never be presented as the other.
    package enum Purpose: Sendable {
        /// A client's request, relayed by the account directory, that the host
        /// meet it at its public address.
        case invitation
        /// A host's reply to an invitation, with its own public address.
        case acceptance
        /// A client's request, on the host's own network, that the host open
        /// a direct connection for it.
        case wake
        /// A host's answer to a wake from its own network, saying where it
        /// listens for that device.
        case answer

        fileprivate var context: String {
            switch self {
            case .invitation: "Daylight/Direct/Invitation/v1\0"
            case .acceptance: "Daylight/Direct/Acceptance/v1\0"
            case .wake: "Daylight/Direct/Wake/v1\0"
            case .answer: "Daylight/Direct/Answer/v1\0"
            }
        }
    }

    // The signing key reference is immutable and kept inside this module.
    private struct SigningKey: @unchecked Sendable {
        let value: SecKey
        let identity: SecIdentity
    }

    package let role: Role
    package var pairID: Data { verifier.pairID }
    /// For a link whose two ends present their pairing certificates and pin
    /// each other's: the local certificate with its key, and the SHA-256
    /// digest of the peer's certificate.
    package var credentials: SecIdentity { signing.identity }
    package let peerFingerprint: Data
    private let verifier: DirectPeerVerifier
    private let signing: SigningKey

    package init(local: ClientCredentials, peerDER: Data, role: Role) throws {
        let localDER = try ClientCredentials.certificateDER(local.certificate)
        let verifier = try DirectPeerVerifier(localDER: localDER, peerDER: peerDER, role: role)
        let identity = try local.identity()
        var privateKey: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &privateKey) == errSecSuccess,
              let signing = privateKey, SecKeyGetBlockSize(signing) == 256,
              SecKeyIsAlgorithmSupported(signing, .sign, .rsaSignatureMessagePSSSHA256),
              let localPublic = SecKeyCopyPublicKey(signing),
              let localBytes = SecKeyCopyExternalRepresentation(localPublic, nil) as Data?,
              let peerBytes = SecKeyCopyExternalRepresentation(verifier.key.value, nil) as Data?,
              localBytes != peerBytes else { throw SessionError.crypto }

        self.role = role
        self.verifier = verifier
        self.signing = SigningKey(value: signing, identity: identity)
        peerFingerprint = Data(SHA256.hash(data: peerDER))
    }

    package func sign(_ payload: Data, for purpose: Purpose) throws -> Data {
        let message = try Self.message(payload, pairID: pairID, sender: role, purpose: purpose)
        guard let signature = SecKeyCreateSignature(signing.value, .rsaSignatureMessagePSSSHA256,
                                                    message as CFData, nil) as Data?,
              signature.count == 256 else { throw SessionError.crypto }
        return signature
    }

    package func verify(_ payload: Data, signature: Data, for purpose: Purpose) throws {
        try verifier.verify(payload, signature: signature, for: purpose)
    }

    /// Bind the fixed-size payload to this specific pair, direction, purpose
    /// and protocol. Never sign an arbitrary message with the pairing key.
    fileprivate static func message(_ payload: Data, pairID: Data, sender: Role,
                                    purpose: Purpose) throws -> Data {
        guard payload.count == 64 else { throw SessionError.crypto }
        var data = Data(purpose.context.utf8)
        data.append(pairID)
        data.append(sender.rawValue)
        data.append(payload)
        return data
    }
}

/// Checks one paired peer's signatures using only the two pairing
/// certificates. It never needs the local private key, so a host can check
/// a relayed request against the one device it names before loading a key.
package struct DirectPeerVerifier: Sendable {
    // The Security key reference is immutable and kept inside this module.
    fileprivate struct Key: @unchecked Sendable {
        let value: SecKey
    }

    package let pairID: Data
    /// The local end's role. Signatures are checked as coming from the other.
    private let role: DirectPeerIdentity.Role
    fileprivate let key: Key

    package init(localDER: Data, peerDER: Data, role: DirectPeerIdentity.Role) throws {
        guard (1...8192).contains(peerDER.count), localDER != peerDER,
              let certificate = SecCertificateCreateWithData(nil, peerDER as CFData),
              SecCertificateCopyData(certificate) as Data == peerDER,
              let verification = SecCertificateCopyKey(certificate),
              SecKeyGetBlockSize(verification) == 256,
              SecKeyIsAlgorithmSupported(verification, .verify, .rsaSignatureMessagePSSSHA256)
        else { throw SessionError.crypto }
        self.role = role
        key = Key(value: verification)
        pairID = role == .host ? Self.pairID(host: localDER, client: peerDER)
            : Self.pairID(host: peerDER, client: localDER)
    }

    /// Identifies one host and client pairing from both certificates. It
    /// reveals nothing a relay could use to sign or verify.
    package static func pairID(host hostDER: Data, client clientDER: Data) -> Data {
        var pair = Data("Daylight/Direct/Pair/v1\0".utf8)
        pair.append(contentsOf: SHA256.hash(data: hostDER))
        pair.append(contentsOf: SHA256.hash(data: clientDER))
        return Data(SHA256.hash(data: pair))
    }

    package func verify(_ payload: Data, signature: Data, for purpose: DirectPeerIdentity.Purpose) throws {
        let message = try DirectPeerIdentity.message(payload, pairID: pairID, sender: role.peer, purpose: purpose)
        guard signature.count == 256,
              SecKeyVerifySignature(key.value, .rsaSignatureMessagePSSSHA256,
                                    message as CFData, signature as CFData, nil)
        else { throw SessionError.crypto }
    }
}
