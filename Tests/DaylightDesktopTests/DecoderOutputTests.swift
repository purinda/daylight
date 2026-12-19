import CoreVideo
import XCTest
@testable import DaylightDesktop

final class DecoderOutputTests: XCTestCase {
    private let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)

    private func pixels() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }

    private func fill(_ output: inout DecoderOutput) {
        for _ in 0..<3 {
            guard case .accepted = output.reserve(now: start) else { return XCTFail("Expected a free slot") }
        }
    }

    func testColdSubmissionsShareOneDeadlineAndNeverExceedThreeFrames() throws {
        let image = try pixels()
        var output = DecoderOutput()
        fill(&output)
        guard case .awaitingCapacity(let first, let deadline) = output.reserve(now: start) else {
            return XCTFail("The cold decoder discarded a picture")
        }
        XCTAssertEqual(deadline, start + .milliseconds(16))
        XCTAssertEqual(first.wait(timeout: .now()), .timedOut)
        guard case .rejected = output.reserve(now: start) else { return XCTFail("Admitted a second waiter") }

        output.complete(1, pixels: image)
        XCTAssertEqual(first.wait(timeout: .now()), .success)
        guard case .accepted = output.reserve(now: start + .milliseconds(4)),
              case .awaitingCapacity(let second, let sameDeadline) = output.reserve(now: start + .milliseconds(5))
        else { return XCTFail("Expected one returned slot") }
        XCTAssertEqual(sameDeadline, deadline)
        output.complete(2, pixels: image)
        XCTAssertEqual(second.wait(timeout: .now()), .success)
        guard case .accepted = output.reserve(now: deadline),
              case .rejected = output.reserve(now: deadline) else { return XCTFail("Extended the startup deadline") }

        output.complete(4, pixels: image)
        output.complete(3, pixels: image)
        XCTAssertEqual(output.latest?.number, 4)
    }

    func testOldCompletionCannotWakeNewWaiterAndFailureRejectsPicture() {
        var output = DecoderOutput(firstNumber: 21)
        fill(&output)
        guard case .awaitingCapacity(let ready, _) = output.reserve(now: start) else {
            return XCTFail("Expected to wait for the new configuration")
        }
        output.complete(20, pixels: nil)
        XCTAssertEqual(ready.wait(timeout: .now()), .timedOut)
        XCTAssertFalse(output.failed)
        output.complete(21, pixels: nil)
        XCTAssertEqual(ready.wait(timeout: .now()), .success)
        XCTAssertTrue(output.failed)
        guard case .rejected = output.reserve(now: start) else { return XCTFail("Ignored a decode failure") }
    }

    func testFullQueueAfterStartupStillRejectsImmediately() throws {
        var output = DecoderOutput()
        guard case .accepted = output.reserve(now: start) else { return XCTFail("Expected a free slot") }
        output.complete(1, pixels: try pixels())
        fill(&output)
        guard case .rejected = output.reserve(now: start) else { return XCTFail("Waited during steady playback") }
    }
}
