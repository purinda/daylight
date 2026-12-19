import CryptoKit
import DaylightPairing
import Foundation

/// Confined to the host control queue. Only a controller that has completed
/// the encrypted stream startup can request an additional TLS connection.
final class SharingGate {
    private struct Ticket {
        let token: Data
        let deadline: ContinuousClock.Instant
    }

    private let queue: DispatchQueue
    private let now: HostRuntime.Clock
    private let host: OpaquePointer
    private var grants: SharingPermissions = []
    private var listener: SharingListener?
    private var port: UInt16?
    private var owner: Data?
    private var ticket: Ticket?
    private(set) var session: SharingSession?

    init(queue: DispatchQueue, network: HostNetwork, host: OpaquePointer, pairing: HostPairing,
         now: @escaping HostRuntime.Clock) throws {
        self.now = now
        self.queue = queue
        self.host = host
        listener = try SharingListener(queue: queue, network: network, identity: pairing.identity, verify: { [weak self] der in
            self?.owner == der && pairing.isTrusted(der)
        }, accept: { [weak self] der, pipe in
            guard let self else { return pipe.stop() }
            self.accept(der, pipe: pipe)
        })
    }

    func start() async throws {
        guard let listener else { throw SharingFailure.denied }
        let bound = try await listener.start()
        queue.sync { port = bound }
    }

    func activate(owner: Data, grants: SharingPermissions) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !grants.isEmpty else { return }
        self.grants = grants
        self.owner = owner
    }

    func issue(for der: Data, version: String?) -> String {
        dispatchPrecondition(condition: .onQueue(queue))
        guard owner == der, version == "1", let port, session == nil else {
            return #"<root status_code="401"/>"#
        }
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        ticket = Ticket(token: token, deadline: now().advanced(by: .seconds(10)))
        return "<root status_code=\"200\"><version>1</version><port>\(port)</port>"
            + "<binding>\(token.base64EncodedString())</binding></root>"
    }

    private func accept(_ der: Data, pipe: SharingPipe) {
        guard der == owner, ticket != nil, session == nil else { return pipe.stop() }
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak pipe] in
            if let pipe, self?.session?.pipe !== pipe { pipe.stop() }
        }
        pipe.receive { [weak self, weak pipe] hello in
            guard let pipe else { return }
            guard let self, self.owner == der, self.session == nil, let ticket = self.ticket,
                  self.now() < ticket.deadline, let hello, hello.count == 34,
                  hello.first == 1, let remote = hello.dropFirst().first,
                  ticket.token.withUnsafeBytes({ expected in
                      hello.suffix(32).withUnsafeBytes { timingsafe_bcmp(expected.baseAddress!, $0.baseAddress!, 32) == 0 }
                  }) else { return pipe.stop() }
            self.ticket = nil
            do {
                let engine = try SharingProtocol(host: self.host, fingerprint: Array(SHA256.hash(data: der)),
                                                 local: self.grants, remote: remote)
                let session = SharingSession(queue: self.queue, pipe: pipe, engine: engine)
                self.session = session
                pipe.send(Data([1, self.grants.rawValue])) { [weak session] ok in
                    if ok { session?.listen() } else { session?.close() }
                }
            } catch { pipe.stop() }
        }
    }

    func invalidate() {
        owner = nil
        grants = []
        ticket = nil
        session?.close()
        session = nil
    }

    func stop() {
        invalidate()
        listener?.stop()
    }
}

extension SharingSession {
    /// Complete the authenticated extension handshake before any user data.
    static func connect(_ invitation: SharingInvitation, grants: SharingPermissions) async throws -> SharingSession {
        guard !grants.isEmpty else { throw SharingFailure.denied }
        let queue = DispatchQueue(label: "app.daylight.sharing.client", qos: .userInitiated)
        let pipe = try await SharingPipe.connect(queue: queue, address: invitation.address, port: invitation.port,
                                                 identity: invitation.identity, serverDER: invitation.serverDER)
        let timeout = DispatchWorkItem { [weak pipe] in pipe?.stop() }
        queue.asyncAfter(deadline: .now() + 5, execute: timeout)
        defer { timeout.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { completion in
                    pipe.send(Data([1, grants.rawValue]) + invitation.binding) { ok in
                        guard ok else { return completion.resume(throwing: SharingFailure.unavailable) }
                        pipe.receive { frame in
                            do {
                                guard let frame, frame.count == 2, frame.first == 1, let remote = frame.last
                                else { throw SharingFailure.denied }
                                let engine = try SharingProtocol(local: grants, remote: remote)
                                let session = SharingSession(queue: queue, pipe: pipe, engine: engine)
                                session.listen()
                                completion.resume(returning: session)
                            } catch { completion.resume(throwing: error) }
                        }
                    }
                }
            } onCancel: { pipe.stop() }
        } catch {
            pipe.stop()
            throw error
        }
    }
}
