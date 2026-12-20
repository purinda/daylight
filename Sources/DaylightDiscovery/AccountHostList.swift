import Combine
import Foundation

/// Account presence is advisory. Saved devices keep their own pairing and identity.
@MainActor
package final class AccountHostList: ObservableObject {
    package enum State: Equatable, Sendable {
        case disabled
        case loading
        case ready([AccountHost])
        case unavailable
    }

    @Published package private(set) var state: State = .disabled

    private let fetch: @MainActor (AccountDiscovery) async throws -> [AccountHost]
    private let sleep: @MainActor (Duration) async throws -> Void
    private var discovery: AccountDiscovery?
    private var ownID: UUID?
    private var active = false
    private var poll: Task<Void, Never>?

    package convenience init() {
        self.init(fetch: { try await $0.hosts() }, sleep: { try await Task.sleep(for: $0) })
    }

    init(fetch: @escaping @MainActor (AccountDiscovery) async throws -> [AccountHost],
         sleep: @escaping @MainActor (Duration) async throws -> Void) {
        self.fetch = fetch
        self.sleep = sleep
    }

    deinit { poll?.cancel() }

    package func configure(discovery: AccountDiscovery?, ownID: UUID? = nil) {
        guard self.discovery !== discovery || self.ownID != ownID else { return }
        self.discovery = discovery
        self.ownID = ownID
        if active { restart() }
    }

    package func start() {
        guard !active else { return }
        active = true
        restart()
    }

    package func stop() {
        active = false
        poll?.cancel()
        poll = nil
        state = .disabled
    }

    package func retry() {
        guard state == .unavailable else { return }
        restart()
    }

    package func host(id: UUID) -> AccountHost? {
        guard case .ready(let hosts) = state else { return nil }
        return hosts.first { $0.id == id }
    }

    package func unsavedHosts(excluding savedIDs: Set<UUID>) -> [AccountHost] {
        guard case .ready(let hosts) = state else { return [] }
        return hosts.filter { !savedIDs.contains($0.id) }
    }

    private func restart() {
        poll?.cancel()
        poll = nil
        guard let discovery else {
            state = .disabled
            return
        }
        state = .loading
        poll = Task { [weak self, fetch, sleep, ownID] in
            while !Task.isCancelled {
                let next: State
                do {
                    let hosts = try await fetch(discovery)
                    next = .ready(hosts.filter { $0.id != ownID })
                } catch {
                    next = .unavailable
                }
                // A request may finish after a stop, sign-out, or account switch.
                guard !Task.isCancelled else { return }
                if self?.state != next { self?.state = next }
                do { try await sleep(.seconds(10)) }
                catch { return }
            }
        }
    }
}
