import DaylightHosts
import Network
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

final class ControlListenerTests: XCTestCase {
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

    func testPlainHTTPHasNoPeerAndRejectsStateChangingBody() async throws {
        let queue = DispatchQueue(label: "test.host.public")
        let listener = try ControlListener(queue: queue, identity: nil, verify: { _ in
            XCTFail("Plain HTTP cannot verify a client")
            return false
        }) { path, query, peer in
            dispatchPrecondition(condition: .onQueue(queue))
            XCTAssertEqual(path, "/serverinfo")
            XCTAssertEqual(query, [:])
            XCTAssertNil(peer)
            return "<root status_code=\"200\"><uniqueid>Studio</uniqueid><hostname>Büro</hostname></root>"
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
        }) { _, _, peer in
            dispatchPrecondition(condition: .onQueue(queue))
            guard let peer, let index = approved.firstIndex(of: peer) else {
                XCTFail("Handler ran without a permitted peer")
                return "denied"
            }
            return String(index)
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
            return ""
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
            return ""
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

    func testIncompleteRequestClosesOnTimeoutAndShutdown() async throws {
        for stop in [false, true] {
            let queue = DispatchQueue(label: "test.host.deadline")
            let listener = try ControlListener(queue: queue, identity: nil, verify: { _ in false },
                                               requestTimeout: stop ? .seconds(10) : .milliseconds(150)) { _, _, _ in
                XCTFail("An incomplete request reached the handler")
                return ""
            }
            defer { listener.stop() }
            let port = try await listener.start()
            let client = NWConnection(host: .ipv4(.loopback), port: try XCTUnwrap(.init(rawValue: port)), using: .tcp)
            defer { client.cancel() }
            let closed = expectation(description: "Incomplete request cancelled")
            let sent = expectation(description: "Sent part of the request")
            client.start(queue: queue)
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
