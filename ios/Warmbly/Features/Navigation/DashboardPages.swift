import SwiftUI

/// A workspace settings page with no tool of its own, opened directly.
enum WorkspaceSubpage: String, Hashable, Sendable {
    /// `/app/settings/branding`: name, logo and color on public pages.
    case brand
    /// `/app/settings/tracking`: the website visitor script.
    case tracking
    /// `/app/settings/inbox-tagging`: the read-only review of how replies were tagged.
    case inboxTagging
    /// `/app/settings/mailbox-sign-in`: the workspace's own Google and Microsoft sign-in apps.
    case mailboxSignIn
    /// `/app/settings/connections`: the MCP servers Remie can use; opening it runs and enables nothing.
    case connections
    /// `/app/settings/warmbly-cloud`: this server's Cloud link on a self-host, the linked instances on the hosted service.
    case warmblyCloud

    var title: String {
        switch self {
        case .brand: "Brand"
        case .tracking: "Website tracking"
        case .inboxTagging: "Tagging review"
        case .mailboxSignIn: "Sign-in apps"
        case .connections: "Connections"
        case .warmblyCloud: "Warmbly Cloud"
        }
    }

    /// The base read each page opens with (routes.go), so a link never opens onto a refusal.
    @MainActor func available(_ session: SessionStore) -> Bool {
        guard !session.restricted else { return false }
        switch self {
        case .brand: return true
        case .tracking, .connections: return session.can(.manageSettings)
        case .inboxTagging: return session.can(.viewAnalytics)
        case .mailboxSignIn: return session.can(.manageEmails)
        // Either side may apply until the server says which it is; the page then holds the member to that side's gate.
        case .warmblyCloud: return session.can(.manageEmails) || session.can(.manageSettings)
        }
    }

    @ViewBuilder @MainActor var destination: some View {
        switch self {
        case .brand: OrganizationBrandView()
        case .tracking: WebsiteTrackingView()
        case .inboxTagging: InboxTaggingReviewView()
        case .mailboxSignIn: MailboxOAuthAppsView()
        case .connections: AIConnectionsView()
        case .warmblyCloud: WarmblyCloudLinkDestination()
        }
    }
}

/// One page of the agency area (`/app/agency/<page>`), opened in the agency's existing screen under its own gates.
enum AgencyLinkPage: String, Hashable, Sendable {
    case clients, inbox, mailboxes, store, usage, billing, staff, branding, apiKeys = "api-keys", migrate

    var title: String {
        switch self {
        case .clients: "Clients"
        case .inbox: "Agency inbox"
        case .mailboxes: "Agency mailboxes"
        case .store: "Domains and mailboxes"
        case .usage: "Usage"
        case .billing: "Billing"
        case .staff: "Staff"
        case .branding: "Branding"
        case .apiKeys: "API keys"
        case .migrate: "Migrate"
        }
    }
}

/// Known dashboard paths (`web/src/router.tsx`) and the gated native page each opens; unknown paths are refused.
enum DashboardPages {
    /// `/app/agency/<page>`, including the legacy `/app/agency/settings/<page>` forwards; anything else opens the agency home.
    static func agency(_ rest: [String]) -> AppRoute {
        switch rest.count {
        case 0: return .agency
        case 1 where rest[0] == "settings": return .agencyPage(.clients)
        case 1: return AgencyLinkPage(rawValue: rest[0]).map(AppRoute.agencyPage) ?? .agency
        case 2 where rest[0] == "settings":
            switch rest[1] {
            case "clients", "staff", "usage", "billing", "branding": return AgencyLinkPage(rawValue: rest[1]).map(AppRoute.agencyPage) ?? .agency
            default: return .agency
            }
        default: return .agency
        }
    }


    /// `/app/<page>` with no further segments read.
    static func app(_ page: String) -> AppRoute? {
        switch page {
        case "leads": .tool(.leads)
        case "api-keys": .tool(.keys)
        case "deliverability": .deliverability
        // Web forwards for older links.
        case "oauth-apps": .tool(.oauth)
        case "billing": .settings(.billing)
        default: nil
        }
    }

    /// `/app/contacts/<page>`; a segment's own id is read by the parser.
    static func contacts(_ page: String) -> AppRoute? {
        switch page {
        case "segments": .tool(.segments)
        case "labels", "categories": .tool(.labels)
        case "suppressions": .tool(.suppressions)
        default: nil
        }
    }

