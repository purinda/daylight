import DaylightDiscovery

/// What hosting needs to meet paired devices over the internet. Creating it
/// contacts nothing. Tests meet devices in memory instead.
struct HostInternetSource: Sendable {
    /// Answers one run's invitations, collected from this Mac's account
    /// listing, by meeting each verified device.
    var answer: @MainActor @Sendable (HostRun, AccountDiscovery, StunServer) -> DirectWakeService
    /// Encodes and sends a desktop admitted over the internet.
    var media: DirectHostMediaFactory

    static let live = Self(answer: { run, directory, stun in
        DirectWakeService(run: run, requests: directory.connectionRequests(for: run.id), stun: stun) {
            try await directory.answerConnectionRequest($0, for: run.id, payload: $1)
        }
    }, media: DirectMediaSender.make)
}
