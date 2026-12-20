import CryptoKit
import Darwin
import DaylightPairing
import Network
import XCTest
@testable import DaylightHosting

final class DirectTransportTests: XCTestCase {
    private struct Peers: Sendable {
        let host: ClientCredentials
        let client: ClientCredentials
        let left: NWEndpoint
        let right: NWEndpoint

        init() throws {
            host = try ClientCredentials.generate()
            client = try ClientCredentials.generate()
            // Reserve both ports before releasing either, just as the successful
            // UDP rendezvous hands off the two local endpoints to QUIC.
            let first = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard first >= 0 else { throw DirectError.network }
            defer { close(first) }
            let second = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard second >= 0 else { throw DirectError.network }
            defer { close(second) }
            left = try Self.reserve(first)
            right = try Self.reserve(second)
        }

        private static func reserve(_ descriptor: Int32) throws -> NWEndpoint {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            var length = socklen_t(address.sin_len)
            let bound = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
                }
            }
            guard bound, let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)),
                  port != .any else { throw DirectError.network }
            return .hostPort(host: .ipv4(.loopback), port: port)
        }

        func open(hosting: Bool, mismatch: Bool = false, timeout: Duration = .seconds(3)) async throws -> DirectTransport {
            let local = hosting ? host : client
            let remote = hosting ? client : host
            let der = try ClientCredentials.certificateDER((mismatch ? local : remote).certificate)
            return try await DirectTransport.open(
                host: hosting, local: hosting ? left : right, peer: hosting ? right : left,
                identity: local.identity(), expectedPeerSHA256: Data(SHA256.hash(data: der)), timeout: timeout
            )
        }
    }

    func testControlAndDatagramsShareOneAuthenticatedPathInBothDirections() async throws {
        let peers = try Peers()
        async let incoming = peers.open(hosting: true)
        try await Task.sleep(for: .milliseconds(100))
        async let outgoing = peers.open(hosting: false)
        let (host, client) = try await (incoming, outgoing)
        defer { host.stop(); client.stop() }

        for (from, to) in [(host, client), (client, host)] {
            let packet = Data(repeating: 19, count: DirectTransport.maximumDatagramSize)
            let control = Data(repeating: 41, count: 32768)
            let exchange = expectation(description: "Separate reliable and unreliable payloads")
            exchange.expectedFulfillmentCount = 4
            to.receiveDatagram { data, error in
                XCTAssertNil(error)
                XCTAssertEqual(data, packet)
                exchange.fulfill()
            }
            to.connection.receive(minimumIncompleteLength: control.count, maximumLength: control.count) {
                data, _, end, error in
                XCTAssertNil(error)
                XCTAssertFalse(end)
                XCTAssertEqual(data, control)
                exchange.fulfill()
            }
            from.sendDatagram(packet) { error in
                XCTAssertNil(error)
                exchange.fulfill()
            }
            from.connection.send(content: control, completion: .contentProcessed { error in
                XCTAssertNil(error)
                exchange.fulfill()
            })
            await fulfillment(of: [exchange], timeout: 3)
        }

        let rejected = expectation(description: "Size and cancellation enforced")
        rejected.expectedFulfillmentCount = 4
        for count in [0, DirectTransport.maximumDatagramSize + 1] {
            host.sendDatagram(Data(count: count)) { error in
                XCTAssertEqual(error, .posix(.EMSGSIZE))
                rejected.fulfill()
            }
        }
        host.receiveDatagram { data, error in
            XCTAssertNil(data)
            XCTAssertNotNil(error)
            rejected.fulfill()
        }
        host.stop()
        host.stop()
        host.sendDatagram(Data([1])) { error in
            XCTAssertEqual(error, .posix(.ECANCELED))
            rejected.fulfill()
        }
        await fulfillment(of: [rejected], timeout: 2)
    }

    func testWrongPinAtEitherEndCannotOpenEitherChannel() async throws {
        for wrongHost in [true, false] {
            let peers = try Peers()
            let incoming = Task { try await peers.open(hosting: true, mismatch: wrongHost, timeout: .seconds(2)) }
            try await Task.sleep(for: .milliseconds(100))
            let outgoing = Task { try await peers.open(hosting: false, mismatch: !wrongHost, timeout: .seconds(2)) }
            var timedOut = 0
            for attempt in [incoming, outgoing] {
                do {
                    let unexpected = try await attempt.value
                    unexpected.stop()
                    XCTFail("Transport opened despite a certificate mismatch")
                } catch DirectTransport.Failure.timeout {
                    timedOut += 1
                } catch is NWError {
                    // Network.framework tears down the group on TLS rejection.
                } catch DirectTransport.Failure.authentication {}
            }
            XCTAssertLessThan(timedOut, 2)
        }
    }

    func testOpeningIsCancellableAndTimesOutWithoutAPeer() async throws {
        let peers = try Peers()
        let pending = Task { try await peers.open(hosting: true) }
        try await Task.sleep(for: .milliseconds(50))
        pending.cancel()
        do {
            _ = try await pending.value
            XCTFail("Cancelled host opened")
        } catch is CancellationError {}
        do {
            _ = try await peers.open(hosting: false, timeout: .zero)
            XCTFail("Expired attempt opened")
        } catch DirectTransport.Failure.timeout {}
    }
}
