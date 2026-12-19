import CDaylightHost
import DaylightHosts
import dnssd
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightPairing

/// Record the selected service in memory. No DNS-SD calls or advertisements.
private final class RegistrationFixture: Sendable {
    private struct State {
        var record: HostDiscovery.Record?
        var callback: HostDiscovery.Report?
        var withdrawals = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var record: HostDiscovery.Record? { state.withLock { $0.record } }
    var withdrawals: Int { state.withLock { $0.withdrawals } }

    func registrar(timeout: DispatchTimeInterval = .seconds(5)) -> HostDiscovery {
        HostDiscovery(timeout: timeout) { [state] record, queue, report in
            dispatchPrecondition(condition: .onQueue(queue))
            state.withLock {
                XCTAssertNil($0.record)
                $0.record = record
                $0.callback = report
            }
            return {
                dispatchPrecondition(condition: .onQueue(queue))
                state.withLock { $0.withdrawals += 1 }
            }
        }
    }

    func reply(_ result: Result<Void, HostDiscovery.Failure>) {
        state.withLock { $0.callback }?(result)
    }

    func waitForRecord() async throws -> HostDiscovery.Record {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while record == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        return try XCTUnwrap(record)
    }
}

@MainActor
final class HostDiscoveryTests: LoopbackTestCase {
    func testNoRealRegistrationOnLoopbackOrUnscopedInterfaces() throws {
        XCTAssertThrowsError(try HostDiscovery.bonjour(on: .loopback)) {
            XCTAssertEqual($0 as? HostDiscovery.Failure, .invalidInterface)
        }
        for interface: UInt32 in [0, 0xffff_fffb, 0xffff_fffc, 0xffff_fffd, 0xffff_fffe, 0xffff_ffff] {
            XCTAssertThrowsError(try HostDiscovery.Record(name: "Mac", interface: interface, port: 47989))
        }
        let name = String(repeating: "é", count: 31)
        let good = try HostDiscovery.Record(name: name + "A", interface: 7, port: 47989)
        XCTAssertEqual(good.interface, 7)
        for bad in ["", name + "é", "Mac\0Office"] {
            XCTAssertThrowsError(try HostDiscovery.Record(name: bad, interface: 7, port: 47989))
        }
        XCTAssertThrowsError(try HostDiscovery.Record(name: "Mac", interface: 7, port: 0))
    }

    func testVerifiedLookupAndPairingUseTheReadyPortAndLosingTheRecordEndsTheSession() async throws {
        let fixture = RegistrationFixture()
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        let finished = OSAllocatedUnfairLock(initialState: false)
        let start = Task {
            let run = try await runtime.listen(name: "Studio & Lab", streaming: true, sharing: true,
                                               discovery: fixture.registrar())
            finished.withLock { $0 = true }
            return run
        }
        defer { start.cancel() }
        let record = try await fixture.waitForRecord()
        XCTAssertEqual(record.name, "Studio & Lab")
        XCTAssertEqual(record.interface, if_nametoindex("lo0"))
        XCTAssertEqual(record.type, "_nvstream._tcp")
        XCTAssertEqual(record.domain, "local.")
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(record.port))
        let info = try await SunshineClient().serverInfo(at: endpoint)
        XCTAssertFalse(finished.withLock { $0 })
        fixture.reply(.success(()))
        let run = try await start.value
        XCTAssertEqual(UUID(uuidString: info.id), run.id)
        XCTAssertEqual(record.port, run.port)
        XCTAssertNotNil(run.streamPort)
        fixture.reply(.success(()))
        let client = SunshineSessionClient(store: IsolatedPairings())
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
        let certificate = try XCTUnwrap(run.pairedCertificates().first)
        try run.authorize(certificate, .synthetic, [.sendText])
        _ = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280, height: 720,
                                           fps: 60, bitrateKbps: 15_000)
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
        fixture.reply(.failure(.withdrawn))
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_STOPPED))
        XCTAssertThrowsError(try run.authorize(certificate, .synthetic, []))
        XCTAssertEqual(fixture.withdrawals, 1)

        // Late notifications from the previous generation cannot stop a replacement.
        _ = try await runtime.listen(name: "Studio", streaming: true, sharing: false)
        fixture.reply(.failure(.registration(-1)))
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_AVAILABLE))
        XCTAssertEqual(fixture.withdrawals, 1)
    }

    func testImmediateFailureAndRejectedRecordLeaveTheHostStopped() async throws {
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        let failure = HostDiscovery { _, _, _ in throw HostDiscovery.Failure.registration(-1) }
        for invalidName in [true, false] {
            do {
                let name = invalidName ? String(repeating: "A", count: 64) : "Mac"
                _ = try await runtime.listen(name: name, streaming: true, sharing: true, discovery: failure)
                XCTFail("Unexpected discovery success")
            } catch {
                XCTAssertEqual(error as? HostDiscovery.Failure, invalidName ? .invalidRecord : .registration(-1))
                XCTAssertEqual(runtime.status, UInt8(DL_HOST_STOPPED))
            }
        }
    }

    func testFailureTimeoutStopAndCancellationReleasePendingStartExactlyOnce() async throws {
        enum Event { case conflict, timeout, stop, cancellation }
        let conflict = DNSServiceErrorType(kDNSServiceErr_NameConflict)
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        for event in [Event.conflict, .timeout, .stop, .cancellation] {
            let fixture = RegistrationFixture()
            let discovery = fixture.registrar(timeout: event == .timeout ? .milliseconds(100) : .seconds(5))
            let start = Task {
                try await runtime.listen(name: "Mac", streaming: true, sharing: false, discovery: discovery)
            }
            defer { start.cancel() }
            _ = try await fixture.waitForRecord()
            switch event {
            case .conflict: fixture.reply(.failure(.registration(conflict)))
            case .timeout: break
            case .stop: runtime.stop()
            case .cancellation: start.cancel()
            }
            do {
                _ = try await start.value
                XCTFail("Incomplete registration succeeded")
            } catch {
                switch event {
                case .conflict: XCTAssertEqual(error as? HostDiscovery.Failure, .registration(conflict))
                case .timeout: XCTAssertEqual(error as? HostDiscovery.Failure, .timeout)
                case .stop, .cancellation: XCTAssertTrue(error is CancellationError)
                }
            }
            fixture.reply(.success(()))
            runtime.stop()
            XCTAssertEqual(fixture.withdrawals, 1)
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_STOPPED))
        }
    }

    func testDroppingTheRuntimeWithdrawsEvenIfTheCallerRetainsTheRun() async throws {
        let fixture = RegistrationFixture()
        weak var released: HostRuntime?
        let run: HostRun
        do {
            let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
            released = runtime
            let start = Task {
                try await runtime.listen(name: "Mac", streaming: false, sharing: false, discovery: fixture.registrar())
            }
            _ = try await fixture.waitForRecord()
            fixture.reply(.success(()))
            run = try await start.value
        }
        XCTAssertNil(released)
        XCTAssertEqual(fixture.withdrawals, 1)
        XCTAssertThrowsError(try run.approve("2380"))
    }
}
