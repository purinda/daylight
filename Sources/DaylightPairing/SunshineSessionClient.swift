import CMoonlight
import DaylightHosts
import Foundation
import Security

package enum PairingStatus: Sendable {
    case unpaired, paired, daylight

    package var isPaired: Bool { self != .unpaired }
}

public actor SunshineSessionClient {
    typealias SendRequest = @Sendable (SunshineHTTP, String, String, TimeInterval) async throws -> SunshineHTTP.Reply
    private let send: SendRequest
    private let store: any PairingStore
    private var busy = false
    // Older pairings have no picker label. Remember a verified Daylight
    // client ID for this run without rewriting any credentials on Connect.
    private var legacyDaylightClients = [UUID: UUID]()
    private var directPeers = [UUID: DirectPeerLease]()

    deinit { directPeers.values.forEach { $0.revoke() } }

    public init() { self.init(store: KeychainStore()) }
    init(store: any PairingStore, send: @escaping SendRequest = { http, path, query, timeout in
        try await http.reply(path, query: query, timeout: timeout)
    }) {
        self.store = store
        self.send = send
    }

    /// Local credentials only. Sunshine may since have disallowed this client.
    public func isPaired(id: UUID) async -> Bool {
        await pairingStatus(id: id).isPaired
    }

    package func pairingStatus(id: UUID) async -> PairingStatus {
        await localPairing(id: id)?.status ?? .unpaired
    }

    /// The client ID changes on every successful pairing. Read both values
    /// from the same verified local credentials, without exposing key material.
    package func localPairing(id: UUID) async -> (status: PairingStatus, clientID: UUID)? {
        guard let pairing = try? store.load(id),
              (try? pairing.client.identity()) != nil else { return nil }
        let daylight = pairing.daylight ?? (legacyDaylightClients[id] == pairing.client.id)
        return (daylight ? .daylight : .paired, pairing.client.id)
    }

    /// Only a pairing marked by the authenticated Daylight handshake can
    /// participate in rendezvous. An in-memory legacy picker label is insufficient.
    package func directPeerIdentity(for id: UUID) throws -> DirectPeerIdentity {
        try Task.checkCancellation()
        guard !busy else { throw SessionError.busy }
        guard let pairing = try store.load(id), pairing.supportsDirectConnections else { throw SessionError.missingPairing }
        return try DirectPeerIdentity(local: pairing.client, peerDER: pairing.serverDER, role: .client)
    }

    package func beginDirectConnection(to id: UUID) throws -> DirectPeerLease {
        let lease = try DirectPeerLease(directPeerIdentity(for: id))
        directPeers.updateValue(lease, forKey: id)?.revoke()
        return lease
    }

    public func forget(id: UUID) async throws {
        try Task.checkCancellation()
        guard !busy else { throw SessionError.busy }
        try store.remove(id)
        directPeers.removeValue(forKey: id)?.revoke()
        legacyDaylightClients[id] = nil
    }

    public func pair(id: UUID, endpoint: HostEndpoint,
                     onPIN: @escaping @Sendable (String) -> Void) async throws {
        try Task.checkCancellation()
        guard !busy else { throw SessionError.busy }
        busy = true
        defer { busy = false }

        let (port, info) = try await publicInfo(id, at: endpoint)
        let client = try ClientCredentials.generate()
        let handshake = try PairingHandshake(client: client, appVersion: info.appVersion())
        let serverDER = try await handshake.run(at: endpoint, port: port, onPIN: onPIN)
        var pairing = Pairing(client: client, serverDER: serverDER)
        // Verify both the identity and pairing status on the authenticated
        // channel before replacing any existing trust record.
        let (_, verified) = try await authenticate(id, at: endpoint, port: port, pairing: pairing)
        pairing.daylight = verified.daylightEndpoint != nil
        try Task.checkCancellation()
        try store.save(pairing, for: id)
        directPeers.removeValue(forKey: id)?.revoke()
        legacyDaylightClients[id] = nil
    }

    public func launchDesktop(id: UUID, endpoint: HostEndpoint, width: Int, height: Int,
                              fps: Int, bitrateKbps: Int) async throws -> StreamLaunch {
        try Task.checkCancellation()
        guard !busy else { throw SessionError.busy }
        busy = true
        defer { busy = false }

        // Validate the same H.264 limits as DaylightStream before changing host state.
        guard (2...4096).contains(width), (2...4096).contains(height),
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              (1...240).contains(fps), (1...500_000).contains(bitrateKbps)
        else { throw SessionError.unsupportedMode }
        guard let pairing = try store.load(id) else { throw SessionError.missingPairing }
        let port: Int
        do {
            (port, _) = try await publicInfo(id, at: endpoint, recover: true)
        } catch var failure as StartupFailure {
            // Use the same saved marker required by directPeerIdentity(for:).
            // Never copy the credentials or infer trust from a LAN response.
            failure.pairedForDirect = pairing.supportsDirectConnections
            throw failure
        }
        let (http, initial) = try await authenticate(id, at: endpoint, port: port, pairing: pairing)
        let client = pairing.client
        if pairing.daylight == nil {
            legacyDaylightClients[id] = initial.daylightEndpoint == nil ? nil : client.id
        }
        var server = try DesktopStatus(initial.response)
        let desktop = try await request(.applications, http, query: client.query()) { reply, _ in try reply.desktopID() }
        if server.current != 0 {
            guard server.current == desktop else { throw SessionError.otherApp }
            // Sunshine resumes the running app regardless of the appid in the
            // query. Check again after the app list, before sending any keys.
            let fresh = try await verifiedInfo(id, http: http, port: port, client: client)
            guard fresh.daylightEndpoint == initial.daylightEndpoint else { throw SessionError.changedHost }
            server = try DesktopStatus(fresh.response)
        }
        let operation = try server.operation(for: desktop)

        var key = Data(count: 16)
        guard key.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) })
                == errSecSuccess else { throw SessionError.crypto }
        // Moonlight sends a signed decimal int32, with those four bytes in
        // network order at the start of the otherwise zero IV.
        let keyID = Int32.random(in: .min ... .max)
        let iv = withUnsafeBytes(of: keyID.bigEndian) { Data($0) } + Data(count: 12)
        let hex = key.map { String(format: "%02x", $0) }.joined()
        let launchID = UUID()
        let query = client.query(launchID) + "&appid=\(desktop)&mode=\(width)x\(height)x\(fps)"
            + "&additionalStates=1&sops=0&rikey=\(hex)&rikeyid=\(keyID)"
            + "&localAudioPlayMode=0&surroundAudioInfo=196610&hdrMode=0"
            + "&remoteControllersBitmap=0&gcmap=0&gcpersist=0"
            + String(cString: LiGetLaunchUrlQueryParameters())
        let (url, inputAllowed) = try await request(operation, http, query: query,
                                                    verifiedDaylight: initial.daylightEndpoint != nil) { reply, peer in
            let url = try reply.sessionURL(resumed: operation == .resume)
            if let bound = initial.daylightEndpoint {
                guard peer?.literal == bound.host, let streamURL = url, let parts = URLComponents(string: streamURL),
                      parts.scheme == "rtspenc", parts.host == bound.host else { throw SessionError.invalidResponse }
                if let input = reply.fields["DaylightInput"] {
                    guard input == "0" || input == "1" else { throw SessionError.invalidResponse }
                    return (url, input == "1")
                }
            }
            // Older Daylight versions and Sunshine do not signal view-only mode.
            return (url, true)
        }
        try Task.checkCancellation()
        let sharing = initial.daylightEndpoint.map { SharingRequest(hostID: id, endpoint: $0, launchID: launchID) }
        return StreamLaunch(host: http.endpoint.host, sharingRequest: sharing, inputAllowed: inputAllowed,
                            appVersion: server.version, gfeVersion: server.gfeVersion,
                            codecSupport: server.codecs, sessionURL: url, inputKey: key, inputIV: iv,
                            width: width, height: height, fps: fps, bitrateKbps: bitrateKbps)
    }

    private func publicInfo(_ id: UUID, at endpoint: HostEndpoint, recover: Bool = false) async throws -> (Int, SunshineResponse) {
        let http = SunshineHTTP(endpoint: endpoint, trust: nil)
        return try await request(.lookup, http, query: "", recover: recover) { reply, _ in
            (try reply.checkHost(id, authenticated: false), reply)
        }
    }

    private struct VerifiedHost {
        let response: SunshineResponse
        let daylightEndpoint: HostEndpoint?
    }

    private func authenticate(_ id: UUID, at endpoint: HostEndpoint, port: Int,
                              pairing: Pairing) async throws -> (SunshineHTTP, VerifiedHost) {
        let trust = try SunshineHTTP.Trust(port: port, identity: pairing.client.identity(), serverDER: pairing.serverDER)
        let http = SunshineHTTP(endpoint: endpoint, trust: trust)
        let server = try await verifiedInfo(id, http: http, port: port, client: pairing.client)
        // Keep a discovered Daylight host on the verified address for every
        // remaining request, media transport and optional sharing connection.
        guard let bound = server.daylightEndpoint else { return (http, server) }
        return (SunshineHTTP(endpoint: bound, trust: trust), server)
    }

    private func verifiedInfo(_ id: UUID, http: SunshineHTTP, port: Int,
                              client: ClientCredentials) async throws -> VerifiedHost {
        let (server, peer) = try await request(.verify, http, query: client.query()) { reply, peer in
            guard try reply.checkHost(id, authenticated: true) == port else { throw SessionError.invalidResponse }
            return (reply, peer)
        }
        guard server.fields["DaylightHostVersion"] == "1" else {
            return VerifiedHost(response: server, daylightEndpoint: nil)
        }
        let requested = http.endpoint.host
        guard let peer, server.fields["LocalIP"] == peer.literal,
              requested == peer.literal || (requested.hasSuffix(".local") && peer != .loopback)
        else { throw SessionError.invalidResponse }
        let endpoint = try HostEndpoint(host: peer.literal, port: http.endpoint.port)
        return VerifiedHost(response: server, daylightEndpoint: endpoint)
    }

    private func request<T>(_ step: StartupFailure.Step, _ http: SunshineHTTP, query: String,
                            recover: Bool = false, verifiedDaylight: Bool = false,
                            decode: (SunshineResponse, DaylightIPv4?) throws -> T) async throws -> T {
        let timeout: TimeInterval = step == .resume || step == .launch ? 30 : 5
        // Only Connect's initial, anonymous status check is replayable. Each
        // call to send creates a fresh Exchange and NWConnection for the same host.
        let canRetry = recover && step == .lookup && http.trust == nil && query.isEmpty
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                let reply = try await send(http, step.path, query, timeout)
                try Task.checkCancellation()
                return try decode(SunshineResponse(reply.body), reply.authenticatedPeer)
            } catch let error as SessionError {
                try Task.checkCancellation()
                if canRetry && attempt == 1 && error.transientLookupFailure {
                    attempt += 1
                    try await Task.sleep(for: .milliseconds(250))
                    continue
                }
                let cause: SessionError
                switch error {
                case .changedCertificate, .changedHost, .unauthorized, .noDesktop: throw error
                // The PIN meanings of these XML statuses only apply to /pair.
                case .pinExpired: cause = .rejected(408)
                case .pairingBusy: cause = .rejected(409)
                default: cause = error
                }
                throw StartupFailure(step: step, cause: cause, attempt: attempt, verifiedDaylight: verifiedDaylight)
            }
        }
    }
}

