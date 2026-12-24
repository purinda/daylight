#if arch(arm64)
import Foundation

/// The account directory's HTTPS origin, configured at build time. Neither a
/// host listing nor an environment override may redirect a login.
struct AccountOrigin: Equatable, Sendable {
    let url: URL

    init?(info: [String: Any]) {
        guard let raw = info["DaylightAccountOrigin"] as? String,
              let url = URL(string: raw), url.scheme == "https",
              let host = url.host(percentEncoded: true), !host.isEmpty,
              !host.contains("%"), raw == "https://" + host else { return nil }
        self.url = url
    }
}
#endif
