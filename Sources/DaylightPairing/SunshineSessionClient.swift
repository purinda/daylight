import CMoonlight
import DaylightHosts
import Foundation
import Security

public actor SunshineSessionClient {
    private let store: any PairingStore
    private var busy = false

    public init() { store = KeychainStore() }
    init(store: any PairingStore) { self.store = store }

    /// Local credentials only. Sunshine may since have disallowed this client.
    public func isPaired(id: UUID) async -> Bool {
        guard let pairing = try? store.load(id) else { return false }
        return (try? pairing.client.identity()) != nil
    }

    public func forget(id: UUID) async throws {
        try Task.checkCancellation()
        guard !busy else { throw SessionError.busy }
        try store.remove(id)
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
        let pairing = Pairing(client: client, serverDER: serverDER)
        // Verify both the identity and pairing status on the authenticated
        // channel before replacing any existing trust record.
        _ = try await authenticate(id, at: endpoint, port: port, pairing: pairing)
        try Task.checkCancellation()
        try store.save(pairing, for: id)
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
        let (port, _) = try await publicInfo(id, at: endpoint)
        let (http, server) = try await authenticate(id, at: endpoint, port: port, pairing: pairing)
        let version = try server.appVersion()
        guard let codecs = UInt32(server.fields["ServerCodecModeSupport"] ?? ""),
              let current = Int32(server.fields["currentgame"] ?? ""), current >= 0,
              server.fields["state"] == (current == 0 ? "SUNSHINE_SERVER_FREE" : "SUNSHINE_SERVER_BUSY")
        else { throw SessionError.invalidResponse }
        guard codecs & UInt32(SCM_H264) != 0 else { throw SessionError.noH264 }

        let client = pairing.client
        let apps = try await http.request("/applist", query: client.query)
        let desktop = try SunshineResponse(apps).desktopID()
        guard current == 0 || current == desktop else { throw SessionError.otherApp }
        let resume = current == desktop

        var key = Data(count: 16)
        guard key.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) })
                == errSecSuccess else { throw SessionError.crypto }
        // Moonlight sends a signed decimal int32, with those four bytes in
        // network order at the start of the otherwise zero IV.
        let keyID = Int32.random(in: .min ... .max)
        let iv = withUnsafeBytes(of: keyID.bigEndian) { Data($0) } + Data(count: 12)
        let hex = key.map { String(format: "%02x", $0) }.joined()
        let query = client.query + "&appid=\(desktop)&mode=\(width)x\(height)x\(fps)"
            + "&additionalStates=1&sops=0&rikey=\(hex)&rikeyid=\(keyID)"
            + "&localAudioPlayMode=0&surroundAudioInfo=196610&hdrMode=0"
            + "&remoteControllersBitmap=0&gcmap=0&gcpersist=0"
            + String(cString: LiGetLaunchUrlQueryParameters())
        let url: String?
        do {
            let body = try await http.request(resume ? "/resume" : "/launch", query: query, timeout: 30)
            url = try SunshineResponse(body).sessionURL(resumed: resume)
        } catch SessionError.rejected(503) {
            throw SessionError.launchFailed
        }
        try Task.checkCancellation()
        return StreamLaunch(host: endpoint.host, appVersion: version, gfeVersion: server.fields["GfeVersion"],
                            codecSupport: codecs, sessionURL: url, inputKey: key, inputIV: iv,
                            width: width, height: height, fps: fps, bitrateKbps: bitrateKbps)
    }

    private func publicInfo(_ id: UUID, at endpoint: HostEndpoint) async throws -> (Int, SunshineResponse) {
        let http = SunshineHTTP(endpoint: endpoint, trust: nil)
        let info = try await SunshineResponse(http.request("/serverinfo", query: ""))
        return (try info.checkHost(id, authenticated: false), info)
    }

    private func authenticate(_ id: UUID, at endpoint: HostEndpoint, port: Int,
                              pairing: Pairing) async throws -> (SunshineHTTP, SunshineResponse) {
        let trust = try SunshineHTTP.Trust(port: port, identity: pairing.client.identity(), serverDER: pairing.serverDER)
        let http = SunshineHTTP(endpoint: endpoint, trust: trust)
        let server = try await SunshineResponse(http.request("/serverinfo", query: pairing.client.query))
        guard try server.checkHost(id, authenticated: true) == port else { throw SessionError.invalidResponse }
        return (http, server)
    }
}

private extension ClientCredentials {
    var query: String {
        "uniqueid=\(uniqueID)&uuid=\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
    }
}
