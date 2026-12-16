import CommonCrypto
import CryptoKit
import DaylightHosts
import Foundation
import Security
import XCTest
@testable import DaylightPairing

/// Runs both halves of Sunshine's control service on loopback, including
/// the host-side challenge and client-certificate checks. No user keychain.
final class SunshineFixture: @unchecked Sendable {
    let id = UUID()
    let store = MemoryStore()
    let client: SunshineSessionClient
    private let queue = DispatchQueue(label: "test.sunshine")
    private let server: ClientCredentials
    private var http: LoopbackServer!
    private var https: LoopbackServer!
    private var pin = ""
    private var clientID: String?
    private var clientDER = Data()
    private var verified = false
    private var aesKey = Data()
    private var clientHash = Data()
    private let challenge = Data(repeating: 7, count: 16)
    private let secret = Data(repeating: 8, count: 16)
    private var requests = [String]()
    private var launches = [[String: String]]()

    enum Mode {
        case normal, wrongPIN, holdPIN, otherApp, desktopRunning, changedID, stale, rejected, invalidSignature
        case dropFirstLookup, dropLaunchReply
    }
    private var mode: Mode = .normal
    func set(_ value: Mode) { queue.sync { mode = value } }
    var history: [String] { queue.sync { requests } }
    var lastLaunch: [String: String] { queue.sync { launches.last ?? [:] } }
    var endpoint: HostEndpoint { try! HostEndpoint(host: "127.0.0.1", port: http.port) }
    let pending = XCTestExpectation(description: "Wait for PIN")

    init(changeCertificateBeforeTLS: Bool = false) throws {
        server = try ClientCredentials.generate()
        client = SunshineSessionClient(store: store)
        let tlsServer = changeCertificateBeforeTLS ? try ClientCredentials.generate() : server
        https = try LoopbackServer(queue: queue, identity: tlsServer.identity(), verify: { [weak self] der in
            self?.verified == true && der == self?.clientDER
        }) { [weak self] path, query in
            try self?.respond(path, query, secure: true)
        }
        http = try LoopbackServer(queue: queue) { [weak self] path, query in
            try self?.respond(path, query, secure: false)
        }
    }

    func pair() async throws {
        try await client.pair(id: id, endpoint: endpoint) { [self] value in
            XCTAssertTrue(value.count == 4 && value.allSatisfy(\.isNumber))
            queue.sync { pin = value }
        }
    }

    func launch() async throws -> StreamLaunch {
        try await client.launchDesktop(id: id, endpoint: endpoint, width: 1920, height: 1080, fps: 60,
                                       bitrateKbps: 20_000)
    }

    private func respond(_ path: String, _ query: [String: String], secure: Bool) throws -> String? {
        requests.append((secure ? "TLS " : "") + path)
        if secure {
            guard query["uniqueid"] == clientID, query["uuid"]?.count == 32 else { throw FixtureError.request }
            if mode == .rejected { return "<root status_code=\"401\" status_message=\"private details\"/>" }
        }
        let fields: String
        switch (secure, path) {
        case (_, "/serverinfo"):
            if !secure, mode == .dropFirstLookup {
                mode = .normal
                throw FixtureError.dropConnection
            }
            let current = mode == .otherApp ? 32 : mode == .desktopRunning ? 9001 : 0
            let hostID = secure && mode == .changedID ? UUID() : id
            fields = """
            <uniqueid>\(hostID)</uniqueid><HttpsPort>\(https.port)</HttpsPort>
            <PairStatus>\(secure && mode != .stale ? 1 : 0)</PairStatus>
            <appversion>7.1.431.-1</appversion><GfeVersion>3.23.0.74</GfeVersion>
            <currentgame>\(current)</currentgame><state>SUNSHINE_SERVER_\(current == 0 ? "FREE" : "BUSY")</state>
            <ServerCodecModeSupport>\(secure ? 257 : 0)</ServerCodecModeSupport>
            """
        case (false, "/pair"):
            if mode == .holdPIN {
                pending.fulfill()
                return nil
            }
            fields = try handshake(query)
        case (false, "/unpair"): return "<root status_code=\"404\"/>"
        case (true, "/pair"):
            guard query["phrase"] == "pairchallenge" else { throw FixtureError.request }
            fields = "<paired>1</paired>"
        case (true, "/applist"):
            fields = """
            <App><AppTitle>Steam</AppTitle><ID>32</ID></App>
            <App><AppTitle>Desktop</AppTitle><ID>9001</ID></App>
            """
        case (true, "/launch"), (true, "/resume"):
            launches.append(query)
            if mode == .dropLaunchReply {
                mode = .desktopRunning
                throw FixtureError.dropConnection
            }
            let flag = path == "/launch" ? "gamesession" : "resume"
            fields = "<\(flag)>1</\(flag)><sessionUrl0>rtspenc://127.0.0.1:48111</sessionUrl0>"
        default: throw FixtureError.request
        }
        return "<?xml version=\"1.0\" encoding=\"utf-8\"?><root status_code=\"200\">\(fields)</root>"
    }

