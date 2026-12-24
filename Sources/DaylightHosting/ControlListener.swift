import Foundation
import Network
import Security

/// One selected port for GameStream control. Create a new listener
/// for each start. TLS verification and request handling share a serial queue.
final class ControlListener: @unchecked Sendable {
    struct Peer {
        let source: HostSource
        let certificate: Data?
    }
    typealias Handler = (String, [String: String], Peer) throws -> Response
    struct Response {
        let body: String
        let undelivered: (() -> Void)?

        init(_ body: String, undelivered: (() -> Void)? = nil) {
            self.body = body
            self.undelivered = undelivered
        }
    }
    struct Pending {
        let start: (@escaping (String) -> Void) -> Void
        let cancel: () -> Void
    }

    private enum Failure: Error { case identity, oversized }
    /// TLS 1.3, and the TLS 1.2 suites in which the pairing key only signs.
    /// Left out is RSA key transport, on by default, in which that key would
    /// decrypt what any stranger sends. The key's signatures also open
    /// direct connections, so no port may offer a way to forge them.
    private static let suites: [tls_ciphersuite_t] = [
        .AES_128_GCM_SHA256, .AES_256_GCM_SHA384, .CHACHA20_POLY1305_SHA256,
        .ECDHE_RSA_WITH_AES_128_GCM_SHA256, .ECDHE_RSA_WITH_AES_256_GCM_SHA384,
        .ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256,
        .ECDHE_RSA_WITH_AES_128_CBC_SHA, .ECDHE_RSA_WITH_AES_256_CBC_SHA
    ]
    private let listener: HostRequestListener

    init(queue: DispatchQueue, network: HostNetwork = .init(), identity: SecIdentity?, verify: @escaping (Data) -> Bool,
         requestTimeout: DispatchTimeInterval = .seconds(5),
         pendingPIN: (([String: String], HostSource) -> Pending?)? = nil,
         pendingShare: ((Data, [String: String], HostSource) -> Pending?)? = nil, handle: @escaping Handler) throws {
        let secure = identity != nil
        var tls: NWProtocolTLS.Options?
        if let identity {
            guard let local = sec_identity_create(identity) else { throw Failure.identity }
            let options = NWProtocolTLS.Options()
            let security = options.securityProtocolOptions
            sec_protocol_options_set_local_identity(security, local)
            sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
            Self.suites.forEach { sec_protocol_options_append_tls_ciphersuite(security, $0) }
            sec_protocol_options_set_tls_resumption_enabled(security, false)
            sec_protocol_options_set_tls_tickets_enabled(security, false)
            sec_protocol_options_set_peer_authentication_required(security, true)
            sec_protocol_options_set_verify_block(security, { _, peer, accept in
                let trust = sec_trust_copy_ref(peer).takeRetainedValue()
                SecTrustSetNetworkFetchAllowed(trust, false)
                let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
                guard let leaf = chain?.first else { return accept(false) }
                accept(verify(SecCertificateCopyData(leaf) as Data))
            }, queue)
            tls = options
        }

        listener = try HostRequestListener(queue: queue, network: network, channel: secure ? .https : .http,
                                        tls: tls, maximumBytes: ControlRequestBuffer.limit,
                                        requestTimeout: requestTimeout) { source in
            let buffer = ControlRequestBuffer()
            return { data, connection in
                do {
                    guard let request = try buffer.append(data) else { return nil }
                    if !secure, request.path == "/pair", request.query["phrase"] == "getservercert",
                       let pending = pendingPIN?(request.query, source) {
                        return Self.deferred(pending)
                    }
                    var peer: Data?
                    if secure {
                        guard let der = Self.peerCertificate(connection), verify(der) else {
                            throw Failure.identity
                        }
                        peer = der
                        if request.path == "/daylight-share",
                           let pending = pendingShare?(der, request.query, source) {
                            return Self.deferred(pending)
                        }
                    }
                    let response = try handle(request.path, request.query, Peer(source: source, certificate: peer))
                    do {
                        return .immediate(try Self.reply(response.body), undelivered: response.undelivered)
                    } catch {
                        response.undelivered?()
                        throw error
                    }
                } catch let error as Failure {
                    throw error
                } catch {
                    return .immediate(Self.response(status: "400 Bad Request", body: ""))
                }
            }
        }
    }

