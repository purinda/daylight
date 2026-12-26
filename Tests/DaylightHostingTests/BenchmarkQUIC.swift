#if DAYLIGHT_HOST_METRICS
import Foundation
import Network
import XCTest
import os
@testable import DaylightHosting

/// Transfer reports on multiplexed flows may share counters or omit path data.
/// Keep the two views separate. Never delay sends or teardown to wait for one.
@MainActor
final class BenchmarkQUIC {
    struct Sample: Encodable, Sendable {
        let flow: String
        let fromMs, toMs: Int
        let durationMs, smoothedRTTMs, rttVarianceMs: Double
        let sentPackets, receivedPackets, sentBytes, receivedBytes, retransmittedBytes: UInt64
        let applicationSentBytes, applicationReceivedBytes: UInt64

        init(flow: String, from: Int, to: Int, report: NWConnection.DataTransferReport) {
            self.flow = flow
            fromMs = from
            toMs = to
            durationMs = report.duration * 1000
            let path = report.aggregatePathReport
            smoothedRTTMs = path.transportSmoothedRTT * 1000
            rttVarianceMs = path.transportRTTVariance * 1000
            sentPackets = path.sentIPPacketCount
            receivedPackets = path.receivedIPPacketCount
            sentBytes = path.sentTransportByteCount
            receivedBytes = path.receivedTransportByteCount
            retransmittedBytes = path.retransmittedTransportByteCount
            applicationSentBytes = path.sentApplicationByteCount
            applicationReceivedBytes = path.receivedApplicationByteCount
        }
    }

    private weak var transport: DirectTransport?
    private let completed = OSAllocatedUnfairLock(initialState: [Sample]())
    private let queue = DispatchQueue(label: "org.nerdstorm.daylight.benchmark.reports")
    private var pending = [String: NWConnection.PendingDataTransferReport]()
    private var previous = -1

    init(_ transport: DirectTransport) { self.transport = transport }

    func sample(elapsedMs: Int) {
        guard elapsedMs > previous else { return }
        for (flow, report) in pending {
            report.collect(queue: queue) { [completed, previous] data in
                let sample = Sample(flow: flow, from: previous, to: elapsedMs, report: data)
                completed.withLock { $0.append(sample) }
            }
        }
        pending.removeAll(keepingCapacity: true)
        previous = elapsedMs
        guard let transport else { return }
        for (flow, connection) in [("control", transport.connection), ("media", transport.benchmarkDatagramConnection)]
            where connection.state == .ready {
            pending[flow] = connection.startDataTransferReport()
        }
    }

    func measurements() -> [Sample] {
        completed.withLock { $0 }.sorted { ($0.fromMs, $0.flow) < ($1.fromMs, $1.flow) }
    }
}

final class BenchmarkQUICTests: XCTestCase {
    @MainActor
    func testReportsKeepFlowAndIntervalSeparateAndSkipDuplicatePolls() async throws {
        let (host, client) = try await DirectLoopbackPeers().connect()
        defer { host.stop(); client.stop() }
        let monitor = BenchmarkQUIC(host)
        monitor.sample(elapsedMs: 0)
        monitor.sample(elapsedMs: 0)
        try await Task.sleep(for: .milliseconds(30))
        monitor.sample(elapsedMs: 30)
        let deadline = ContinuousClock.now + .seconds(2)
        while monitor.measurements().count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let samples = monitor.measurements()
        XCTAssertEqual(samples.map(\.flow), ["control", "media"])
        XCTAssertTrue(samples.allSatisfy { $0.fromMs == 0 && $0.toMs == 30 })
        XCTAssertNoThrow(try JSONEncoder().encode(samples))
    }
}
#endif
