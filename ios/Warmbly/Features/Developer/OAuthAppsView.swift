import SwiftUI

/// Registered OAuth apps for developers, and every member's own authorizations, CLI sign-ins and consent links.
struct OAuthAppsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var load = WorkspaceLoad()
    @State private var creating = false

    var body: some View {
        Group {
            // Registering apps is the manage API keys family, the same gate the server holds.
            if env.session.can(.manageAPIKeys) {
                developer
            } else {
                List { OAuthAccessSections() }
                    .listStyle(.insetGrouped)
                    .navigationTitle("OAuth apps")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .onChange(of: env.session.can(.manageAPIKeys)) { _, allowed in
            if !allowed { load.reset(); creating = false }
        }
    }

    private var developer: some View {
        DevScreen("OAuth apps", .init("oauth/applications", key: "applications"), load: load, domains: [.apiKeys, .integrations]) { page in
            let access = page.root.object("developer_access")
            let blocked = access.flag("blocked")
            if blocked {
                Section {
                    Label("The instance’s administrators blocked this workspace from registering and publishing apps\(access.text("reason").isEmpty ? "." : ": \(access.text("reason"))") Existing apps keep working unless they’re suspended.",
                          systemImage: "hand.raised")
                        .foregroundStyle(WTheme.warning)
                }
            }
            Section {
                Button { creating = true } label: { Label("Register app", systemImage: "plus") }
                    .disabled(blocked || !env.session.canAct(.manageAPIKeys))
            } footer: {
                Text("An app connects to Warmbly on a member’s behalf through OAuth, with only the permissions they approve.")
            }
            Section("Your apps") {
                WorkspaceRows(page.rows, empty: "No OAuth apps yet.") { app in
                    NavigationLink {
                        OAuthAppDetailView(id: app.recordID, blocked: blocked, changed: load.reload)
                    } label: {
                        OAuthAppRow(app: app)
                    }
                }
            }
            OAuthAccessSections()
        }
        .sheet(isPresented: $creating, onDismiss: load.reload) {
            NavigationStack { OAuthAppEditor(app: nil) }
        }
    }
}

/// Connecting, authorizing and reviewing, which every member reaches.
struct OAuthAccessSections: View {
    @Environment(AppEnvironment.self) private var env

    private var serverURL: String { AppConfig.apiBaseURL?.appending(path: "mcp").absoluteString ?? "" }

    var body: some View {
        if !serverURL.isEmpty {
            Section {
                DevValueRow(label: "MCP server", value: serverURL)
            } header: {
                Text("Connect GraphKit or an MCP client")
            } footer: {
                Text("Paste this address into the app and approve access in Warmbly. It needs no app registration or API key.")
            }
        }
        Section {
            NavigationLink { OAuthAuthorizationsView(workspace: false) } label: {
                Label("Apps you’ve authorized", systemImage: "person.badge.key")
            }
            if env.session.can(.manageAPIKeys) || env.session.can(.manageSettings) {
                NavigationLink { OAuthAuthorizationsView(workspace: true) } label: {
                    Label("Everyone’s authorizations", systemImage: "person.2.badge.key")
                }
            }
        } header: {
            Text("Authorized apps")
        } footer: {
            Text("Revoking ends an app’s access right away.")
        }
        Section {
            NavigationLink { CLIAuthorizeView() } label: {
                Label("Approve a CLI or AI agent", systemImage: "terminal")
            }
            NavigationLink { OAuthConsentEntryView() } label: {
                Label("Review an authorization link", systemImage: "link")
            }
        } header: {
            Text("Sign-in requests")
        } footer: {
            Text("Approve a code your terminal or AI agent shows, or open an app’s authorization link here instead of in a browser.")
        }
    }
}

struct OAuthAppRow: View {
    let app: WorkspaceDocument

    var body: some View {
        HStack(spacing: 12) {
            DevLogo(url: app.text("logo_url"))
            VStack(alignment: .leading, spacing: 4) {
                Text(app.text("name")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(2)
                Text(app.text("client_id")).font(WFont.code(11)).foregroundStyle(WTheme.inkTertiary).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    OAuthAppStateTag(app: app)
                    if !app.text("webhook_url").isEmpty { DevTag(text: "Webhook", color: WTheme.accentDeep) }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct OAuthAppStateTag: View {
    let app: WorkspaceDocument

    var body: some View {
        if app.devDate("suspended_at") != nil {
            DevTag(text: "Suspended", color: WTheme.negative)
        } else if app.text("status") != "active" {
            DevTag(text: app.text("status", "Disabled").workspaceLabel, color: WTheme.paused)
        } else {
            DevTag(text: "Active", color: WTheme.positive)
        }
    }
}

// MARK: - Authorizations

/// The member's own authorizations, or every member's for people who manage credentials.
struct OAuthAuthorizationsView: View {
    @Environment(AppEnvironment.self) private var env
    let workspace: Bool
    @State private var load = WorkspaceLoad()
    @State private var catalog: DevPermissionCatalog?

    private var query: WorkspaceQuery {
        workspace ? .init("oauth/workspace-authorizations", key: "authorizations") : .init("oauth/authorized-apps", key: "authorized_apps")
    }

    var body: some View {
        DevScreen(workspace ? "Everyone’s authorizations" : "Apps you’ve authorized", query, load: load, domains: [.apiKeys, .integrations]) { page in
            Section {
                WorkspaceRows(page.rows, empty: workspace ? "No member has authorized an app in this workspace." : "You haven’t authorized any apps in this workspace.") { grant in
                    NavigationLink {
                        OAuthAuthorizationView(grant: grant, workspace: workspace, catalog: catalog, changed: load.reload)
                    } label: {
                        OAuthAuthorizationRow(grant: grant, workspace: workspace)
                    }
                }
            } footer: {
                Text(workspace ? "Each row is one member’s authorization. Revoking it ends that member’s connection to the app here." : "Authorizations in other workspaces are managed there.")
            }
        }
        .task(id: env.session.currentOrgID) {
            // The catalog names the permissions; without manage API keys the counts still show.
            if env.session.can(.manageAPIKeys) {
                catalog = try? await DevPermissionCatalog.load(env.api)
            } else {
                catalog = nil
            }
        }
    }
}

private func grantMember(_ grant: WorkspaceDocument) -> String {
    grant.firstText(["user_name", "user_email"], fallback: "A former member")
}

struct OAuthAuthorizationRow: View {
    let grant: WorkspaceDocument
    let workspace: Bool

    var body: some View {
        HStack(spacing: 12) {
            DevLogo(url: grant.text("logo_url"))
            VStack(alignment: .leading, spacing: 4) {
                Text(grant.text("name")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(2)
                Text(workspace ? "\(grantMember(grant)) · \(grant.devStamp("authorized_at"))" : "Authorized \(grant.devStamp("authorized_at"))")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                HStack(spacing: 6) {
                    if grant.flag("launch_campaigns") { DevTag(text: "Can launch campaigns", color: WTheme.warning) }
                    if grant.flag("self_registered") { DevTag(text: "Self-registered", color: WTheme.inkSecondary) }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct OAuthAuthorizationView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let grant: WorkspaceDocument
    let workspace: Bool
    let catalog: DevPermissionCatalog?
    let changed: () -> Void
    @State private var launch: Bool

    init(grant: WorkspaceDocument, workspace: Bool, catalog: DevPermissionCatalog?, changed: @escaping () -> Void) {
        self.grant = grant
        self.workspace = workspace
        self.catalog = catalog
        self.changed = changed
        _launch = State(initialValue: grant.flag("launch_campaigns"))
    }

    private var path: String {
        let app = grant.text("application_id")
        return workspace ? "oauth/workspace-authorizations/\(app)/members/\(grant.text("user_id"))" : "oauth/authorized-apps/\(app)"
    }

    private var who: String { workspace ? grantMember(grant) : "you" }

    var body: some View {
        let name = grant.text("name")
        List {
            Section {
                HStack(spacing: 12) {
                    DevLogo(url: grant.text("logo_url"), size: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name).font(.headline).foregroundStyle(WTheme.ink)
                        if DevURL.web(grant.text("website_url")) {
                            Text(DevURL.host(grant.text("website_url"))).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                        }
                    }
                }
                .padding(.vertical, 4)
                if grant.flag("self_registered") {
                    Text("This client registered itself, as MCP agents do, so it chose its own name.")
                        .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
            }
            Section("Authorization") {
                if workspace {
                    LabeledContent("Member", value: grantMember(grant))
                    if !grant.text("user_email").isEmpty, !grant.text("user_name").isEmpty {
                        LabeledContent("Email", value: grant.text("user_email"))
                    }
                }
                LabeledContent("Authorized", value: grant.devStamp("authorized_at"))
                LabeledContent("Last used", value: grant.devWhen("last_used_at"))
                LabeledContent("Launch campaigns", value: launch ? "Allowed" : "Not allowed")
                NavigationLink {
                    DevGrantedList(title: "Permissions", mask: grant.devMask("scopes"), catalog: catalog)
                } label: {
                    LabeledContent("Permissions", value: "\(grant.devMask("scopes").nonzeroBitCount)")
                }
            }
            if launch {
                Section {
                    WorkspaceButton("Stop launching campaigns", symbol: "pause.circle",
                                    confirmation: "Stop \(name) from launching and pausing campaigns for \(who)? It keeps its other access.") {
                        try await env.api.change(.delete, path + "/launch")
                        launch = false
                        changed()
                    }
                } footer: {
                    Text("Launching sends real mail, so this can be taken back on its own.")
                }
            }
            Section {
                WorkspaceButton("Revoke access", symbol: "xmark.circle", destructive: true,
                                confirmation: "This ends every connection to \(name) for \(who) in this workspace. The app loses access immediately.") {
                    try await env.api.change(.delete, path)
                    changed()
                    dismiss()
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: env.session.currentOrgID) { dismiss() }
    }
}