private struct DesktopStatus {
    let version: String
    let gfeVersion: String?
    let codecs: UInt32
    let current: Int32

    init(_ server: SunshineResponse) throws {
        guard let version = try? server.appVersion(),
              let codecs = UInt32(server.fields["ServerCodecModeSupport"] ?? ""),
              let current = Int32(server.fields["currentgame"] ?? ""), current >= 0,
              server.fields["state"] == (current == 0 ? "SUNSHINE_SERVER_FREE" : "SUNSHINE_SERVER_BUSY")
        else { throw StartupFailure(step: .verify, cause: .invalidResponse) }
        guard codecs & UInt32(SCM_H264) != 0 else { throw SessionError.noH264 }
        self.version = version
        self.gfeVersion = server.fields["GfeVersion"]
        self.codecs = codecs
        self.current = current
    }

    // Decide once from the latest authenticated state. The outgoing path
    // and expected reply field must describe the very same operation.
    func operation(for desktop: Int32) throws -> StartupFailure.Step {
        if current == 0 { return .launch }
        guard current == desktop else { throw SessionError.otherApp }
        return .resume
    }
}

private extension UUID {
    var queryValue: String { uuidString.replacingOccurrences(of: "-", with: "") }
}

private extension ClientCredentials {
    func query(_ requestID: UUID = UUID()) -> String {
        "uniqueid=\(uniqueID)&uuid=\(requestID.queryValue)"
    }
}

