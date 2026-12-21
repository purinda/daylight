#if arch(arm64)
import AppKit
import Combine
import DaylightDiscovery

protocol MacAccountService: Sendable {
    @MainActor func signIn(window: NSWindow) async throws -> AppleSession
    func restore() async throws -> AppleSession?
    func validate(_ session: AppleSession) async throws -> Bool
    func signOut(_ session: AppleSession) async throws
    func forget() async throws
}

extension AppleAccount: MacAccountService {}

/// Serializes Keychain transitions. Neither a late 401 nor a cancelled browser
/// can clear or install a credential belonging to the next login.
@MainActor
final class MacAccount: ObservableObject {
    enum Phase { case restoring, signedOut, signingIn, signedIn, signingOut }
    enum Notice {
        case failed, expired, keychain, offlineSignOut

        var title: String {
            switch self {
            case .failed: "Couldn’t sign in"
            case .expired: "Sign in again"
            case .keychain: "Couldn’t update Keychain"
            case .offlineSignOut: "Signed out on this Mac"
            }
        }

        var message: String {
            switch self {
            case .failed: "Check your internet connection and try again. Local connections are still available."
            case .expired: "Your session has expired. Sign in with Apple to find Macs on your account."
            case .keychain: "Unlock your login keychain and try again. This Mac may still have a saved session."
            case .offlineSignOut: "Daylight couldn’t confirm sign-out with the coordinator. The previous session will expire automatically."
            }
        }
    }

    @Published private(set) var phase = Phase.restoring
    @Published var notice: Notice?
    private let service: any MacAccountService
    private let origin: URL
    private let changed: @MainActor (AccountDiscovery?) -> Void
    private var current: AppleSession?
    private var operation: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var validation: Task<Void, Never>?
    private var generation = UUID()

    init(service: any MacAccountService, origin: URL, changed: @escaping @MainActor (AccountDiscovery?) -> Void) {
        self.service = service
        self.origin = origin
        self.changed = changed
    }

    deinit {
        operation?.cancel()
        expiry?.cancel()
        validation?.cancel()
    }

    func restore() {
        guard phase == .restoring, operation == nil else { return }
        operation = Task {
            do {
                guard let saved = try await service.restore() else {
                    phase = .signedOut
                    return
                }
                try activate(saved)
                validate(saved)
            } catch {
                phase = .signedOut
                notice = .keychain
            }
        }
    }

    private func validate(_ saved: AppleSession) {
        let login = generation
        validation = Task { [weak self, service] in
            // An offline coordinator must never discard a saved session.
            if (try? await service.validate(saved)) == false { self?.expire(login) }
        }
    }

    func signIn(window: NSWindow?) {
        guard phase == .signedOut else { return }
        guard let window else { notice = .failed; return }
        phase = .signingIn
        notice = nil
        operation = Task {
            do {
                let session = try await service.signIn(window: window)
                guard !Task.isCancelled else {
                    try? await service.signOut(session)
                    phase = .signedOut
                    return
                }
                try activate(session)
            } catch {
                phase = .signedOut
                if !Task.isCancelled, !(error is CancellationError) {
                    if case AppleAccount.Failure.keychain = error { notice = .keychain }
                    else { notice = .failed }
                }
            }
        }
    }

    func cancel() {
        if phase == .signingIn { operation?.cancel() }
    }

    private func activate(_ session: AppleSession) throws {
        let login = UUID()
        let directory = try AccountDiscovery(baseURL: origin, token: session.token) { [weak self] in
            Task { @MainActor in self?.expire(login) }
        }
        generation = login
        current = session
        phase = .signedIn
        changed(directory)
        expiry = Task { [weak self] in
            // Recheck wall time after sleep or a clock change.
            while session.expiresAt > Date() {
                let seconds = min(60, max(0, session.expiresAt.timeIntervalSinceNow))
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            }
            self?.expire(login)
        }
    }

    private func expire(_ login: UUID) {
        guard login == generation else { return }
        end(expired: true)
    }

    func signOut() { end(expired: false) }

    private func end(expired: Bool) {
        guard let session = current else { return }
        current = nil
        generation = UUID()
        expiry?.cancel()
        validation?.cancel()
        phase = .signingOut
        changed(nil)
        operation = Task {
            do {
                if expired {
                    try await service.forget()
                    notice = .expired
                } else {
                    try await service.signOut(session)
                }
            } catch AppleAccount.Failure.notRevoked {
                notice = .offlineSignOut
            } catch {
                notice = .keychain
            }
            phase = .signedOut
        }
    }
}
#endif
