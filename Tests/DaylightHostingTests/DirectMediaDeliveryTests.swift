import CoreMedia
import os
import XCTest
@testable import DaylightHosting

/// Pictures reach the decoder in order, a bounded number at a time, while
/// feedback and failure stay responsive to a decoder that blocks. Waiting
/// uses gates and expectations, never fixed sleeps. Pictures are synthetic.
final class DirectMediaDeliveryTests: XCTestCase {
    /// A decoder that records each picture it is offered and can hold one
    /// until the test opens its gate.
    private final class GatedDecoder: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (offered: [UInt32](), refuse: Set<UInt32>(),
                                                                hold: Set<UInt32>()))
        private let gate = DispatchSemaphore(value: 0)
        /// Signalled each time a held picture starts decoding.
        let entered = DispatchSemaphore(value: 0)

        init(hold: Set<UInt32> = [], refuse: Set<UInt32> = []) {
            state.withLock {
                $0.hold = hold
                $0.refuse = refuse
            }
        }

        /// Frame numbers in the order the decoder was offered them.
        var offered: [UInt32] { state.withLock { $0.offered } }

        func open() { gate.signal() }

        var decode: DirectMediaDelivery.Decode {
            { [self] bytes, _ in
                let frame = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                let (held, refused) = state.withLock { state in
                    state.offered.append(frame)
                    return (state.hold.contains(frame), state.refuse.contains(frame))
                }
                if held {
                    entered.signal()
                    gate.wait()
                }
                return !refused
            }
        }
    }

    private struct Delivery {
        let delivery: DirectMediaDelivery
        let decoder: GatedDecoder
        let control: OSAllocatedUnfairLock<[Data]>
        let failures: DirectMediaTestFailures
        /// Each picture the delivery reported as stopping decoding.
        let stopped: OSAllocatedUnfairLock<[UInt32]>
    }

    private func delivery(_ decoder: GatedDecoder, controlled: (@Sendable (Data) -> Void)? = nil,
                          failed: (@Sendable (Error) -> Void)? = nil) -> Delivery {
        let control = OSAllocatedUnfairLock(initialState: [Data]())
        let failures = DirectMediaTestFailures()
        let stopped = OSAllocatedUnfairLock(initialState: [UInt32]())
        let delivery = DirectMediaDelivery(codec: .h264, decode: decoder.decode, control: { message in
            control.withLock { $0.append(message) }
            controlled?(message)
        }, failure: { error in
            failures.record(error)
            failed?(error)
        }, refusal: { frame in stopped.withLock { $0.append(frame) } })
        return Delivery(delivery: delivery, decoder: decoder, control: control, failures: failures,
                        stopped: stopped)
    }

    private static func picture(_ frame: UInt32, keyframe: Bool = false) -> DirectVideoReceiver.Picture {
        var bytes = Data(count: 4)
        bytes.withUnsafeMutableBytes { $0.storeBytes(of: frame, as: UInt32.self) }
        return DirectVideoReceiver.Picture(bytes: bytes, frame: frame, keyframe: keyframe, ticks: 0)
    }

    /// Wait for a condition another queue makes true, without a fixed sleep.
    private func wait(_ message: String, timeout: TimeInterval = 2, _ condition: @escaping () -> Bool) {
        let met = expectation(description: message)
        let poll = DispatchSource.makeTimerSource(queue: .global())
        poll.schedule(deadline: .now(), repeating: .milliseconds(2))
        poll.setEventHandler {
            if condition() {
                poll.cancel()
                met.fulfill()
            }
        }
        poll.resume()
        wait(for: [met], timeout: timeout)
        poll.cancel()
    }

    func testABlockedDecoderNeitherHoldsUpFeedbackNorKeepsEveryPicture() {
        let decoder = GatedDecoder(hold: [1])
        let fixture = delivery(decoder)
        defer {
            decoder.open()
            fixture.delivery.stop()
        }
        fixture.delivery.picture(Self.picture(1, keyframe: true))
        XCTAssertEqual(decoder.entered.wait(timeout: .now() + 2), .success)
        for frame in UInt32(2)...121 { fixture.delivery.picture(Self.picture(frame)) }
        // Feedback for the host goes out while the decoder holds picture 1.
        fixture.delivery.send(Data([1]))
        wait("Feedback waited behind a blocked decode") { fixture.control.withLock { $0 } == [Data([1])] }
        // Eight pictures may wait. The ninth found no room: the chain was
        // stale, so it went with them and the rest were discarded until a keyframe.
        XCTAssertEqual(fixture.delivery.statistics.discarded, 120)
        XCTAssertEqual(fixture.stopped.withLock { $0 }, [10], "The newest dropped picture stopped decoding")
        decoder.open()
        // The keyframe answering the request decodes next, then what follows it.
        fixture.delivery.picture(Self.picture(122, keyframe: true))
        fixture.delivery.picture(Self.picture(123))
        wait("Decoding did not resume at a keyframe") { decoder.offered.count == 3 }
        fixture.delivery.stop()
        XCTAssertEqual(decoder.offered, [1, 122, 123])
        XCTAssertEqual(fixture.delivery.statistics.decoded, 3)
        XCTAssertFalse(fixture.delivery.statistics.awaitingKeyframe)
    }

    func testAFailureReachesTheOwnerWhileADecodeIsBlockedAndNoPictureFollowsIt() {
        let decoder = GatedDecoder(hold: [1])
        let fixture = delivery(decoder)
        defer {
            decoder.open()
            fixture.delivery.stop()
        }
        fixture.delivery.picture(Self.picture(1, keyframe: true))
        XCTAssertEqual(decoder.entered.wait(timeout: .now() + 2), .success)
        for frame in UInt32(2)...5 { fixture.delivery.picture(Self.picture(frame)) }
        fixture.delivery.send(Data([1]))
        fixture.delivery.fail(DirectMediaError.link)
        wait("The failure waited behind a blocked decode") { !fixture.failures.errors.isEmpty }
        // Feedback sent before the failure went first.
        XCTAssertEqual(fixture.control.withLock { $0 }, [Data([1])])
        fixture.delivery.send(Data([2]))
        fixture.delivery.picture(Self.picture(6, keyframe: true))
        decoder.open()
        fixture.delivery.stop()
        XCTAssertEqual(decoder.offered, [1], "No picture was offered after the failure")
        XCTAssertEqual(fixture.control.withLock { $0 }, [Data([1])], "No feedback followed the failure")
        XCTAssertEqual(fixture.failures.errors.map { $0 as? DirectMediaError }, [.link])
    }

    func testStopDropsWaitingPicturesAndWaitsOnlyForTheDecodeInProgress() {
        let decoder = GatedDecoder(hold: [1])
        let fixture = delivery(decoder)
        fixture.delivery.picture(Self.picture(1, keyframe: true))
        XCTAssertEqual(decoder.entered.wait(timeout: .now() + 2), .success)
        for frame in UInt32(2)...6 { fixture.delivery.picture(Self.picture(frame)) }
        let stopped = expectation(description: "Stop returned")
        DispatchQueue.global().async {
            fixture.delivery.stop()
            stopped.fulfill()
        }
        // Stop drops what waits at once, then waits for picture 1.
        wait("Stop kept the waiting pictures") { fixture.delivery.statistics.discarded == 5 }
        decoder.open()
        wait(for: [stopped], timeout: 2)
        XCTAssertEqual(decoder.offered, [1])
        fixture.delivery.picture(Self.picture(7, keyframe: true))
        fixture.delivery.send(Data([1]))
        fixture.delivery.stop()
        XCTAssertEqual(decoder.offered, [1], "Nothing is offered after stop")
        XCTAssertEqual(fixture.control.withLock { $0 }, [])
    }

    func testCancelNeverWaitsForAStuckDecodeYetStopStillDoes() {
        let decoder = GatedDecoder(hold: [1])
        let fixture = delivery(decoder)
        defer {
            decoder.open()
            fixture.delivery.stop()
        }
        fixture.delivery.picture(Self.picture(1, keyframe: true))
        XCTAssertEqual(decoder.entered.wait(timeout: .now() + 2), .success)
        for frame in UInt32(2)...6 { fixture.delivery.picture(Self.picture(frame)) }
        // Cancel returns while picture 1 is still held, having dropped what waits.
        let cancelled = expectation(description: "Cancel waited for a stuck decode")
        DispatchQueue.global().async {
            fixture.delivery.cancel()
            cancelled.fulfill()
        }
        wait(for: [cancelled], timeout: 2)
        XCTAssertEqual(fixture.delivery.statistics.discarded, 5)
        // Nothing starts once it has returned.
        fixture.delivery.picture(Self.picture(7, keyframe: true))
        fixture.delivery.send(Data([1]))
        fixture.delivery.fail(DirectMediaError.link)
        // Stop, which callers use to know no callback still runs, waits for picture 1.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) { decoder.open() }
        fixture.delivery.stop()
        XCTAssertEqual(fixture.delivery.statistics.decoded, 1, "Stop returned with a decode still running")
        XCTAssertEqual(decoder.offered, [1], "A picture was offered after cancel")
        XCTAssertEqual(fixture.control.withLock { $0 }, [], "Feedback went out after cancel")
        XCTAssertTrue(fixture.failures.errors.isEmpty, "A failure was delivered after cancel")
    }

    func testARefusedPictureDropsItsDependentsButNotANewerKeyframe() {
        // Picture 2 is refused while 3 and 4 wait: they depend on it.
        let decoder = GatedDecoder(hold: [2, 6], refuse: [2, 6])
        let fixture = delivery(decoder)
        defer {
            decoder.open()
            fixture.delivery.stop()
        }
        fixture.delivery.picture(Self.picture(1, keyframe: true))
        fixture.delivery.picture(Self.picture(2))
        XCTAssertEqual(decoder.entered.wait(timeout: .now() + 2), .success)
        fixture.delivery.picture(Self.picture(3))
        fixture.delivery.picture(Self.picture(4))
        decoder.open()
        wait("No refusal") { fixture.stopped.withLock { $0 } == [2] }
        XCTAssertTrue(fixture.delivery.statistics.awaitingKeyframe)
        // Dependent pictures arriving later are discarded too, until a keyframe.
        fixture.delivery.picture(Self.picture(5, keyframe: true))
        // Picture 6 is refused while keyframe 7 and its dependent 8 wait.
        fixture.delivery.picture(Self.picture(6))
        XCTAssertEqual(decoder.entered.wait(timeout: .now() + 2), .success)
        fixture.delivery.picture(Self.picture(7, keyframe: true))
        fixture.delivery.picture(Self.picture(8))
        decoder.open()
        wait("Decoding did not resume at the waiting keyframe") { fixture.delivery.statistics.decoded == 4 }
        XCTAssertEqual(decoder.offered, [1, 2, 5, 6, 7, 8])
        XCTAssertEqual(fixture.stopped.withLock { $0 }, [2, 6])
        let counters = fixture.delivery.statistics
        XCTAssertEqual(counters.decoded, 4)
        XCTAssertEqual(counters.refused, 2)
        XCTAssertEqual(counters.discarded, 2)
        XCTAssertFalse(counters.awaitingKeyframe)
    }

    func testAKeyframeReplacesPicturesStillWaiting() {
        let decoder = GatedDecoder(hold: [1])
        let fixture = delivery(decoder)
        defer {
            decoder.open()
            fixture.delivery.stop()
        }
        fixture.delivery.picture(Self.picture(1, keyframe: true))
        XCTAssertEqual(decoder.entered.wait(timeout: .now() + 2), .success)
        for frame in UInt32(2)...5 { fixture.delivery.picture(Self.picture(frame)) }
        fixture.delivery.picture(Self.picture(6, keyframe: true))
        fixture.delivery.picture(Self.picture(7))
        decoder.open()
        wait("The keyframe did not decode") { decoder.offered.count == 3 }
        XCTAssertEqual(decoder.offered, [1, 6, 7])
        XCTAssertEqual(fixture.delivery.statistics.discarded, 4)
        XCTAssertEqual(fixture.stopped.withLock { $0 }, [], "Nothing stopped decoding")
    }

    func testStopFromInsideEachCallbackReturns() {
        // From a decode.
        let holder = OSAllocatedUnfairLock<DirectMediaDelivery?>(initialState: nil)
        let offered = OSAllocatedUnfairLock(initialState: 0)
        let decoding = DirectMediaDelivery(codec: .h264, decode: { _, _ in
            offered.withLock { $0 += 1 }
            holder.withLock { $0 }?.stop()
            return true
        }, control: { _ in }, failure: { _ in }, refusal: { _ in })
        holder.withLock { $0 = decoding }
        for frame in UInt32(1)...3 { decoding.picture(Self.picture(frame, keyframe: frame == 1)) }
        wait("The decode never ran") { offered.withLock { $0 } == 1 }
        decoding.stop()
        XCTAssertEqual(offered.withLock { $0 }, 1)
        holder.withLock { $0 = nil }
        // From feedback and from the failure.
        let other = OSAllocatedUnfairLock<DirectMediaDelivery?>(initialState: nil)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let controlling = DirectMediaDelivery(codec: .h264, decode: { _, _ in true }, control: { _ in
            calls.withLock { $0 += 1 }
            other.withLock { $0 }?.stop()
        }, failure: { _ in calls.withLock { $0 += 1 } }, refusal: { _ in })
        other.withLock { $0 = controlling }
        controlling.send(Data([1]))
        controlling.send(Data([2]))
        controlling.fail(DirectMediaError.link)
        wait("Feedback never went out") { calls.withLock { $0 } >= 1 }
        controlling.stop()
        XCTAssertEqual(calls.withLock { $0 }, 1, "Nothing followed a stop from inside feedback")
        other.withLock { $0 = nil }
    }

    // MARK: Through the receiver

    func testAReceiverWithABlockedDecoderKeepsReportingAndStopsWithoutDecodingWhatWaited() async throws {
        let (host, link) = DirectMediaTestLink.pair()
        let feed = try DirectMediaTestFeed(host)
        let toHost = DirectMediaTestControl(), failures = DirectMediaTestFailures()
        let gate = DispatchSemaphore(value: 0)
        let offers = OSAllocatedUnfairLock(initialState: 0)
        let receiver = try DirectMediaReceiver(configuration: .test(), link: link, video: { _, _ in
            if offers.withLock({ count -> Int in
                count += 1
                return count
            }) == 1 { gate.wait() }
            return true
        }, sendControl: toHost.send, failed: failures.record)
        defer {
            gate.signal()
            feed.stop()
            receiver.stop()
        }
        receiver.start()
        try feed.picture(keyframe: true)
        try await eventually { offers.withLock { $0 } == 1 }
        // The decoder holds the first picture while 120 more arrive.
        var frames = [UInt32]()
        for _ in 0..<120 { frames.append(try feed.picture(keyframe: false)) }
        try await eventually { receiver.statistics.pictures == 121 }
        let reports = toHost.reports.count
        try await eventually(timeout: .seconds(2), "Feedback waited behind a blocked decode") {
            toHost.reports.count >= reports + 3
        }
        // Eight pictures waited and the ninth found no room, so the stale
        // chain asks for a keyframe sent after that picture.
        guard case .keyframeRequest(let newest)? = toHost.keyframeRequests.first else {
            return XCTFail("No keyframe request for the stale chain")
        }
        XCTAssertGreaterThan(newest ?? 0, frames[8])
        gate.signal()
        receiver.stop()
        XCTAssertEqual(offers.withLock { $0 }, 1, "Stop decoded pictures that had waited")
        XCTAssertEqual(receiver.statistics.discarded, 120)
        XCTAssertTrue(failures.errors.isEmpty, "\(failures.errors)")
    }
}
