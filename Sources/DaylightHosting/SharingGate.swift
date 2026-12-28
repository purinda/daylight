import CryptoKit
import DaylightHosts
import DaylightPairing
import Foundation
import Network

/// Confined to the host control queue. Only a controller that has completed
/// the encrypted stream startup can request an additional TLS connection, or
/// bind a stream of its direct desktop's own connection.
final class SharingGate {
    private static let denied = #"<root status_code="401"/>"#

    /// A LAN desktop opens a TLS connection from its source. A direct
    /// desktop opens a stream on its own authenticated connection.
    private enum Route: Equatable { case local(HostSource), direct }

    private struct Approval: Equatable {
        let owner: Data
        let route: Route
        let launchID: String
        let grants: SharingPermissions
    }

    private final class Ticket {
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let destination: SharingDestinationHint
        var deadline: ContinuousClock.Instant?
        var listener: SharingListener?
        var reply: ((String) -> Void)?

        init(destination: SharingDestination?) {
            self.destination = SharingDestinationHint(destination)
        }

        func complete(_ body: String) {
            let completion = reply
            reply = nil
            completion?(body)
        }
    }

    // Rust spends the stream grant when it accepts the ticket. The host
    // cannot send clipboard or file data until its reply frees the pipe.
    private struct Binding {
        let session: SharingSession
        var confirmed = false
    }

    private let queue: DispatchQueue
    private let now: HostRuntime.Clock
    private let host: OpaquePointer
    private let network: HostNetwork
    private let pairing: HostPairing
    private let fileCleanup: DispatchGroup
    private var approval: Approval?
    private var ticket: Ticket?
    /// A direct stream until its hello. A LAN pipe stays with its listener.
    private var arriving: SharingPipe?
    private var binding: Binding?
    var session: SharingSession? {
        guard let binding, binding.confirmed else { return nil }
        return binding.session
    }

    init(queue: DispatchQueue, network: HostNetwork, host: OpaquePointer, pairing: HostPairing,
         fileCleanup: DispatchGroup, now: @escaping HostRuntime.Clock) {
        self.fileCleanup = fileCleanup
        self.now = now
        self.queue = queue
        self.host = host
        self.network = network
        self.pairing = pairing
    }

    func activate(owner: Data, source: HostSource, launchID: String?, grants: SharingPermissions) {
        activate(owner: owner, route: .local(source), launchID: launchID, grants: grants)
    }

    /// The admitted direct desktop can bind one stream on its own connection.
    func activateDirect(owner: Data, launchID: String, grants: SharingPermissions) {
        activate(owner: owner, route: .direct, launchID: launchID, grants: grants)
    }