    func start() async throws -> UInt16 { try await listener.start() }
    func stop() { listener.stop() }

    private static func deferred(_ pending: Pending) -> HostRequestListener.Reply {
        .deferred(start: { complete in
            pending.start { body in complete(try? Self.reply(body)) }
        }, cancel: pending.cancel)
    }

    private static func reply(_ body: String) throws -> Data {
        guard body.utf8.count <= 1024 * 1024 else { throw Failure.oversized }
        return response(status: "200 OK", body: body)
    }

    // Multiple handshakes can overlap. Read this connection's own TLS peer
    // and recheck authorisation in case it was revoked after the handshake.
    private static func peerCertificate(_ connection: NWConnection) -> Data? {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition)
            as? NWProtocolTLS.Metadata else { return nil }
        var leaf: Data?
        let found = sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) {
            if leaf == nil { leaf = SecCertificateCopyData(sec_certificate_copy_ref($0).takeRetainedValue()) as Data }
        }
        return found ? leaf : nil
    }

    private static func response(status: String, body: String) -> Data {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/xml; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Data((header + body).utf8)
    }
}

/// One bodyless GET per connection. Reject ambiguous request targets, repeated
/// keys and unsupported framing before a state-changing handler can see them.
final class ControlRequestBuffer {
    private enum Failure: Error { case malformed }
    private static let delimiter = Data("\r\n\r\n".utf8)
    private var bytes = Data()
    static let limit = 16 * 1024
    var remaining: Int { Self.limit - bytes.count }

    func append(_ data: Data) throws -> (path: String, query: [String: String])? {
        guard data.count <= remaining else { throw Failure.malformed }
        let start = max(0, bytes.count - 3)
        bytes.append(data)
        guard let delimiter = bytes.range(of: Self.delimiter, in: start..<bytes.count) else {
            guard remaining > 0 else { throw Failure.malformed }
            return nil
        }
        guard delimiter.upperBound == bytes.endIndex,
              let headers = String(data: bytes[..<delimiter.lowerBound], encoding: .ascii)
        else { throw Failure.malformed }
        let lines = headers.components(separatedBy: "\r\n")
        guard lines.count <= 65, lines.allSatisfy({ $0.utf8.allSatisfy { (32...126).contains($0) } })
        else { throw Failure.malformed }
        let request = lines[0].components(separatedBy: " ")
        guard request.count == 3, request[0] == "GET", ["HTTP/1.1", "HTTP/1.0"].contains(request[2])
        else { throw Failure.malformed }
        var names = Set<String>()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw Failure.malformed }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
                  names.insert(name).inserted else { throw Failure.malformed }
            switch name {
            case "host" where value.isEmpty || value.contains(" "): throw Failure.malformed
            case "content-length" where value != "0": throw Failure.malformed
            case "transfer-encoding", "upgrade", "expect", "content-encoding": throw Failure.malformed
            default: break
            }
        }
        guard request[2] == "HTTP/1.0" || names.contains("host") else { throw Failure.malformed }

        let target = request[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard let path = target.first, path.hasPrefix("/"), path.count > 1,
              path.dropFirst().allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              !request[1].contains("#") else { throw Failure.malformed }
        var query: [String: String] = [:]
        if target.count == 2 {
            for item in target[1].split(separator: "&", omittingEmptySubsequences: false) {
                let fields = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard fields.count == 2, query.count < 64,
                      let name = fields[0].removingPercentEncoding, !name.isEmpty,
                      name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
                      let value = fields[1].removingPercentEncoding,
                      value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                      query.updateValue(value, forKey: name) == nil else { throw Failure.malformed }
            }
        }
        return (String(path), query)
    }
}
