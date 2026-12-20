import DaylightDiscovery
import Foundation

/// Renew only while this host is running. Losing the directory must never
/// take down LAN sessions. A crashed or disconnected host expires in 30 s.
@MainActor
final class AccountPresence {
    private var publication: Task<Void, Never>?

    func update(directory: AccountDiscovery?, id: UUID?, name: String) {
        stop()
        guard let directory, let id else { return }
        let previous = publication
        publication = Task {
            // Finish the old DELETE before reusing this identity on rapid
            // restarts or after a credential change.
            await previous?.value
            guard !Task.isCancelled else { return }
            while !Task.isCancelled {
                do {
                    try await directory.publish(id: id, name: name)
                } catch AccountDiscovery.Failure.httpStatus(401) {
                    // A different credential starts a new publication.
                    break
                } catch AccountDiscovery.Failure.invalidHost {
                    break
                } catch {
                    // Transient failures retry at the next refresh.
                }
                do { try await Task.sleep(for: .seconds(10)) }
                catch { break }
            }
            // Cleanup needs a fresh task because publish/sleep was cancelled.
            await Task { try? await directory.withdraw(id: id) }.value
        }
    }

    func stop() { publication?.cancel() }
    deinit { publication?.cancel() }
}
