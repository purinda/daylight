import CryptoKit
import DaylightHosts
import Foundation
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class DelayedApprovalTests: XCTestCase {
    private struct Attempt {
        let endpoint: HostEndpoint
        let client: SunshineSessionClient
        let store = IsolatedPairings()
        let code = OSAllocatedUnfairLock<String?>(initialState: nil)
        let task: Task<Void, Error>

        init(_ run: LoopbackHost) throws {
            endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
            client = SunshineSessionClient(store: store)
            task = Task { [client, code, endpoint] in
                try await client.pair(id: run.id, endpoint: endpoint) { pin in
                    code.withLock { $0 = pin }
                }
            }
        }

        func pending(on run: LoopbackHost) async throws -> (HostPairingRequest, String) {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while run.pendingPairing() == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let request = try XCTUnwrap(run.pendingPairing())
            let pin = try XCTUnwrap(code.withLock { $0 })
            XCTAssertEqual(request.fingerprint.count, 32)
            XCTAssertTrue(run.pairedCertificates().isEmpty)
            return (request, pin)
        }

        // A broken rejection or shutdown must not wait for the client's
        // two-minute PIN timeout. Cancellation itself is never a passing result.
        func finish() async throws {
            let timeout = Task {
                try await Task.sleep(for: .seconds(5))
                task.cancel()
            }
            defer { timeout.cancel() }
            try await task.value
        }

        func expectFailure(_ expected: SessionError, on run: LoopbackHost) async throws {
            do {
                try await finish()
                XCTFail("Unexpected pairing success")
            } catch let error as SessionError {
                XCTAssertEqual(error, expected)
            }
            XCTAssertTrue(store.load(run.id) == nil)
            XCTAssertTrue(run.pairedCertificates().isEmpty)
        }
    }

    func testDelayedApprovalKeepsControlResponsiveAndBindsAuthorizationToRequest() async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter()))
        let run = try await host.startLoopback(name: "Studio", streaming: true)
        defer { host.stop() }
        let first = try Attempt(run)
        defer { first.task.cancel() }
        let (request, pin) = try await first.pending(on: run)
        let afterDeadline = ContinuousClock.now.advanced(by: .milliseconds(5250))
        XCTAssertThrowsError(try run.approve(pin))
        XCTAssertThrowsError(try run.decidePairing(UUID(), pin))
        XCTAssertThrowsError(try run.decidePairing(request.id, "12x4"))
        let other = try Attempt(run)
        try await other.expectFailure(.pairingBusy, on: run)
        let info = try await SunshineClient().serverInfo(at: first.endpoint)
        XCTAssertEqual(UUID(uuidString: info.id), run.id)

        // Deliberately outlive the ordinary five-second HTTP request deadline.
        try await Task.sleep(until: afterDeadline, clock: .continuous)
        XCTAssertEqual(run.pendingPairing(), request)
        try run.decidePairing(request.id, pin)
        try await first.finish()
        XCTAssertNil(run.pendingPairing())
        XCTAssertThrowsError(try run.decidePairing(request.id, pin))

        // Select the paired identity through the host's API only. The locally
        // displayed fingerprint is informational, not an authorization token.
        let trusted = run.pairedCertificates()
        XCTAssertEqual(trusted.count, 1)
        let certificate = try XCTUnwrap(trusted.first)
        XCTAssertTrue(Data(SHA256.hash(data: certificate)) == request.fingerprint)
        XCTAssertThrowsError(try run.authorize(request.fingerprint, .synthetic, []))
        try run.authorize(certificate, .synthetic, [])
        _ = try await first.client.launchDesktop(id: run.id, endpoint: first.endpoint,
                                                 width: 1280, height: 720, fps: 60, bitrateKbps: 15_000)
        XCTAssertEqual(host.status, .inSession)
        try run.revoke(certificate)
        XCTAssertTrue(run.pairedCertificates().isEmpty)
        XCTAssertEqual(host.status, .available)
    }

    func testDeclineAndExpiryLeaveNoTrustOrReusableDecision() async throws {
        let now = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(), now: { now.withLock { $0 } }))
        let run = try await host.startLoopback(name: "Studio")
        defer { host.stop() }
        let first = try Attempt(run)
        defer { first.task.cancel() }
        let (declined, pin) = try await first.pending(on: run)
        try run.decidePairing(declined.id, nil)
        try await first.expectFailure(.pairingRejected, on: run)
        XCTAssertNil(run.pendingPairing())

        let second = try Attempt(run)
        defer { second.task.cancel() }
        let (current, nextPIN) = try await second.pending(on: run)
        XCTAssertNotEqual(declined.id, current.id)
        XCTAssertThrowsError(try run.decidePairing(declined.id, pin))
        now.withLock { $0 = $0.advanced(by: .seconds(89)) }
        XCTAssertEqual(run.pendingPairing(), current)
        now.withLock { $0 = $0.advanced(by: .seconds(1)) }
        XCTAssertThrowsError(try run.decidePairing(current.id, nextPIN)) {
            XCTAssertEqual($0 as? HostPairing.Failure, .expired)
        }
        try await second.expectFailure(.pairingRejected, on: run)
        XCTAssertNil(run.pendingPairing())
        XCTAssertEqual(host.status, .available)
    }

    func testStopClosesHeldRequestAndInvalidatesDecisionAcrossRestart() async throws {
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter()))
        let run = try await host.startLoopback(name: "Studio")
        defer { host.stop() }
        let attempt = try Attempt(run)
        defer { attempt.task.cancel() }
        let (request, pin) = try await attempt.pending(on: run)
        host.stop()
        do {
            try await attempt.finish()
            XCTFail("Stopped host accepted a pairing")
        } catch is SessionError {
            XCTAssertTrue(attempt.store.load(run.id) == nil)
        }
        let restarted = try await host.startLoopback(name: "Studio")
        XCTAssertNil(run.pendingPairing())
        XCTAssertThrowsError(try run.decidePairing(request.id, pin))
        XCTAssertThrowsError(try restarted.decidePairing(request.id, pin))
        XCTAssertTrue(restarted.pairedCertificates().isEmpty)
    }
}
