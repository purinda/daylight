import CryptoKit
import Foundation
import Security

/// Authenticates a direct connection claim with the keys from an existing
/// Daylight pairing. The coordinator can match pair IDs, but cannot choose
/// the verification key or authorise a new device.
package struct DirectPeerIdentity: Sendable {
    package enum Role: UInt8, Sendable {
        case host = 1
        case client = 2

        fileprivate var peer: Self { self == .host ? .client : .host }
    }

    /// Each purpose signs under its own context. A signature made for one
    /// can never be presented as the other.
    package enum Purpose: Sendable {
        /// An observed endpoint offered to the coordinator during rendezvous.
        case claim
        /// A client's request, relayed by the account directory, that the host
        /// start a rendezvous with it.
        case wake

        fileprivate var context: String {
            switch self {
            case .claim: "Daylight/Direct/Claim/v1\0"
            case .wake: "Daylight/Direct/Wake/v1\0"
            }
        }
    }

    // Both Security key references are immutable and kept inside this module.
    private struct Keys: @unchecked Sendable {
        let signing: SecKey
        let verification: SecKey
    }

    package let role: Role
    package let pairID: Data
    private let keys: Keys

    package init(local: ClientCredentials, peerDER: Data, role: Role) throws {
        let localDER = try ClientCredentials.certificateDER(local.certificate)
        let identity = try local.identity()
        var privateKey: SecKey?
        guard (1...8192).contains(peerDER.count), localDER != peerDER,
              let certificate = SecCertificateCreateWithData(nil, peerDER as CFData),
              SecCertificateCopyData(certificate) as Data == peerDER,
              let verification = SecCertificateCopyKey(certificate),
              SecKeyGetBlockSize(verification) == 256,
              SecKeyIsAlgorithmSupported(verification, .verify, .rsaSignatureMessagePSSSHA256),
              SecIdentityCopyPrivateKey(identity, &privateKey) == errSecSuccess,
              let signing = privateKey, SecKeyGetBlockSize(signing) == 256,
              SecKeyIsAlgorithmSupported(signing, .sign, .rsaSignatureMessagePSSSHA256),
              let localPublic = SecKeyCopyPublicKey(signing),
              let localBytes = SecKeyCopyExternalRepresentation(localPublic, nil) as Data?,
              let peerBytes = SecKeyCopyExternalRepresentation(verification, nil) as Data?,
              localBytes != peerBytes else { throw SessionError.crypto }

        self.role = role
        keys = Keys(signing: signing, verification: verification)
        var pair = Data("Daylight/Direct/Pair/v1\0".utf8)
        pair.append(contentsOf: SHA256.hash(data: role == .host ? localDER : peerDER))
        pair.append(contentsOf: SHA256.hash(data: role == .host ? peerDER : localDER))
        pairID = Data(SHA256.hash(data: pair))
    }

    package func sign(_ payload: Data, for purpose: Purpose) throws -> Data {
        let message = try message(payload, sender: role, purpose: purpose)
        guard let signature = SecKeyCreateSignature(keys.signing, .rsaSignatureMessagePSSSHA256,
                                                    message as CFData, nil) as Data?,
              signature.count == 256 else { throw SessionError.crypto }
        return signature
    }

    package func verify(_ payload: Data, signature: Data, for purpose: Purpose) throws {
        let message = try message(payload, sender: role.peer, purpose: purpose)
        guard signature.count == 256,
              SecKeyVerifySignature(keys.verification, .rsaSignatureMessagePSSSHA256,
                                    message as CFData, signature as CFData, nil)
        else { throw SessionError.crypto }
    }

    /// Bind the fixed-size payload to this specific pair, direction, purpose
    /// and protocol. Never sign an arbitrary message with the pairing key.
    private func message(_ payload: Data, sender: Role, purpose: Purpose) throws -> Data {
        guard payload.count == 64 else { throw SessionError.crypto }
        var data = Data(purpose.context.utf8)
        data.append(pairID)
        data.append(sender.rawValue)
        data.append(payload)
        return data
    }
}
