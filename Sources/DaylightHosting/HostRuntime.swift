import CDaylightHost
import CryptoKit
import DaylightHosts
import DaylightPairing
import Foundation

/// A local session ID follows one launch through setup and the first picture.
/// No media credentials cross the presentation boundary.
struct HostActivity: Sendable {
    struct Session: Equatable, Sendable {
        enum Phase: Equatable, Sendable {
            case approved(until: ContinuousClock.Instant)
            case starting
            case streaming(width: Int, height: Int, fps: Int)
        }
        let id: UUID
        let peer: Data
        var phase: Phase
        var source: HostSource?
        /// The device reached this Mac over the internet. It has no LAN source.
        var overInternet = false

        var address: String? { source?.literal }
    }

    let request: HostPairingRequest?
    let verifying: UUID?
    let pairedRequest: UUID?
    let devices: HostAccessList
    var certificates: [Data] { devices.certificates }
    let blockedAttempt: UUID?
    let session: Session?
    let sharing: SharingSession?
}

/// A local address and short-lived authority for one host run. Retaining an
/// address cannot keep listeners alive or approve pairing on a later run.
struct HostRun: Sendable {
    let id: UUID
    let address: DaylightIPv4
    let port: UInt16
    let securePort: UInt16
    let streamPort: UInt16?
    /// The UDP port where paired devices on this network ask for a direct
    /// connection. Nil if this run serves none.
    let wakePort: UInt16?
    /// A lease for one meeting with a paired device that has connection
    /// access, and the LAN binding whose local address the meeting uses.
    /// The binding's Allowed Local IP applies to the local network only.
    let directPeer: @Sendable (Data) throws -> (DirectPeerLease, HostRoute.Binding)
    /// Authenticate a wake request from this network and return the paired,
    /// allowed peer that signed it. Each request is accepted once.
    let acceptWake: @Sendable (Data) throws -> Data
    /// The same for an invitation that the account directory relayed.
    let acceptInvitation: @Sendable (Data) throws -> (peer: Data, invitation: DirectInvitation)
    let approve: @Sendable (String) throws -> Void
    let pendingPairing: @Sendable () -> HostPairingRequest?
    let pairWithAccess: @Sendable (UUID, String?, HostAccess) throws -> Void
    func decidePairing(_ id: UUID, _ pin: String?, access: HostAccess = .all) throws {
        try pairWithAccess(id, pin, access)
    }
    let updateAccess: @Sendable ([Data: HostAccess], HostAccessList) throws -> HostAccessList
    let pairedCertificates: @Sendable () -> [Data]
    /// Locally authorize the next launch or resume by this paired controller.
    let authorize: @Sendable (Data, HostDesktop, SharingPermissions) throws -> Void
    let revoke: @Sendable (Data) throws -> Void
    /// Serve the desktop over an authenticated direct link this run issued
    /// for the peer. The link gains nothing until a launch passes the same
    /// saved access and single-controller rules as a LAN launch.
    let serveDirect: @Sendable (DirectSession, Data) throws -> Void
    let sharing: @Sendable () -> SharingSession?
    let activity: @Sendable () async -> HostActivity?
    let endSession: @Sendable (UUID) -> Void
    let stopSharing: @Sendable (UUID) -> Void
    /// Calls `handler` once this run stops, whatever stops it, or at once if
    /// it already has. Work that serves only this run ends with it.
    let whenStopped: @Sendable (@escaping @Sendable () -> Void) -> Void
}

/// One serial queue owns the Rust handle, both control listeners and all
/// pairing state. No handler calls the main actor synchronously.
final class HostRuntime: @unchecked Sendable {
    /// The app supplies the display and input gate once per hosting run.
    /// Only the verified client's saved rights select what to capture.
    struct SavedHosting: Sendable {
        let inputReady: Bool
        let desktop: @Sendable (HostAccess) -> HostDesktop
        /// Encodes and sends a direct desktop. Without it, direct launches are refused.
        let directMedia: DirectHostMediaFactory?
        #if DAYLIGHT_REFERENCE_STREAM
        // A policy cannot be re-labelled as a field test after it has
        // acquired a real desktop factory. Only this factory sets the bit.
        private(set) var referenceOnly = false

        static func referenceHost(output: URL? = nil) -> Self {
            // Keep stored grants and future PIN defaults unchanged. A saved
            // input grant cannot create a sink on this synthetic desktop.
            var policy = Self(inputReady: true, directMedia: DirectMediaSender.make) { _ in
                ReferenceHost(output: output).desktop
            }
            policy.referenceOnly = true
            return policy
        }
        #endif

        init(inputReady: Bool, directMedia: DirectHostMediaFactory? = nil,
             desktop: @escaping @Sendable (HostAccess) -> HostDesktop) {
            self.inputReady = inputReady
            self.directMedia = directMedia
            self.desktop = desktop
        }
    }

