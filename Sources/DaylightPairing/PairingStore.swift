import CMoonlight
import Foundation
import Security

package struct ClientCredentials: Codable, Sendable {
    package let id: UUID
    package let certificate: Data
    let privateKey: Data

    var uniqueID: String { id.uuidString.replacingOccurrences(of: "-", with: "") }

    package static func generate() throws -> Self {
        // A fresh key and protocol ID for each attempt also avoid collisions with
        // unanswered PIN requests on servers which don't implement /unpair.
        let pair = "Daylight".withCString { name in
            "RSA".withCString { algorithm in
                "2048".withCString { bits in
                    var config = CLIENT_KEYPAIR_CONFIG()
                    config.commonName = name
                    config.algorithm = algorithm
                    config.parameter = bits
                    return LiGenerateClientKeyPair(&config)
                }
            }
        }
        guard let pair else { throw SessionError.crypto }
        defer { LiFreeClientKeyPair(pair) }
        guard let certificate = pair.pointee.clientCertPem, let key = pair.pointee.clientKeyPem
        else { throw SessionError.crypto }
        return Self(id: UUID(), certificate: Data(bytes: certificate, count: strlen(certificate)),
                    privateKey: Data(bytes: key, count: strlen(key)))
    }

    package static func certificateDER(_ pem: Data) throws -> Data {
        let lines = String(decoding: pem, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard lines.count >= 3, lines.first == "-----BEGIN CERTIFICATE-----",
              lines.last == "-----END CERTIFICATE-----",
              let der = Data(base64Encoded: lines.dropFirst().dropLast().joined()),
              SecCertificateCreateWithData(nil, der as CFData) != nil else { throw SessionError.crypto }
        return der
    }

    package func identity() throws -> SecIdentity {
        // OpenSSL produces PKCS#8 PEM. Passing nil for importKeychain keeps
        // this SecKey in memory and avoids creating a second persistent key.
        var format = SecExternalFormat.formatUnknown
        var type = SecExternalItemType.itemTypePrivateKey
        var items: CFArray?
        let result = SecItemImport(privateKey as CFData, nil, &format, &type, [], nil, nil, &items)
        guard result == errSecSuccess, let items, CFArrayGetCount(items) == 1,
              let cert = SecCertificateCreateWithData(nil, try Self.certificateDER(certificate) as CFData)
        else { throw SessionError.crypto }
        let key = (items as NSArray)[0] as CFTypeRef
        guard CFGetTypeID(key) == SecKeyGetTypeID(),
              let identity = SecIdentityCreate(nil, cert, key as! SecKey) else { throw SessionError.crypto }
        return identity
    }
}

struct Pairing: Codable, Sendable {
    let client: ClientCredentials
    let serverDER: Data
    // Older records lack this authenticated host marker. A true value
    // permits direct discovery, but the saved certificate still pins the peer.
    var daylight: Bool?

    var supportsDirectConnections: Bool { daylight == true }
}

protocol PairingStore: Sendable {
    func load(_ id: UUID) throws -> Pairing?
    func save(_ pairing: Pairing, for id: UUID) throws
    func remove(_ id: UUID) throws
}

/// A single non-synchronizing Keychain item per computer. Re-pairing replaces
/// the certificate pin and client key together, only after authentication.
/// Use the default Mac keychain and its access controls for the ad-hoc signed
/// app, which has no provisioned keychain access group.
struct KeychainStore: PairingStore {
    private func query(_ id: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "app.daylight.mac.sunshine",
         kSecAttrAccount: id.uuidString]
    }

    func load(_ id: UUID) throws -> Pairing? {
        var request = query(id)
        request[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let pairing = try? PropertyListDecoder().decode(Pairing.self, from: data),
              SecCertificateCreateWithData(nil, pairing.serverDER as CFData) != nil
        else { throw SessionError.keychain }
        return pairing
    }

    func save(_ pairing: Pairing, for id: UUID) throws {
        guard let data = try? PropertyListEncoder().encode(pairing) else { throw SessionError.keychain }
        var item = query(id)
        item[kSecValueData] = data
        item[kSecAttrLabel] = "Daylight Sunshine pairing"
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(id) as CFDictionary, [kSecValueData: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw SessionError.keychain }
    }

    func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SessionError.keychain }
    }
}