    private func activate(owner: Data, route: Route, launchID: String?, grants: SharingPermissions) {
        dispatchPrecondition(condition: .onQueue(queue))
        // An ordinary Moonlight controller may omit the request UUID.
        // It can still stream, but cannot request the Daylight extension.
        guard !grants.isEmpty, let launchID, launchID.utf8.count == 32,
              launchID.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return }
        approval = Approval(owner: owner, route: route, launchID: launchID, grants: grants)
    }

    /// Wait for an ephemeral listener without blocking other control requests.
    /// No socket is opened until a verified owner asks for sharing.
    func request(for der: Data, source: HostSource, version: String?, launchID: String?,
                 destination: SharingDestination?) -> ControlListener.Pending? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard version == "1", let approval, approval.owner == der, approval.route == .local(source),
              approval.launchID == launchID,
              pairing.isTrusted(der), binding == nil, ticket?.reply == nil else { return nil }
        let next = Ticket(destination: destination)
        return ControlListener.Pending(start: { [weak self] complete in
            guard let self, self.approval == approval, self.binding == nil else { return complete(Self.denied) }
            if let old = self.ticket { self.retire(old) }
            self.ticket = next
            next.reply = complete
            self.open(next, source: source)
        }, cancel: { [weak self] in self?.retire(next) })
    }

    private func open(_ current: Ticket, source: HostSource) {
        do {
            let listener = try SharingListener(queue: queue, network: network, source: source, identity: pairing.identity,
                                             verify: { [weak self, weak current] der in
                guard let self, let current else { return false }
                return self.permits(der, for: current)
            }, accept: { [weak self, weak current] der, pipe in
                guard let self, let current else { return pipe.stop() }
                self.accept(der, ticket: current, pipe: pipe)
            })
            current.listener = listener
            listener.start { [weak self, weak current] result in
                guard let self, let current, self.ticket === current else { return }
                guard case .success(let port) = result, self.network.route.available
                else { return self.retire(current) }
                self.issue(current, port: port)
            }
        } catch {
            retire(current)
        }
    }

    private func issue(_ current: Ticket, port: UInt16) {
        guard let approval else { return retire(current) }
        current.deadline = now().advanced(by: .seconds(10))
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak current] in
            if let current { self?.retire(current) }
        }
        current.complete("<root status_code=\"200\"><version>1</version><port>\(port)</port>"
                         + "<launch>\(approval.launchID)</launch>"
                         + "<binding>\(current.token.base64EncodedString())</binding></root>")
    }

    private func permits(_ der: Data, for current: Ticket) -> Bool {
        guard ticket === current, let deadline = current.deadline, now() < deadline else { return false }
        return der == approval?.owner && binding == nil && pairing.isTrusted(der)
    }

    private func retire(_ current: Ticket, keeping pipe: SharingPipe? = nil) {
        guard ticket === current else { return }
        ticket = nil
        current.listener?.stop(keeping: pipe)
        current.listener = nil
        current.complete(Self.denied)
    }

    private func accept(_ der: Data, ticket current: Ticket, pipe: SharingPipe) {
        guard permits(der, for: current) else { return pipe.stop() }
        // One deadline covers both the client hello and the host grant.
        let deadline = DispatchTime.now() + .seconds(5)
        expire(pipe, at: deadline)
        pipe.receive { [weak self, weak pipe, weak current] hello in
            guard let pipe else { return }
            guard let self, let current, DispatchTime.now() < deadline, self.permits(der, for: current),
                  let grants = self.approval?.grants, let hello, hello.count == 34,
                  hello.first == 1, let remote = hello.dropFirst().first,
                  current.token.withUnsafeBytes({ expected in
                      hello.suffix(32).withUnsafeBytes { timingsafe_bcmp(expected.baseAddress!, $0.baseAddress!, 32) == 0 }
                  }) else { return pipe.stop() }
            self.retire(current, keeping: pipe)
            self.bind(der, grants: grants, remote: remote, destination: current.destination,
                      pipe: pipe, deadline: deadline) { [network] frame, sent in
                pipe.send(frame, using: network.writeReply, completion: sent)
            }
        }
    }

    /// Bind the extension stream of the admitted direct desktop. Its
    /// connection authenticated the owner's paired certificate and belongs
    /// to this launch, so the hello carries only the client's grants.
    func bindDirect(owner der: Data, launchID: String, destination: SharingDestinationHint, pipe: SharingPipe) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let approval, approval.route == .direct, approval.owner == der, approval.launchID == launchID,
              pairing.isTrusted(der), binding == nil, ticket == nil, arriving == nil else { return pipe.stop() }
        let deadline = DispatchTime.now() + .seconds(5)
        arriving = pipe
        expire(pipe, at: deadline)
        pipe.receive { [weak self, weak pipe] hello in
            guard let pipe else { return }
            if self?.arriving === pipe { self?.arriving = nil }
            guard let self, DispatchTime.now() < deadline, self.approval == approval, self.binding == nil,
                  self.pairing.isTrusted(der), let hello, hello.count == 2, hello.first == 1,
                  let remote = hello.last else { return pipe.stop() }
            self.bind(der, grants: approval.grants, remote: remote, destination: destination,
                      pipe: pipe, deadline: deadline) { frame, sent in
                pipe.send(frame, completion: sent)
            }
        }
    }

    private func expire(_ pipe: SharingPipe, at deadline: DispatchTime) {
        queue.asyncAfter(deadline: deadline) { [weak self, weak pipe] in
            guard let pipe else { return }
            if self?.arriving === pipe { self?.arriving = nil }
            guard let binding = self?.binding, binding.session.pipe === pipe else { return pipe.stop() }
            if !binding.confirmed { binding.session.close() }
        }
    }

    private func bind(_ der: Data, grants: SharingPermissions, remote: UInt8,
                      destination: SharingDestinationHint, pipe: SharingPipe,
                      deadline: DispatchTime, reply: (Data, @escaping (Bool) -> Void) -> Void) {
        do {
            let engine = try SharingProtocol(host: host, fingerprint: Array(SHA256.hash(data: der)),
                                             local: grants, remote: remote)
            // A successful Rust binding spends the stream's approval.
            // Dropping a closed channel must never reopen ticket issuance.
            approval = nil
            let session = SharingSession(queue: queue, pipe: pipe, engine: engine, destination: destination,
                                         hostCleanup: fileCleanup, now: now) { [weak self] closed in
                if self?.binding?.session === closed { self?.binding = nil }
            }
            binding = Binding(session: session)
            reply(Data([1, grants.rawValue])) { [weak self, weak session] ok in
                guard let self, let session, self.binding?.session === session else { return }
                guard ok, DispatchTime.now() < deadline, session.pipe.isReady else { return session.close() }
                self.binding?.confirmed = true
                session.listen()
            }
        } catch { pipe.stop() }
    }

    func invalidate() {
        approval = nil
        if let ticket { retire(ticket) }
        arriving?.stop()
        arriving = nil
        binding?.session.close()
        binding = nil
    }
}

