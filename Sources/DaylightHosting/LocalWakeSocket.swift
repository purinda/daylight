import Darwin
import Foundation
import Network

/// The UDP port where paired devices on the host's own network ask for a
/// direct connection. It listens only on the selected interface and address,
/// drops anything that isn't shaped like a request, and holds a bounded
/// number of them. It decides nothing about who may connect.
final class LocalWakeSocket: Sendable {
    struct Arrival: Sendable {
        let request: DirectWakeRequest
        let wire: Data
        let source: HostSource
        /// Where the answer goes, and where the device will connect from.
        let endpoint: NWEndpoint
    }

    /// Devices repeat a request until it is answered, so a full queue costs a
    /// real one only a moment.
    private static let waiting = 32

    let port: UInt16
    let arrivals: AsyncStream<Arrival>
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "app.daylight.direct.wake")
    private let reader: DispatchSourceRead
    private let closed = DispatchGroup()
    private let arrived: AsyncStream<Arrival>.Continuation

    /// Throws `NWError.posix(.EADDRINUSE)` if another program has the port.
    /// - Parameter port: 0 lets the system choose one, for loopback tests.
    init(binding: HostRoute.Binding, port wanted: UInt16) throws {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw Self.failure() }
        var index = binding.index
        var bound = sockaddr_in(binding.local.address, port: wanted)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0
            && fcntl(fd, F_SETFL, O_NONBLOCK) == 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
            && withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
                }
            }
        guard ready else {
            let error = Self.failure()
            Darwin.close(fd)
            throw error
        }
        descriptor = fd
        port = UInt16(bigEndian: bound.sin_port)
        (arrivals, arrived) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(Self.waiting))
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        closed.enter()
        reader.setEventHandler { [arrived] in
            // Bound each turn, even under continuous input.
            for _ in 0..<Self.waiting {
                guard let (wire, endpoint) = Self.receive(fd) else { return }
                guard let source = binding.source(of: endpoint),
                      let request = try? DirectWakeRequest(wire: wire) else { continue }
                arrived.yield(Arrival(request: request, wire: wire, source: source, endpoint: endpoint))
            }
        }
        reader.setCancelHandler { [closed] in
            Darwin.close(fd)
            closed.leave()
        }
        reader.activate()
    }

    deinit { stop() }

    /// The port is free again when this returns, so hosting can restart at
    /// once. The socket's own queue never waits for anything.
    func stop() {
        arrived.finish()
        reader.cancel()
        closed.wait()
    }

    /// Best effort. A device that misses the answer repeats its request.
    func send(_ data: Data, to endpoint: NWEndpoint) {
        guard case .hostPort(.ipv4(let address), let port) = endpoint else { return }
        var target = sockaddr_in(address, port: port.rawValue)
        // A stopped socket's descriptor could already belong to something else.
        queue.sync {
            guard !reader.isCancelled else { return }
            _ = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    data.withUnsafeBytes {
                        Darwin.sendto(descriptor, $0.baseAddress, $0.count, 0, address,
                                      socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    private static func receive(_ fd: Int32) -> (Data, NWEndpoint)? {
        var source = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        // The extra byte keeps an oversized datagram from passing for a request.
        var data = Data(count: DirectWakeRequest.size + 1)
        let received = withUnsafeMutablePointer(to: &source) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                data.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, 0, address, &length) }
            }
        }
        guard received >= 0 else { return nil }
        data.count = received
        guard let address = IPv4Address(withUnsafeBytes(of: source.sin_addr.s_addr) { Data($0) }),
              let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: source.sin_port)) else { return nil }
        return (data, .hostPort(host: .ipv4(address), port: port))
    }

    private static func failure() -> NWError { .posix(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