    /// `/app/settings/<page>`. Billing opens read only; the danger zone is not linked.
    static func settings(_ page: String) -> AppRoute? {
        switch page {
        case "profile": .settings(.profile)
        case "notifications": .settings(.notifications)
        case "security": .settings(.security)
        case "billing": .settings(.billing)
        case "limits": .settings(.limits)
        case "members": .settings(.team)
        case "roles": .team(.roles)
        case "teams": .team(.teams)
        case "workspace": .settings(.organization)
        case "branding": .workspacePage(.brand)
        case "tracking": .workspacePage(.tracking)
        case "sending": .tool(.sending)
        case "inbox-tagging": .workspacePage(.inboxTagging)
        case "social": .social
        case "ai-skills": .tool(.skills)
        case "webhooks": .tool(.webhooks)
        case "oauth-apps": .tool(.oauth)
        case "data": .tool(.data)
        case "migrate": .tool(.migration)
        case "mailbox-sign-in": .workspacePage(.mailboxSignIn)
        case "connections": .workspacePage(.connections)
        case "warmbly-cloud": .workspacePage(.warmblyCloud)
        default: nil
        }
    }
}

/// One Lead finder business, with `GET /leads/config` read fresh per scope for pricing; opening only reads.
struct LeadLinkDestination: View {
    @Environment(AppEnvironment.self) private var env
    let id: String

    var body: some View {
        if env.session.restricted {
            LeadRestrictedNotice().navigationTitle("Lead finder")
        } else {
            AppLinkRecord(id: id, noun: "business", fetch: { api in try await api.get("leads/config") as WorkspaceDocument },
                          matches: { _ in true }) { config in
                LeadDetail(id: id, config: config)
            }
        }
    }
}

/// Opens the self-hosted or cloud Warmbly Cloud page per the server's scoped answer; opening only reads.
struct WarmblyCloudLinkDestination: View {
    @Environment(AppEnvironment.self) private var env
    @State private var answer: Answer?

    private struct Answer: Equatable {
        let scope: String
        let selfHosted: Bool?
    }

    /// The server, sign-in, workspace and access on screen; an answer from any other is not shown.
    private var scope: String {
        let session = env.session
        return [APIClient.originKey(), String(session.clientPreviewSignIn), session.shellIdentity].joined(separator: "#")
    }

    var body: some View {
        let scope = scope
        Group {
            if let answer, answer.scope == scope {
                if let selfHosted = answer.selfHosted {
                    page(selfHosted: selfHosted).id(scope)
                } else {
                    ContentUnavailableView {
                        Label("Couldn't check this server", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("The server didn't say whether it is self-hosted, so the right Warmbly Cloud page can't be chosen.")
                    } actions: {
                        Button("Try again") { self.answer = nil }
                            .buttonStyle(.bordered)
                    }
                    .navigationTitle("Warmbly Cloud")
                }
            } else {
                ProgressView("Checking this server…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle("Warmbly Cloud")
            }
        }
        .task(id: answer == nil ? "\(scope)|reading" : scope) { await read(scope) }
    }

    @ViewBuilder private func page(selfHosted: Bool) -> some View {
        let session = env.session
        if session.restricted {
            refusal("Warmbly Cloud needs full access in this workspace. Your access here is restricted.")
        } else if selfHosted {
            // Disconnecting and bringing in Cloud mailboxes still take an instance administrator with a second factor there.
            if session.can(.manageEmails) {
                CloudLinkView()
            } else {
                refusal("This server's Warmbly Cloud link needs the Manage mailboxes permission in this workspace.")
            }
        } else if session.can(.manageSettings) {
            LinkedInstancesView()
        } else {
            refusal("Linked instances need the Manage settings permission in this workspace.")
        }
    }

    private func refusal(_ message: String) -> some View {
        AppLinkUnavailable(title: "Not available", message: message)
            .navigationTitle("Warmbly Cloud")
    }

    private func read(_ asked: String) async {
        guard answer?.scope != asked else { return }
        let selfHosted = await StoreServer.selfHosted(env.api)
        // A switch of server, sign-in, workspace or access mid-read leaves the answer unused.
        guard !Task.isCancelled, asked == scope else { return }
        answer = Answer(scope: asked, selfHosted: selfHosted)
    }
}
