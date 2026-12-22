import SwiftUI

extension AppTab {
    /// The dashboard path a tab stands for in presence; nil for pages with no web counterpart or that stay private.
    var presencePage: String? {
        switch self {
        case .home: "/app"
        case .inbox: "/app/unibox"
        case .campaigns: "/app/campaigns"
        case .contacts: "/app/contacts"
        case .deals: "/app/crm/deals"
        case .tasks: "/app/crm/tasks"
        case .meetings: "/app/crm/meetings"
        case .mailboxes: "/app/emails"
        case .analytics: "/app/analytics"
        case .templates: "/app/templates"
        case .team: "/app/settings/members"
        case .activity: "/app/audit"
        case .more, .tools, .assistant: nil
        }
    }
}

/// Keeps realtime collaboration bound to the member, workspace, role and page on screen.
private struct CollaborationShellModifier: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.scenePhase) private var scenePhase
    let tab: AppTab

    func body(content: Content) -> some View {
        content
            .onAppear {
                applyPolicy()
                env.realtime.setPage(tab.presencePage, orgID: env.session.currentOrgID)
                env.realtime.setForeground(scenePhase != .background)
            }
            .onChange(of: policyKey) { _, _ in applyPolicy() }
            .onChange(of: tab) { _, next in env.realtime.setPage(next.presencePage, orgID: env.session.currentOrgID) }
            .onChange(of: env.session.currentOrgID) { _, org in env.realtime.setPage(tab.presencePage, orgID: org) }
            // A privacy change arrives as an organization audit; reread the flags so policy follows the server.
            .onChange(of: env.realtime.pulse(for: .settings)) { _, _ in
                Task { await env.session.refreshCurrentOrg() }
            }
            .onChange(of: scenePhase) { _, phase in
                // Inactive (a pulled-down Control Center) keeps the session; only the background ends it.
                if phase == .background { env.realtime.setForeground(false) }
                if phase == .active { env.realtime.setForeground(true) }
            }
    }

    /// Changes whenever what may be shared or seen could.
    private var policyKey: String {
        let session = env.session
        let org = session.currentOrg
        let online: String = org?.presenceShowOnline.map { $0 ? "true" : "false" } ?? "unknown"
        let activity: String = org?.presenceShowActivity.map { $0 ? "true" : "false" } ?? "unknown"
        return [
            session.phase == .ready ? "ready" : "",
            session.user?.id ?? "",
            session.currentOrgID ?? "",
            org?.id ?? "",
            online,
            activity,
            session.shellIdentity,
            session.activeClientPreview == nil ? "" : "preview",
        ].joined(separator: "|")
    }

    private func applyPolicy() {
        env.realtime.applyCollaborationPolicy(Self.policy(env.session))
    }

    @MainActor
    static func policy(_ session: SessionStore) -> CollaborationPolicy? {
        guard session.phase == .ready, let userID = session.user?.id, let orgID = session.currentOrgID else { return nil }
        let presence = !session.restricted
        // Activity waits for this workspace's privacy flags; an omitted flag is unknown, never on.
        let org = session.currentOrg
        let flagsKnown = org?.id == orgID
        let activity = presence && flagsKnown && org?.presenceShowOnline == true && org?.presenceShowActivity == true
            && session.activeClientPreview == nil
        var surfaces: LiveChatSurfaces = []
        if session.can(.accessUnibox) { surfaces.insert(.unibox) }
        if session.can(.viewCampaigns) { surfaces.insert(.campaigns) }
        if session.can(.viewContacts) { surfaces.insert(.contacts) }
        if session.can(.manageEmails) { surfaces.insert(.mailboxes) }
        if session.can(.manageSettings) { surfaces.insert(.settings) }
        return CollaborationPolicy(userID: userID, orgID: orgID, presence: presence, activity: activity, chatSurfaces: surfaces)
    }
}

extension View {
    /// Attached once by the shell: binds presence and live collaboration to the open scope and the selected tab.
    func collaborationShell(tab: AppTab) -> some View {
        modifier(CollaborationShellModifier(tab: tab))
    }
}
