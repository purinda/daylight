import Darwin
import Foundation
import Network
import os
@testable import DaylightHosting

/// A UDP path between two loopback endpoints that can lose packets or fall
/// silent, as a congested or failing network does. QUIC authenticates and
/// encrypts end to end, so the path only ever sees opaque packets.
final class DirectLossyPath: @unchecked Sendable {
    struct Counters: Equatable {
        var forwarded = 0
        var dropped = 0
    }

    /// Where the client sends.
    let front: NWEndpoint
    /// Where the host hears the client from.
    let back: NWEndpoint

    private struct State {
        var loss = 0.0
        var silent = false
        var random = SplitMix(seed: 0x6c6f_7373)
        var client: sockaddr_in?
        var counters = Counters()
    }

    private let frontSocket: Int32
    private let backSocket: Int32
    private let host: sockaddr_in
    private let queue = DispatchQueue(label: "app.daylight.test.lossy-path", qos: .userInteractive)
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: 65_536, alignment: 16)
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var sources = [DispatchSourceRead]()

    /// The fraction of packets lost in each direction, independently.
    var loss: Double {
        get { state.withLock { $0.loss } }
        set { state.withLock { $0.loss = newValue } }
    }

    /// Lose every packet in both directions.
    var silent: Bool {
        get { state.withLock { $0.silent } }
        set { state.withLock { $0.silent = newValue } }
    }

    var counters: Counters { state.withLock { $0.counters } }

    init(to host: NWEndpoint) throws {
        guard case .hostPort(.ipv4(let address), let port) = host else { throw DirectError.invalidAddress }
        var destination = sockaddr_in()
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_port = port.rawValue.bigEndian
        address.rawValue.withUnsafeBytes { destination.sin_addr.s_addr = $0.load(as: UInt32.self) }
        self.host = destination
        let (frontSocket, front) = try Self.bind()
        let (backSocket, back): (Int32, NWEndpoint)
        do { (backSocket, back) = try Self.bind() } catch {
            close(frontSocket)
            throw error
        }
        self.frontSocket = frontSocket
        self.backSocket = backSocket
        self.front = front
        self.back = back
        sources = [frontSocket, backSocket].map { descriptor in
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler { [weak self] in self?.drain(descriptor) }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            return source
        }
    }

    /// A drain holds the path, so none runs once this begins. Cancelling
    /// closes both sockets on the path's queue.
    deinit {
        sources.forEach { $0.cancel() }
        buffer.deallocate()
    }

    private static func bind() throws -> (Int32, NWEndpoint) {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw DirectError.network }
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
        guard bound, fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0,
              let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)) else {
            close(descriptor)
            throw DirectError.network
        }
        return (descriptor, .hostPort(host: .ipv4(.loopback), port: port))
    }

    /// Forward everything queued on one socket, losing what the path loses.
    private func drain(_ descriptor: Int32) {
        while true {
            var sender = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(descriptor, buffer, 65_536, 0, $0, &length)
                }
            }
            guard count > 0 else { return }
            let fromClient = descriptor == frontSocket
            let origin = sender
            let destination: sockaddr_in? = state.withLock { state in
                if fromClient { state.client = origin }
                let lost = state.silent || (state.loss > 0 && state.random.next() < state.loss)
                if lost { state.counters.dropped += 1 } else { state.counters.forwarded += 1 }
                return lost ? nil : (fromClient ? host : state.client)
            }
            guard var destination else { continue }
            _ = withUnsafeMutablePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fromClient ? backSocket : frontSocket, buffer, count, 0, $0,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}
