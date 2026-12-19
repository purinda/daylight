import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

/// XCTest prints POSIXErrorCode as its type name when a test throws.
/// Report only the original transport reason and locally defined stage.
/// Keep XCTest's failure, source location and stack intact.
class LoopbackTestCase: XCTestCase {
    override func record(_ issue: XCTIssue) {
        if let error = issue.associatedError, let detail = Self.transportDetail(error) {
            print("loopback \(detail)")
        }
        super.record(issue)
    }

    static func transportDetail(_ error: Error) -> String? {
        if let sharing = error as? SharingTransportError {
            switch sharing {
            case .network(let code): return "phase=SHARE posix=\(code.rawValue)"
            case .tls(let status): return "phase=SHARE tls=\(status)"
            case .timeout: return "phase=SHARE timeout"
            default: return nil
            }
        }
        let failure = error as? StartupFailure
        guard let reason = failure?.cause ?? (error as? SessionError) else { return nil }
        let detail: String
        switch reason {
        case .network(let code): detail = "posix=\(code.rawValue)"
        case .nameLookup(let code): detail = "dns=\(code)"
        case .unavailable(let code): detail = "network=\(code)"
        case .connectionLost: detail = "lost"
        case .timedOut: detail = "timeout"
        case .localNetworkDenied: detail = "denied"
        case .tls: detail = "tls"
        default: return nil
        }
        guard let failure else { return detail }
        return "phase=\(failure.step.code) attempt=\(failure.attempt) \(detail)"
    }
}

@MainActor
func withLoopbackDiagnostics(cycle: Int, _ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch {
        print("loopback cycle=\(cycle) errorType=\(type(of: error))")
        throw error
    }
}
