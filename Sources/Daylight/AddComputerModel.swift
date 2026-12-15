import Combine
import DaylightDiscovery
import DaylightHosts
import Foundation

@MainActor
final class AddComputerModel: ObservableObject {
    typealias Lookup = @Sendable (HostEndpoint) async throws -> ServerInfo

    @Published private(set) var selected: DiscoveredComputer?
    @Published private(set) var address = ""
    @Published private(set) var error: String?
    @Published private(set) var lookupTask: Task<Void, Never>?

    private let lookup: Lookup

    init(lookup: @escaping Lookup = { try await SunshineClient().serverInfo(at: $0) }) {
        self.lookup = lookup
    }

    var isChecking: Bool { lookupTask != nil }

    var canAdd: Bool {
        !isChecking && (selected != nil || !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func select(_ computer: DiscoveredComputer?) {
        guard !isChecking else { return }
        selected = computer
        if computer != nil { address = "" }
        error = nil
    }

    func editAddress(_ value: String) {
        guard !isChecking else { return }
        address = value
        selected = nil
        error = nil
    }

    func discoveryChanged(_ computers: [DiscoveredComputer]) {
        // A replacement advertisement can reuse the service ID with a different endpoint.
        guard let selected, !computers.contains(selected) else { return }
        cancel()
        self.selected = nil
        error = "That computer changed or disappeared. Select it again or enter its address."
    }

    func cancel() {
        lookupTask?.cancel()
        lookupTask = nil
    }

    func add(to library: ComputerLibrary, onSuccess: @escaping () -> Void) {
        guard canAdd else { return }
        let endpoint: HostEndpoint
        do {
            if let selected {
                endpoint = try HostEndpoint(host: selected.host, port: selected.port)
            } else {
                endpoint = try HostEndpoint(parsing: address.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        } catch {
            self.error = error.localizedDescription
            return
        }

        error = nil
        lookupTask = Task { [lookup] in
            do {
                try Task.checkCancellation()
                let info = try await lookup(endpoint)
                // Some transports still deliver a result after cancellation. A cancelled
                // request must never save or clear the state of a newer request.
                try Task.checkCancellation()
                try library.add(info, at: endpoint)
                lookupTask = nil
                onSuccess()
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                lookupTask = nil
            }
        }
    }
}
