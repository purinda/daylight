import DaylightHosts
import CryptoKit
import Foundation

struct StreamEndpoints: Sendable {
    let audio, video, control: UInt16
    let audioPing, videoPing: String
    let connectData: UInt32

    var valid: Bool {
        audio > 0 && video > 0 && control > 0 &&
        [audioPing, videoPing].allSatisfy { ping in
            ping.utf8.count == 16 && ping.utf8.allSatisfy { (33...126).contains($0) }
        }
    }
}

/// The control queue installs a fresh handshake after each authenticated
/// launch. Empty TCP probes and obsolete connections cannot advance it.
final class RTSPListener: @unchecked Sendable {
    private final class Run {
        var current: (handshake: RTSPHandshake, source: HostSource, failed: () -> Void)?

        func fail(_ handshake: RTSPHandshake) {
            guard let current, current.handshake === handshake else { return }
            self.current = nil
            current.failed()
        }

        // A subsequent authenticated request supersedes an earlier write
        // error, including one for the original HTTP launch or resume.
        func deliveryFailure(for handshake: RTSPHandshake) -> () -> Void {
            let expected = handshake.nextSequence
            return { [weak self, weak handshake] in
                guard let handshake, handshake.nextSequence == expected else { return }
                self?.fail(handshake)
            }
        }
    }
    private let queue: DispatchQueue
    private let local: DaylightIPv4
    private let listener: HostRequestListener
    private let run = Run()

    init(queue: DispatchQueue, network: HostNetwork = .init()) throws {
        self.queue = queue
        local = network.route.local
        listener = try HostRequestListener(queue: queue, network: network, channel: .rtsp,
                                        maximumBytes: RTSPRecord.limit) { [weak run] source in
            guard let current = run?.current, current.source == source else { return nil }
            let handshake = current.handshake
            let record = RTSPRecord()
            return { [weak run, weak handshake] bytes, _ in
                guard let run, let handshake, run.current?.handshake === handshake else { throw CancellationError() }
                guard let frame = try record.append(bytes) else { return nil }
                let response: Data
                do { response = try handshake.respond(to: frame) }
                catch {
                    // Only authenticated requests consume a step. Untrusted
                    // records must never be able to evict the controller.
                    if handshake.finished { run.fail(handshake) }
                    throw error
                }
                if handshake.finished {
                    guard let current = run.current, current.handshake === handshake else { throw CancellationError() }
                    run.current = nil
                    return .immediate(response, undelivered: current.failed)
                }
                return .immediate(response, undelivered: run.deliveryFailure(for: handshake))
            }
        }
    }

    func start() async throws -> UInt16 { try await listener.start() }

    /// Return the failure handler for the HTTP response advertising this
    /// handshake. The overall PLAY deadline belongs to the runtime.
    func configure(launch: MediaLaunch, endpoints: StreamEndpoints, source: HostSource = .loopback,
                   hevc: HEVCOffer? = nil,
                   failed: @escaping () -> Void, play: @escaping (RTSPMediaParameters) -> Void) -> (() -> Void)? {
        dispatchPrecondition(condition: .onQueue(queue))
        reset()
        guard let port = listener.port,
              let handshake = RTSPHandshake(launch: launch, endpoints: endpoints, port: port, local: local,
                                            hevc: hevc, play: play) else {
            failed()
            return nil
        }
        run.current = (handshake, source, failed)
        return run.deliveryFailure(for: handshake)
    }

    func reset() {
        dispatchPrecondition(condition: .onQueue(queue))
        run.current = nil
        listener.resetConnections()
    }

    func stop() {
        listener.stop()
        queue.async { [run] in run.current = nil }
    }
}

enum RTSPFailure: Error { case framing, sequence, request, unsupported }

/// One encrypted record per TCP connection. Length and sequence are big
/// endian on the wire. Each direction has its own nonce domain.
final class RTSPRecord {
    private static let encrypted: UInt32 = 1 << 31
    private static let header = 24
    static let limit = header + 64 * 1024
    private var bytes = Data()

    func append(_ fragment: Data) throws -> Data? {
        guard fragment.count <= Self.limit - bytes.count else { throw RTSPFailure.framing }
        bytes.append(fragment)
        guard bytes.count >= 4 else { return nil }
        let size = try Self.size(bytes)
        guard bytes.count <= size else { throw RTSPFailure.framing }
        return bytes.count == size ? bytes : nil
    }

    private static func size(_ record: Data) throws -> Int {
        let field = record.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let length = Int(field & ~encrypted)
        guard field & encrypted != 0, (1...(limit - header)).contains(length) else {
            throw RTSPFailure.framing
        }
        return length + header
    }

    private static func nonce(sequence: UInt32, fromHost: Bool) throws -> AES.GCM.Nonce {
        var bytes = withUnsafeBytes(of: sequence.littleEndian) { Data($0) }
        bytes.append(Data(count: 6))
        bytes.append(contentsOf: (fromHost ? "HR" : "CR").utf8)
        return try AES.GCM.Nonce(data: bytes)
    }

    static func open(_ frame: Data, key: SymmetricKey, sequence: UInt32) throws -> Data {
        guard try size(frame) == frame.count else { throw RTSPFailure.framing }
        let number = frame.dropFirst(4).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard number == sequence else { throw RTSPFailure.sequence }
        let box = try AES.GCM.SealedBox(nonce: nonce(sequence: sequence, fromHost: false),
                                        ciphertext: frame.dropFirst(header), tag: frame.dropFirst(8).prefix(16))
        return try AES.GCM.open(box, using: key)
    }

    static func seal(_ bytes: Data, key: SymmetricKey, sequence: UInt32) throws -> Data {
        guard (1...(limit - header)).contains(bytes.count) else { throw RTSPFailure.framing }
        let box = try AES.GCM.seal(bytes, using: key, nonce: nonce(sequence: sequence, fromHost: true))
        var frame = withUnsafeBytes(of: (encrypted | UInt32(bytes.count)).bigEndian) { Data($0) }
        withUnsafeBytes(of: sequence.bigEndian) { frame.append(contentsOf: $0) }
        frame.append(box.tag)
        frame.append(box.ciphertext)
        return frame
    }
}
