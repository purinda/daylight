import Darwin
import Foundation
import Network
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

/// A paired device on the host's own network, written against the wire
/// format rather than the host's code. One UDP port asks and hears the
/// answer. The encrypted link then starts from that same port, though a
/// device may use another.
final class LocalDevice {
    private let descriptor: Int32
    let port: NWEndpoint.Port
    private var open = true

    init() throws {
        descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw DirectError.network }
        var address = sockaddr_in(.loopback, port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = descriptor
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)) else {
            Darwin.close(fd)
            throw DirectError.network
        }
        self.port = port
    }

    deinit { close() }

    func close() {
        guard open else { return }
        open = false
        Darwin.close(descriptor)
    }

    func send(_ data: Data, to port: UInt16) {
        var target = sockaddr_in(.loopback, port: port)
        let sent = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                data.withUnsafeBytes {
                    sendto(descriptor, $0.baseAddress, $0.count, 0, address, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        XCTAssertEqual(sent, data.count)
    }

    /// The next datagram, or nil if none arrives in time.
    func receive(within timeout: Duration) async throws -> Data? {
        let deadline = ContinuousClock.now + timeout
        var buffer = [UInt8](repeating: 0, count: 2048)
        while ContinuousClock.now < deadline {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            if count >= 0 { return Data(buffer.prefix(count)) }
            try await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    /// The port an answer names, if the paired host signed it for `wake`.
    static func port(in answer: Data, to wake: Data, as identity: DirectPeerIdentity) throws -> NWEndpoint.Port {
        let answer = Data(answer), wake = Data(wake)
        XCTAssertEqual(answer.count, 324)
        XCTAssertEqual(answer.prefix(4), Data("DLA1".utf8))
        let body = Data(answer[4..<68])
        try identity.verify(body, signature: Data(answer[68...]), for: .answer)
        // The host's ID and the nonce, exactly as they were asked.
        XCTAssertEqual(body.prefix(32), wake[36..<68])
        XCTAssertEqual(body[34...], Data(count: 30))
        return try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(body[32]) << 8 | UInt16(body[33])))
    }

    func open(_ port: NWEndpoint.Port, as identity: DirectPeerIdentity,
              timeout: Duration = .seconds(3)) async throws -> DirectTransport {
        close()
        return try await DirectTransport.open(
            host: false, local: .hostPort(host: .ipv4(.loopback), port: self.port),
            peer: .hostPort(host: .ipv4(.loopback), port: port), identity: identity.credentials,
            expectedPeerSHA256: identity.peerFingerprint, timeout: timeout)
    }
}