extension SharingSession {
    /// Complete the authenticated extension handshake before any user data.
    static func connect(_ invitation: SharingInvitation, grants: SharingPermissions,
                        connector: TCPConnector = .system, cleanup: DispatchGroup? = nil) async throws -> SharingSession {
        guard !grants.isEmpty else { throw SharingFailure.denied }
        let queue = DispatchQueue(label: "app.daylight.sharing.client", qos: .userInitiated)
        let pipe = try await SharingPipe.connect(queue: queue, address: invitation.address, port: invitation.port,
                                                 identity: invitation.identity, serverDER: invitation.serverDER,
                                                 connector: connector)
        return try await handshake(pipe, queue: queue, hello: Data([1, grants.rawValue]) + invitation.binding,
                                   grants: grants, cleanup: cleanup)
    }

    /// Over the direct desktop's own connection, which already authenticated
    /// both paired certificates and belongs to this launch.
    static func connect(direct desktop: DirectClientSession, grants: SharingPermissions,
                        cleanup: DispatchGroup? = nil) async throws -> SharingSession {
        guard !grants.isEmpty, !desktop.reply.sharing.isEmpty else { throw SharingFailure.denied }
        let queue = DispatchQueue(label: "app.daylight.sharing.client", qos: .userInitiated)
        let stream: NWConnection
        do { stream = try await desktop.openStream(on: queue) } catch {
            try Task.checkCancellation()
            throw SharingFailure.unavailable
        }
        return try await handshake(SharingPipe.established(stream, queue: queue), queue: queue,
                                   hello: Data([1, grants.rawValue]), grants: grants, cleanup: cleanup)
    }

    private static func handshake(_ pipe: SharingPipe, queue: DispatchQueue, hello: Data, grants: SharingPermissions,
                                  cleanup: DispatchGroup?) async throws -> SharingSession {
        let timeout = DispatchWorkItem { [weak pipe] in pipe?.stop() }
        queue.asyncAfter(deadline: .now() + 5, execute: timeout)
        defer { timeout.cancel() }
        let session: SharingSession
        do {
            session = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { completion in
                    pipe.send(hello) { ok in
                        guard ok else { return completion.resume(throwing: SharingFailure.unavailable) }
                        pipe.receive { frame in
                            do {
                                guard let frame, frame.count == 2, frame.first == 1, let remote = frame.last
                                else { throw SharingFailure.denied }
                                let engine = try SharingProtocol(local: grants, remote: remote)
                                let session = SharingSession(queue: queue, pipe: pipe, engine: engine,
                                                             destination: SharingDestinationHint(.macDownloads),
                                                             hostCleanup: cleanup)
                                // End setup on the pipe queue, even if the
                                // caller takes longer to resume its task.
                                timeout.cancel()
                                session.listen()
                                completion.resume(returning: session)
                            } catch { completion.resume(throwing: error) }
                        }
                    }
                }
            } onCancel: { pipe.stop() }
        } catch {
            pipe.stop()
            // Closing the pipe also completes the pending send or receive.
            // Preserve cancellation instead of reporting a rejected grant.
            try Task.checkCancellation()
            throw error
        }
        // A successful reply may have raced cancellation of the task
        // waiting for the grant. Do not publish a cancelled session.
        if Task.isCancelled {
            session.stop()
            throw CancellationError()
        }
        return session
    }
}
