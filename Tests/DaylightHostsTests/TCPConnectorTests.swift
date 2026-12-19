import Network
import XCTest
@testable import DaylightHosts

final class TCPConnectorTests: XCTestCase {
    func testOnlySourcePortConflictsCanRetryAndBothAttemptsShareOneDeadline() async throws {
        var deadlines = [DispatchTime]()
        let conflict = try XCTUnwrap(TCPConnector.SourcePortConflict(.waiting(.posix(.EADDRINUSE))))
        do {
            try await TCPConnector.system.open(timeout: 5) { deadline, _ in
                deadlines.append(deadline)
                throw conflict
            }
            XCTFail("Ignored a persistent bind failure")
        } catch is TCPConnector.SourcePortConflict {}
        XCTAssertEqual(deadlines.count, 2)
        XCTAssertEqual(deadlines.first, deadlines.last)
        XCTAssertNil(TCPConnector.SourcePortConflict(.failed(.posix(.EADDRNOTAVAIL))))
        XCTAssertNil(TCPConnector.SourcePortConflict(.waiting(.posix(.ECONNREFUSED))))
        XCTAssertNil(TCPConnector.SourcePortConflict(.failed(.tls(-1))))
    }

    func testExpiredDeadlineAndCancellationPreventAReplacement() async throws {
        let conflict = try XCTUnwrap(TCPConnector.SourcePortConflict(.failed(.posix(.EADDRINUSE))))
        var attempts = 0
        do {
            try await TCPConnector.system.open(timeout: 0) { _, _ in
                attempts += 1
                throw conflict
            }
            XCTFail("Ignored an expired bind failure")
        } catch is TCPConnector.SourcePortConflict {}
        XCTAssertEqual(attempts, 1)

        let cancelled = Task {
            var attempts = 0
            do {
                try await TCPConnector.system.open(timeout: 5) { _, _ in
                    attempts += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw conflict
                }
                XCTFail("Ignored cancellation")
            } catch is CancellationError {}
            return attempts
        }
        let count = try await cancelled.value
        XCTAssertEqual(count, 1)
    }
}
