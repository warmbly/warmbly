import SwiftUI

/// Third-party apps on the Warmbly API; they install on their developer's site and return through consent.
struct IntegrationCommunityView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Group {
            if IntegrationAccess.canRead(env.session) {
                IntegrationStoreBrowser(fixedKind: .community)
            } else {
                ContentUnavailableView("No access to integrations", systemImage: "lock",
                                       description: Text("Ask a workspace admin for the Manage settings or Use integrations permission."))
            }
        }
        .navigationTitle("Community apps")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// This member's own authorization of one app, read from `GET /oauth/authorized-apps`; separate from the app's workspace installs.
@MainActor @Observable
final class IntegrationGrantState {
    enum Phase {
        case idle, loading, absent
        case granted(WorkspaceDocument)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private var key: String?
    private var generation = 0

    var grant: WorkspaceDocument? {
        if case let .granted(row) = phase { return row }
        return nil
    }

    /// `key` binds the read to the scope and app it was asked for; `current` reports the key now on screen.
    func load(_ api: APIClient, key: String, applicationID: String, current: @escaping @MainActor () -> String) async {
        if key != self.key { phase = .idle; self.key = key }
        generation += 1
        let mine = generation
        guard !applicationID.isEmpty, UUID(uuidString: applicationID) != nil else { phase = .absent; return }
        if case .granted = phase {} else { phase = .loading }
        do {
            let answer: WorkspaceValue = try await api.get("oauth/authorized-apps")
            guard !Task.isCancelled, mine == generation, key == self.key, key == current() else { return }
            let row = answer.record.rows("authorized_apps").first { $0.text("application_id").lowercased() == applicationID.lowercased() }
            phase = row.map(Phase.granted) ?? .absent
        } catch is CancellationError {
            return
        } catch {
            guard mine == generation, key == self.key, key == current() else { return }
            phase = .failed(error.localizedDescription)
        }
    }

    /// After a revoke: no read started before it may bring the access back.
    func revoked(key: String) {
        guard key == self.key else { return }
        generation += 1
        phase = .absent
    }
}

/// A community app's page: what it does, who makes it, the access it asks for and this member's approval.
struct IntegrationCommunityAppView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    let slug: String
    @State private var grant = IntegrationGrantState()
    @State private var installAsk: InstallAsk?
    /// Set when the member left for the developer's site, so the page re-reads when they come back.
    @State private var awaitingReturn: String?
    @State private var handoffRefused = false

    /// The install exactly as confirmed: destination, app and scope at the moment it was asked.
    private struct InstallAsk: Identifiable {
        let id = UUID()
        let url: URL
        let host: String
        let applicationID: String
        let scope: String
    }

    private var cleanSlug: String { slug.trimmingCharacters(in: .whitespaces).lowercased() }
    private var scope: String { IntegrationScope.current(env.session) }

    var body: some View {
        if !IntegrationAccess.canRead(env.session) {
            ContentUnavailableView("No access to integrations", systemImage: "lock",
                                   description: Text("Ask a workspace admin for the Manage settings or Use integrations permission."))
                .navigationTitle("App")
        } else if !IntegrationListingLink.validSlug(cleanSlug) {
            ContentUnavailableView("Not an app link", systemImage: "link",
                                   description: Text("That address doesn't name a community app."))
                .navigationTitle("App")
        } else {
            screen
        }
    }

    private var screen: some View {
        WorkspaceScreen("App", .init("integrations/community/\(cleanSlug)")) { page, load in
            let app = page.root
            let appID = app.text("application_id")
            if app.text("slug").lowercased() != cleanSlug {
                Section { Text("This listing couldn't be confirmed. Go back and open it again.").foregroundStyle(.secondary) }
            } else {
                header(app)
                    .onChange(of: scenePhase) { _, phase in
                        guard phase == .active, let pending = awaitingReturn else { return }
                        awaitingReturn = nil
                        guard pending == scope + "|" + appID else { return }
                        load.reload()
                        Task { await loadGrant(appID) }
                    }
                    .task(id: scope + "|" + appID) { await loadGrant(appID) }
                facts(app)
                permissions(app)
                grantSection(app, load: load)
                links(app)
                Section("Share") {
                    IntegrationListingShare(slug: cleanSlug, name: app.text("name"))
                }
            }
        }
        .onChange(of: scope) { installAsk = nil; awaitingReturn = nil }
        .alert("The app changed", isPresented: $handoffRefused) {
            Button("OK") {}
        } message: {
            Text("This app's install address or your workspace changed after you confirmed, so nothing was opened. Check the page and try again.")
        }
    }

    // MARK: Sections

