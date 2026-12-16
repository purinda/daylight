import DaylightClipboard
import DaylightHosts
import Foundation

/// A saved Sunshine UUID is the lookup key. Also check the endpoint so a
/// change of address or port can't redirect an automatic SSH connection.
struct ClipboardAccount: Codable, Equatable {
    enum Startup: String, Codable {
        case manual, firstUse, automatic
    }
    let endpoint: HostEndpoint
    let user: String
    var startup: Startup
    var autoConnect: Bool { startup != .manual }

    @MainActor
    static func validUser(_ user: String, host: String) -> String? {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        return SharedClipboard.acceptsAccount(host: host, user: trimmed) ? trimmed : nil
    }
}

@MainActor
struct ClipboardPreferences {
    private let defaults: UserDefaults?
    private static let key = "sshClipboardAccounts"
    private var accounts: [String: ClipboardAccount]

    init(_ defaults: UserDefaults?) {
        self.defaults = defaults
        accounts = defaults?.data(forKey: Self.key).flatMap {
            try? PropertyListDecoder().decode([String: ClipboardAccount].self, from: $0)
        } ?? [:]
    }

    subscript(_ computer: SavedComputer) -> ClipboardAccount? {
        get {
            guard let entry = accounts[computer.id.uuidString], entry.endpoint == computer.endpoint,
                  ClipboardAccount.validUser(entry.user, host: entry.endpoint.host) == entry.user else { return nil }
            return entry
        }
        set {
            accounts[computer.id.uuidString] = newValue
            if accounts.isEmpty {
                defaults?.removeObject(forKey: Self.key)
            } else if let data = try? PropertyListEncoder().encode(accounts) {
                defaults?.set(data, forKey: Self.key)
            }
        }
    }
}
