import DaylightHosts
import dnssd
import Network
import XCTest
@testable import DaylightPairing

/// Script responses at the HTTP boundary. No sockets, Keychain or user credentials.
private actor StartupScript {
    enum Reply {
        case status(Int), apps, success, rejected(Int), error(SessionError), pendingPermission
    }

    nonisolated let id = UUID()
    private var replies: [Reply]
    private(set) var history: [String] = []
    private(set) var timeouts: [TimeInterval] = []
    private let first: XCTestExpectation?

    init(_ replies: [Reply], first: XCTestExpectation? = nil) {
        self.replies = replies
        self.first = first
    }

    nonisolated func client(daylight: Bool? = nil) throws -> SunshineSessionClient {
        let store = MemoryStore()
        let identity = try ClientCredentials.generate()
        let der = try ClientCredentials.certificateDER(identity.certificate)
        store.save(Pairing(client: identity, serverDER: der, daylight: daylight), for: id)
        return SunshineSessionClient(store: store) { [self] http, path, query, timeout in
            let data = try await reply(path, secure: http.trust != nil, anonymous: query.isEmpty, timeout: timeout)
            return SunshineHTTP.Reply(body: data, authenticatedPeer: nil)
        }
    }

    nonisolated func connect(_ client: SunshineSessionClient) async throws -> StreamLaunch {
        try await client.launchDesktop(id: id, endpoint: HostEndpoint(parsing: "studio.invalid"),
                                       width: 1920, height: 1080, fps: 60, bitrateKbps: 20_000)
    }

    private func reply(_ path: String, secure: Bool, anonymous: Bool, timeout: TimeInterval) async throws -> Data {
        history.append(secure ? path : "public " + path)
        timeouts.append(timeout)
        if history.count == 1 { first?.fulfill() }
        XCTAssertEqual(secure, !anonymous)
        guard !replies.isEmpty else {
            XCTFail("Unexpected additional request")
            throw SessionError.invalidResponse
        }
        let fields: String
        switch replies.removeFirst() {
        case .pendingPermission:
            try await Task.sleep(for: .seconds(5))
            throw SessionError.localNetworkDenied
        case .error(let error): throw error
        case .rejected(let status):
            return Data("<root status_code=\"\(status)\" status_message=\"sensitive fixture\"/>".utf8)
        case .status(let current):
            fields = """
            <uniqueid>\(id)</uniqueid><HttpsPort>47984</HttpsPort><PairStatus>1</PairStatus>
            <appversion>7.1.431.-1</appversion><ServerCodecModeSupport>1</ServerCodecModeSupport>
            <currentgame>\(current)</currentgame><state>SUNSHINE_SERVER_\(current == 0 ? "FREE" : "BUSY")</state>
            """
        case .apps:
            fields = "<App><AppTitle>Desktop</AppTitle><ID>9</ID></App>"
        case .success:
            fields = path == "/launch" ? "<gamesession>1</gamesession>" : "<resume>1</resume>"
        }
        return Data("<root status_code=\"200\">\(fields)</root>".utf8)
    }
}

final class StartupTests: XCTestCase {
    func testInternetRetryRequiresTheStoredDaylightHandshake() async throws {
        for marker: Bool? in [nil, false, true] {
            let script = StartupScript([.error(.nameLookup(Int32(kDNSServiceErr_NoSuchName)))])
            let client = try script.client(daylight: marker)
            do {
                _ = try await script.connect(client)
                XCTFail("The local name did not resolve")
            } catch let failure as StartupFailure {
                XCTAssertEqual(failure.step, .lookup)
                XCTAssertEqual(failure.permitsInternetRetry, marker == true)
            }
        }
    }

