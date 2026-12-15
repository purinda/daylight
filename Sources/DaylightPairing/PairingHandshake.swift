import CMoonlight
import DaylightHosts
import Foundation

/// Owns a single pairing context. The core owns the challenge protocol and
/// requests cleanup on cancellation, bad PIN and transport errors.
final class PairingHandshake {
    private let client: ClientCredentials
    private let context: OpaquePointer
    private let pin: UnsafeMutablePointer<CChar>

    init(client: ClientCredentials, appVersion: String) throws {
        guard let pin = LiGeneratePairingPin() else { throw SessionError.crypto }
        let context = client.uniqueID.withCString { id in
            appVersion.withCString { version in
                "Daylight".withCString { name in
                    (client.certificate + Data([0])).withUnsafeBytes { cert in
                        (client.privateKey + Data([0])).withUnsafeBytes { key in
                            var config = PAIRING_CONFIG()
                            config.pin = UnsafePointer(pin)
                            config.clientCertPem = cert.bindMemory(to: CChar.self).baseAddress
                            config.clientKeyPem = key.bindMemory(to: CChar.self).baseAddress
                            config.uniqueId = id
                            config.clientDeviceName = name
                            config.appVersion = version
                            return LiAllocatePairingContext(&config)
                        }
                    }
                }
            }
        }
        guard let context else {
            LiFreePairingPin(pin)
            throw SessionError.crypto
        }
        self.context = context
        self.pin = pin
        self.client = client
    }

    deinit {
        LiFreePairingPin(pin)
        LiFreePairingContext(context)
    }

    func run(at endpoint: HostEndpoint, port: Int,
             onPIN: @Sendable (String) -> Void) async throws -> Data {
        let identity = try client.identity()
        var serverDER: Data?
        var previous: Data?
        var failure: Error?
        try Task.checkCancellation()
        while true {
            if Task.isCancelled { previous = nil }
            var request: PHTTP_REQUEST_DATA?
            let status: Int32
            if let previous {
                status = previous.withUnsafeBytes {
                    LiNextPairingStep(context, &request, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
                }
            } else {
                status = LiNextPairingStep(context, &request, nil, 0)
            }
            guard status == LI_PS_SEND_REQ, let request else {
                try Task.checkCancellation()
                if let failure { throw failure }
                switch status {
                case LI_PS_OK:
                    guard let serverDER else { throw SessionError.crypto }
                    return serverDER
                case LI_PS_INCORRECT_PIN: throw SessionError.wrongPIN
                case LI_PS_ALREADY_IN_PROGRESS: throw SessionError.pairingBusy
                case LI_PS_CRYPTO_ERROR: throw SessionError.crypto
                case LI_PS_INVALID_RESP: throw SessionError.invalidResponse
                default: throw SessionError.pairingRejected
                }
            }
            defer { LiFreeHttpRequestData(request) }
            let step = request.pointee
            let path = String(cString: step.path)
            let query = step.query.map { String(cString: $0) } ?? ""
            previous = nil
            if path == "/unpair" {
                // An already-cancelled task cannot perform cleanup itself.
                // Sunshine versions without this route may return 404.
                let http = SunshineHTTP(endpoint: endpoint, trust: nil)
                _ = await Task.detached { try? await http.request(path, query: query, timeout: 1) }.value
                continue
            }
            do {
                try Task.checkCancellation()
                var trust: SunshineHTTP.Trust?
                if step.useHttps {
                    guard let pem = step.unverifiedCertPem else { throw SessionError.crypto }
                    let der = try ClientCredentials.certificateDER(Data(bytes: pem, count: strlen(pem)))
                    trust = .init(port: port, identity: identity, serverDER: der)
                    serverDER = der
                }
                let http = SunshineHTTP(endpoint: endpoint, trust: trust)
                let post = step.postBody.map { Data(bytes: $0, count: step.postBodyLength) }
                let type = step.contentType.map { String(cString: $0) }
                let waitsForPIN = step.timeoutMs == 0
                if waitsForPIN { onPIN(String(cString: pin)) }
                let timeout = waitsForPIN ? 120 : Double(step.timeoutMs) / 1000
                let data = try await http.request(path, query: query, timeout: timeout, post: post, contentType: type)
                let response = try SunshineResponse(data)
                guard response.apps.isEmpty, let paired = response.fields["paired"],
                      paired == "0" || paired == "1" else {
                    throw SessionError.invalidResponse
                }
                previous = data
            } catch SessionError.timedOut where step.timeoutMs == 0 {
                failure = SessionError.pinExpired
            } catch {
                failure = error
            }
        }
    }
}