    private func handshake(_ query: [String: String]) throws -> String {
        guard query["devicename"] == "Daylight", query["updateState"] == "1",
              let id = query["uniqueid"], !id.isEmpty else { throw FixtureError.request }
        let paired = "<paired>1</paired>"
        if query["phrase"] == "getservercert" {
            clientID = id
            verified = false
            clientDER = try ClientCredentials.certificateDER(Data(hex: query["clientcert"]))
            let salt = try Data(hex: query["salt"])
            let digits = mode == .wrongPIN ? "wrong" : pin
            aesKey = Data(SHA256.hash(data: salt + Data(digits.utf8)).prefix(16))
            return paired + "<plaincert>\(server.certificate.hex)</plaincert>"
        }
        guard id == clientID else { throw FixtureError.request }
        if let input = query["clientchallenge"] {
            let bytes = try crypt(Data(hex: input), kCCDecrypt)
            // Self-signed RSA-2048 certificates end in the 256-byte signature.
            let signature = try ClientCredentials.certificateDER(server.certificate).suffix(256)
            let digest = SHA256.hash(data: bytes + signature + secret)
            let encrypted = try crypt(Data(digest) + challenge, kCCEncrypt)
            return paired + "<challengeresponse>\(encrypted.hex)</challengeresponse>"
        }
        if let input = query["serverchallengeresp"] {
            clientHash = try crypt(Data(hex: input), kCCDecrypt)
            var key: SecKey?
            guard try SecIdentityCopyPrivateKey(server.identity(), &key) == errSecSuccess,
                  let key, var signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                                                secret as CFData, nil) as Data?
            else { throw FixtureError.crypto }
            if mode == .invalidSignature { signature[0] ^= 1 }
            return paired + "<pairingsecret>\((secret + signature).hex)</pairingsecret>"
        }
        let signed = try Data(hex: query["clientpairingsecret"])
        let nonce = signed.prefix(16)
        guard let cert = SecCertificateCreateWithData(nil, clientDER as CFData),
              let publicKey = SecCertificateCopyKey(cert),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, nonce as CFData,
                                    signed.dropFirst(16) as CFData, nil),
              Data(SHA256.hash(data: challenge + clientDER.suffix(256) + nonce)) == clientHash
        else { throw FixtureError.crypto }
        verified = true
        return paired
    }

    private func crypt(_ bytes: Data, _ operation: Int) throws -> Data {
        var output = [UInt8](repeating: 0, count: bytes.count)
        var written = 0
        let status = aesKey.withUnsafeBytes { key in
            bytes.withUnsafeBytes { input in
                CCCrypt(CCOperation(operation), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                        key.baseAddress, key.count, nil, input.baseAddress, input.count,
                        &output, input.count, &written)
            }
        }
        guard status == kCCSuccess, written == bytes.count else { throw FixtureError.crypto }
        return Data(output)
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init(hex: String?) throws {
        guard let hex, hex.utf8.count % 2 == 0 else { throw FixtureError.request }
        self.init()
        var remaining = hex[...]
        while !remaining.isEmpty {
            guard let byte = UInt8(remaining.prefix(2), radix: 16) else { throw FixtureError.request }
            append(byte)
            remaining = remaining.dropFirst(2)
        }
    }
}

final class MemoryStore: PairingStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items = [UUID: Pairing]()
    func load(_ id: UUID) -> Pairing? { lock.withLock { items[id] } }
    func save(_ pairing: Pairing, for id: UUID) { lock.withLock { items[id] = pairing } }
    func remove(_ id: UUID) { lock.withLock { items[id] = nil } }
}
