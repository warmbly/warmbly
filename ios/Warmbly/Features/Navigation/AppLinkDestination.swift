import Combine
import SwiftUI

extension AppRoute {
    /// Whether the member may open this here, mirroring the shell's tab gates and the tools hub.
    @MainActor
    func allowed(_ env: AppEnvironment) -> Bool {
        let session = env.session
        let open = !session.restricted
        switch self {
        case .inbox, .thread: return session.can(.accessUnibox)
        case .campaigns, .campaign: return session.can(.viewCampaigns)
        case .analytics: return session.can(.viewAnalytics)
        case .deliverability: return open && session.can(.viewAnalytics)
        case .contacts, .contact, .deals, .tasks, .meetings, .forms, .form, .deal, .task, .segment:
            return open && session.can(.viewContacts)
        case .mailboxes, .mailbox, .mailboxResources, .domains, .storeDomains, .storeOrder, .storeOrders:
            return open && session.can(.manageEmails)
        case .vendorImport: return open && session.canAct(.manageEmails)
        case .automations, .automation, .integrations:
            return open && (session.can(.manageSettings) || session.can(.useIntegrations))
        case .communityApp, .integrationConnection, .integrationProvider, .integrationEntry: return IntegrationAccess.canRead(session)
        case .placement, .placementTest, .placementBatch, .reports, .report: return open && session.can(.viewAnalytics)
        case .template: return HubAccess(env).allows(.templates)
        case .social: return open && (session.can(.manageEmails) || session.can(.viewContacts) || session.can(.accessUnibox))
        case .socialThread: return open && session.can(.accessUnibox)
        case .agency, .agencyPage: return true
        case let .settings(destination): return HubAccess(env).allows(destination)
        case .team: return HubAccess(env).allows(.team)
        case .assistant: return open && session.can(.useAI)
        case let .tool(tool): return tool.available(session)
        case let .workspacePage(page): return page.available(session)
        case .lead: return WorkspaceTool.leads.available(session)
        case .slackLink, .oauthReview, .cliReview, .invitation, .passwordReset: return true
        }
    }

    /// Routes whose screen brings its own navigation stack and close control, so they are covered, not pushed.
    var ownsNavigation: Bool {
        switch self {
        case .mailboxes, .mailbox, .analytics, .deliverability, .deals, .tasks, .meetings, .assistant: true
        default: false
        }
    }

    /// An app, CLI or AI agent asking for access.
    var isAccessReview: Bool {
        switch self {
        case .oauthReview, .cliReview: true
        default: false
        }
    }

    /// The shell tab that already shows this, when a link names a whole list.
    var tab: AppTab? {
        switch self {
        case .inbox: .inbox
        case .campaigns: .campaigns
        case .contacts: .contacts
        default: nil
        }
    }
}

/// A route's screen pushed in the caller's stack; by-id reads verify the record and report deletion or lost access.
struct AppLinkDestination: View {
    @Environment(AppEnvironment.self) private var env
    let route: AppRoute

