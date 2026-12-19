import AppKit
import CDaylightHost

/// The app owns one dormant host. Only an explicit start can make it available.
@MainActor
public final class EmbeddedHost {
    public enum Status: Equatable {
        case stopped, available, inSession, unknown
    }

    private let runtime: HostRuntime
    private let workspace: NotificationCenter
    private var observers: [NSObjectProtocol] = []

    public convenience init?(workspace: NotificationCenter) {
        self.init(workspace: workspace, now: { .now })
    }

    init?(workspace: NotificationCenter, store: HostIdentityStore? = nil,
          now: @escaping HostRuntime.Clock = { .now }) {
        guard let runtime = HostRuntime(store: store, now: now) else { return nil }
        self.runtime = runtime
        self.workspace = workspace
        // A user switch or sleep ends hosting. Moving focus to another app
        // on this desktop must leave the remote controller connected.
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            let observer = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated { self.stop() }
            }
            observers.append(observer)
        }
    }

    deinit {
        for observer in observers { workspace.removeObserver(observer) }
        runtime.stop()
    }

    public var status: Status {
        switch runtime.status {
        case UInt8(DL_HOST_STOPPED): .stopped
        case UInt8(DL_HOST_AVAILABLE): .available
        case UInt8(DL_HOST_IN_SESSION): .inSession
        default: .unknown
        }
    }

    /// Returns false if the host is already started.
    public func start() -> Bool {
        runtime.start()
    }

    /// No user-facing entry point until the consent and capture gates pass.
    func startLoopback(name: String, streaming: Bool = false,
                       sharing: Bool = false, allowHEVC: Bool = false) async throws -> HostRun {
        try await start(name: name, on: .loopback, streaming: streaming, sharing: sharing, allowHEVC: allowHEVC)
    }

    func start(name: String, on route: HostRoute, streaming: Bool, sharing: Bool,
               advertise: Bool = false, allowHEVC: Bool = false) async throws -> HostRun {
        let discovery = advertise ? try HostDiscovery.bonjour(on: route) : nil
        return try await runtime.listen(name: name, streaming: streaming, sharing: sharing,
                                        allowHEVC: allowHEVC, route: route, discovery: discovery)
    }

    public func stop() {
        runtime.stop()
    }

    /// Stop immediately. Only normal application exit needs to wait for
    /// private staging files left with an asynchronous storage worker.
    package func stopForTermination() -> Task<Void, Never>? {
        runtime.stopForTermination()
    }
}
