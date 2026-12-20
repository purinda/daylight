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
    private var starting: Task<HostRun, Error>?

    public convenience init?(workspace: NotificationCenter) {
        self.init(workspace: workspace, now: { .now })
    }

    init?(workspace: NotificationCenter, store: HostIdentityStore? = nil,
          now: @escaping HostRuntime.Clock = { .now },
          directTimeouts: DirectHostSession.Timeouts = .standard) {
        guard let runtime = HostRuntime(store: store, now: now, directTimeouts: directTimeouts) else { return nil }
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
        starting?.cancel()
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

    /// Internal integration tests never select a physical network.
    func startLoopback(name: String, streaming: Bool = false,
                       sharing: Bool = false, allowHEVC: Bool = false) async throws -> HostRun {
        try await start(name: name, on: .loopback, streaming: streaming, sharing: sharing, allowHEVC: allowHEVC)
    }

    func start(name: String, on route: HostRoute, streaming: Bool, sharing: Bool,
               advertise: Bool = false, allowHEVC: Bool = false,
               lanStore: HostIdentityStore? = nil, savedHosting: HostRuntime.SavedHosting? = nil) async throws -> HostRun {
        guard starting == nil else { throw HostRuntime.Failure.unavailable }
        try Task.checkCancellation()
        let discovery = advertise ? try HostDiscovery.bonjour(on: route) : nil
        let task = Task { [runtime] in
            try await runtime.listen(name: name, streaming: streaming, sharing: sharing,
                                     allowHEVC: allowHEVC, route: route, lanStore: lanStore,
                                     savedHosting: savedHosting, discovery: discovery)
        }
        starting = task
        defer { starting = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func cancelStart() {
        // A sleep or user switch might arrive during a Keychain prompt,
        // before a listener exists for runtime.stop() to close.
        starting?.cancel()
    }

    public func stop() {
        cancelStart()
        runtime.stop()
    }

    /// Stop immediately. Only normal application exit needs to wait for
    /// private staging files left with an asynchronous storage worker.
    package func stopForTermination() -> Task<Void, Never>? {
        cancelStart()
        return runtime.stopForTermination()
    }
}