    var body: some View {
        Group {
            if !route.allowed(env) {
                AppLinkUnavailable(title: "Not available", message: "Your role in this workspace doesn't include this.")
            } else {
                content
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch route {
        case let .thread(key, mailboxID):
            UniboxThreadView(threadID: key, mailboxID: mailboxID)
                .id("\(env.session.currentOrgID ?? "")|\(key)")
        case let .campaign(id, section):
            CampaignLinkDestination(id: id, section: section)
        case let .contact(id):
            ContactLinkDestination(id: id)
        case .mailboxResources:
            MailboxResourcesView()
        case let .vendorImport(connectionID, organizationID):
            if organizationID == env.session.currentOrgID {
                MailboxVendorImportView(connectionID: connectionID, organizationID: organizationID)
                    .id("\(organizationID)|\(connectionID)")
            } else {
                AppLinkUnavailable(title: "Another workspace", message: "These mailboxes are imported in another workspace. Switch to it first.")
            }
        case .automations: AutomationsView()
        case let .automation(id): AutomationDetailView(id: id).id(id)
        case .forms: FormsView()
        case let .form(id, tab): FormDetailView(formID: id, tab: tab).id(id)
        case .placement: PlacementTestsView()
        case let .placementTest(id): PlacementTestDetail(id: id).id(id)
        case let .placementBatch(id): PlacementBatchDetail(id: id).id("\(env.session.currentOrgID ?? "")|\(id)")
        case .domains: SendingDomainsView()
        case .storeDomains: StoreDomainsView()
        case let .storeOrder(id): StoreOrderDetailView(id: id).id("\(env.session.currentOrgID ?? "")|\(id)")
        case .storeOrders: StoreOrdersView()
        case .integrations: IntegrationsView()
        case let .integrationConnection(id): IntegrationLinkDestination(id: id, provider: nil)
        case let .integrationProvider(slug, id): IntegrationLinkDestination(id: id, provider: slug)
        case let .integrationEntry(provider): IntegrationEntryLinkDestination(provider: provider)
        case let .communityApp(slug): IntegrationCommunityAppView(slug: slug).id("\(env.session.currentOrgID ?? "")|\(slug)")
        case .social: SocialWorkspaceView()
        case let .socialThread(id): SocialThreadLinkDestination(id: id)
        case .reports: ClientReportsView()
        case let .report(id):
            AppLinkRecord(id: id, noun: "report", fetch: { api in try await api.get("reports/\(id)") as WorkspaceDocument },
                          matches: { $0.recordID.lowercased() == id }) { report in
                ClientReportDetailView(report: report) {}
            }
        case let .deal(id): CRMRecordDetails(kind: .deals, id: id).id("\(env.session.currentOrgID ?? "")|\(id)")
        case let .task(id): CRMRecordDetails(kind: .tasks, id: id).id("\(env.session.currentOrgID ?? "")|\(id)")
        case let .segment(id): SegmentDetail(id: id).id("\(env.session.currentOrgID ?? "")|\(id)")
        case let .template(id): TemplateLinkDestination(id: id)
        case .agency: AgencyView()
        case let .agencyPage(page): AgencyView(opening: page)
        case let .settings(destination): SettingsDestinationPage(destination: destination)
        case let .team(tab): WorkspaceTeamView(initialTab: tab)
        case let .tool(tool): tool.destination
        case let .workspacePage(page): page.destination
        case let .lead(id): LeadLinkDestination(id: id).id("\(env.session.currentOrgID ?? "")|\(id)")
        case let .slackLink(code): IntegrationSlackLinkView(initialCode: code)
        case let .oauthReview(params): OAuthConsentView(params: params)
        case let .cliReview(code): CLIAuthorizeView(code: code)
        case .invitation: PersonalInvitationsView()
        case .passwordReset:
            AppLinkUnavailable(title: "You're signed in", message: "To reset this account's password from a link, sign out first. You can change your password in Security while signed in.")
        case .inbox, .campaigns, .contacts, .mailboxes, .mailbox, .analytics, .deliverability, .deals, .tasks, .meetings, .assistant:
            // Shown by the shell (a tab) or as a cover; reached here only through a stale caller.
            AppLinkUnavailable(title: route.title, message: "Open it from its own page.")
        }
    }
}

/// A route that brings its own stack, presented over everything with its own close control.
struct AppLinkCover: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let route: AppRoute

    var body: some View {
        if !route.allowed(env) {
            NavigationStack {
                AppLinkUnavailable(title: "Not available", message: "Your role in this workspace doesn't include this.")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            }
            .appRoutingSurface()
        } else if route.ownsNavigation {
            owned.appRoutingSurface()
        } else {
            // Hosts routing itself.
            AppLinkSheet(route: route)
        }
    }

    @ViewBuilder private var owned: some View {
        switch route {
        case .mailboxes: MailboxesRootView(onClose: { dismiss() })
        case let .mailbox(id, tab): MailboxesRootView(onClose: { dismiss() }, initialMailboxID: id, initialTab: tab)
        case .analytics: AnalyticsRootView(onClose: { dismiss() })
        case .deliverability: AnalyticsRootView(onClose: { dismiss() }, opening: .deliverability)
        case .deals: CRMDealsView()
        case .tasks: CRMTasksView()
        case .meetings: CRMMeetingsView()
        case let .assistant(sessionID): AssistantView(page: nil, initialPrompt: nil, resource: nil, sessionID: sessionID)
        default: AppLinkDestination(route: route)
        }
    }
}

/// A pushable route shown on its own, in a fresh stack with a close button.
struct AppLinkSheet: View {
    @Environment(\.dismiss) private var dismiss
    let route: AppRoute

