import DaylightHosts
import Network
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

final class ControlListenerTests: LoopbackTestCase {
    func testRequestFragmentsAndSizeLimit() throws {
        let reader = ControlRequestBuffer()
        let request = Data("GET /pair?clientcert=0a&devicename=Daylight%20Mac HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
        for byte in request.dropLast() {
            XCTAssertNil(try reader.append(Data([byte])))
        }
        let result = try XCTUnwrap(reader.append(request.suffix(1)))
        XCTAssertEqual(result.path, "/pair")
        XCTAssertEqual(result.query, ["clientcert": "0a", "devicename": "Daylight Mac"])

        let incomplete = ControlRequestBuffer()
        XCTAssertThrowsError(try incomplete.append(Data(repeating: 65, count: incomplete.remaining)))
        let large = ControlRequestBuffer()
        XCTAssertThrowsError(try large.append(Data(repeating: 65, count: large.remaining + 1)))
    }

    func testRejectsAmbiguousTargetsBodiesAndDuplicateFields() {
        let base = "GET /pair HTTP/1.1\r\nHost: localhost\r\n"
        let complete = base + "\r\n"
        for invalid in [
            complete + "body", complete + complete, base + "HOST: other\r\n\r\n",
            base + "Content-Length: 1\r\n\r\n", base + "Transfer-Encoding: chunked\r\n\r\n",
            base + "Content-Length: 0\r\ncontent-length: 0\r\n\r\n",
            base + "Expect: 100-continue\r\n\r\n", base + " folded: a\r\n\r\n",
            "GET /serverinfo HTTP/1.1\r\n\r\n", "POST /launch HTTP/1.0\r\n\r\n",
            "GET /pair HTTP/1.1\r\nHost: a\nX: x\r\n\r\n",
            "GET /pair HTTP/1.0\r\nA:B\r\nC:\0\r\n\r\n"
        ] {
            XCTAssertThrowsError(try ControlRequestBuffer().append(Data(invalid.utf8)), invalid)
        }
        for target in ["/pair?id=a&id=b", "/pair?a=3&%61=4", "/pair?flag", "/pair?x=%00",
                       "/pair?x=%ZZ", "/pair?x=%0d%0a", "/pair?x=3&", "/pair#fragment",
                       "http://127.0.0.1/pair", "//pair", "/%70air", "/../pair"] {
            let invalid = complete.replacingOccurrences(of: "/pair", with: target)
            XCTAssertThrowsError(try ControlRequestBuffer().append(Data(invalid.utf8)), target)
        }
    }

    /// This port and local direct connections both authenticate with the
    /// pairing key. RSA key transport decrypts what any stranger sends, and
    /// a timing leak there could forge the key's signatures elsewhere, so
    /// the key may only ever sign.
    func testThePairingKeyNeverDecryptsATLSHandshake() async throws {
        let queue = DispatchQueue(label: "test.host.ciphers")
        func listener() throws -> ControlListener {
            try ControlListener(queue: queue, identity: ClientCredentials.generate().identity(),
                                verify: { _ in false }) { _, _, _ in throw CancellationError() }
        }
        let signing = try listener()
        defer { signing.stop() }
        let port = try await signing.start()
        let version = try await negotiatedVersion(port: port)
        XCTAssertEqual(version, .TLSv13)
        // The TLS 1.2 suites with forward secrecy that Moonlight clients may choose.
        for suite: UInt16 in [0xc02f, 0xc030, 0xcca8, 0xc013, 0xc014] {
            let answer = try await firstTLSRecord(offering: [suite], port: port)
            XCTAssertEqual(answer, 22, "No handshake for \(suite)")
        }
        // Every RSA key transport suite Apple's TLS defines, alone and
        // together. A listener takes only 16 connections at a time, and one
        // it turns away for that must not pass for a refused suite.
        let decrypting = try listener()
        defer { decrypting.stop() }
        let other = try await decrypting.start()
        let transport: [UInt16] = [0x000a, 0x002f, 0x0035, 0x003c, 0x003d, 0x009c, 0x009d]
        for suites in transport.map({ [$0] }) + [transport] {
            let answer = try await firstTLSRecord(offering: suites, port: other)
            XCTAssertEqual(answer, 21, "Expected an alert for \(suites)")
        }
    }

    /// What a current client that offers everything agrees with the server.
    private func negotiatedVersion(port: UInt16) async throws -> tls_protocol_version_t? {
        let options = NWProtocolTLS.Options(), queue = DispatchQueue(label: "test.host.ciphers.version")
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { $2(true) }, queue)
        let connection = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .init(tls: options))
        defer { connection.forceCancel() }
        return try await withCheckedThrowingContinuation { done in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.stateUpdateHandler = nil
                    let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
                    done.resume(returning: tls.map {
                        sec_protocol_metadata_get_negotiated_tls_protocol_version($0.securityProtocolMetadata)
                    })
                case .failed(let error), .waiting(let error):
                    connection.stateUpdateHandler = nil
                    done.resume(throwing: error)
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    /// The type of the server's first record: 22 for a handshake, 21 for an
    /// alert, or nil if it closes without one.
    private func firstTLSRecord(offering suites: [UInt16], port: UInt16) async throws -> UInt8? {
        func sized(_ body: [UInt8], _ bytes: Int) -> [UInt8] {
            (0..<bytes).reversed().map { UInt8(truncatingIfNeeded: body.count >> ($0 * 8)) } + body
        }
        let extensions: [UInt8] = [0, 0x0a, 0, 6, 0, 4, 0, 0x1d, 0, 0x17,  // X25519 and P-256
                                   0, 0x0b, 0, 2, 1, 0,                    // Uncompressed points
                                   0, 0x0d, 0, 6, 0, 4, 8, 4, 4, 1]        // RSA-PSS and PKCS #1, SHA-256
        let hello: [UInt8] = [3, 3] + [UInt8](repeating: 7, count: 32) + [0]
            + sized(suites.flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] }, 2) + [1, 0] + sized(extensions, 2)
        let record: [UInt8] = [22, 3, 1] + sized([1] + sized(hello, 3), 2)
        let connection = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp)
        defer { connection.forceCancel() }
        connection.start(queue: DispatchQueue(label: "test.host.ciphers.client"))
        connection.send(content: Data(record), completion: .idempotent)
        return try await withCheckedThrowingContinuation { done in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, error in
                if let error, data == nil, error != .posix(.ECONNRESET) { return done.resume(throwing: error) }
                done.resume(returning: data?.first)
            }
        }
    }

    func testPlainHTTPHasNoPeerAndRejectsStateChangingBody() async throws {
        let queue = DispatchQueue(label: "test.host.public")
        let listener = try ControlListener(queue: queue, identity: nil, verify: { _ in
            XCTFail("Plain HTTP cannot verify a client")
            return false
        }) { path, query, peer in
            dispatchPrecondition(condition: .onQueue(queue))
            XCTAssertEqual(path, "/serverinfo")
            XCTAssertEqual(query, [:])
            XCTAssertNil(peer.certificate)
            XCTAssertEqual(peer.source, .loopback)
            return .init("<root status_code=\"200\"><uniqueid>Studio</uniqueid><hostname>Büro</hostname></root>")
        }
        defer { listener.stop() }
        let endpoint = try await HostEndpoint(host: "127.0.0.1", port: Int(listener.start()))
        let info = try await SunshineClient().serverInfo(at: endpoint)
        XCTAssertEqual(info.name, "Büro")
        do {
            _ = try await SunshineHTTP(endpoint: endpoint, trust: nil).request(
                "/launch", query: "", post: Data([1]))
            XCTFail("Unexpected POST response")
        } catch { XCTAssertEqual(error as? SessionError, .invalidResponse) }
        listener.stop()
        listener.stop()
        do {
            _ = try await listener.start()
            XCTFail("A stopped listener cannot be restarted")
        } catch {}
    }

    func testConcurrentClientsReceiveOnlyTheirOwnCertificate() async throws {
        let server = try ClientCredentials.generate()
        let first = try ClientCredentials.generate()
        let second = try ClientCredentials.generate()
        let approved = try [first, second].map { try ClientCredentials.certificateDER($0.certificate) }
        let queue = DispatchQueue(label: "test.host.certificates")
        let listener = try ControlListener(queue: queue, identity: server.identity(), verify: {
            dispatchPrecondition(condition: .onQueue(queue))
            return approved.contains($0)
        }, pendingPIN: { _, _ in
            XCTFail("TLS requests must not open a PIN prompt")
            return nil
        }) { _, _, peer in
            dispatchPrecondition(condition: .onQueue(queue))
            XCTAssertEqual(peer.source, .loopback)
            guard let der = peer.certificate, let index = approved.firstIndex(of: der) else {
                XCTFail("Handler ran without a permitted peer")
                return .init("denied")
            }
            return .init(String(index))
        }
        defer { listener.stop() }
        let port = try await listener.start()
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(port))
        let pin = try ClientCredentials.certificateDER(server.certificate)
        func transport(_ credentials: ClientCredentials) throws -> SunshineHTTP {
            try SunshineHTTP(endpoint: endpoint, trust: .init(
                port: Int(port), identity: credentials.identity(), serverDER: pin))
        }
        let a = try transport(first), b = try transport(second)
        async let left = a.request("/serverinfo", query: "")
        async let right = b.request("/serverinfo", query: "")
        let results = try await [left, right]
        XCTAssertEqual(results, [Data("0".utf8), Data("1".utf8)])
        let protected = try await a.request("/pair", query: "phrase=getservercert")
        XCTAssertEqual(protected, Data("0".utf8))
        let unpaired = try transport(ClientCredentials.generate())
        do {
            _ = try await unpaired.request("/serverinfo", query: "")
            XCTFail("Unknown client was authenticated")
        } catch let error as SessionError {
            XCTAssertTrue([.tls, .connectionLost].contains(error))
        }
    }

    func testRevokedBetweenHandshakeAndRequest() async throws {
        let server = try ClientCredentials.generate()
        let client = try ClientCredentials.generate()
        let pin = try ClientCredentials.certificateDER(server.certificate)
        let approved = try ClientCredentials.certificateDER(client.certificate)
        let queue = DispatchQueue(label: "test.host.revocation")
        var checks = 0
        let listener = try ControlListener(queue: queue, identity: server.identity(), verify: { peer in
            // The first check allows the handshake. The grant then expires.
            checks += 1
            return checks == 1 && peer == approved
        }) { _, _, _ in
            XCTFail("Revoked peer reached the handler")
            return .init("")
        }
        defer { listener.stop() }
        let port = try await listener.start()
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(port))
        let transport = try SunshineHTTP(endpoint: endpoint, trust: .init(
            port: Int(port), identity: client.identity(), serverDER: pin))
        do {
            _ = try await transport.request("/applist", query: "")
            XCTFail("Revoked peer received a reply")
        } catch let error as SessionError {
            XCTAssertTrue([.tls, .connectionLost].contains(error))
        }
        XCTAssertEqual(queue.sync { checks }, 2)
    }

    func testStopBeforeReadyCompletesTheStartTask() async throws {
        let queue = DispatchQueue(label: "test.host.cancel")
        let listener = try ControlListener(queue: queue, identity: nil, verify: { _ in false }) { _, _, _ in
            XCTFail("Stopped listener dispatched a request")
            return .init("")
        }
        queue.suspend()
        let start = Task { try await listener.start() }
        await Task.yield()
        listener.stop()
        queue.resume()
        do {
            _ = try await start.value
            XCTFail("Listener started after cancellation")
        } catch {}
    }

    func testStopCancelsEachUnfinishedExchangeOnceOnTheOwnerQueue() async throws {
        let queue = DispatchQueue(label: "test.host.writes")
        let waiting = expectation(description: "PIN approval pending")
        let writing = expectation(description: "Two replies in progress")
        writing.expectedFulfillmentCount = 2
        let written = expectation(description: "Normal reply finished")
        let success = Data("/completed".utf8)
        let completions = OSAllocatedUnfairLock(initialState: [@Sendable (Bool) -> Void]())
        let cancelled = OSAllocatedUnfairLock(initialState: [String]())
        let network = HostNetwork(write: { connection, data, complete in
            if data.suffix(success.count) == success {
                return HostNetwork.write(connection, data) { delivered in
                    complete(delivered)
                    written.fulfill()
                }
            }
            completions.withLock { $0.append(complete) }
            writing.fulfill()
        })
        let listener = try ControlListener(queue: queue, network: network, identity: nil, verify: { _ in false },
                                           pendingPIN: { _, _ in
            .init(start: { _ in waiting.fulfill() }, cancel: {
                dispatchPrecondition(condition: .onQueue(queue))
                cancelled.withLock { $0.append("pin") }
            })
        }) { path, _, _ in
            .init(path, undelivered: {
                dispatchPrecondition(condition: .onQueue(queue))
                cancelled.withLock { $0.append(path) }
            })
        }
        defer { listener.stop() }
        let endpoint = try await HostEndpoint(host: "127.0.0.1", port: Int(listener.start()))
        let http = SunshineHTTP(endpoint: endpoint, trust: nil)
        async let approval = try? http.request("/pair", query: "phrase=getservercert")
        await fulfillment(of: [waiting], timeout: 2)
        async let first = try? http.request("/launch", query: "")
        async let second = try? http.request("/resume", query: "")
        await fulfillment(of: [writing], timeout: 2)
        let live = try await http.request("/completed", query: "")
        XCTAssertEqual(live, success)
        await fulfillment(of: [written], timeout: 2)
        listener.stop()
        listener.stop()
        queue.sync {
            for complete in completions.withLock({ $0 }) { complete(false) }
        }
        let results = await [approval, first, second]
        XCTAssertTrue(results.allSatisfy { $0 == nil })
        XCTAssertEqual(cancelled.withLock { $0.sorted() }, ["/launch", "/resume", "pin"])
    }

    func testOversizedResponseAbandonsReservationBeforeWriting() async throws {
        let queue = DispatchQueue(label: "test.host.oversized")
        let cancelled = expectation(description: "Failed to serialize reply")
        let listener = try ControlListener(queue: queue, identity: nil, verify: { _ in false }) { _, _, _ in
            .init(String(repeating: "a", count: 1_048_577), undelivered: {
                dispatchPrecondition(condition: .onQueue(queue))
                cancelled.fulfill()
            })
        }
        defer { listener.stop() }
        let endpoint = try await HostEndpoint(host: "127.0.0.1", port: Int(listener.start()))
        let body = try? await SunshineHTTP(endpoint: endpoint, trust: nil).request("/launch", query: "")
        XCTAssertNil(body)
        await fulfillment(of: [cancelled], timeout: 2)
    }

    func testDeferredPINWaitsBeyondReadDeadlineAndKeepsControlResponsive() async throws {
        let queue = DispatchQueue(label: "test.host.deferred")
        let waiting = expectation(description: "Waiting for operator")
        var reply: ((String) -> Void)?
        let listener = try ControlListener(queue: queue, identity: nil, verify: { _ in false },
                                           requestTimeout: .milliseconds(250), pendingPIN: { fields, source in
            dispatchPrecondition(condition: .onQueue(queue))
            XCTAssertEqual(source, .loopback)
            XCTAssertEqual(fields["phrase"], "getservercert")
            guard fields["uniqueid"] == "one" else { return nil }
            return .init(start: {
                reply = $0
                waiting.fulfill()
            }, cancel: { XCTFail("Cancelled a valid response") })
        }) { path, fields, _ in
            XCTAssertNil(fields["uniqueid"])
            return .init(path)
        }
        defer { listener.stop() }
        let endpoint = try await HostEndpoint(host: "127.0.0.1", port: Int(listener.start()))
        let http = SunshineHTTP(endpoint: endpoint, trust: nil)
        async let pairing = http.request("/pair", query: "phrase=getservercert&uniqueid=one", timeout: 4)
        await fulfillment(of: [waiting], timeout: 2)
        for (path, query) in [("/serverinfo", ""), ("/pair", "phrase=pairchallenge"),
                              ("/pair", "phrase=getservercert")] {
            let result = try await http.request(path, query: query)
            XCTAssertEqual(result, Data(path.utf8))
        }
        try await Task.sleep(for: .milliseconds(350))
        let body = #"<root status_code="200"><paired>1</paired></root>"#
        queue.sync {
            reply?(body)
            reply?("duplicate")
        }
        let result = try await pairing
        XCTAssertEqual(result, Data(body.utf8))
    }

    func testRawPeerResolvesPortConflictsBeforeSubmittingTheRequest() async throws {
        let queue = DispatchQueue(label: "test.host.raw-peer")
        let reserved = try ControlListener(queue: queue, identity: nil, verify: { _ in false }) { _, _, _ in
            XCTFail("Request went to the reserved port")
            return .init("")
        }
        defer { reserved.stop() }
        let occupied = try await reserved.start()
        let received = expectation(description: "Exactly one complete request")
        let listener = try ControlListener(queue: queue, identity: nil, verify: { _ in false }) { path, _, _ in
            XCTAssertEqual(path, "/serverinfo")
            received.fulfill()
            return .init("ok")
        }
        defer { listener.stop() }
        let port = try await listener.start()
        let destination = try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        let blocked = OccupiedSourcePort(occupied, always: true)
        do {
            let unexpected = try await openLoopbackPeer(port: destination, queue: queue, connector: blocked.connector)
            unexpected.cancel()
            XCTFail("Reused an occupied source port")
        } catch let error as NWError { XCTAssertEqual(error, .posix(.EADDRINUSE)) }
        XCTAssertEqual(blocked.attempts, 2)
        let temporary = OccupiedSourcePort(occupied)
        let peer = try await openLoopbackPeer(port: destination, queue: queue, connector: temporary.connector)
        defer { peer.cancel() }
        XCTAssertEqual(temporary.attempts, 2)
        peer.send(content: Data("GET /serverinfo HTTP/1.0\r\n\r\n".utf8), completion: .idempotent)
        await fulfillment(of: [received], timeout: 2)
    }

    func testDeferredPINCancelledOnDisconnectTrailingBytesStopAndOversize() async throws {
        enum End: CaseIterable { case disconnect, trailingData, stop, oversized }
        for reason in End.allCases {
            let queue = DispatchQueue(label: "test.host.deferredCancel")
            let waiting = expectation(description: "Waiting for operator")
            let cancelled = expectation(description: "Pending request cancelled exactly once")
            var reply: ((String) -> Void)?
            let listener = try ControlListener(queue: queue, identity: nil, verify: { _ in false },
                                               pendingPIN: { _, _ in
                .init(start: {
                    reply = $0
                    waiting.fulfill()
                }, cancel: {
                    dispatchPrecondition(condition: .onQueue(queue))
                    cancelled.fulfill()
                })
            }) { _, _, _ in
                XCTFail("Deferred request reached ordinary control handler")
                return .init("")
            }
            defer { listener.stop() }
            let port = try await listener.start()
            let client = try await openLoopbackPeer(port: XCTUnwrap(.init(rawValue: port)), queue: queue)
            defer { client.cancel() }
            let request = "GET /pair?phrase=getservercert HTTP/1.1\r\nHost: localhost\r\n\r\n"
            client.send(content: Data(request.utf8), completion: .idempotent)
            await fulfillment(of: [waiting], timeout: 2)
            switch reason {
            case .disconnect: client.forceCancel()
            case .trailingData: client.send(content: Data([1]), completion: .idempotent)
            case .stop: listener.stop()
            case .oversized: queue.sync { reply?(String(repeating: "a", count: 1024 * 1024 + 1)) }
            }
            await fulfillment(of: [cancelled], timeout: 2)
            queue.sync { reply?("late") }
            listener.stop()
            queue.sync {}
        }
    }

    func testIncompleteRequestClosesOnTimeoutAndShutdown() async throws {
        for stop in [false, true] {
            let queue = DispatchQueue(label: "test.host.deadline")
            let listener = try ControlListener(queue: queue, identity: nil, verify: { _ in false },
                                               requestTimeout: stop ? .seconds(10) : .milliseconds(150)) { _, _, _ in
                XCTFail("An incomplete request reached the handler")
                return .init("")
            }
            defer { listener.stop() }
            let port = try await listener.start()
            let client = try await openLoopbackPeer(port: XCTUnwrap(.init(rawValue: port)), queue: queue)
            defer { client.cancel() }
            let closed = expectation(description: "Incomplete request cancelled")
            let sent = expectation(description: "Sent part of the request")
            client.send(content: Data("GET /pair HTTP/1.1\r\n".utf8), completion: .contentProcessed { error in
                XCTAssertNil(error)
                sent.fulfill()
            })
            client.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, end, error in
                XCTAssertTrue(data?.isEmpty != false)
                XCTAssertTrue(end || error != nil)
                closed.fulfill()
            }
            await fulfillment(of: [sent], timeout: 2)
            if stop { listener.stop() }
            await fulfillment(of: [closed], timeout: 2)
        }
    }
}
