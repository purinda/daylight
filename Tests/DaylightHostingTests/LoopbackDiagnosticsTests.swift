import XCTest
@testable import DaylightPairing

final class LoopbackDiagnosticsTests: LoopbackTestCase {
    func testBridgedTransportErrorsKeepNumericReasonAndAttempt() {
        let failure = StartupFailure(step: .lookup, cause: .network(.EHOSTUNREACH), attempt: 2)
        XCTAssertEqual(Self.transportDetail(failure as NSError),
                       "phase=LOOKUP attempt=2 posix=\(POSIXErrorCode.EHOSTUNREACH.rawValue)")
        XCTAssertEqual(Self.transportDetail(SessionError.network(.ENETDOWN) as NSError),
                       "posix=\(POSIXErrorCode.ENETDOWN.rawValue)")
        XCTAssertEqual(Self.transportDetail(SessionError.nameLookup(-65568)), "dns=-65568")
        XCTAssertEqual(Self.transportDetail(StartupFailure(step: .verify, cause: .timedOut)),
                       "phase=VERIFY attempt=1 timeout")
    }

    func testUnrelatedErrorsAndExpectedRejectionsAreIgnored() {
        let unrelated = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "private"])
        XCTAssertNil(Self.transportDetail(unrelated))
        XCTAssertNil(Self.transportDetail(SessionError.wrongPIN))
        XCTAssertNil(Self.transportDetail(StartupFailure(step: .launch, cause: .rejected(403))))
    }
}
