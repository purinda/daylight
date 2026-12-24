import Darwin
import Foundation
import Network
import os
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

/// The internet between two devices, on loopback: a STUN server, and a router
/// in front of each device that asks it. As behind a home router, a device's
/// public port differs from its own, and nothing gets in from an address its
/// device has not sent to. `Scripts/test-direct.py` runs another STUN server.
final class LoopbackInternet: Sendable {
    enum Routers {
        /// Let in what their device asked for.
        case ordinary
        /// Let nothing in, as when a network blocks UDP between devices.
        case blocking
    }

    let stun: StunServer
    private let network: Network
    private let queue = DispatchQueue(label: "app.daylight.test.internet")

    init(_ routers: Routers = .ordinary) throws {
        let server = try LoopbackSocket()
        network = Network(server: server, routers: routers, queue: queue)
        stun = try .loopback(server.port)
        queue.sync { network.start() }
    }

    deinit { queue.sync { network.stop() } }

    /// Packets the routers kept out.
    var refused: Int { queue.sync { network.refused } }
    /// Devices that asked for their public address.
    var devices: Int { queue.sync { network.devices } }

    /// Used only on its queue.
    private final class Network: @unchecked Sendable {
        private final class Router {
            let device: UInt16
            let outside: LoopbackSocket
            /// Public ports its device has sent to.
            var contacts = Set<UInt16>()

            init(device: UInt16, outside: LoopbackSocket) {
                self.device = device
                self.outside = outside
            }
        }

        private let server: LoopbackSocket
        private let routers: Routers
        private let queue: DispatchQueue
        /// By each device's own port.
        private var homes = [UInt16: Router]()
        private(set) var refused = 0
        var devices: Int { homes.count }

        init(server: LoopbackSocket, routers: Routers, queue: DispatchQueue) {
            self.server = server
            self.routers = routers
            self.queue = queue
        }

        func start() {
            server.read(on: queue) { [weak self] in self?.answer($0, from: $1) }
        }

        func stop() {
            server.stop()
            homes.values.forEach { $0.outside.stop() }
        }

        private func answer(_ request: Data, from device: UInt16) {
            let start: [UInt8] = [0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42]
            guard request.count == 20, Array(request.prefix(8)) == start, let home = home(of: device) else { return }
            // XOR-MAPPED-ADDRESS for 127.0.0.1 and the device's public port.
            let port = home.outside.port ^ 0x2112
            let mapping: [UInt8] = [0, 0x20, 0, 8, 0, 1, UInt8(port >> 8), UInt8(truncatingIfNeeded: port),
                                    127 ^ 0x21, 0x12, 0xA4, 1 ^ 0x42]
            var answer = Data([1, 1, 0, 12] as [UInt8])
            answer.append(request.suffix(16))
            answer.append(contentsOf: mapping)
            server.send(answer, to: device)
        }

        private func home(of device: UInt16) -> Router? {
            if let home = homes[device] { return home }
            guard let outside = try? LoopbackSocket() else { return nil }
            let home = Router(device: device, outside: outside)
            homes[device] = home
            outside.read(on: queue) { [weak self, unowned home] in self?.carry($0, from: $1, to: home) }
            return home
        }

        /// A packet arrives from its sender's public port, never its own.
        private func carry(_ data: Data, from device: UInt16, to home: Router) {
            guard let sender = homes[device] else { return }
            sender.contacts.insert(home.outside.port)
            guard routers == .ordinary, home.contacts.contains(sender.outside.port) else {
                refused += 1
                return
            }
            sender.outside.send(data, to: home.device)
        }
    }
}

/// One UDP socket on loopback.
final class LoopbackSocket: Sendable {
    let port: UInt16
    private let descriptor: Int32
    private let reads: OSAllocatedUnfairLock<DispatchSourceRead?>

    init() throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw DirectError.network }
        var address = sockaddr_in(.loopback, port: 0)
        var length = socklen_t(address.sin_len)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        // Room for a burst of a desktop's packets.
        var room: Int32 = 4 << 20
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &room, socklen_t(MemoryLayout<Int32>.size))
        guard bound, fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0 else {
            close(descriptor)
            throw DirectError.network
        }
        self.descriptor = descriptor
        port = UInt16(bigEndian: address.sin_port)
        reads = OSAllocatedUnfairLock(uncheckedState: nil)
    }

    /// Until `stop`, hands each datagram and its sender's port to `receive`.
    func read(on queue: DispatchQueue, _ receive: @escaping (Data, UInt16) -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [descriptor] in
            while let (data, port) = Self.next(on: descriptor) { receive(data, port) }
        }
        source.setCancelHandler { [descriptor] in close(descriptor) }
        reads.withLockUnchecked { $0 = source }
        source.resume()
    }

    func stop() { reads.withLockUnchecked { $0?.cancel() } }

    func send(_ data: Data, to port: UInt16) {
        var target = sockaddr_in(.loopback, port: port)
        _ = data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func next(on descriptor: Int32) -> (Data, UInt16)? {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var sender = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &sender) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length)
            }
        }
        return count < 0 ? nil : (Data(buffer[..<count]), UInt16(bigEndian: sender.sin_port))
    }
}

/// Connects a paired device to its host over the internet, handing their
/// signed messages across in memory as the account directory does.
func meetOverInternet(_ run: HostRun, _ client: SunshineSessionClient, stun: StunServer,
                      timeout: Duration = .seconds(9)) async throws -> (host: DirectSession, client: DirectSession) {
    let (invitations, invite) = AsyncStream.makeStream(of: Data.self)
    let (acceptances, accept) = AsyncStream.makeStream(of: Data.self)
    async let incoming = { () async throws -> DirectSession in
        for await wire in invitations {
            let (peer, invitation) = try run.acceptInvitation(wire)
            return try await DirectSession.accept(invitation, on: run, peer: peer, stun: stun,
                                                  timeout: timeout) { accept.yield($0) }
        }
        throw CancellationError()
    }()
    async let outgoing = DirectSession.connect(to: run.id, using: client, stun: stun, timeout: timeout) {
        invite.yield($0)
        for await acceptance in acceptances { return acceptance }
        throw CancellationError()
    }
    return try await (incoming, outgoing)
}

extension StunServer {
    /// By default, a port where tests expect nobody to ask.
    static func loopback(_ port: UInt16 = 47_995) throws -> StunServer {
        try XCTUnwrap(configured(in: ["DAYLIGHT_STUN": "127.0.0.1:\(port)"]))
    }
}

#if DAYLIGHT_COORDINATOR_TESTS
/// The STUN server that `Scripts/test-direct.py` runs.
func testStun() throws -> StunServer {
    let port = ProcessInfo.processInfo.environment["DAYLIGHT_TEST_STUN_PORT"].flatMap(UInt16.init)
    return try .loopback(XCTUnwrap(port))
}
#endif
