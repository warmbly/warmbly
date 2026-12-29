import SwiftUI

/// Keeps the Inbox tab badge on the server's count for the open member and workspace, whichever tab is showing.
private struct UniboxBadgeLifecycle: ViewModifier {
    @Environment(AppEnvironment.self) private var env

    func body(content: Content) -> some View {
        content
            // Member, workspace, permissions or client view changed (opening one is handled by onReady): read again.
            .onChange(of: env.session.shellIdentity) { _, _ in
                env.badges.uniboxScopeChanged()
            }
            // Inbox events (and the catch-up after a reconnect) arrive already filtered to this workspace and socket.
            .onChange(of: env.realtime.pulse(for: .unibox)) { _, _ in
                env.badges.refreshUnibox()
            }
    }
}

extension View {
    /// Attached once, at the shell.
    func uniboxBadgeLifecycle() -> some View {
        modifier(UniboxBadgeLifecycle())
    }
}
