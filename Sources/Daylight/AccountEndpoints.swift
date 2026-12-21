#if arch(arm64)
import DaylightHosting
import Foundation

/// The HTTPS origin and UDP endpoint are configured together at build time.
/// Neither a host listing nor an environment override may redirect a login.
struct AccountEndpoints: Equatable, Sendable {
    let origin: URL
    let rendezvous: DirectEndpoint

    init?(info: [String: Any]) {
        guard let raw = info["DaylightAccountOrigin"] as? String,
              let url = URL(string: raw), url.scheme == "https",
              let host = url.host(percentEncoded: true), !host.isEmpty,
              !host.contains("%"), raw == "https://" + host,
              let address = info["DaylightRendezvous"] as? String,
              let rendezvous = DirectEndpoint.publicEndpoint(address) else { return nil }
        self.origin = url
        self.rendezvous = rendezvous
    }
}
#endif
