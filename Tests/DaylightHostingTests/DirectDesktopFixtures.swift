import DaylightDiscovery
import DaylightPairing
import Foundation
import Network
import os
@testable import DaylightHosting

/// Stands in for a meeting over the internet. Each hands the host and
/// the client the two ends of one fresh authenticated loopback link, over a
/// lossy path if asked. `LoopbackInternet` has the real one.
actor DirectMeetingPoint {
    private struct Meeting {
        let peers: DirectLoopbackPeers
        let path: DirectLossyPath?
    }

    private let lossy: Bool
    private let wait: Duration
    private var pending: Meeting?
    /// Every path made so far, newest last.
    private(set) var paths = [DirectLossyPath]()

    /// - Parameter wait: how long a client waits for its host, as its
    ///   own attempt would.
    init(lossy: Bool = false, wait: Duration = .seconds(5)) {
        self.lossy = lossy
        self.wait = wait
    }

    func host() async throws -> DirectTransport {
        let peers = try DirectLoopbackPeers()
        let path = lossy ? try DirectLossyPath(to: peers.left) : nil
        if let path { paths.append(path) }
        pending = Meeting(peers: peers, path: path)
        return try await peers.open(hosting: true, peer: path?.back, timeout: .seconds(5))
    }

    /// Waits for the host to arrive, as both reach each other before either
    /// side dials.
    func client() async throws -> DirectTransport {
        let deadline = ContinuousClock.now + wait
        while pending == nil {
            guard ContinuousClock.now < deadline else { throw DirectError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let meeting = pending else { throw DirectError.timedOut }
        pending = nil
        // Let the host's listener bind before the first QUIC Initial.
        try await Task.sleep(for: .milliseconds(100))
        return try await meeting.peers.open(hosting: false, peer: meeting.path?.front, timeout: .seconds(5))
    }
}

/// Carries wake requests in memory, as the account directory does, and
/// records withdrawals. It can refuse requests, as an unreachable directory
/// would, or hold them, as a directory whose host never collects would.
final class DirectTestRelay: DirectWakeRelay, @unchecked Sendable {
    struct Record: Equatable {
        var delivered = [UUID]()
        var withdrawn = [UUID]()
    }

    private struct State {
        var record = Record()
        var refusing = false
        var holding = false
        var inbox: AsyncStream<ConnectionRequest>.Continuation?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    deinit { state.withLock { $0.inbox?.finish() } }

    var record: Record { state.withLock { $0.record } }
    var refusing: Bool {
        get { state.withLock { $0.refusing } }
        set { state.withLock { $0.refusing = newValue } }
    }
    var holding: Bool {
        get { state.withLock { $0.holding } }
        set { state.withLock { $0.holding = newValue } }
    }

    /// The requests a host collects. A new inbox replaces the previous one,
    /// as when hosting starts again.
    func inbox() -> AsyncStream<ConnectionRequest> {
        let (stream, continuation) = AsyncStream.makeStream(of: ConnectionRequest.self)
        state.withLock { state in
            state.inbox?.finish()
            state.inbox = continuation
        }
        return stream
    }

    func deliver(_ request: Data, to host: UUID) async throws -> UUID {
        let id = UUID()
        try state.withLock { state in
            guard !state.refusing else { throw AccountDiscovery.Failure.httpStatus(503) }
            state.record.delivered.append(id)
            if !state.holding { state.inbox?.yield(ConnectionRequest(id: id, payload: request)) }
        }
        return id
    }

    /// The two meet in memory, so the host's reply says nothing.
    func answer(to id: UUID, from host: UUID) async throws -> Data { Data() }

    func withdraw(_ id: UUID, from host: UUID) async {
        state.withLock { $0.record.withdrawn.append(id) }
    }
}

/// Keeps the media endpoints the runtime and the client session create, so
/// end-to-end tests can read their statistics.
final class DirectMediaTaps: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (senders: [DirectMediaSender](),
                                                             receivers: [DirectMediaReceiver]()))
    var sender: DirectMediaSender? { state.withLock { $0.senders.last } }
    var receiver: DirectMediaReceiver? { state.withLock { $0.receivers.last } }
    /// How many desktops the host has sent.
    var count: Int { state.withLock { $0.senders.count } }

    var host: DirectHostMediaFactory {
        { [state] configuration, desktop, transport, internet, sendControl, failed in
            let sender = try DirectMediaSender(configuration: configuration, desktop: desktop, link: transport, overInternet: internet,
                                               sendControl: sendControl, failed: failed)
            state.withLock { $0.senders.append(sender) }
            return sender
        }
    }

    var client: DirectClientMediaFactory {
        { [state] configuration, transport, video, sendControl, failed in
            let receiver = try DirectMediaReceiver(configuration: configuration, link: transport, video: video,
                                                   sendControl: sendControl, failed: failed)
            state.withLock { $0.receivers.append(receiver) }
            return receiver
        }
    }
}
