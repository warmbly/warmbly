import SwiftUI

/// The tools hub, listing tools by group or searching everything (`CommandCatalog`) when typed into.
struct WorkspaceToolsView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.commandShell) private var shell
    @Environment(\.dismiss) private var dismiss
    var showsClose = false
    @State private var search = ""

    private var searching: Bool { !search.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        let results = searching ? CommandCatalog(env: env, shell: shell).results(search) : []
        NavigationStack {
            List {
                if searching {
                    if !results.isEmpty {
                        // Opening a page elsewhere closes this cover first; a standalone tab has nothing to close.
                        CommandResultsSection(items: results, title: nil, close: showsClose ? { dismiss() } : nil)
                    }
                } else {
                    ForEach(WorkspaceToolGroup.allCases, id: \.self) { group in
                        let tools = WorkspaceTool.allCases.filter { $0.group == group && $0.available(env.session) }
                        if !tools.isEmpty {
                            Section(group.rawValue) {
                                ForEach(tools, id: \.self) { tool in
                                    NavigationLink(value: tool) {
                                        WorkspaceRow(tool.title, tool.detail, symbol: tool.symbol, color: group.color)
                                            .frame(minHeight: 44)
                                    }
                                }
                            }
                        }
                    }
                    if !env.session.restricted {
                        Section {
                            Button {
                                if showsClose { dismiss() }
                                env.session.productTourOpen = true
                            } label: {
                                WorkspaceRow("Product tour", "Find your way around the app", symbol: "play.circle", color: WTheme.accent)
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
            .navigationTitle("Workspace tools")
            .searchable(text: $search, prompt: "Find a tool, page or setting")
            .overlay {
                if searching, results.isEmpty { ContentUnavailableView.search(text: search) }
            }
            .navigationDestination(for: WorkspaceTool.self) { tool in
                if tool.available(env.session) { tool.destination }
                else { ContentUnavailableView("Access changed", systemImage: "lock") }
            }
            .navigationDestination(for: CommandItem.self) { item in
                CommandPushedDestination(item: item)
            }
            .toolbar {
                if showsClose {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                            .keyboardShortcut(.cancelAction)
                    }
                }
            }
        }
    }
}

/// The tools hub's groups, in the order it shows them.
enum WorkspaceToolGroup: String, CaseIterable {
    case audience = "Audience"
    case sales = "Sales and automation"
    case sending = "Sending and delivery"
    case insights = "Insights"
    case connect = "Connections and developers"
    case manage = "Administration"

    var color: Color {
        switch self {
        case .audience: WTheme.accentDeep
        case .sales: WTheme.special
        case .sending: WTheme.positive
        case .insights: WTheme.warning
        case .connect: .indigo
        case .manage: WTheme.inkSecondary
        }
    }
}

/// Every workspace tool, with the base read gate each page opens with. Search reads the same table.
enum WorkspaceTool: CaseIterable, Hashable {
    case leads, forms, segments, labels, suppressions, imports
    case crm, automations, templates, social
    case domains, setup, sending, placement, inbox
    case reports, metrics, advisor
    case integrations, keys, webhooks, oauth, skills
    case organization, standing, team, data, migration, agency

    var group: WorkspaceToolGroup { info.0 }
    var title: String { info.1 }
    var symbol: String { info.2 }
    var detail: String { info.3 }

    /// Other words a member might search for it by.
    var keywords: String {
        switch self {
        case .leads: "prospects find businesses maps"
        case .forms: "lead capture signup embed submissions"
        case .segments: "lists audiences filters"
        case .labels: "tags categories"
        case .suppressions: "blocklist unsubscribe exclude"
        case .imports: "csv import export verification"
        case .crm: "pipelines stages deals tasks meetings records sync"
        case .automations: "workflows flows triggers"
        case .templates: "copy snippets"
        case .social: "linkedin messages"
        case .domains: "dns spf dkim dmarc"
        case .setup: "connect mailbox oauth grants orders smtp imap"
        case .sending: "deliverability limits schedule outreach rules"
        case .placement: "inbox placement seed spam test"
        case .inbox: "unibox agent rules shared inbox"
        case .reports: "client reports share schedule"
        case .metrics: "compare campaigns deliverability charts"
        case .advisor: "recommendations health tips"
        case .integrations: "apps connectors crm sync"
        case .keys: "api developer token"
        case .webhooks: "events callbacks developer"
        case .oauth: "apps authorizations developer"
        case .skills: "ai remie tools"
        case .organization: "workspace settings branding tracking domain ownership name"
        case .standing: "limits usage posture"
        case .team: "members roles invite"
        case .data: "export import archive backup"
        case .migration: "migrate another tool switch import"
        case .agency: "clients reseller"
        }
    }

    private var info: (WorkspaceToolGroup, String, String, String) {
        switch self {
        case .leads: (.audience, "Lead finder", "map", "Search businesses and find contacts")
        case .forms: (.audience, "Forms", "list.bullet.rectangle", "Design, publish and review submissions")
        case .segments: (.audience, "Segments", "person.2", "Live audiences and campaign enrollment")
        case .labels: (.audience, "Labels", "tag", "Contact and inbox labels")
        case .suppressions: (.audience, "Suppression list", "hand.raised", "Excluded addresses and domains")
        case .imports: (.audience, "Contact data", "tray.and.arrow.down", "Import history, verification and exports")
        case .crm: (.sales, "CRM", "rectangle.3.group", "Pipelines, deals, tasks and meetings")
        case .automations: (.sales, "Automations", "point.3.connected.trianglepath.dotted", "Build flows and inspect runs")
        case .templates: (.sales, "Templates", "doc.on.doc", "Write, preview and share email copy")
        case .social: (.sales, "Social accounts", "bubble.left.and.bubble.right", "Connections, conversations and searches")
        case .domains: (.sending, "Sending domains", "globe", "DNS, authentication and reputation")
        case .setup: (.sending, "Mailbox setup", "envelope.badge", "Sign-in, grants, imports and orders")
        case .sending: (.sending, "Sending rules", "slider.horizontal.3", "Deliverability, replies and inbox tagging")
        case .placement: (.sending, "Placement tests", "tray.full", "Run tests, batches and manage seeds")
        case .inbox: (.sending, "Inbox tools", "tray.2", "Agent, rules and shared inbox settings")
        case .reports: (.insights, "Reports", "doc.text", "Client reports, links and schedules")
        case .metrics: (.insights, "Analytics", "chart.xyaxis.line", "Compare campaigns and inspect deliverability")
        case .advisor: (.insights, "Advisor", "lightbulb", "Review workspace recommendations")
        case .integrations: (.connect, "Integrations", "puzzlepiece.extension", "Connect services, map fields and sync")
        case .keys: (.connect, "API keys", "key", "Permissions, expiry and access")
        case .webhooks: (.connect, "Webhooks", "bolt.horizontal", "Endpoints, events and deliveries")
        case .oauth: (.connect, "OAuth apps", "app.connected.to.app.below.fill", "Applications and authorizations")
        case .skills: (.connect, "AI skills", "sparkles", "Manage skills and Remie’s tools")
        case .organization: (.manage, "Workspace", "building.2", "General, branding, tracking and ownership")
        case .standing: (.manage, "Workspace standing", "gauge.with.dots.needle.33percent", "Sending posture, limits and usage")
        case .team: (.manage, "Teams and roles", "person.3", "Members, permissions and resource access")
        case .data: (.manage, "Workspace data", "archivebox", "Export and import workspace archives")
        case .migration: (.manage, "Migrate", "arrow.right.arrow.left", "Bring data from another tool")
        case .agency: (.manage, "Agency", "building.2.crop.circle", "Clients, staff and agency operations")
        }
    }

    /// Mirrors the base read each page opens with (routes.go), so no tool opens onto a refusal.
    @MainActor func available(_ session: SessionStore) -> Bool {
        // Agency pages authorize each client through the caller's own membership there.
        if self == .agency { return true }
        guard !session.restricted else { return false }
        switch self {
        case .leads, .forms, .segments, .labels, .crm, .suppressions, .imports: return session.can(.viewContacts)
        case .automations, .integrations: return session.can(.manageSettings) || session.can(.useIntegrations)
        case .templates: return session.can(.viewCampaigns)
        // Social opens on whichever page the role reads: accounts (manage_emails), search (view_contacts) or conversations (access_unibox).
        case .social: return session.can(.manageEmails) || session.can(.viewContacts) || session.can(.accessUnibox)
        case .domains, .setup: return session.can(.manageEmails)
        case .inbox: return session.can(.accessUnibox)
        case .sending, .webhooks: return session.can(.manageSettings)
        case .skills: return session.can(.manageSettings) || session.can(.useAI)
        case .migration: return session.can(.manageContacts)
        case .placement, .reports, .metrics, .advisor: return session.can(.viewAnalytics)
        case .keys: return session.can(.manageAPIKeys)
        // Archives are owner-only, checked in the handler.
        case .data: return session.isOwner
        case .organization, .standing, .team, .oauth, .agency: return true
        }
    }

    @ViewBuilder @MainActor var destination: some View {
        switch self {
        case .leads: LeadFinderView()
        case .forms: FormsView()
        case .segments: SegmentsView()
        case .labels: ContactLabelsView()
        case .suppressions: SuppressionsView()
        case .imports: ContactDataView()
        case .crm: CRMWorkspaceView()
        case .automations: AutomationsView()
        case .templates: TemplateLibraryView()
        case .social: SocialWorkspaceView()
        case .domains: SendingDomainsView()
        case .setup: MailboxSetupView()
        case .sending: OutreachSettingsView()
        case .placement: PlacementTestsView()
        case .inbox: InboxToolsView()
        case .reports: ClientReportsView()
        case .metrics: WorkspaceAnalyticsView()
        case .advisor: AdvisorView()
        case .integrations: IntegrationsView()
        case .keys: APIKeysView()
        case .webhooks: WebhooksView()
        case .oauth: OAuthAppsView()
        case .skills: AISkillsView()
        case .organization: OrganizationSettingsView()
        case .standing: WorkspaceStandingView()
        case .team: WorkspaceTeamView()
        case .data: WorkspaceDataView()
        case .migration: MigrationView()
        case .agency: AgencyView()
        }
    }
}
