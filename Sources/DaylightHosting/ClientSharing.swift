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

    @Published package private(set) var state: State = .connecting
    let model: HostSharingModel
    private let cleanup = DispatchGroup()
    private var channel: SharingSession?
    private var request: (@MainActor () async throws -> SharingInvitation?)?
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
        self.request = request
        join()
    }

    func retry() {
        guard state == .unavailable, pending == nil else { return }
        join()
    }

    private func join() {
        guard let request else { return }
        state = .connecting
        pending = Task { [weak self] in
            defer { self?.pending = nil }
            do {
                guard let invitation = try await request() else { throw SharingFailure.unavailable }
                try Task.checkCancellation()
                guard let self else { return }
                // The ticket is single-use. Never reopen a channel that
                // either device has ended during this desktop session.
                self.request = nil
                let session = try await SharingSession.connect(
                    invitation, grants: [.sendText, .receiveText, .sendFiles, .receiveFiles], cleanup: cleanup
                )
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
                    self.request = nil
                    state = .denied
                } else {
                    state = self.request == nil ? .ended : .unavailable
                }
            }
        }
    }

    package func stop() {
        state = .ended
        request = nil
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
