#if arch(arm64)
import AuthenticationServices
import SwiftUI

struct AccountFooter: View {
    @ObservedObject var account: MacAccount

    var body: some View {
        VStack(spacing: 0) { content }
            .frame(maxWidth: .infinity, minHeight: 37)
            .padding(.horizontal, 21)
            .padding(.bottom, 19)
            // The window already presents session failures with alert(item:).
            // Use the independent presentation API on a stable parent so a
            // transition from the spinner to the button cannot hide a notice.
            .alert(account.notice?.title ?? "", isPresented: presentingNotice, presenting: account.notice) { _ in
                Button("OK", role: .cancel) {}
            } message: { notice in
                Text(notice.message)
            }
    }

    private var presentingNotice: Binding<Bool> {
        Binding(get: { account.notice != nil }, set: { if !$0 { account.notice = nil } })
    }

    @ViewBuilder private var content: some View {
        switch account.phase {
        case .signedOut:
            AppleLoginButton(account: account)
                .frame(maxWidth: .infinity)
                .frame(height: 37)
        case .signedIn:
            VStack(spacing: 12) {
                Divider()
                HStack {
                    Text("Signed in with Apple")
                    Spacer(minLength: 4)
                    Button("Sign Out") { account.signOut() }.buttonStyle(.link)
                }
                .font(.system(size: 13))
            }
        case .signingIn:
            HStack {
                ProgressView().controlSize(.small)
                Text("Signing in…")
                Spacer()
                Button("Cancel") { account.cancel() }.buttonStyle(.link)
            }
        case .restoring, .signingOut:
            ProgressView().controlSize(.small)
                .accessibilityLabel(account.phase == .restoring ? "Restoring account" : "Signing out")
        }
    }
}

/// Use Apple's localized button, with the browser attached to the same
/// window as the button even if Settings is also open.
private struct AppleLoginButton: NSViewRepresentable {
    let account: MacAccount

    @MainActor
    final class Coordinator: NSObject {
        weak var account: MacAccount?

        @objc func begin(_ sender: NSControl) {
            account?.signIn(window: sender.window)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ASAuthorizationAppleIDButton {
        let button = ASAuthorizationAppleIDButton(authorizationButtonType: .signIn, authorizationButtonStyle: .black)
        button.cornerRadius = 9
        button.target = context.coordinator
        button.action = #selector(Coordinator.begin(_:))
        button.setAccessibilityIdentifier("apple-sign-in")
        return button
    }

    func updateNSView(_ button: ASAuthorizationAppleIDButton, context: Context) {
        context.coordinator.account = account
        button.isEnabled = context.environment.isEnabled
    }
}
#endif