    @ViewBuilder private func header(_ app: WorkspaceDocument) -> some View {
        let install = IntegrationListingLink.https(app.text("install_url"))
        Section {
            HStack(spacing: 14) {
                IntegrationCommunityGlyph(name: app.text("name"), size: 48)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(app.text("name")).font(.title3.weight(.semibold))
                        if app.text("status") == "featured" {
                            Text("Featured").font(.caption2.weight(.semibold)).padding(.horizontal, 5).padding(.vertical, 1)
                                .background(WTheme.accentDeep.opacity(0.12), in: Capsule()).foregroundStyle(WTheme.accentDeep)
                        }
                    }
                    Text("By \(app.text("developer", "a community developer"))").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            if !app.text("tagline").isEmpty { Text(app.text("tagline")) }
            if !app.text("description").isEmpty {
                Text(app.text("description")).font(.subheadline).foregroundStyle(.secondary)
            }
            if let install, let host = install.host() {
                Button {
                    installAsk = InstallAsk(url: install, host: host, applicationID: app.text("application_id"), scope: scope)
                } label: {
                    Label(grant.grant != nil ? "Install again" : "Install", systemImage: "arrow.up.forward.app")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .confirmationDialog("Install \(app.text("name"))?", isPresented: Binding(
                    get: { installAsk != nil }, set: { if !$0 { installAsk = nil } }
                ), titleVisibility: .visible, presenting: installAsk) { ask in
                    Button("Open \(ask.host)") { handoff(ask, app: app) }
                    Button("Cancel", role: .cancel) {}
                } message: { ask in
                    Text("Install opens \(ask.host), run by the app's developer. You then approve exactly the access listed here in Warmbly; nothing is approved until you do. You can remove it at any time.")
                }
            } else {
                Text("This app doesn't list a secure install address. Contact its developer to connect it.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func facts(_ app: WorkspaceDocument) -> some View {
        Section("About") {
            LabeledContent("Developer", value: app.text("developer", "Community developer"))
            LabeledContent("Category", value: IntegrationProviders.categoryName(app.text("category")))
            if let published = IntegrationSlackMyLinkSection.date(app.text("published_at")) {
                LabeledContent("Published", value: published.formatted(date: .abbreviated, time: .omitted))
            }
            LabeledContent("Installs", value: app.int("installs") == 1 ? "1 workspace" : "\(app.int("installs").formatted()) workspaces")
            LabeledContent("In this workspace", value: app.flag("installed") ? "Approved by a member" : "Not in use")
        }
    }

    @ViewBuilder private func permissions(_ app: WorkspaceDocument) -> some View {
        let rows = app.rows("permissions")
        Section {
            if rows.isEmpty {
                Text("This app asks for no API permissions.").foregroundStyle(.secondary)
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, permission in
                VStack(alignment: .leading, spacing: 2) {
                    Label(permission.text("name").workspaceLabel, systemImage: "checkmark.shield").foregroundStyle(WTheme.ink)
                    if !permission.text("description").isEmpty {
                        Text(permission.text("description")).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                    if !permission.text("category").isEmpty {
                        Text(permission.text("category").workspaceLabel).font(.caption).foregroundStyle(WTheme.inkTertiary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Access it asks for")
        } footer: {
            Text("Community apps are built and supported by their developers, not Warmbly. The consent screen shows this list again before anything is approved.")
        }
    }

    @ViewBuilder private func grantSection(_ app: WorkspaceDocument, load: WorkspaceLoad) -> some View {
        let appID = app.text("application_id")
        let name = app.text("name")
        let key = scope + "|" + appID
        Section {
            switch grant.phase {
            case .idle, .loading:
                HStack { Text("Checking your approval…").foregroundStyle(.secondary); Spacer(); ProgressView() }
            case .absent:
                Text("You haven't approved this app in this workspace.").foregroundStyle(.secondary)
            case let .failed(message):
                Label("Couldn't check your approval: \(message)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.negative)
                Button("Try again") { Task { await loadGrant(appID) } }
            case let .granted(authorization):
                LabeledContent("Approved", value: IntegrationText.date(authorization.text("authorized_at")))
                if !authorization.text("last_used_at").isEmpty {
                    LabeledContent("Last used", value: IntegrationText.date(authorization.text("last_used_at")))
                }
                LabeledContent("Can launch campaigns", value: authorization.flag("launch_campaigns") ? "Yes" : "No")
                if authorization.flag("launch_campaigns") {
                    WorkspaceButton("Stop launching campaigns", symbol: "pause.circle", destructive: true,
                                    confirmation: "Stop \(name) from launching and pausing campaigns? It stays connected with its other access.") {
                        try requireCurrent(key, appID)
                        _ = try await env.api.change(.delete, "oauth/authorized-apps/\(appID)/launch")
                        grant.revoked(key: key)
                        await loadGrant(appID)
                    }
                }
                WorkspaceButton("Remove access", symbol: "xmark.circle", destructive: true,
                                confirmation: "Remove \(name)'s access? Its tokens stop working right away.") {
                    try requireCurrent(key, appID)
                    _ = try await env.api.change(.delete, "oauth/authorized-apps/\(appID)")
                    grant.revoked(key: key)
                    load.reload()
                }
            }
        } header: {
            Text("Your approval")
        } footer: {
            Text("This is the access you approved. Other members manage their own.")
        }
    }

    @ViewBuilder private func links(_ app: WorkspaceDocument) -> some View {
        let links = [("Website", "website_url"), ("Support", "support_url"), ("Privacy policy", "privacy_url")]
            .compactMap { title, key in IntegrationListingLink.https(app.text(key)).map { (title, $0) } }
        if !links.isEmpty {
            Section("Links") {
                ForEach(links, id: \.0) { title, url in
                    Button(title, systemImage: "safari") { openURL(url) }
                }
            }
        }
    }

    // MARK: Actions

    private func loadGrant(_ appID: String) async {
        let key = scope + "|" + appID
        await grant.load(env.api, key: key, applicationID: appID) { [env] in IntegrationScope.current(env.session) + "|" + appID }
    }

    private func requireCurrent(_ key: String, _ appID: String) throws {
        guard key == scope + "|" + appID else {
            throw WorkspaceIssue("Your workspace or access changed. Nothing was changed; open the app again.")
        }
    }

    /// Opens the developer's site only when what was confirmed is still what the page shows.
    private func handoff(_ ask: InstallAsk, app: WorkspaceDocument) {
        installAsk = nil
        guard ask.scope == scope,
              app.text("application_id") == ask.applicationID,
              app.text("slug").lowercased() == cleanSlug,
              let url = IntegrationListingLink.https(app.text("install_url")), url == ask.url,
              url.host()?.lowercased() == ask.host.lowercased()
        else {
            handoffRefused = true
            return
        }
        awaitingReturn = ask.scope + "|" + ask.applicationID
        openURL(url)
    }
}
