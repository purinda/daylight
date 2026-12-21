import AppKit
import Foundation

/// Optional sign-in with Apple for finding this account's Macs over the
/// internet. Signing in grants nothing by itself: saved Macs keep their own
/// pairing and permissions, and none of that depends on an account.
///
/// Apple is the only provider. The coordinator asks Apple for no name or email
/// and keeps the account's identifier to itself. This Mac keeps only the
/// coordinator's session token and its expiry, in the local login keychain
/// under the coordinator's origin. Networking and storage live here; showing
/// any of it is the caller's.
package final class AppleAccount: Sendable {
    package enum Failure: Error, Equatable, Sendable {
        /// The coordinator origin is not HTTPS, nor HTTP to 127.0.0.1 with an
        /// explicit port from 1024, for tests.
        case invalidOrigin
        /// The session came from another coordinator. Nothing was sent.
        case wrongOrigin
        /// The coordinator's sign-in page is not Apple's, or asks Apple for
        /// more than an anonymous code for this coordinator. Nothing was opened.
        case untrustedAuthorization
        /// The browser returned to the app at an address it did not expect.
        case invalidCallback
        /// Apple or the coordinator refused the sign-in.
        case signInFailed
        /// The sign-in sheet could not be shown, for example over a closed window.
        case browserUnavailable
        /// The coordinator issued a session that had already expired on this Mac.
        case expired
        /// The coordinator answered outside the account contract.
        case invalidResponse
        case responseTooLarge
        /// An unexpected status. A redirect is never followed and lands here.
        case httpStatus(Int)
        /// The request did not complete; only its code is kept.
        case transport(URLError.Code)
        /// This Mac's keychain refused the operation.
        case keychain(OSStatus)
        /// The session is gone from this Mac, but the coordinator did not
        /// confirm that it ended. It stays valid there until it expires.
        case notRevoked
        /// The system had no secure random bytes to give.
        case randomUnavailable
    }

    /// The coordinator's sessions last 30 days at most. A day more allows for
    /// this Mac's clock.
    static let longestSession: TimeInterval = 31 * 24 * 60 * 60

    let origin: AppleOrigin
    let api: AppleAccountAPI
    private let vault: AppleSessionVault
    private let browser: any AppleBrowser
    private let now: @Sendable () -> Date

    /// An account at the coordinator's HTTPS `origin`, such as
    /// `https://coordinator.example`, that signs in on a sheet and keeps its
    /// session in this Mac's login keychain. HTTP is accepted only for a
    /// coordinator on 127.0.0.1 with an explicit port from 1024, for tests.
    /// Throws `Failure.invalidOrigin` for anything else.
    package convenience init(origin: URL) throws {
        try self.init(origin: origin, storage: AppleKeychain(), browser: AppleWebBrowser())
    }

    /// Tests supply storage, a browser, URL protocols and a clock. None of
    /// them changes a check.
    init(origin: URL, storage: any AppleSessionStorage, browser: any AppleBrowser,
         protocols: [AnyClass] = [], now: @escaping @Sendable () -> Date = { Date() }) throws {
        guard let origin = AppleOrigin(origin) else { throw Failure.invalidOrigin }
        self.origin = origin
        api = try AppleAccountAPI(origin: origin, protocols: protocols)
        vault = AppleSessionVault(storage: storage, account: origin.serialized)
        self.browser = browser
        self.now = now
    }

    /// Signs in with Apple on a sheet over `window`, then keeps the new session
    /// in place of any earlier one, which is revoked. Only an unexpired session
    /// is kept and returned.
    ///
    /// Throws `CancellationError` if the person closes the sheet or cancels at
    /// Apple, or the task is cancelled. A session the coordinator issues after
    /// its caller has gone is revoked rather than kept.
    @MainActor
    package func signIn(window: NSWindow) async throws -> AppleSession {
        guard let proof = AppleProof.random() else { throw Failure.randomUnavailable }
        let page = try await api.begin(challenge: proof.challenge)
        let returned: URL
        do {
            returned = try await browser.open(page, callbackScheme: AppleCallback.scheme, over: window)
        } catch is AppleBrowserUnavailable {
            throw Failure.browserUnavailable
        }
        try Task.checkCancellation()
        switch AppleCallback(returned) {
        case .ticket(let ticket)?:
            let issued = try await redeem(ticket: ticket, verifier: proof.verifier)
            return try await keep(issued)
        case .cancelled?:
            throw CancellationError()
        case .failed?:
            throw Failure.signInFailed
        case nil:
            throw Failure.invalidCallback
        }
    }

    /// The session kept on this Mac, unless it has expired. Reads only the
    /// keychain. An expired or unreadable record is removed and reported as
    /// none; a keychain failure throws `Failure.keychain`.
    package func restore() async throws -> AppleSession? {
        try keychain { try vault.load(at: now()) }
    }

    /// Whether the coordinator still accepts `session`: false once it has
    /// expired or the coordinator refuses it. Throws if the coordinator cannot
    /// be reached or answers unexpectedly. Nothing kept on this Mac changes;
    /// call `forget()` after a false result.
    package func validate(_ session: AppleSession) async throws -> Bool {
        guard session.origin == origin.serialized else { throw Failure.wrongOrigin }
        guard session.expiresAt > now() else { return false }
        guard let expiry = try await api.expiry(of: session.token) else { return false }
        // Sessions end at a fixed time. Another time means another session, or
        // a coordinator outside the contract.
        guard expiry == session.expirySeconds else { throw Failure.invalidResponse }
        return true
    }

    /// Forgets the session on this Mac, even offline, then asks the
    /// coordinator to end it. Throws `Failure.notRevoked` if the coordinator
    /// did not confirm that; the session is gone from this Mac regardless. If
    /// the keychain refuses, throws `Failure.keychain` once the coordinator has
    /// been asked.
    package func signOut(_ session: AppleSession) async throws {
        guard session.origin == origin.serialized else { throw Failure.wrongOrigin }
        let removal = Result { try keychain { try vault.remove() } }
        // An expired session has ended at the coordinator already.
        if session.expiresAt > now() {
            do {
                try await api.revoke(session.token)
            } catch is CancellationError {
                try removal.get()
                throw CancellationError()
            } catch {
                try removal.get()
                throw Failure.notRevoked
            }
        }
        try removal.get()
    }

    /// Forgets the session on this Mac only. The coordinator accepts it until
    /// it expires.
    package func forget() async throws {
        try keychain { try vault.remove() }
    }

    /// Redeems the ticket apart from its caller. Cancelling the request would
    /// not unsend it, and the coordinator may have issued a session already, so
    /// the exchange always finishes, and revokes a session whose caller has gone.
    private func redeem(ticket: String, verifier: String) async throws -> AppleAccountAPI.Issued {
        try Task.checkCancellation()
        let handoff = AppleHandoff<AppleAccountAPI.Issued>()
        Task { [api] in
            let outcome: Result<AppleAccountAPI.Issued, Error>
            do {
                outcome = .success(try await api.redeem(ticket: ticket, verifier: verifier))
            } catch {
                outcome = .failure(error)
            }
            if handoff.deliver(outcome), case .success(let issued) = outcome {
                try? await api.revoke(issued.token)
            }
        }
        return try await withTaskCancellationHandler {
            try await handoff.value()
        } onCancel: {
            handoff.abandon()
        }
    }

    /// Keeps a session the coordinator has just issued, unless its caller has
    /// gone or it cannot be used, in which case it is revoked.
    private func keep(_ issued: AppleAccountAPI.Issued) async throws -> AppleSession {
        let session = AppleSession(token: issued.token, expiresAt: issued.expiresAt, origin: origin.serialized)
        let replaced: AppleSession?
        do {
            try Task.checkCancellation()
            let current = now()
            guard session.expiresAt > current else { throw Failure.expired }
            guard session.expiresAt.timeIntervalSince(current) <= Self.longestSession
            else { throw Failure.invalidResponse }
            replaced = try keychain { try vault.replace(with: session) }
        } catch {
            discard(session)
            throw error
        }
        if let replaced, replaced.token != session.token, replaced.expiresAt > now() {
            discard(replaced)
        }
        return session
    }

    /// Revokes a session nobody will hold, in the background and best-effort.
    private func discard(_ session: AppleSession) {
        Task.detached(priority: .utility) { [api] in
            try? await api.revoke(session.token)
        }
    }

    private func keychain<Value>(_ operation: () throws -> Value) throws -> Value {
        do {
            return try operation()
        } catch let error as AppleKeychainError {
            throw Failure.keychain(error.status)
        }
    }
}
