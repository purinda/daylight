import Combine
import Foundation

public struct DiscoveredComputer: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: Int

    public init(id: String, name: String, host: String, port: Int) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
    }

    init?(service: Service, target: Target) {
        guard target.port != 0, let host = target.normalizedHost else { return nil }
        let separators = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        let name = service.name.components(separatedBy: separators)
            .filter { !$0.isEmpty }.joined(separator: " ")
        // The service type and domain are fixed. The instance persists across
        // interfaces and changes to the advertised SRV target.
        self.init(id: service.key.instance, name: name.isEmpty ? host : name,
                  host: host, port: Int(target.port))
    }
}

private extension Target {
    var normalizedHost: String? {
        var value = host.lowercased()
        if value.hasSuffix(".") { value.removeLast() }
        if value.contains(":") {
            if value.hasPrefix("["), value.hasSuffix("]") {
                value = String(value.dropFirst().dropLast())
            }
            var address = in6_addr()
            return !value.utf8.contains(0) && inet_pton(AF_INET6, value, &address) == 1 ? value : nil
        }
        guard !value.isEmpty, value.utf8.count <= 253 else { return nil }
        for label in value.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-",
                  label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
            else { return nil }
        }
        return value
    }
}

@MainActor
public final class ComputerDiscovery: ObservableObject {
    @Published public private(set) var computers: [DiscoveredComputer] = []
    @Published public private(set) var message: String? = nil

    private final class Session {
        var browser: AnyCancellable?
        var resolutions: [Service.Key: Resolution] = [:]
    }

    private final class Resolution {
        var query: AnyCancellable?
        var computer: DiscoveredComputer?
        var failed = false
    }

    private let client: any BonjourClient
    private var session: Session?

    public convenience init() {
        self.init(client: SunshineBonjour())
    }

    init(client: any BonjourClient) {
        self.client = client
    }

    public func start() {
        guard session == nil else { return }
        let current = Session()
        session = current
        message = nil
        current.browser = client.browse { [weak self, weak current] result in
            guard let self, let current, self.session === current else { return }
            switch result {
            case .success(.added(let service)):
                self.resolve(service, in: current)
            case .success(.removed(let service)):
                current.resolutions[service.key] = nil
                self.refresh(current)
            case .failure(let error):
                self.fail(error)
            }
        }
    }

    public func stop() {
        session = nil
        computers = []
        message = nil
    }

    // Keep listening for SRV changes until removal, even after a successful
    // reply. A reappearance gets its own lookup and cannot inherit old replies.
    private func resolve(_ service: Service, in current: Session) {
        let key = service.key
        if let existing = current.resolutions[key], !existing.failed { return }
        let lookup = Resolution()
        current.resolutions[key] = lookup
        lookup.query = client.resolve(service) { [weak self, weak lookup] result in
            guard let self, let lookup, !lookup.failed, let session = self.session,
                  session.resolutions[key] === lookup else { return }
            switch result {
            case .success(let target):
                lookup.computer = DiscoveredComputer(service: service, target: target)
            case .failure(let error):
                if error.accessDenied {
                    self.fail(error)
                    return
                }
                lookup.failed = true
                lookup.query = nil
                lookup.computer = nil
            }
            self.refresh(session)
        }
    }

    private func refresh(_ current: Session) {
        // Prefer the lowest available interface index, independent of reply
        // order. Removing one route leaves other resolved routes available.
        var instances: [String: DiscoveredComputer] = [:]
        for (_, lookup) in current.resolutions.sorted(by: { $0.key.interface > $1.key.interface }) {
            guard let computer = lookup.computer else { continue }
            instances[computer.id] = computer
        }
        var endpoints = Set<String>()
        let rows = instances.values.sorted {
            ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id)
        }.filter { endpoints.insert("\($0.host):\($0.port)").inserted }
        if rows != computers { computers = rows }
        let failed = rows.isEmpty && current.resolutions.values.contains { $0.failed }
        let notice = failed ? String(localized: "Couldn’t resolve a computer. Check that Sunshine is running or enter its address manually.") : nil
        if message != notice { message = notice }
    }

    private func fail(_ error: BonjourFailure) {
        session = nil
        computers = []
        message = error.accessDenied
            ? String(localized: "Allow Daylight in System Settings → Privacy & Security → Local Network, then try again.")
            : String(localized: "Bonjour discovery failed. Check your network and try again, or enter the computer’s address manually.")
    }
}
