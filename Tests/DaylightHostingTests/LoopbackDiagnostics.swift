import Foundation
@testable import DaylightPairing

/// XCTest can format a POSIXErrorCode as just its type name. Preserve the
/// numeric reason on failure without logging endpoints, requests or payloads.
@MainActor
func withLoopbackDiagnostics(cycle: Int = 1, _ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch {
        if let failure = error as? StartupFailure {
            print("loopback cycle=\(cycle) \(failure.localizedDescription)")
        } else if let failure = error as? SessionError, case .network(let code) = failure {
            print("loopback cycle=\(cycle) posix=\(code.rawValue)")
        } else {
            print("loopback cycle=\(cycle) errorType=\(type(of: error))")
        }
        throw error
    }
}
