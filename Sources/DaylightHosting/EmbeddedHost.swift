import AppKit
import CDaylightHost

/// The app owns one dormant host. Only an explicit start can make it available.
@MainActor
public final class EmbeddedHost {
    public enum Status: Equatable {
        case stopped, available, inSession, unknown
    }

    private let handle: OpaquePointer
    private let workspace: NotificationCenter
    private var observers: [NSObjectProtocol] = []

    public init?(workspace: NotificationCenter) {
        guard let handle = daylight_host_create() else { return nil }
        self.handle = handle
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
        daylight_host_stop(handle)
        daylight_host_destroy(handle)
    }

    public var status: Status {
        switch daylight_host_status(handle) {
        case UInt8(DL_HOST_STOPPED): .stopped
        case UInt8(DL_HOST_AVAILABLE): .available
        case UInt8(DL_HOST_IN_SESSION): .inSession
        default: .unknown
        }
    }

    /// Returns false if the host is already started.
    public func start() -> Bool {
        daylight_host_start(handle)
    }

    public func stop() {
        daylight_host_stop(handle)
    }
}
