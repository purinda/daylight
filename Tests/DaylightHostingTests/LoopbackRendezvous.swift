import Darwin
import Foundation
@testable import DaylightHosting

/// Introduces two Macs on loopback as the rendezvous coordinator does. It
/// reports each socket's observed endpoint, then gives each side the other's
/// signed claim for the same pair. It verifies nothing, so only the two Macs'
/// own checks decide whether they meet. `Scripts/test-direct.py` runs the
/// real coordinator.
final class LoopbackRendezvous: Sendable {
    let endpoint: DirectEndpoint
    private let reads: DispatchSourceRead

    init() throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw DirectError.network }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(address.sin_len)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound, fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0,
              let endpoint = try? DirectEndpoint(.loopback, UInt16(bigEndian: address.sin_port)) else {
            close(descriptor)
            throw DirectError.network
        }
        self.endpoint = endpoint
        let queue = DispatchQueue(label: "app.daylight.test.rendezvous")
        let introductions = Introductions(descriptor: descriptor)
        reads = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        reads.setEventHandler { introductions.answerWaiting() }
        reads.setCancelHandler { close(descriptor) }
        reads.resume()
    }

    deinit { reads.cancel() }

    /// Used only on the read source's queue.
    private final class Introductions: @unchecked Sendable {
        private static let size = 408
        private let descriptor: Int32
        /// The newest claim from each side of each pair.
        private var claims = [Data: Data]()

        init(descriptor: Int32) {
            self.descriptor = descriptor
        }

        func answerWaiting() {
            var buffer = [UInt8](repeating: 0, count: Self.size + 1)
            while true {
                var sender = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutablePointer(to: &sender) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length)
                    }
                }
                guard count >= 0 else { return }
                guard let reply = answer(Data(buffer[..<count]), from: sender) else { continue }
                _ = reply.withUnsafeBytes { bytes in
                    withUnsafePointer(to: &sender) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0,
                                   socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }

        /// A probe learns the endpoint it was seen from. A registration waits
        /// until the other side of its pair has registered too.
        private func answer(_ query: Data, from sender: sockaddr_in) -> Data? {
            guard query.count == Self.size, query.prefix(4) == Data("DLR1".utf8) else { return nil }
            let role = query[5]
            let pair = Data(query[24..<56])
            var reply = Data(query.prefix(56))
            switch query[4] {
            case 1:
                reply[4] = 2
                reply.append(Data((0..<32).map { _ in UInt8.random(in: 1...255) }))
                withUnsafeBytes(of: sender.sin_addr.s_addr) { reply.append(contentsOf: $0) }
                withUnsafeBytes(of: sender.sin_port) { reply.append(contentsOf: $0) }
            case 3:
                claims[pair + [role]] = Data(query[88...])
                if let other = claims[pair + [role == 1 ? 2 : 1]] {
                    reply[4] = 4
                    reply.append(Data(count: 32))
                    reply.append(other)
                } else {
                    reply[4] = 5
                }
            default:
                return nil
            }
            reply.append(Data(count: Self.size - reply.count))
            return reply
        }
    }
}