    var body: some View {
        NavigationStack {
            AppLinkDestination(route: route)
                .toolbar {
                    // A review opens with the logo where the button would be, as on the web.
                    ToolbarItem(placement: route.isAccessReview ? .topBarTrailing : .cancellationAction) {
                        if route.isAccessReview {
                            Button("Close", systemImage: "xmark") { dismiss() }
                        } else {
                            Button("Close") { dismiss() }
                        }
                    }
                }
        }
        // A row inside (a notification, a related record) opens on top of this page rather than waiting for it.
        .appRoutingSurface()
        .presentationSizing(LinkedPageSizing(review: route.isAccessReview))
    }
}

/// Opens a route: pushed or covered here, or after a confirmed workspace switch; disabled with a reason when refused.
struct AppLinkButton<Label: View>: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router
    let route: AppRoute
    /// The workspace the destination lives in; nil means the one on screen.
    var orgID: String?
    /// Shown in the confirmation when switching; the membership's name is used when it is known.
    var workspaceName: String?
    @ViewBuilder let label: () -> Label
    @State private var covered = false
    @State private var asking = false

    init(_ route: AppRoute, in orgID: String? = nil, workspaceName: String? = nil, @ViewBuilder label: @escaping () -> Label) {
        self.route = route
        self.orgID = orgID
        self.workspaceName = workspaceName
        self.label = label
    }

    private var target: String? { orgID ?? env.session.currentOrgID }
    private var here: Bool { route.scope == .account || target == env.session.currentOrgID }

    var body: some View {
        if here {
            if !route.allowed(env) {
                label().disabled(true)
            } else if route.ownsNavigation {
                Button { covered = true } label: { label() }
                    .fullScreenCover(isPresented: $covered) { AppLinkCover(route: route) }
            } else {
                NavigationLink { AppLinkDestination(route: route) } label: { label() }
            }
        } else if let target, router.isMember(of: target) {
            Button { asking = true } label: { label() }
                .disabled(env.session.isSwitchingOrganization)
                .confirmationDialog(router.switchTitle(to: target, name: workspaceName), isPresented: $asking, titleVisibility: .visible) {
                    Button("Switch and open") { router.switchAndOpen(route, in: target) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(router.switchMessage(to: target))
                }
        } else {
            label().disabled(true)
        }
    }
}

/// A destination that could not be shown, keeping the surrounding back or close control.
struct AppLinkUnavailable: View {
    let title: String
    let message: String

    var body: some View {
        ContentUnavailableView(title, systemImage: "exclamationmark.triangle", description: Text(message))
    }
}

/// One campaign, shown only while the answer matches its read scope; a reload after a scope change shows the overview.
struct CampaignLinkDestination: View {
    let id: String
    let section: CampaignLinkSection
    @State private var opening: CampaignSectionRequest

    init(id: String, section: CampaignLinkSection = .overview) {
        self.id = id
        self.section = section
        _opening = State(initialValue: CampaignSectionRequest(section))
    }

