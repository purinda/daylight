import Combine
import DaylightPairing
import Foundation

/// One instance per authenticated desktop. Only the desktop owner can
/// supply a ticket and only the negotiated subset can reach the pasteboard.
@MainActor
package final class ClientSharing: ObservableObject {
    package enum State: Equatable {
        case connecting, connected, denied, unavailable, ended
    }

    /// Where this desktop's sharing channel comes from. Each is single-use.
    private enum Source {
        /// A ticket for the LAN launch, from its authenticated pairing client.
        case invitation(@MainActor () async throws -> SharingInvitation?)
        /// The one extra stream of a direct desktop's own connection, once
        /// `ready` confirms that its picture plays.
        case direct(DirectClientSession, ready: @MainActor () async throws -> Bool)
    }

    @Published package private(set) var state: State = .connecting
    let model: HostSharingModel
    private static let grants: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
    private let cleanup = DispatchGroup()
    private var channel: SharingSession?
    private var source: Source?
    private var pending: Task<Void, Never>?
    private var observation: AnyCancellable?

    package convenience init() { self.init(model: HostSharingModel()) }

    init(model: HostSharingModel) {
        self.model = model
        observation = model.$permissions.sink { [weak self] grants in
            guard let self, grants.isEmpty, state == .connected else { return }
            state = .ended
            channel = nil
        }
    }

    package var canSend: Bool {
        state == .connected && !model.permissions.isDisjoint(with: [.sendText, .sendFiles])
    }

    package var canReceive: Bool {
        state == .connected && !model.permissions.isDisjoint(with: [.receiveText, .receiveFiles])
    }

    package func start(_ request: @escaping @MainActor () async throws -> SharingInvitation?) {
        guard state == .connecting, pending == nil else { return }
        source = .invitation(request)
        join()
    }

    /// Share over a direct desktop's own connection, which already
    /// authenticated both Macs for this launch. `ready` returns false if the
    /// desktop's picture did not start in time, which leaves a retry.
    package func start(direct desktop: DirectDesktop, when ready: @escaping @MainActor () async throws -> Bool) {
        guard state == .connecting, pending == nil else { return }
        // The host's saved access offers this device no direction.
        guard !desktop.session.reply.sharing.isEmpty else {
            state = .denied
            return
        }
        source = .direct(desktop.session, ready: ready)
        join()
    }

    func retry() {
        guard state == .unavailable, pending == nil else { return }
        join()
    }

    private func join() {
        guard let source else { return }
        state = .connecting
        pending = Task { [weak self] in
            defer { self?.pending = nil }
            do {
                let session: SharingSession
                switch source {
                case .invitation(let request):
                    guard let invitation = try await request() else { throw SharingFailure.unavailable }
                    try Task.checkCancellation()
                    guard let self else { return }
                    // The ticket is single-use. Never reopen a channel that
                    // either device has ended during this desktop session.
                    self.source = nil
                    session = try await SharingSession.connect(invitation, grants: Self.grants, cleanup: cleanup)
                case .direct(let desktop, let ready):
                    guard try await ready() else { throw SharingFailure.unavailable }
                    try Task.checkCancellation()
                    guard let self else { return }
                    // The connection carries one sharing stream, which an
                    // attempt to open it uses up.
                    self.source = nil
                    session = try await SharingSession.connect(direct: desktop, grants: Self.grants, cleanup: cleanup)
                }
                guard let self else { return session.stop() }
                guard !Task.isCancelled, state == .connecting, !session.permissions.isEmpty else {
                    session.stop()
                    if state == .connecting { state = .ended }
                    return
                }
                channel = session
                model.attach(session)
                state = model.permissions.isEmpty ? .ended : .connected
            } catch {
                guard let self, !Task.isCancelled, state == .connecting else { return }
                if SharingInvitation.wasDenied(error) {
                    self.source = nil
                    state = .denied
                } else {
                    state = self.source == nil ? .ended : .unavailable
                }
            }
        }
    }

    package func stop() {
        state = .ended
        source = nil
        pending?.cancel()
        channel?.stop()
        channel = nil
        model.detach()
    }

    package func drain() async {
        await pending?.value
        await withCheckedContinuation { done in
            cleanup.notify(queue: .global()) { done.resume() }
        }
    }
}
