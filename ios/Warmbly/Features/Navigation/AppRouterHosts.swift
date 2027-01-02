import SwiftUI

extension View {
    /// App-wide routing above `RootView`, outside the shell, so a rebuild never loses a request.
    func appRoutingRoot() -> some View {
        modifier(AppRoutingRoot())
    }

    /// The shell's half: presents routed destinations, asks before a switch, and selects tabs.
    func appRoutingShell(selectTab: @escaping (AppTab) -> Void) -> some View {
        modifier(AppRoutingHost(isShell: true, selectTab: selectTab))
    }
}

private struct AppRoutingRoot: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in router.open(url: url) }
            .onAppear {
                router.attach(env)
                router.sessionChanged()
                #if DEBUG
                // Scripted runs can open a link the way a tap on it would (WARMBLY_DEBUG_LINK).
                if let raw = ProcessInfo.processInfo.environment["WARMBLY_DEBUG_LINK"], let url = URL(string: raw) { router.open(url: url) }
                #endif
            }
            .onChange(of: env.session.phase) { router.sessionChanged() }
            .onChange(of: env.session.user?.id) { router.sessionChanged() }
            .onChange(of: env.session.shellIdentity) { router.shellRebuilt() }
            .onChange(of: env.session.isSwitchingOrganization) { router.shellRebuilt() }
            .sheet(item: Binding(
                get: { env.session.phase == .loggedOut ? router.signedOutLink : nil },
                set: { if $0 == nil { router.signedOutLink = nil } }
            )) { request in
                signedOutSheet(request)
            }
            .alert("Can't open that", isPresented: Binding(
                get: { env.session.phase != .ready && router.notice != nil },
                set: { if !$0 { router.notice = nil } }
            )) {
                Button("OK") {}
            } message: {
                Text(router.notice ?? "")
            }
    }

    @ViewBuilder private func signedOutSheet(_ request: AppLinkRequest) -> some View {
        switch request.route {
        case let .invitation(link):
            InvitationLinkSheet(initialLink: link) { invitation, _ in
                env.session.pendingInvitation = invitation
            }
        case let .passwordReset(link):
            PasswordResetLinkSheet(email: "", initialLink: link) {
                router.notice = "Password changed. Sign in with your new password."
            }
        default:
            EmptyView()
        }
    }
}