    var body: some View {
        AppLinkRecord(id: id, noun: "campaign", fetch: { api in try await api.get("campaigns/\(id)") as Campaign },
                      matches: { $0.id.lowercased() == id.lowercased() }) { campaign in
            CampaignDetailView(campaign: campaign, opening: opening)
        }
    }
}

/// One contact (`GET /contacts/:id`), shown only while the answer is that contact in the scope it was read in.
struct ContactLinkDestination: View {
    let id: String

    var body: some View {
        AppLinkRecord(id: id, noun: "contact", fetch: { api in try await api.get("contacts/\(id)") as Contact },
                      matches: { $0.id.lowercased() == id.lowercased() }) { contact in
            ContactDetailView(contact: contact)
        }
    }
}

/// One social conversation (`GET /social/conversations/:id`), whose thread opens only while the answer is that conversation.
struct SocialThreadLinkDestination: View {
    let id: String

    var body: some View {
        AppLinkRecord(id: id, noun: "conversation",
                      fetch: { api in try await api.get("social/conversations/\(id)") as WorkspaceDocument },
                      matches: { $0.recordID.lowercased() == id }) { thread in
            SocialThread(thread: thread)
        }
    }
}

/// Reads one record by id and shows it only while it matches and the server, sign-in, workspace and access are unchanged.
struct AppLinkRecord<Value, Content: View>: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    let noun: String
    let fetch: @MainActor (APIClient) async throws -> Value
    let matches: (Value) -> Bool
    @ViewBuilder let content: (Value) -> Content
    @State private var loaded: (key: String, value: Value)?
    @State private var issue: (key: String, message: String)?
    /// Only the latest read may change the screen.
    @State private var serial = 0

    init(id: String, noun: String, fetch: @escaping @MainActor (APIClient) async throws -> Value,
         matches: @escaping (Value) -> Bool, @ViewBuilder content: @escaping (Value) -> Content) {
        self.id = id
        self.noun = noun
        self.fetch = fetch
        self.matches = matches
        self.content = content
    }

    private var key: String? {
        guard let owner = env.session.workspaceOwner else { return nil }
        return [APIClient.originKey(), String(env.session.clientPreviewSignIn), owner.userID, owner.orgID,
                env.session.shellIdentity, id].joined(separator: "|")
    }

    var body: some View {
        let key = key
        Group {
            if let loaded, loaded.key == key {
                content(loaded.value).id(loaded.key)
            } else if let issue, issue.key == key {
                AppLinkRetry(title: "Couldn't open the \(noun)", message: issue.message) { await load() }
            } else {
                ProgressView()
            }
        }
        .task(id: key) { await load() }
    }

    private func load() async {
        guard let key, let owner = env.session.workspaceOwner else { return }
        serial += 1
        let mine = serial
        issue = nil
        if loaded?.key != key { loaded = nil }
        func current() -> Bool { mine == serial && key == self.key && !Task.isCancelled }
        // Read per attempt and checked with the key, so a retry never runs under an earlier sign-in.
        let identity = await env.api.identity
        guard current() else { return }
        do {
            let fresh = try await WorkspaceContext.$owner.withValue(owner) {
                try await WorkspaceContext.$identity.withValue(identity) { try await fetch(env.api) }
            }
            guard current() else { return }
            guard matches(fresh) else {
                loaded = nil
                issue = (key, "The server answered with a different \(noun).")
                return
            }
            loaded = (key, fresh)
        } catch is CancellationError {
        } catch {
            guard current() else { return }
            loaded = nil
            issue = (key, AppLinkRetry.describe(error, noun: noun))
        }
    }
}

/// One reply template (`GET /templates/:id`), shown with a store of its own for the detail's actions.
struct TemplateLinkDestination: View {
    let id: String
    @State private var store = TemplatesStore()

    var body: some View {
        AppLinkRecord(id: id, noun: "template", fetch: { api in try await api.get("templates/\(id)") as EmailTemplate },
                      matches: { $0.id.lowercased() == id }) { template in
            TemplateDetailView(store: store, template: template)
        }
    }
}

