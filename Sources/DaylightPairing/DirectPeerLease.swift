import Foundation
import os

/// A single attempt and its resulting connection share one revocation point.
/// Replace the cancellation hook as the attempt becomes a live transport.
package final class DirectPeerLease: Sendable {
    package let identity: DirectPeerIdentity

    private struct State {
        var revoked = false
        var stop: (@Sendable () -> Void)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    package init(_ identity: DirectPeerIdentity) {
        self.identity = identity
    }

    package func onRevoke(_ stop: @escaping @Sendable () -> Void) throws {
        let revoked = state.withLock {
            guard !$0.revoked else { return true }
            $0.stop = stop
            return false
        }
        if revoked {
            stop()
            throw CancellationError()
        }
    }

    /// Once true, never false again. Admission checks it on the host's queue.
    package var isRevoked: Bool { state.withLock { $0.revoked } }

    package func revoke() {
        let stop = state.withLock { value in
            value.revoked = true
            defer { value.stop = nil }
            return value.stop
        }
        stop?()
    }
}