    enum SetupRequired: Error {
        case review(HostAccessList)
        case inputPermission(HostAccessList)
    }

    typealias Clock = @Sendable () -> ContinuousClock.Instant
    private let now: Clock
    private let directTimeouts: DirectHostSession.Timeouts
    private let probeHEVC: @Sendable () async -> HEVCOffer?
    private let store: HostIdentityStore?
    private var pendingRevocation: Data?
    /// Outlives runs, so restarting hosting cannot make a request acceptable again.
    private var wakes = DirectWakeReplay()
    enum Failure: Error { case unavailable, invalidConfiguration }
    private let queue = DispatchQueue(label: "app.daylight.host.control", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    // Outlive individual connections and runs. A user can stop sharing
    // or restart the host while the previous disk operation is pending.
    private let fileCleanup = DispatchGroup()
    private let handle: OpaquePointer
    private var service: Service?

    private struct Authorization {
        let id = UUID()
        let peer: Data
        let desktop: HostDesktop
        let grants: SharingPermissions
        let expires: ContinuousClock.Instant
    }

    private final class Service {
        let generation: UUID
        let pairing: HostPairing
        let http: ControlListener
        let https: ControlListener
        let rtsp: RTSPListener?
        var hevc: HEVCOffer?
        var authorization: Authorization?
        var savedHosting: SavedHosting?
        /// One attempt at a time per peer. A newer request replaces it.
        var pendingDirectPeers = [Data: DirectPeerLease]()
        /// The served link per peer. Only a successful new link replaces it,
        /// so a stale or repeated request cannot interrupt a working desktop.
        var directPeers = [Data: DirectPeerLease]()
        /// Every served direct link, launched or not, until it ends.
        var directSessions = [ObjectIdentifier: DirectHostSession]()
        /// The admitted direct controller. It is also `current`.
        var direct: DirectHostSession?
        /// What the admitted direct controller was offered for sharing.
        var directSharing: SharingPermissions = []
        var blockedAttempt: UUID?
        var current: HostActivity.Session?
        let sharing: SharingGate?
        let route: HostRoute
        let monitor: DispatchSourceTimer
        let publication: HostPublication?
        var transport: HostedStream?
        var waitingForPlay = false
        var localWakes: LocalWakeService?
        /// Work that serves only this run. Each handler runs once, as it stops.
        var stopHandlers = [@Sendable () -> Void]()

        init(queue: DispatchQueue, network: HostNetwork, generation: UUID, pairing: HostPairing, now: @escaping Clock,
             streaming: Bool, host: OpaquePointer, sharingEnabled: Bool, fileCleanup: DispatchGroup,
             publication: HostPublication?,
             handle: @escaping ControlListener.Handler) throws {
            self.generation = generation
            self.publication = publication
            self.route = network.route
            self.pairing = pairing
            let gate = sharingEnabled ? SharingGate(queue: queue, network: network, host: host,
                                                    pairing: pairing, fileCleanup: fileCleanup, now: now) : nil
            sharing = gate
            rtsp = streaming ? try RTSPListener(queue: queue, network: network) : nil
            https = try ControlListener(queue: queue, network: network, identity: pairing.identity,
                                        verify: pairing.permitsTLS, pendingShare: { [weak gate] der, fields, source in
                gate?.request(for: der, source: source, version: fields["version"], launchID: fields["launch"],
                              destination: fields["destination"] == "macDownloads" ? .macDownloads : nil)
            }, handle: handle)
            http = try ControlListener(queue: queue, network: network, identity: nil, verify: { _ in false }, pendingPIN: {
                [weak pairing] fields, source in pairing?.waitForPIN(fields, queue: queue, source: source)
            }, handle: handle)
            monitor = network.watch(on: queue)
        }

        /// End the matching direct desktops with `reason`, then revoke the
        /// remaining links and attempts, or all of them.
        func retireDirectPeers(_ peer: Data? = nil, ending reason: DirectEndReason) {
            endDirectSessions(of: peer, reason)
            for leases in [pendingDirectPeers, directPeers] {
                for (key, lease) in leases where peer == nil || key == peer { lease.revoke() }
            }
            if let peer {
                pendingDirectPeers[peer] = nil
                directPeers[peer] = nil
            } else {
                pendingDirectPeers.removeAll()
                directPeers.removeAll()
            }
        }

        func endStream(_ reason: DirectEndReason = .endedByHost) {
            authorization = nil
            current = nil
            sharing?.invalidate()
            waitingForPlay = false
            rtsp?.reset()
            transport?.stop()
            transport = nil
            if let direct { end(direct, reason) }
            direct = nil
            directSharing = []
        }

        /// End every served link of `peer`, or of every peer, launched or not.
        func endDirectSessions(of peer: Data?, _ reason: DirectEndReason) {
            for session in directSessions.values.filter({ peer == nil || $0.peer == peer }) {
                end(session, reason)
            }
        }

        /// Input and media have stopped when this returns, and the session
        /// can no longer be admitted, even with a launch already queued. It
        /// then closes its link, which revokes the lease, once the reason has
        /// had a moment to leave. Until then the link carries nothing else,
        /// so retiring peers leaves that lease to the session.
        private func end(_ session: DirectHostSession, _ reason: DirectEndReason) {
            directSessions.removeValue(forKey: ObjectIdentifier(session))
            session.end(reason)
            if let lease = directPeers[session.peer], session.holds(lease) { directPeers[session.peer] = nil }
        }

        func stop() {
            let handlers = stopHandlers
            stopHandlers.removeAll()
            handlers.forEach { $0() }
            direct = nil
            retireDirectPeers(ending: .hostStopped)
            directSessions.removeAll()
            publication?.stop()
            monitor.cancel()
            authorization = nil
            sharing?.invalidate()
            rtsp?.stop()
            transport?.stop()
            transport = nil
            http.stop()
            https.stop()
            pairing.reset()
        }
    }

    init?(store: HostIdentityStore?, probeHEVC: @escaping @Sendable () async -> HEVCOffer? = {
        await HEVCOffer.probe()
    }, now: @escaping Clock, directTimeouts: DirectHostSession.Timeouts = .standard) {
        self.store = store
        self.probeHEVC = probeHEVC
        self.now = now
        self.directTimeouts = directTimeouts
        guard let handle = daylight_host_create() else { return nil }
        self.handle = handle
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        // The last reference can be released inside a control callback.
        // DNS-SD must be withdrawn on this queue in either case.
        if DispatchQueue.getSpecific(key: queueKey) == true { service?.stop() }
        else { queue.sync { service?.stop() } }
        daylight_host_destroy(handle)
    }

    var status: UInt8 { queue.sync { daylight_host_status(handle) } }
    func start() -> Bool { queue.sync { service == nil && daylight_host_start(handle) } }

    func stop() {
        queue.sync { shutdown() }
    }

    func stopForTermination() -> Task<Void, Never>? {
        stop()
        // Shutdown has closed every channel on its owner queue. All
        // pending cleanup is registered before this nonblocking check.
        guard fileCleanup.wait(timeout: .now()) == .timedOut else { return nil }
        return Task { [fileCleanup] in
            await withCheckedContinuation { done in
                fileCleanup.notify(queue: .global(qos: .utility)) { done.resume() }
            }
        }
    }

    private func shutdown() {
        service?.stop()
        service = nil
        daylight_host_stop(handle)
    }

    /// The optional stream endpoint belongs to the in-process media adapter.
    /// Without a bound endpoint all launch and resume requests fail closed.
    func listen(name: String, streaming: Bool, sharing: Bool, allowHEVC: Bool = false,
                route: HostRoute = .loopback,
                lanStore: HostIdentityStore? = nil,
                savedHosting: SavedHosting? = nil,
                discovery: HostDiscovery? = nil, write: @escaping HostNetwork.Write = HostNetwork.write,
                bind: @escaping HostNetwork.Bind = HostNetwork.bind) async throws -> HostRun {
        try Task.checkCancellation()
        guard !name.utf8.contains(0), streaming || (!sharing && !allowHEVC) else { throw Failure.invalidConfiguration }
        #if DAYLIGHT_REFERENCE_STREAM
        // Ordinary isolated integration tests still run on loopback. Never
        // expose their configurable desktops on a real interface.
        guard route.interface == nil || savedHosting?.referenceOnly == true else {
            throw Failure.invalidConfiguration
        }
        if savedHosting?.referenceOnly == true && (sharing || !streaming || !allowHEVC) {
            throw Failure.invalidConfiguration
        }
        #endif
        let generation = UUID()
        // Keychain access can require user interaction on a new build. Leave
        // the control queue free so stop and sleep can cancel the pending run.
        let prepared = try route.interface == nil ? nil : lanStore.map { try HostPairing(store: $0, now: now) }
        let run: Service = try queue.sync {
            try Task.checkCancellation()
            // An app delegate used by loopback tests must never read the user's Keychain.
            let store = route.interface == nil ? self.store : (lanStore ?? self.store)
            guard service == nil, daylight_host_status(handle) == DL_HOST_STOPPED else {
                throw Failure.unavailable
            }
            guard route.available, route.interface == nil || store != nil else {
                throw Failure.invalidConfiguration
            }
            let pairing = try prepared ?? HostPairing(store: store, now: now)
            if let pendingRevocation {
                try pairing.revoke(pendingRevocation)
                self.pendingRevocation = nil
            }
            if let savedHosting {
                let list = pairing.accessList
                // Review older pairings before starting any listeners.
                guard list.certificates.count == list.permissions.count else {
                    throw SetupRequired.review(list)
                }
                if !savedHosting.inputReady && list.permissions.values.contains(where: \.requiresInput) {
                    throw SetupRequired.inputPermission(list)
                }
            }
            let failed: @Sendable () -> Void = { [weak self] in
                // Cancellation callbacks can follow stop or an immediate restart.
                guard let self, self.service?.generation == generation else { return }
                self.shutdown()
            }
            let network = HostNetwork(route: route, bind: bind, write: write, failed: failed)
            let publication = discovery.map { HostPublication(queue: queue, registrar: $0, lost: failed) }
            let service = try Service(queue: queue, network: network, generation: generation, pairing: pairing,
                                      now: now, streaming: streaming, host: handle, sharingEnabled: sharing,
                                      fileCleanup: fileCleanup,
                                      publication: publication) {
                [weak self] path, fields, peer in
                guard let self, self.service?.generation == generation else { throw CancellationError() }
                return try self.respond(path: path, fields: fields, peer: peer)
            }
            service.savedHosting = savedHosting
            self.service = service
            return service
        }
        do {
            // Reserve the run before probing so a stop or sleep during the
            // hardware check cannot start a new listener after shutdown.
            if allowHEVC {
                let offer = await probeHEVC()
                try Task.checkCancellation()
                try queue.sync {
                    guard service === run else { throw CancellationError() }
                    run.hevc = offer
                }
            }
            let streamPort = try await run.rtsp?.start()
            let securePort = try await run.https.start()
            let port = try await run.http.start()
            // The same port number as HTTP, over UDP, so a device that knows
            // only this Mac's address can find it. Closed if starting fails.
            let wakes = savedHosting?.directMedia == nil ? nil : try LocalWakeSocket(
                binding: route.binding, port: route.interface == nil ? 0 : HostNetwork.lanPort.rawValue)
            try Task.checkCancellation()
            let result = try queue.sync {
                guard service === run else { throw CancellationError() }
                guard route.interface == nil || port == HostNetwork.lanPort.rawValue,
                      route.available, daylight_host_start(handle) else { throw Failure.unavailable }
                let id = run.pairing.id
                let configured = withUnsafeBytes(of: id.uuid) { bytes in
                    daylight_host_configure_video(handle, bytes.bindMemory(to: UInt8.self).baseAddress,
                                                  name, route.local.number, securePort, streamPort ?? 0,
                                                  run.hevc != nil)
                }
                guard configured else { throw Failure.invalidConfiguration }
                return HostRun(id: id, address: route.local, port: port, securePort: securePort,
                               streamPort: streamPort, wakePort: wakes?.port, directPeer: { [weak self] peer in
                    guard let self else { throw CancellationError() }
                    return try self.queue.sync {
                        guard let service = self.service, service.generation == generation,
                              service.savedHosting != nil, service.route.available else { throw CancellationError() }
                        let lease = try DirectPeerLease(service.pairing.directIdentity(for: peer))
                        service.pendingDirectPeers.updateValue(lease, forKey: peer)?.revoke()
                        return (lease, service.route.binding)
                    }
                }, acceptWake: { [weak self] wire in
                    guard let self else { throw CancellationError() }
                    return try self.accept(DirectWakeRequest(wire: wire), generation: generation)
                }, acceptInvitation: { [weak self] wire in
                    guard let self else { throw CancellationError() }
                    let invitation = try DirectInvitation(wire: wire)
                    return (try self.accept(invitation, generation: generation), invitation)
                }, approve: { [weak self] pin in
                    guard let self else { throw CancellationError() }
                    try self.queue.sync {
                        guard let service = self.service, service.generation == generation else { throw CancellationError() }
                        try service.pairing.approve(pin: pin)
                    }
                }, pendingPairing: { [weak self] in
                    guard let self else { return nil }
                    return self.queue.sync {
                        guard let service = self.service, service.generation == generation else { return nil }
                        return service.pairing.pending
                    }
                }, pairWithAccess: { [weak self] id, pin, access in
                    guard let self else { throw CancellationError() }
                    try self.queue.sync {
                        guard let service = self.service, service.generation == generation else { throw CancellationError() }
                        try service.pairing.decide(id, pin: pin, access: access)
                    }
                }, updateAccess: { [weak self] permissions, expected in
                    guard let self else { throw CancellationError() }
                    return try self.updateAccess(permissions, expected: expected, for: generation)
                }, pairedCertificates: { [weak self] in
                    guard let self else { return [] }
                    return self.queue.sync {
                        guard let service = self.service, service.generation == generation else { return [] }
                        return service.pairing.pairedCertificates
                    }
                }, authorize: { [weak self] der, desktop, grants in
                    guard let self else { throw CancellationError() }
                    try self.queue.sync {
                        guard let service = self.service, service.generation == generation,
                              service.savedHosting == nil, service.rtsp != nil, service.pairing.isTrusted(der),
                              grants.isEmpty || service.sharing != nil else { throw Failure.unavailable }
                        service.authorization = Authorization(peer: der, desktop: desktop, grants: grants,
                                                              expires: self.now().advanced(by: .seconds(60)))
                    }
                }, revoke: { [weak self] der in
                    guard let self else { throw CancellationError() }
                    try self.revoke(der: der, for: generation)
                }, serveDirect: { [weak self] link, peer in
                    guard let self else {
                        link.stop()
                        throw CancellationError()
                    }
                    try self.serveDirect(link, peer: peer, generation: generation)
                }, sharing: { [weak self] in
                    guard let self else { return nil }
                    return self.queue.sync {
                        guard let service = self.service, service.generation == generation else { return nil }
                        return service.sharing?.session
                    }
                }, activity: { [weak self] in
                    await self?.activity(for: generation)
                }, endSession: { [weak self] id in
                    self?.endSession(id, generation: generation)
                }, stopSharing: { [weak self] id in
                    guard let self else { return }
                    self.queue.sync {
                        guard let service = self.service, service.generation == generation,
                              service.current?.id == id else { return }
                        service.sharing?.invalidate()
                    }
                }, whenStopped: { [weak self] handler in
                    guard let self else { return handler() }
                    let running = self.queue.sync {
                        guard let service = self.service, service.generation == generation else { return false }
                        service.stopHandlers.append(handler)
                        return true
                    }
                    if !running { handler() }
                })
            }
            if let publication = run.publication {
                let record = try HostDiscovery.Record(name: name, interface: route.binding.index, port: port)
                try await publication.start(record)
                try queue.sync {
                    guard service === run, route.available else { throw Failure.unavailable }
                }
            }
            if let wakes {
                let local = LocalWakeService(run: result, route: route, socket: wakes)
                try queue.sync {
                    guard service === run else { throw CancellationError() }
                    run.localWakes = local
                }
            }
            try Task.checkCancellation()
            return result
        } catch {
            queue.sync { if service === run { shutdown() } }
            throw error
        }
    }

    private func activity(for generation: UUID) async -> HostActivity? {
        await withCheckedContinuation { reply in
            queue.async { [self] in
                guard let service, service.generation == generation else { return reply.resume(returning: nil) }
                if let grant = service.authorization, grant.expires <= now() { service.authorization = nil }
                let pairing = service.pairing
                let grant = service.authorization.map {
                    HostActivity.Session(id: $0.id, peer: $0.peer, phase: .approved(until: $0.expires))
                }
                reply.resume(returning: HostActivity(
                    request: pairing.pending, verifying: pairing.verifying,
                    pairedRequest: pairing.lastPairedRequest, devices: pairing.accessList,
                    blockedAttempt: service.blockedAttempt,
                    session: service.current ?? grant, sharing: service.sharing?.session))
            }
        }
    }

    // Serialize edits with admission. Retire an affected stream before the
    // Keychain write so ongoing input and file operations lose access now.
    private func updateAccess(_ permissions: [Data: HostAccess], expected: HostAccessList,
                              for generation: UUID) throws -> HostAccessList {
        try queue.sync {
            guard let service, service.generation == generation, service.savedHosting != nil else {
                throw CancellationError()
            }
            guard service.pairing.accessList == expected else { throw HostIdentityError.conflict }
            if let peer = service.current?.peer, expected.permissions[peer] != permissions[peer] {
                service.endStream(.revoked)
                _ = daylight_host_revoke(handle, Array(SHA256.hash(data: peer)))
            }
            for peer in expected.certificates where expected.permissions[peer] != permissions[peer] {
                service.retireDirectPeers(peer, ending: .revoked)
            }
            do {
                let saved = try service.pairing.updateAccess(permissions, expected: expected)
                service.blockedAttempt = nil
                return saved
            } catch {
                // Don't keep accepting connections using settings the
                // operator tried to withdraw if persistence failed.
                shutdown()
                throw error
            }
        }
    }

    /// An operator can cancel a pending approval or end the resulting stream.
    /// Neither operation removes the controller's persistent pairing.
    private func endSession(_ id: UUID, generation: UUID) {
        queue.sync {
            guard let service, service.generation == generation else { return }
            if service.authorization?.id == id { service.authorization = nil }
            guard let current = service.current, current.id == id else { return }
            service.endStream()
            _ = daylight_host_revoke(handle, Array(SHA256.hash(data: current.peer)))
        }
    }

    private func revoke(der: Data, for generation: UUID) throws {
        try queue.sync {
            guard let service, service.generation == generation else { throw CancellationError() }
            if service.authorization?.peer == der { service.authorization = nil }
            if daylight_host_revoke(handle, Array(SHA256.hash(data: der))) { service.endStream(.revoked) }
            service.retireDirectPeers(der, ending: .revoked)
            do { try service.pairing.revoke(der) }
            catch {
                // Stop immediately and retry before opening any new listener.
                // Surface the failed write so the operator knows it is not durable.
                pendingRevocation = der
                shutdown()
                throw error
            }
        }
    }

    private func serveDirect(_ link: DirectSession, peer: Data, generation: UUID) throws {
        let session = DirectHostSession(link: link, peer: peer, timeouts: directTimeouts)
        do {
            try queue.sync {
                // Only the live lease this run issued for this peer's latest
                // attempt can serve it.
                guard let service, service.generation == generation, service.savedHosting != nil,
                      let lease = service.pendingDirectPeers[peer], lease === link.lease, !lease.isRevoked
                else { throw CancellationError() }
                service.pendingDirectPeers[peer] = nil
                // The new link replaces this device's previous links now, with
                // any desktop they carried, so a launch on it never finds the
                // device's own earlier desktop in the way.
                if service.direct?.peer == peer {
                    service.endStream(.disconnected)
                    _ = daylight_host_revoke(handle, Array(SHA256.hash(data: peer)))
                }
                service.endDirectSessions(of: peer, .disconnected)
                service.directPeers.updateValue(lease, forKey: peer)?.revoke()
                service.directSessions[ObjectIdentifier(session)] = session
            }
        } catch {
            link.stop()
            throw error
        }
        // The session never waits for this queue, so the runtime can end it synchronously.
        session.start(admit: { [weak self] request, session, decide in
            guard let self else { return decide(.failure(.unavailable)) }
            self.queue.async { decide(self.admitDirect(request, from: session, generation: generation)) }
        }, streaming: { [weak self] session, id, media in
            self?.queue.async { self?.directStreaming(session, id: id, media: media, generation: generation) }
        }, ended: { [weak self] session, _ in
            self?.queue.async { self?.directEnded(session, generation: generation) }
        })
    }

    private func accept(_ request: some DirectSignedRequest, generation: UUID) throws -> Data {
        try queue.sync {
            guard let service, service.generation == generation, service.savedHosting != nil,
                  service.route.available else { throw CancellationError() }
            // The request's own bytes are checked first, so one for another
            // host, a stale one or a replay costs no certificate hashing or
            // signature check.
            let now = Date()
            try request.precheck(host: service.pairing.id, now: now)
            guard !wakes.contains(request, now: now) else { throw DirectWakeRequest.Failure.replayed }
            // Directory membership never authenticates: only a saved pairing
            // with connection access can sign an acceptable request. Only the
            // device the request names is checked, against its certificate.
            guard let signer = try? service.pairing.directSigner(pairID: request.pairID)
            else { throw DirectWakeRequest.Failure.unknownPeer }
            try request.verify(host: service.pairing.id, now: now, signer: signer.verifier)
            try wakes.admit(request, now: now)
            return signer.peer
        }
    }

    /// The same saved access, controller rule and Rust session state as a LAN
    /// launch. The random key only satisfies the shared launch validation:
    /// QUIC protects direct media and input, so nothing uses it.
    private func admitDirect(_ request: DirectLaunchRequest, from session: DirectHostSession,
                             generation: UUID) -> DirectHostSession.Decision {
        dispatchPrecondition(condition: .onQueue(queue))
        // An ended session gains nothing, even if its launch was already queued.
        guard let service, service.generation == generation, let saved = service.savedHosting,
              service.directSessions[ObjectIdentifier(session)] === session, !session.hasEnded,
              !session.isRevoked, daylight_host_status(handle) != DL_HOST_STOPPED else { return .failure(.unavailable) }
        let peer = session.peer
        guard let access = service.pairing.accessList.permissions[peer], access.connections else {
            service.blockedAttempt = UUID()
            return .failure(.blocked)
        }
        // One controller at a time. A device's new link has already ended
        // its own earlier desktop, so every direct launch starts afresh.
        if service.current != nil { return .failure(.busy) }
        guard let directMedia = saved.directMedia else { return .failure(.unavailable) }
        #if DAYLIGHT_REFERENCE_STREAM
        if saved.referenceOnly && !ReferenceHost.accepts(request, hevcAvailable: service.hevc != nil) {
            return .failure(.invalidRequest)
        }
        #endif
        // Bitrates are preferences. Size and rate must match exactly, as on LAN.
        let bitrates = DirectMediaConfiguration.bitrates
        let maximum = min(max(request.maximumBitrateKbps, bitrates.lowerBound), bitrates.upperBound)
        guard let requested = DirectMediaConfiguration(
            width: request.width, height: request.height, fps: request.fps,
            codec: request.hevc && service.hevc != nil ? .hevc : .h264,
            startBitrateKbps: min(max(request.startBitrateKbps, bitrates.lowerBound), maximum),
            maximumBitrateKbps: maximum,
            audio: request.audio && access.audio) else { return .failure(.invalidRequest) }
        let fingerprint = Array(SHA256.hash(data: peer))
        let rikey = SymmetricKey(size: .bits128).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        var activation = DLStreamLaunch()
        let accepted: Bool = fingerprint.withUnsafeBufferPointer { bytes in
            guard let response = DLHostRespond(handle, bytes.baseAddress, "/launch",
                                               "1", "\(requested.width)x\(requested.height)x\(requested.fps)",
                                               rikey, String(UInt32.random(in: 0...UInt32.max)),
                                               &activation) else { return false }
            daylight_host_free_response(response)
            return MediaLaunch(activation) != nil
        }
        guard accepted else { return .failure(.busy) }
        // Nothing a previous desktop left behind carries over to this one.
        service.endStream()
        let id = UUID()
        service.current = HostActivity.Session(id: id, peer: peer, phase: .starting, source: session.source,
                                               overInternet: session.source == nil)
        service.direct = session
        // As on LAN, the host offers its saved grants and the session binds
        // only the directions both devices allow.
        service.directSharing = request.sharing.isEmpty || service.sharing == nil ? [] : access.sharing
        let desktop = saved.desktop(access)
        let reply = DirectLaunchReply(media: requested, inputAllowed: access.input && desktop.input != nil,
                                      sharing: service.directSharing)
        return .success(DirectAdmission(id: id, reply: reply, desktop: desktop, media: directMedia))
    }

    private func directStreaming(_ session: DirectHostSession, id: UUID, media: DirectMediaConfiguration,
                                 generation: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let service, service.generation == generation, service.direct === session,
              let current = service.current, current.id == id, current.phase == .starting else { return }
        service.current?.phase = .streaming(width: media.width, height: media.height, fps: media.fps)
        // Sharing starts once the desktop plays, as on LAN, on a stream of
        // the desktop's own connection. The client may open it at any time
        // while the desktop lasts. Ending the desktop retires it.
        guard let gate = service.sharing, !service.directSharing.isEmpty else { return }
        let launchID = id.uuidString.replacingOccurrences(of: "-", with: "")
        gate.activateDirect(owner: session.peer, launchID: launchID, grants: service.directSharing)
        Task { [weak self, queue] in
            guard let stream = try? await session.acceptStream(on: queue) else { return }
            queue.async {
                guard let self, let service = self.service, service.generation == generation,
                      service.direct === session, service.current?.id == id,
                      let gate = service.sharing else { return stream.forceCancel() }
                gate.bindDirect(owner: session.peer, launchID: launchID,
                                destination: session.destinationHint,
                                pipe: SharingPipe.established(stream, queue: queue))
            }
        }
    }

    private func directEnded(_ session: DirectHostSession, generation: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let service, service.generation == generation else { return }
        service.directSessions.removeValue(forKey: ObjectIdentifier(session))
        guard service.direct === session else { return }
        service.direct = nil
        service.endStream()
        _ = daylight_host_revoke(handle, Array(SHA256.hash(data: session.peer)))
    }

    private func respond(path: String, fields: [String: String],
                         peer controller: ControlListener.Peer) throws -> ControlListener.Response {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let service, daylight_host_status(handle) != DL_HOST_STOPPED else { throw CancellationError() }
        let pairing = service.pairing
        let peer = controller.certificate
        let source = controller.source
        if path == "/pair" {
            do { return .init(try pairing.handle(fields, peerDER: peer, source: source)) }
            catch HostPairing.Failure.expired { return .init(#"<root status_code="408"/>"#) }
            catch HostPairing.Failure.busy, HostPairing.Failure.rateLimited { return .init(#"<root status_code="409"/>"#) }
            catch { return .init(#"<root status_code="200"><paired>0</paired></root>"#) }
        }
        if path == "/unpair", peer == nil, let id = fields["uniqueid"] {
            pairing.cancelPending(clientID: id, source: source)
            return .init(#"<root status_code="200"><paired>0</paired></root>"#)
        }
        if let peer, !pairing.isTrusted(peer) { return .init(#"<root status_code="401"/>"#) }
        if path == "/cancel", let current = service.current, service.direct != nil || current.source != source {
            return .init(#"<root status_code="403"/>"#)
        }
        // Only the verified HTTPS handler can start a ticket request.
        if path == "/daylight-share" { return .init(#"<root status_code="401"/>"#) }
        // The control listener rejects NUL and duplicate fields before dispatch.
        let fingerprint = peer.map { Array(SHA256.hash(data: $0)) } ?? []
        let launching = path == "/launch" || path == "/resume"
        #if DAYLIGHT_REFERENCE_STREAM
        // A GameStream/RTSP fallback is not a direct measurement.
        if launching && service.savedHosting?.referenceOnly == true {
            return .init(#"<root status_code="403"/>"#)
        }
        #endif
        var approvalID: UUID?
        var inputAllowed: Bool?
        var next: HostedStream?
        let grants: SharingPermissions
        if launching, let peer, service.rtsp != nil {
            // Only the verified launch connection chooses the media source.
            // Discovery, pairing and other LAN requests never reserve it.
            guard let mediaRoute = service.route.binding.media(for: source) else {
                return .init(#"<root status_code="403"/>"#)
            }
            let desktop: HostDesktop
            if let saved = service.savedHosting {
                guard let access = pairing.accessList.permissions[peer], access.connections else {
                    service.blockedAttempt = UUID()
                    return .init(#"<root status_code="403"/>"#)
                }
                if let current = service.current, service.direct != nil
                    || current.peer != peer || current.source != source || path != "/resume" {
                    return .init(#"<root status_code="409"/>"#)
                }
                approvalID = UUID()
                inputAllowed = access.input
                grants = access.sharing
                desktop = saved.desktop(access)
            } else {
                // Explicit one-shot grants remain available for isolated
                // media integrations that do not supply a saved policy.
                guard let approved = service.authorization, approved.peer == peer,
                      now() < approved.expires else { return .init(#"<root status_code="403"/>"#) }
                service.authorization = nil
                approvalID = approved.id
                grants = approved.grants
                desktop = approved.desktop
            }
            next = try HostedStream(desktop: desktop, route: mediaRoute)
        } else {
            grants = []
        }
        // A rejected cancel can also leave Rust available. Only an actual
        // session transition may clear the next local launch approval.
        let cancelling = path == "/cancel" && daylight_host_status(handle) == DL_HOST_IN_SESSION
        var activation = DLStreamLaunch()
        let xml: String = try fingerprint.withUnsafeBufferPointer { bytes in
            guard let response = DLHostRespond(handle, peer == nil ? nil : bytes.baseAddress, path,
                fields["appid"] ?? "", fields["mode"] ?? "", fields["rikey"] ?? "",
                fields["rikeyid"] ?? "", &activation) else { throw Failure.unavailable }
            defer { daylight_host_free_response(response) }
            return String(cString: response)
        }
        if let launch = MediaLaunch(activation), let next, let peer, let rtsp = service.rtsp, let approvalID {
            service.endStream()
            service.current = HostActivity.Session(id: approvalID, peer: peer, phase: .starting, source: source)
            service.transport = next
            service.waitingForPlay = true
            let retire: @Sendable () -> Void = { [weak self, weak next] in
                guard let self, let next, let active = self.service, active.transport === next else { return }
                active.endStream()
                _ = daylight_host_revoke(self.handle, fingerprint)
            }
            let finished: @Sendable () -> Void = { [weak self] in
                self?.queue.async(execute: retire)
            }
            let launchID = fields["uuid"]
            let streaming = HostActivity.Session.Phase.streaming(width: launch.width, height: launch.height, fps: launch.fps)
            let connected: @Sendable () -> Void = { [weak self, weak next] in
                self?.queue.async { [weak self, weak next] in
                    guard let next, let active = self?.service, active.transport === next else { return }
                    active.current?.phase = streaming
                    active.sharing?.activate(owner: peer, source: source, launchID: launchID, grants: grants)
                }
            }
            // Before PLAY the control queue owns setup. After PLAY only
            // the media queue knows if the controller has already connected.
            let failed: @Sendable () -> Void = { [weak self, weak next] in
                guard let next, let active = self?.service, active.transport === next else { return }
                if active.waitingForPlay { retire() }
                else { next.playReplyFailed() }
            }
            let undelivered = rtsp.configure(launch: launch, endpoints: next.endpoints, source: source,
                                             hevc: service.hevc, failed: failed) {
                [weak next, weak service] media in
                guard let next, let service, service.transport === next else { return }
                service.waitingForPlay = false
                next.play(launch: launch, media: media, connected: connected, ended: finished)
            }
            guard let undelivered else { return .init(#"<root status_code="503"/>"#) }
            queue.asyncAfter(deadline: .now() + 20) { [weak service] in
                if service?.waitingForPlay == true { retire() }
            }
            // The core generates a fixed GameStream XML envelope. Append the
            // Mac-only hint to successful authenticated launches. Enforcement
            // is in the desktop factory regardless of client support.
            if let inputAllowed, xml.hasSuffix("</root>") {
                let response = xml.dropLast("</root>".count) +
                    "<DaylightInput>\(inputAllowed ? 1 : 0)</DaylightInput></root>"
                return .init(String(response), undelivered: undelivered)
            }
            return .init(xml, undelivered: undelivered)
        } else if cancelling, daylight_host_status(handle) == DL_HOST_AVAILABLE {
            service.endStream()
        }
        return .init(xml)
    }
}