/// One integration connection, optionally its provider's page when the provider matches; opening changes nothing.
struct IntegrationLinkDestination: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    let provider: String?

    var body: some View {
        AppLinkRecord(id: id, noun: "connection",
                      fetch: { api in try await read(api) },
                      matches: { loaded in
                          loaded.connection.recordID.lowercased() == id
                              && (provider.map { loaded.connection.text("provider") == $0 && ConnectorProvider.all.contains($0) } ?? true)
                      }) { loaded in
            if provider == nil {
                IntegrationConnectionView(connection: loaded.connection, entry: loaded.entry)
            } else {
                IntegrationProviderView(connection: loaded.connection)
            }
        }
    }

    /// The connection and, for the generic page only, its exact catalog entry; a failed catalog read leaves the entry out.
    @MainActor
    private func read(_ api: APIClient) async throws -> (connection: WorkspaceDocument, entry: WorkspaceDocument?) {
        let wantsCatalog = provider == nil && IntegrationAccess.canRead(env.session)
        let path = "integrations/connections/\(id)"
        async let detail: WorkspaceDocument = api.get(path)
        async let catalog = Self.catalog(api, wanted: wantsCatalog)
        let connection = try await detail.object("connection")
        let rows = await catalog
        let kind = connection.text("provider")
        return (connection, kind.isEmpty ? nil : rows.first { $0.text("provider") == kind })
    }

    private nonisolated static func catalog(_ api: APIClient, wanted: Bool) async -> [WorkspaceDocument] {
        guard wanted, let answer: WorkspaceValue = try? await api.get("integrations/catalog") else { return [] }
        return answer.record.rows("catalog")
    }
}

/// A CRM provider's directory page (`/app/integrations/{hubspot,pipedrive}`); opening it connects or syncs nothing.
struct IntegrationEntryLinkDestination: View {
    @Environment(AppEnvironment.self) private var env
    let provider: String
    @State private var directory = IntegrationDirectory()

    private var scope: String { IntegrationScope.current(env.session) }

    var body: some View {
        Group {
            if !IntegrationProviders.crm.contains(provider) {
                AppLinkUnavailable(title: "Not available", message: "This link doesn't name an integration the app opens.")
            } else if directory.loaded {
                IntegrationEntryView(provider: provider, directory: directory)
                    .safeAreaInset(edge: .top) { connectionsNotice }
            } else if let issue = directory.catalogIssue {
                AppLinkRetry(title: "Couldn't open the integration", message: issue) { await reload() }
            } else {
                ProgressView()
            }
        }
        .task(id: scope) { await reload() }
        .refreshable { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in Task { await reload() } }
    }

    /// A failed read is said, never shown as "not connected".
    @ViewBuilder private var connectionsNotice: some View {
        if let text = noticeText {
            Button { Task { await reload() } } label: {
                Label(text, systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.negative)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .background(.bar)
        }
    }

    private var noticeText: String? {
        if let issue = directory.connectionsIssue {
            return directory.connectionsLoaded ? "Couldn't refresh this workspace's connections. Tap to try again."
                : "Couldn't read this workspace's connections: \(issue) Tap to try again."
        }
        return directory.catalogIssue == nil ? nil : "Couldn't refresh the integration. Showing what was loaded before. Tap to try again."
    }

    private func reload() async { await directory.load(env.api, scope: scope) }
}

/// A failed read with a retry, for the by-id destinations.
struct AppLinkRetry: View {
    let title: String
    let message: String
    let retry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try again") { Task { await retry() } }
        }
    }

    static func describe(_ error: Error, noun: String) -> String {
        if case let APIError.server(status, _) = error, status == 403 || status == 404 {
            return "This \(noun) was deleted, or your access doesn't include it."
        }
        return (error as? APIError)?.errorDescription ?? error.localizedDescription
    }
}
