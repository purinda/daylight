import XCTest
@testable import DaylightPairing

final class SessionClientTests: XCTestCase {
    func testRejectsWrongPublicHostBeforeShowingPIN() async throws {
        let fixture = try SunshineFixture()
        do {
            try await fixture.client.pair(id: UUID(), endpoint: fixture.endpoint) { _ in
                XCTFail("Showed a PIN for the wrong computer")
            }
            XCTFail("Accepted an unexpected computer ID")
        } catch { XCTAssertEqual(error as? SessionError, .changedHost) }
        XCTAssertEqual(fixture.history, ["/serverinfo"])
    }

    func testCancellationWhileWaitingForPINCleansUpAndAllowsRetry() async throws {
        let fixture = try SunshineFixture()
        fixture.set(.holdPIN)
        let task = Task { try await fixture.pair() }
        await fulfillment(of: [fixture.pending], timeout: 5)
        do {
            try await fixture.pair()
            XCTFail("Started two pairing attempts")
        } catch { XCTAssertEqual(error as? SessionError, .busy) }
        task.cancel()
        do {
            try await task.value
            XCTFail("Cancelled pairing succeeded")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(fixture.history, ["/serverinfo", "/pair", "/unpair"])
        XCTAssertNil(fixture.store.load(fixture.id))
        fixture.set(.normal)
        try await fixture.pair()
    }

    func testBadPINOrSignatureNeverInstallsTrust() async throws {
        let fixture = try SunshineFixture()
        for (mode, expected): (SunshineFixture.Mode, SessionError) in [
            (.wrongPIN, .wrongPIN), (.invalidSignature, .crypto)
        ] {
            fixture.set(mode)
            do {
                try await fixture.pair()
                XCTFail("Invalid handshake succeeded")
            } catch { XCTAssertEqual(error as? SessionError, expected) }
            XCTAssertEqual(fixture.history.last, "/unpair")
            XCTAssertFalse(fixture.history.contains("TLS /pair"))
            XCTAssertNil(fixture.store.load(fixture.id))
        }
    }

    func testRejectsSwappedCertificateDuringPairing() async throws {
        let fixture = try SunshineFixture(changeCertificateBeforeTLS: true)
        do {
            try await fixture.pair()
            XCTFail("Trusted a different certificate for the final TLS challenge")
        } catch { XCTAssertEqual(error as? SessionError, .changedCertificate) }
        XCTAssertNil(fixture.store.load(fixture.id))
        XCTAssertEqual(fixture.history.last, "/unpair")
    }

    func testLaunchChecksSavedPinBeforeSendingAuthenticatedRequests() async throws {
        let fixture = try SunshineFixture()
        try await fixture.pair()
        let original = try XCTUnwrap(fixture.store.load(fixture.id))
        let other = try ClientCredentials.generate()
        let unrelated = try ClientCredentials.certificateDER(other.certificate)
        fixture.store.save(.init(client: original.client, serverDER: unrelated), for: fixture.id)
        do {
            _ = try await fixture.launch()
            XCTFail("Launched with an unrelated certificate pin")
        } catch { XCTAssertEqual(error as? SessionError, .changedCertificate) }
        XCTAssertEqual(fixture.history.last, "/serverinfo")
    }

    func testFailedPairingAttemptPreservesPreviousPairing() async throws {
        let fixture = try SunshineFixture()
        try await fixture.pair()
        let prior = try XCTUnwrap(fixture.store.load(fixture.id))
        fixture.set(.changedID)
        do {
            try await fixture.pair()
            XCTFail("Accepted a different authenticated computer")
        } catch { XCTAssertEqual(error as? SessionError, .changedHost) }
        XCTAssertEqual(fixture.store.load(fixture.id)?.client.id, prior.client.id)
    }

    func testLaunchStopsOnChangedIdentityStalePairingOrDifferentApp() async throws {
        let fixture = try SunshineFixture()
        try await fixture.pair()
        for (mode, expected): (SunshineFixture.Mode, SessionError) in [
            (.changedID, .changedHost), (.stale, .unauthorized), (.rejected, .unauthorized), (.otherApp, .otherApp)
        ] {
            fixture.set(mode)
            do {
                _ = try await fixture.launch()
                XCTFail("Unsafe launch succeeded")
            } catch {
                XCTAssertEqual(error as? SessionError, expected)
                XCTAssertFalse(error.localizedDescription.contains("private details"))
            }
        }
        XCTAssertEqual(fixture.history.filter { $0 == "TLS /applist" }.count, 1)
        XCTAssertTrue(fixture.lastLaunch.isEmpty)
    }

    func testNoConnectionWithIncompatibleStreamMode() async throws {
        let fixture = try SunshineFixture()
        for (width, height) in [(1919, 1080), (1920, 1079), (4098, 2160), (2160, 4098), (0, 1080), (1920, 0)] {
            do {
                _ = try await fixture.client.launchDesktop(id: fixture.id, endpoint: fixture.endpoint,
                                                            width: width, height: height, fps: 60, bitrateKbps: 20_000)
                XCTFail("Accepted invalid stream dimensions")
            } catch { XCTAssertEqual(error as? SessionError, .unsupportedMode) }
        }
        XCTAssertTrue(fixture.history.isEmpty)
    }

    func testLaunchAndResumeSendExactHighResolutionAndCustomModes() async throws {
        let fixture = try SunshineFixture()
        try await fixture.pair()
        for resuming in [false, true] {
            fixture.set(resuming ? .desktopRunning : .normal)
            for (width, height, kbps) in [(2560, 1440, 40_000), (3840, 2160, 80_000),
                                         (3024, 1964, 60_000), (4096, 1152, 45_000), (1440, 2560, 40_000)] {
                let stream = try await fixture.client.launchDesktop(
                    id: fixture.id, endpoint: fixture.endpoint, width: width, height: height,
                    fps: 60, bitrateKbps: kbps
                )
                XCTAssertEqual(fixture.history.last, resuming ? "TLS /resume" : "TLS /launch")
                XCTAssertEqual(fixture.lastLaunch["mode"], "\(width)x\(height)x60")
                XCTAssertEqual(stream.width, width)
                XCTAssertEqual(stream.height, height)
                XCTAssertEqual(stream.fps, 60)
                XCTAssertEqual(stream.bitrateKbps, kbps)
            }
        }
    }

    // Rebuild the client for every first attempt. Only the saved pairing
    // and the loopback Sunshine endpoint survive across client instances.
    func testFirstConnectWithSavedPairingAcrossTenFreshClients() async throws {
        let fixture = try SunshineFixture()
        try await fixture.pair()
        for index in 0..<10 {
            let resuming = !index.isMultiple(of: 2)
            fixture.set(resuming ? .desktopRunning : .normal)
            let client = SunshineSessionClient(store: fixture.store)
            let paired = await client.isPaired(id: fixture.id)
            XCTAssertTrue(paired)
            let start = fixture.history.count
            let launch = try await client.launchDesktop(id: fixture.id, endpoint: fixture.endpoint,
                                                         width: 1920, height: 1080, fps: 60, bitrateKbps: 20_000)
            let setup = ["/serverinfo", "TLS /serverinfo", "TLS /applist"]
            let expected = setup + (resuming ? ["TLS /serverinfo", "TLS /resume"] : ["TLS /launch"])
            XCTAssertEqual(Array(fixture.history.dropFirst(start)), expected)
            XCTAssertEqual(launch.codecSupport, 257)
        }
    }

    func testInterruptedLookupRecoversButLostLaunchReplyNeverRepeatsLaunch() async throws {
        let fixture = try SunshineFixture()
        try await fixture.pair()
        let before = fixture.history.count
        fixture.set(.dropFirstLookup)
        _ = try await fixture.launch()
        XCTAssertEqual(Array(fixture.history.dropFirst(before)),
                       ["/serverinfo", "/serverinfo", "TLS /serverinfo", "TLS /applist", "TLS /launch"])

        fixture.set(.dropLaunchReply)
        let next = fixture.history.count
        do {
            _ = try await fixture.launch()
            XCTFail("Accepted a launch with no response")
        } catch let failure as StartupFailure {
            XCTAssertEqual(failure.step, .launch)
        }
        XCTAssertEqual(Array(fixture.history.dropFirst(next)),
                       ["/serverinfo", "TLS /serverinfo", "TLS /applist", "TLS /launch"])
        let retry = fixture.history.count
        _ = try await fixture.launch()
        XCTAssertEqual(Array(fixture.history.dropFirst(retry)),
                       ["/serverinfo", "TLS /serverinfo", "TLS /applist", "TLS /serverinfo", "TLS /resume"])
    }

    func testPairLaunchResumeAndForget() async throws {
        let fixture = try SunshineFixture()
        try await fixture.pair()
        let paired = await fixture.client.isPaired(id: fixture.id)
        XCTAssertTrue(paired)
        let other = await fixture.client.isPaired(id: UUID())
        XCTAssertFalse(other)
        let first = try await fixture.launch()
        XCTAssertEqual(first.host, "127.0.0.1")
        XCTAssertEqual(first.appVersion, "7.1.431.-1")
        XCTAssertEqual(first.gfeVersion, "3.23.0.74")
        XCTAssertEqual(first.codecSupport, 257)
        XCTAssertEqual(first.sessionURL, "rtspenc://127.0.0.1:48111")
        check(first, query: fixture.lastLaunch)
        fixture.set(.desktopRunning)
        let second = try await fixture.launch()
        check(second, query: fixture.lastLaunch)
        XCTAssertTrue(first.inputKey != second.inputKey)
        XCTAssertEqual(fixture.history, [
            "/serverinfo", "/pair", "/pair", "/pair", "/pair", "TLS /pair", "TLS /serverinfo",
            "/serverinfo", "TLS /serverinfo", "TLS /applist", "TLS /launch",
            "/serverinfo", "TLS /serverinfo", "TLS /applist", "TLS /serverinfo", "TLS /resume"
        ])
        try await fixture.client.forget(id: fixture.id)
        let forgotten = await fixture.client.isPaired(id: fixture.id)
        XCTAssertFalse(forgotten)
        do {
            _ = try await fixture.launch()
            XCTFail("Launched after forgetting the host")
        } catch { XCTAssertEqual(error as? SessionError, .missingPairing) }
    }

    private func check(_ stream: StreamLaunch, query: [String: String]) {
        XCTAssertEqual(query["appid"], "9001")
        XCTAssertEqual(query["mode"], "1920x1080x60")
        XCTAssertEqual(query["surroundAudioInfo"], "196610")
        XCTAssertEqual(query["localAudioPlayMode"], "0")
        XCTAssertEqual(query["hdrMode"], "0")
        XCTAssertEqual(query["corever"], "1")
        XCTAssertEqual(stream.bitrateKbps, 20_000)
        XCTAssertEqual(stream.inputKey.count, 16)
        XCTAssertTrue(query["rikey"] == stream.inputKey.hex)
        XCTAssertEqual(stream.inputIV.count, 16)
        XCTAssertTrue(stream.inputIV.suffix(12).allSatisfy { $0 == 0 })
        let id = stream.inputIV.prefix(4).reduce(Int32(0)) { $0 << 8 | Int32($1) }
        XCTAssertTrue(query["rikeyid"] == String(id))
    }
}