    func testOnlyAnUnreachableInitialLookupPermitsInternetRetry() {
        let unreachable: [SessionError] = [
            .timedOut, .connectionLost, .network(.ECONNREFUSED), .network(.ENETDOWN),
            .network(.ENETUNREACH), .network(.EHOSTDOWN), .network(.EHOSTUNREACH),
            .nameLookup(Int32(kDNSServiceErr_NoSuchName)), .nameLookup(Int32(kDNSServiceErr_NoSuchRecord)),
            .nameLookup(Int32(kDNSServiceErr_Transient)), .nameLookup(Int32(kDNSServiceErr_Timeout))
        ]
        for cause in unreachable {
            XCTAssertTrue(StartupFailure(step: .lookup, cause: cause, pairedForDirect: true).permitsInternetRetry)
            for step in [StartupFailure.Step.verify, .applications, .launch, .resume] {
                XCTAssertFalse(StartupFailure(step: step, cause: cause, pairedForDirect: true).permitsInternetRetry)
            }
        }
        let deniedOrUnknown: [SessionError] = [
            .localNetworkDenied, .unauthorized, .network(.EACCES), .network(.EPERM),
            .nameLookup(Int32(kDNSServiceErr_NotPermitted)), .nameLookup(Int32(kDNSServiceErr_PolicyDenied)),
            .tls, .changedHost, .changedCertificate, .invalidResponse, .rejected(403),
            .unavailable(-1), .keychain, .missingPairing
        ]
        for cause in deniedOrUnknown {
            XCTAssertFalse(StartupFailure(step: .lookup, cause: cause, pairedForDirect: true).permitsInternetRetry)
        }
    }

    func testEmptyCloseIsLostConnectionButTruncatedReplyIsNotRetryable() {
        var empty = HTTPResponse()
        XCTAssertThrowsError(try empty.receive(nil, end: true)) {
            XCTAssertEqual($0 as? SessionError, .connectionLost)
        }
        for text in ["HTTP/1.1 20", "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc"] {
            var partial = HTTPResponse()
            XCTAssertThrowsError(try partial.receive(Data(text.utf8), end: true)) {
                XCTAssertEqual($0 as? SessionError, .invalidResponse)
            }
        }
    }


    func testColdHostnameRouteWaitRetriesFreshPublicProbeAndLaunchesOnce() async throws {
        // Resolved address paths can be prohibited while the parent hostname
        // path still appears satisfied. Only a generic wait reaches the client.
        var cold = RequestProgress()
        XCTAssertFalse(try cold.shouldSend(.waiting(.posix(.ENETDOWN)), localNetworkDenied: false))
        XCTAssertFalse(cold.extendForPermission(publicProbe: true))
        let script = StartupScript([.error(cold.deadlineError), .status(0), .status(0), .apps, .success])
        _ = try await script.connect(script.client())
        let history = await script.history
        XCTAssertEqual(history, ["public /serverinfo", "public /serverinfo", "/serverinfo", "/applist", "/launch"])
    }

