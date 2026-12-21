import AppKit
import AuthenticationServices

/// The sign-in page could not be shown, or ended without returning to the app.
struct AppleBrowserUnavailable: Error, Equatable {}

/// Shows Apple's sign-in page and returns the URL the coordinator sent the
/// browser back to. Throws `CancellationError` if the person closes the page
/// or the waiting task is cancelled.
protocol AppleBrowser: Sendable {
    @MainActor func open(_ page: URL, callbackScheme: String, over window: NSWindow) async throws -> URL
}

/// The part of `ASWebAuthenticationSession` the browser uses, so tests can
/// stand in for the system sheet.
@MainActor
protocol AppleWebSession: AnyObject {
    var presentationContextProvider: (any ASWebAuthenticationPresentationContextProviding)? { get set }
    var prefersEphemeralWebBrowserSession: Bool { get set }
    func start() -> Bool
    func cancel()
}

extension ASWebAuthenticationSession: AppleWebSession {}

/// Signs in through `ASWebAuthenticationSession` on a sheet over the person's
/// window. The browser session is ephemeral: it shares no cookies with Safari
/// and keeps none afterwards.
struct AppleWebBrowser: AppleBrowser {
    typealias Completion = @Sendable (URL?, (any Error)?) -> Void
    typealias SessionFactory = @MainActor @Sendable (URL, String, @escaping Completion) -> any AppleWebSession

    private let makeSession: SessionFactory

    init() {
        makeSession = { @MainActor page, scheme, completion in
            ASWebAuthenticationSession(url: page, callbackURLScheme: scheme, completionHandler: completion)
        }
    }

    /// Tests supply the session. Nothing else changes.
    init(makeSession: @escaping SessionFactory) {
        self.makeSession = makeSession
    }

    @MainActor
    func open(_ page: URL, callbackScheme: String, over window: NSWindow) async throws -> URL {
        let sheet = AppleWebSheet(anchor: AppleWindowAnchor(window: window))
        return try await sheet.run { makeSession(page, callbackScheme, $0) }
    }
}

/// Shows the sign-in sheet on the window the person signed in from.
final class AppleWindowAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    let window: NSWindow

    init(window: NSWindow) {
        self.window = window
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        window
    }
}

/// One sign-in page. It ends once, at whichever comes first: the callback, the
/// person closing the page, or cancellation of the waiting task.
@MainActor
final class AppleWebSheet {
    private let anchor: AppleWindowAnchor
    private var session: (any AppleWebSession)?
    private var waiting: CheckedContinuation<URL, Error>?

    init(anchor: AppleWindowAnchor) {
        self.anchor = anchor
    }

    func run(_ makeSession: (@escaping AppleWebBrowser.Completion) -> any AppleWebSession) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                begin(continuation, makeSession)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.end(.failure(CancellationError())) }
        }
    }

    private func begin(_ continuation: CheckedContinuation<URL, Error>,
                       _ makeSession: (@escaping AppleWebBrowser.Completion) -> any AppleWebSession) {
        guard !Task.isCancelled else { return continuation.resume(throwing: CancellationError()) }
        waiting = continuation
        // The system may finish on any thread. The sheet settles on the main actor.
        let session = makeSession { [weak self] url, error in
            Task { @MainActor in self?.finish(url, error) }
        }
        session.presentationContextProvider = anchor
        session.prefersEphemeralWebBrowserSession = true
        self.session = session
        if !session.start() { end(.failure(AppleBrowserUnavailable())) }
    }

    private func finish(_ url: URL?, _ error: (any Error)?) {
        if let url { return end(.success(url)) }
        if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
            return end(.failure(CancellationError()))
        }
        end(.failure(AppleBrowserUnavailable()))
    }

    /// Settles the sheet once; later outcomes are ignored. A failure also
    /// closes the page if it is still showing.
    private func end(_ outcome: Result<URL, Error>) {
        guard let waiting else { return }
        self.waiting = nil
        let session = self.session
        self.session = nil
        if case .failure = outcome { session?.cancel() }
        waiting.resume(with: outcome)
    }
}
