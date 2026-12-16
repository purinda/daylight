import Foundation
import Network
import Security
import XCTest

/// Test-only HTTP server bound exclusively to an ephemeral IPv4 loopback port.
final class LoopbackServer {
    typealias Handler = (String, [String: String]) throws -> String?
    private let listener: NWListener
    private let queue: DispatchQueue
    private let handle: Handler
    private var pending: [NWConnection] = []

    var port: Int { Int(listener.port!.rawValue) }

    init(queue: DispatchQueue, identity: SecIdentity? = nil,
         maxTLS: tls_protocol_version_t = .TLSv13,
         verify: ((Data) -> Bool)? = nil, handle: @escaping Handler) throws {
        self.queue = queue
        self.handle = handle
        var tls: NWProtocolTLS.Options?
        if let identity {
            let options = NWProtocolTLS.Options()
            let security = options.securityProtocolOptions
            sec_protocol_options_set_max_tls_protocol_version(security, maxTLS)
            sec_protocol_options_set_local_identity(security, try XCTUnwrap(sec_identity_create(identity)))
            sec_protocol_options_set_peer_authentication_required(security, true)
            sec_protocol_options_set_verify_block(security, { _, peer, accept in
                let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(peer).takeRetainedValue()) as? [SecCertificate]
                guard let client = chain?.first else { return accept(false) }
                accept(verify?(SecCertificateCopyData(client) as Data) == true)
            }, queue)
            tls = options
        }
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = {
            switch $0 {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: queue)
            self?.read(connection, bytes: Data())
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, listener.port != nil else { throw FixtureError.server }
    }

    deinit {
        listener.cancel()
        for connection in pending { connection.cancel() }
    }

    private func read(_ connection: NWConnection, bytes: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, end, error in
            guard let self, let data, error == nil else { return connection.cancel() }
            let content = bytes + data
            if content.range(of: Data("\r\n\r\n".utf8)) == nil {
                guard !end, content.count < 32768 else { return connection.cancel() }
                return self.read(connection, bytes: content)
            }
            do {
                let request = String(decoding: content, as: UTF8.self).split(separator: " ", maxSplits: 2)
                guard request.count == 3, request[0] == "GET",
                      let parts = URLComponents(string: String(request[1])) else { throw FixtureError.request }
                var query = [String: String]()
                for item in parts.queryItems ?? [] {
                    guard query[item.name] == nil else { throw FixtureError.request }
                    query[item.name] = item.value
                }
                guard let reply = try self.handle(parts.path, query) else {
                    self.pending.append(connection)
                    return
                }
                let header = "HTTP/1.1 200 OK\r\nContent-Length: \(reply.utf8.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data((header + reply).utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } catch FixtureError.dropConnection {
                // Simulate a peer disappearing before returning an HTTP response.
                connection.cancel()
            } catch {
                XCTFail("Unexpected loopback request")
                connection.cancel()
            }
        }
    }
}

enum FixtureError: Error { case server, request, crypto, dropConnection }