/// Single-use credentials obtained only after verifying the paired Mac.
/// Keep these out of preferences, URLs and diagnostics.
package struct SharingInvitation: @unchecked Sendable {
    package static func wasDenied(_ error: Error) -> Bool {
        (error as? SessionError) == .unauthorized
    }

    package let address: DaylightIPv4
    package let port: UInt16
    package let binding: Data
    package let identity: SecIdentity
    package let serverDER: Data
}

extension SunshineSessionClient {
    /// Use the numeric endpoint from the verified Daylight launch. A discovered
    /// hostname or a redirect from the ticket can never select this connection.
    package func sharingInvitation(for request: SharingRequest) async throws -> SharingInvitation {
        let id = request.hostID, endpoint = request.endpoint
        guard let address = DaylightIPv4(endpoint.host) else { throw SessionError.invalidResponse }
        guard !busy else { throw SessionError.busy }
        busy = true
        defer { busy = false }
        guard let pairing = try store.load(id) else { throw SessionError.missingPairing }
        let (port, _) = try await publicInfo(id, at: endpoint)
        let (http, verified) = try await authenticate(id, at: endpoint, port: port, pairing: pairing)
        guard verified.daylightEndpoint == endpoint else { throw SessionError.invalidResponse }
        // Reuse the public GameStream request UUID, never any launch key.
        // A delayed request cannot select a later stream of the same peer.
        let launch = request.launchID.queryValue
        // Only an authenticated Daylight host receives this optional folder
        // hint. Earlier hosts read just the version and launch ID.
        let query = "version=1&launch=\(launch)&destination=macDownloads"
        let ticketReply = try await send(http, "/daylight-share", query, 5)
        try Task.checkCancellation()
        guard ticketReply.authenticatedPeer == address else { throw SessionError.invalidResponse }
        let reply = try SunshineResponse(ticketReply.body)
        guard reply.fields["version"] == "1", reply.fields["launch"] == launch,
              let port = UInt16(reply.fields["port"] ?? ""), port != 0,
              let ticket = reply.fields["binding"], let binding = Data(base64Encoded: ticket), binding.count == 32
        else { throw SessionError.invalidResponse }
        return try SharingInvitation(address: address, port: port, binding: binding,
                                     identity: pairing.client.identity(), serverDER: pairing.serverDER)
    }
}