    func testPersistentRouteFailureStopsAfterTwoBoundedProbesAndExplainsWhy() async throws {
        let unreachable = RequestProgress.failure(.posix(.EHOSTUNREACH))
        let script = StartupScript([.error(unreachable), .error(unreachable)])
        do {
            _ = try await script.connect(script.client())
            XCTFail("Ignored unreachable host")
        } catch let error as StartupFailure {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("LOOKUP-POSIX-\(POSIXErrorCode.EHOSTUNREACH.rawValue)"))
            XCTAssertTrue(message.contains("attempt 2"))
            XCTAssertTrue(message.contains("Local Network"))
            XCTAssertFalse(message.contains("macOS blocked"))
            XCTAssertFalse(message.contains("studio.invalid"))
        }
        let history = await script.history
        let timeouts = await script.timeouts
        XCTAssertEqual(history, ["public /serverinfo", "public /serverinfo"])
        XCTAssertEqual(timeouts, [5, 5])
    }

    func testColdPermissionWaitIsBoundedAndOnlyOneSendFollowsAllow() throws {
        var cold = RequestProgress()
        XCTAssertFalse(try cold.shouldSend(.waiting(.posix(.ENETDOWN))))
        XCTAssertFalse(cold.extendForPermission(publicProbe: true))
        cold.observedLocalNetworkBlock()
        XCTAssertFalse(cold.extendForPermission(publicProbe: false))
        XCTAssertTrue(cold.extendForPermission(publicProbe: true))
        XCTAssertFalse(cold.extendForPermission(publicProbe: true))
        XCTAssertEqual(cold.deadlineError, .localNetworkDenied)
        XCTAssertFalse(try cold.shouldSend(.preparing))
        XCTAssertTrue(try cold.shouldSend(.ready))
        XCTAssertFalse(try cold.shouldSend(.ready))
        XCTAssertEqual(cold.deadlineError, .timedOut)

        var warm = RequestProgress()
        XCTAssertFalse(warm.extendForPermission(publicProbe: true))
        XCTAssertTrue(try warm.shouldSend(.ready))
        XCTAssertEqual(warm.deadlineError, .timedOut)
        warm.observedLocalNetworkBlock()
        XCTAssertFalse(warm.extendForPermission(publicProbe: true))
        XCTAssertEqual(warm.deadlineError, .localNetworkDenied)
    }

    func testPolicyEvidenceFollowsStateAndIOErrorsUntilReady() throws {
        for code: POSIXErrorCode in [.EPERM, .EACCES, .ENETDOWN, .EHOSTUNREACH] {
            var progress = RequestProgress()
            progress.observedLocalNetworkBlock()
            XCTAssertFalse(try progress.shouldSend(.waiting(.posix(code))))
            XCTAssertEqual(progress.reason(for: .posix(code)), .localNetworkDenied)
            XCTAssertThrowsError(try progress.shouldSend(.failed(.posix(code)))) {
                XCTAssertEqual($0 as? SessionError, .localNetworkDenied)
            }
            XCTAssertTrue(try progress.shouldSend(.ready))
            XCTAssertEqual(progress.reason(for: .posix(code)), .network(code))
            XCTAssertEqual(progress.reason(for: .posix(code), localNetworkDenied: true), .localNetworkDenied)
            progress.observedLocalNetworkBlock()
            XCTAssertEqual(progress.reason(for: .posix(code)), .localNetworkDenied)
            XCTAssertEqual(progress.reason(for: .tls(-1)), .tls)
        }
    }

    func testPermissionRefusalAndInvalidLookupDoNotRetry() async throws {
        for code: POSIXErrorCode in [.EPERM, .EACCES, .ECONNREFUSED, .EINVAL, .ECANCELED, .EADDRNOTAVAIL] {
            let failure = RequestProgress.failure(.posix(code))
            let script = StartupScript([.error(failure)])
            do {
                _ = try await script.connect(script.client())
                XCTFail("Ignored terminal lookup error")
            } catch let error as StartupFailure {
                XCTAssertEqual(error.cause, .network(code))
                XCTAssertTrue(error.localizedDescription.contains("LOOKUP-POSIX-\(code.rawValue), attempt 1"))
            }
            let history = await script.history
            XCTAssertEqual(history, ["public /serverinfo"])
        }
    }

    func testTransientResolverFailureCanRetryButMissingNameStopsWithCode() async throws {
        let transient = DNSServiceErrorType(kDNSServiceErr_Transient)
        let missing = DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)
        let script = StartupScript([.error(RequestProgress.failure(.dns(transient))),
                                    .error(RequestProgress.failure(.dns(missing)))])
        do {
            _ = try await script.connect(script.client())
            XCTFail("Ignored missing DNS record")
        } catch let error as StartupFailure {
            XCTAssertTrue(error.localizedDescription.contains("LOOKUP-DNS\(missing), attempt 2"))
            XCTAssertFalse(error.localizedDescription.contains("studio.invalid"))
        }
        XCTAssertFalse(RequestProgress.failure(.dns(missing)).transientLookupFailure)
        let history = await script.history
        XCTAssertEqual(history, ["public /serverinfo", "public /serverinfo"])
    }

    func testCancellingColdPermissionWaitDoesNotLaunchAndWarmAttemptSucceeds() async throws {
        let first = expectation(description: "Waiting for Local Network access")
        let script = StartupScript([.pendingPermission, .status(0), .status(0), .apps, .success], first: first)
        let client = try script.client()
        let task = Task { try await script.connect(client) }
        await fulfillment(of: [first], timeout: 2)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled startup continued")
        } catch is CancellationError {}
        _ = try await script.connect(client)
        let history = await script.history
        XCTAssertEqual(history, ["public /serverinfo", "public /serverinfo", "/serverinfo", "/applist", "/launch"])
    }

    func testDNSPolicyFailureSurvivesMissingCurrentPath() throws {
        var progress = RequestProgress()
        XCTAssertFalse(try progress.shouldSend(.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)))))
        XCTAssertEqual(progress.deadlineError, .localNetworkDenied)
        XCTAssertThrowsError(try progress.shouldSend(.failed(.posix(.ENETDOWN)))) {
            XCTAssertEqual($0 as? SessionError, .localNetworkDenied)
        }
        let missing = DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)
        XCTAssertEqual(RequestProgress.failure(.dns(missing)), .nameLookup(missing))
    }

    func testDeniedLookupKeepsStageAndDoesNotReplayOrExposeAddress() async throws {
        let script = StartupScript([.error(.localNetworkDenied)])
        do {
            _ = try await script.connect(script.client())
            XCTFail("Connected without a usable route")
        } catch let error as StartupFailure {
            XCTAssertTrue(error.localizedDescription.contains("LOOKUP-LAN"))
            XCTAssertTrue(error.localizedDescription.contains("Local Network"))
            XCTAssertFalse(error.localizedDescription.contains("studio.invalid"))
        }
        let history = await script.history
        XCTAssertEqual(history, ["public /serverinfo"])
    }

    func testWaitingForRouteCanRecoverButNeverSendsTwice() throws {
        var progress = RequestProgress()
        XCTAssertFalse(try progress.shouldSend(.waiting(.posix(.ENETDOWN))))
        XCTAssertFalse(try progress.shouldSend(.preparing))
        XCTAssertTrue(try progress.shouldSend(.ready))
        XCTAssertFalse(try progress.shouldSend(.ready))
        XCTAssertEqual(progress.deadlineError, .timedOut)
        XCTAssertThrowsError(try progress.shouldSend(.waiting(.posix(.ECONNRESET)))) {
            XCTAssertEqual($0 as? SessionError, .connectionLost)
        }
        XCTAssertFalse(try progress.shouldSend(.ready))
    }

    func testOnlyAnUnsentRequestCanReplaceAnOccupiedSourcePort() throws {
        for state in [NWConnection.State.waiting(.posix(.EADDRINUSE)), .failed(.posix(.EADDRINUSE))] {
            var progress = RequestProgress()
            XCTAssertThrowsError(try progress.shouldSend(state)) {
                XCTAssertTrue($0 is TCPConnector.SourcePortConflict)
            }
            XCTAssertTrue(try progress.shouldSend(.ready))
            XCTAssertThrowsError(try progress.shouldSend(state)) {
                XCTAssertEqual($0 as? SessionError, .network(.EADDRINUSE))
            }
            XCTAssertFalse(try progress.shouldSend(.ready))
        }
        var blocked = RequestProgress()
        XCTAssertFalse(try blocked.shouldSend(.waiting(.posix(.EADDRINUSE)), localNetworkDenied: true))
        XCTAssertEqual(blocked.deadlineError, .localNetworkDenied)
        XCTAssertThrowsError(try blocked.shouldSend(.failed(.posix(.EADDRINUSE)))) {
            XCTAssertEqual($0 as? SessionError, .localNetworkDenied)
        }
    }

    func testWaitingPreservesLocalPermissionFailureAndRejectsTLS() throws {
        var progress = RequestProgress()
        XCTAssertFalse(try progress.shouldSend(.waiting(.posix(.ENETDOWN)), localNetworkDenied: true))
        XCTAssertEqual(progress.deadlineError, .localNetworkDenied)
        XCTAssertThrowsError(try progress.shouldSend(.waiting(.tls(-1)))) {
            XCTAssertEqual($0 as? SessionError, .tls)
        }
        XCTAssertThrowsError(try progress.shouldSend(.failed(.posix(.ECONNREFUSED)))) {
            XCTAssertEqual($0 as? SessionError, .network(.ECONNREFUSED))
        }
    }

    func testAnonymousStatusRecoversOnceThenLaunchesOnce() async throws {
        let script = StartupScript([.error(.connectionLost), .status(0), .status(0), .apps, .success])
        let stream = try await script.connect(script.client())
        XCTAssertEqual(stream.width, 1920)
        let history = await script.history
        XCTAssertEqual(history, ["public /serverinfo", "public /serverinfo", "/serverinfo", "/applist", "/launch"])
    }

    func testTimeoutRecoveryIsBoundedAndNextConnectStartsFresh() async throws {
        let script = StartupScript([.error(.timedOut), .error(.timedOut), .status(0), .status(0), .apps, .success])
        let client = try script.client()
        do {
            _ = try await script.connect(client)
            XCTFail("Ignored status timeout")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.step, .lookup)
            XCTAssertEqual(error.cause, .timedOut)
        }
        let failed = await script.history
        XCTAssertEqual(failed, ["public /serverinfo", "public /serverinfo"])
        _ = try await script.connect(client)
        let history = await script.history
        XCTAssertEqual(history.suffix(4), ["public /serverinfo", "/serverinfo", "/applist", "/launch"])
    }

    func testCancelStopsRecoveryAndReleasesClientForNextConnect() async throws {
        let first = expectation(description: "First probe")
        let script = StartupScript([.error(.network(.ENETDOWN)), .status(0), .status(0), .apps, .success], first: first)
        let client = try script.client()
        let task = Task { try await script.connect(client) }
        await fulfillment(of: [first], timeout: 2)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled startup continued")
        } catch is CancellationError {}
        let history = await script.history
        XCTAssertEqual(history, ["public /serverinfo"])
        _ = try await script.connect(client)
    }

    func testTrustAndAuthenticatedFailuresDoNotRetry() async throws {
        for failure in [SessionError.changedCertificate, .changedHost, .unauthorized, .tls, .connectionLost,
                        .network(.ENETDOWN)] {
            let script = StartupScript([.status(0), .error(failure)])
            do {
                _ = try await script.connect(script.client())
                XCTFail("Accepted failed authentication")
            } catch {
                let cause = (error as? StartupFailure)?.cause ?? (error as? SessionError)
                XCTAssertEqual(cause, failure)
            }
            let history = await script.history
            XCTAssertEqual(history, ["public /serverinfo", "/serverinfo"])
        }
    }

    func testPairingNeverUsesConnectRecovery() async throws {
        let script = StartupScript([.error(.connectionLost)])
        let client = try script.client()
        do {
            try await client.pair(id: script.id, endpoint: HostEndpoint(parsing: "studio.invalid")) { _ in
                XCTFail("Displayed a PIN after a failed status check")
            }
            XCTFail("Ignored pairing lookup failure")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.cause, .connectionLost)
        }
        let history = await script.history
        XCTAssertEqual(history, ["public /serverinfo"])
    }

    func testApplicationListRejectionDoesNotSuggestANewPINOrRepeat() async throws {
        let script = StartupScript([.status(0), .status(0), .rejected(408)])
        do {
            _ = try await script.connect(script.client())
            XCTFail("Ignored application list failure")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.step, .applications)
            XCTAssertEqual(error.cause, .rejected(408))
            XCTAssertFalse(error.localizedDescription.contains("PIN"))
        }
        let history = await script.history
        XCTAssertEqual(history, ["public /serverinfo", "/serverinfo", "/applist"])
    }

    func testChangedRunningApplicationNeverResumesAnotherApp() async throws {
        let script = StartupScript([.status(9), .status(9), .apps, .status(42)])
        do {
            _ = try await script.connect(script.client())
            XCTFail("Resumed a different application")
        } catch { XCTAssertEqual(error as? SessionError, .otherApp) }
        let history = await script.history
        XCTAssertEqual(history, ["public /serverinfo", "/serverinfo", "/applist", "/serverinfo"])
    }

    func testLatestAuthenticatedStateDecidesSingleLaunchOrResume() async throws {
        for current in [0, 9] {
            let script = StartupScript([.status(9), .status(9), .apps, .status(current), .success])
            _ = try await script.connect(script.client())
            let history = await script.history
            XCTAssertEqual(history, ["public /serverinfo", "/serverinfo", "/applist", "/serverinfo",
                                     current == 0 ? "/launch" : "/resume"])
        }
    }

    func testUnconfirmedLaunchNeverReplaysAndManualRetryChecksFreshState() async throws {
        let script = StartupScript([.status(0), .status(0), .apps, .error(.timedOut),
                                    .status(9), .status(9), .apps, .status(9), .success])
        let client = try script.client()
        do {
            _ = try await script.connect(client)
            XCTFail("Ignored ambiguous launch result")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.step, .launch)
            XCTAssertTrue(error.localizedDescription.contains("already be running"))
            XCTAssertFalse(error.localizedDescription.contains("studio.invalid"))
        }
        let first = await script.history
        XCTAssertEqual(first, ["public /serverinfo", "/serverinfo", "/applist", "/launch"])
        _ = try await script.connect(client)
        let history = await script.history
        XCTAssertEqual(history, first + ["public /serverinfo", "/serverinfo", "/applist", "/serverinfo", "/resume"])
    }

    func testResumeFailureReportsStageWithoutHostPayloadOrReplay() async throws {
        let script = StartupScript([.status(9), .status(9), .apps, .status(9), .rejected(503)])
        do {
            _ = try await script.connect(script.client())
            XCTFail("Ignored resume rejection")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.step, .resume)
            XCTAssertTrue(error.localizedDescription.contains("503"))
            XCTAssertFalse(error.localizedDescription.contains("sensitive fixture"))
        }
        let history = await script.history
        XCTAssertEqual(history, ["public /serverinfo", "/serverinfo", "/applist", "/serverinfo", "/resume"])
    }
}
