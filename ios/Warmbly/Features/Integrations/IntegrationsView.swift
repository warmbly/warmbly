import Combine
import SwiftUI

/// Built-in integrations, the workspace's connections and listed community apps, searched together as on the dashboard.
struct IntegrationsView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Group {
            if IntegrationAccess.canRead(env.session) {
                IntegrationStoreBrowser(fixedKind: nil)
            } else {
                List {
                    Section {
                        ContentUnavailableView("No access to integrations", systemImage: "lock",
                                               description: Text("Ask a workspace admin for the Manage settings or Use integrations permission."))
                    }
                    if !env.session.restricted, env.session.workspaceOwner != nil {
                        Section {
                            IntegrationSlackPersonalLink()
                        } footer: {
                            Text("Linking your own Slack account doesn't need integrations access.")
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("Integrations")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The member's own Slack link, open to every member whatever their integrations rights.
private struct IntegrationSlackPersonalLink: View {
    var body: some View {
        NavigationLink { IntegrationSlackPersonalView() } label: {
            WorkspaceRow("Your Slack account", "Link it with the code Warmbly sent you in Slack, or see your link", symbol: "person.crop.circle.badge.checkmark", color: WTheme.inkSecondary)
        }
    }
}

/// The directory list: search, sort and filters over built-in integrations and community apps.
struct IntegrationStoreBrowser: View {
    @Environment(AppEnvironment.self) private var env
    /// Community only when opened as the community directory.
    let fixedKind: IntegrationStoreFilters.Kind?
    @State private var directory = IntegrationDirectory()
    @State private var feed = IntegrationCommunityFeed()
    @State private var search = ""
    @State private var filters: IntegrationStoreFilters
    @State private var editingFilters = false
    @State private var openingLink = false
    /// A listing opened from a shared link, pushed on this list so Back returns to it.
    @State private var openedListing: IntegrationListingTarget?

    init(fixedKind: IntegrationStoreFilters.Kind?) {
        self.fixedKind = fixedKind
        _filters = State(initialValue: IntegrationStoreFilters().reset(keeping: fixedKind))
    }

    private var scope: String { IntegrationScope.current(env.session) }
    private var communityOnly: Bool { fixedKind == .community }
    private var searching: Bool { !search.trimmedField.isEmpty }
    private var defaultFilters: IntegrationStoreFilters { IntegrationStoreFilters().reset(keeping: fixedKind) }
    private var filtered: Bool { filters != defaultFilters }
    /// Either feed is enough to browse; a failing one never hides the other.
    private var ready: Bool { communityOnly ? feed.loaded : directory.loaded || feed.loaded }
    /// Hidden only once the server has said it has no community directory.
    private var canOpenLinks: Bool { feed.availability != .unsupported }

    var body: some View {
        List {
            issues
            if ready {
                if filtered { filterSummary }
                if !communityOnly && !searching && !filtered {
                    connectedSection(directory.connections)
                    shortcuts
                } else if !communityOnly, searching, filters.kind != .community, filters.status != .available {
                    connectedSection(matchingConnections)
                }
                results
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if !ready && directory.issue == nil && feed.issue == nil { ProgressView() }
        }
        .searchable(text: $search, prompt: communityOnly ? "Find a community app" : "Search integrations and apps")
        .toolbar {
            if canOpenLinks {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { openingLink = true } label: {
                        Label("Open an app link", systemImage: "link")
                    }
                    .accessibilityHint("Opens a community app from a link someone shared")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { editingFilters = true } label: {
                    let count = filters.activeCount(fixedKind: fixedKind)
                    Label(count > 0 ? "Sort and filter, \(count) active" : "Sort and filter",
                          systemImage: filtered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
            }
        }
        .sheet(isPresented: $editingFilters) {
            IntegrationStoreFilterSheet(filters: $filters, searching: searching, categories: categories,
                                        fixedKind: fixedKind, statusKnown: communityOnly || directory.connectionsLoaded)
        }
        .sheet(isPresented: $openingLink) {
            IntegrationListingOpenSheet { target in
                guard target.scope == scope else { return }
                openedListing = target
            }
        }
        .navigationDestination(item: $openedListing) { target in
            if target.scope == scope {
                IntegrationCommunityAppView(slug: target.slug).id(target.id)
            } else {
                ContentUnavailableView("Workspace changed", systemImage: "arrow.triangle.2.circlepath",
                                       description: Text("This app was opened for another workspace or access. Open the link again."))
            }
        }
        .task(id: scope) { await reload() }
        .refreshable { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in
            Task { await reload() }
        }
        .onChange(of: scope) { filters = defaultFilters; search = ""; openingLink = false; openedListing = nil }
    }

    private func reload() async {
        let scope = scope
        if communityOnly {
            await feed.load(env.api, scope: scope)
        } else {
            async let built: Void = directory.load(env.api, scope: scope)
            async let community: Void = feed.load(env.api, scope: scope)
            _ = await (built, community)
        }
    }

    // MARK: State lines

    @ViewBuilder private var issues: some View {
        if !communityOnly, let issue = directory.catalogIssue {
            issueRow(directory.loaded ? "Couldn't refresh the integrations. Showing what was loaded before." : issue)
        }
        if !communityOnly, let issue = directory.connectionsIssue {
            issueRow(directory.connectionsLoaded ? "Couldn't refresh this workspace's connections. Showing what was loaded before."
                     : "Couldn't read this workspace's connections: \(issue)")
        }
        if let issue = feed.issue {
            issueRow(feed.loaded ? "Couldn't refresh community apps. Showing what was loaded before." : "Couldn't load community apps: \(issue)")
        }
    }

    private func issueRow(_ text: String) -> some View {
        Section {
            Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
            Button("Try again") { Task { await reload() } }
        }
    }

    private var filterSummary: some View {
        Section {
            HStack(alignment: .firstTextBaseline) {
                Text(summaryText).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                Spacer(minLength: 8)
                Button("Reset") { filters = defaultFilters }.buttonStyle(.borderless).font(.footnote.weight(.semibold))
            }
            .accessibilityElement(children: .combine)
            .accessibilityHint("Reset clears the filters and the sort")
        }
    }

    private var summaryText: String {
        var parts: [String] = []
        if let sort = filters.sort { parts.append(sort.title) }
        if fixedKind == nil, filters.kind != .all { parts.append(filters.kind.title) }
        if filters.status != .all { parts.append(filters.status.title) }
        parts += categories.filter { filters.categories.contains($0) }.map { IntegrationProviders.categoryName($0) }
        parts += IntegrationStoreFilters.Method.allCases.filter { filters.methods.contains($0) }.map(\.title)
        if filters.featured { parts.append("Featured") }
        if filters.hideComingSoon { parts.append("No coming soon") }
        return parts.joined(separator: " · ")
    }

    // MARK: Data

    private var items: [IntegrationStoreItem] {
        (communityOnly ? [] : directory.catalog.map(IntegrationStoreItem.builtin)) + feed.apps.map(IntegrationStoreItem.community)
    }

    private var categories: [String] {
        let present = Set(items.map(\.category))
        return IntegrationProviders.categoryOrder.filter(present.contains) + present.subtracting(IntegrationProviders.categoryOrder).sorted()
    }

    private func connected(_ item: IntegrationStoreItem) -> Bool {
        switch item {
        case let .builtin(entry): !directory.connections(for: entry.text("provider")).isEmpty
        case let .community(app): app.flag("installed")
        }
    }

    private var shown: [IntegrationStoreItem] {
        IntegrationStoreSearch.apply(items, query: search, filters: filters, connected: connected)
    }

    private var matchingConnections: [WorkspaceDocument] {
        directory.connections.filter { connection in
            let entry = directory.entry(connection.text("provider")) ?? [:]
            if !filters.categories.isEmpty, !filters.categories.contains(entry.text("category", "other")) { return false }
            let haystack = [connection.text("label"), connection.text("external_account_name"), entry.text("name")].joined(separator: " ").lowercased()
            return IntegrationStoreSearch.words(search).allSatisfy { haystack.contains($0) }
        }
    }

    // MARK: Sections

    @ViewBuilder private func connectedSection(_ rows: [WorkspaceDocument]) -> some View {
        if !rows.isEmpty {
            Section("Connected") {
                ForEach(rows, id: \.recordID) { connection in
                    let entry = directory.entry(connection.text("provider"))
                    let status = IntegrationStatus(connection)
                    NavigationLink {
                        IntegrationConnectionView(connection: connection, entry: entry)
                    } label: {
                        HStack(spacing: 12) {
                            IntegrationGlyph(name: entry?.text("name") ?? "", category: entry?.text("category") ?? "")
                            VStack(alignment: .leading, spacing: 3) {
                                Text(connection.text("label", entry?.text("name") ?? connection.text("provider").workspaceLabel))
                                    .font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                                Label(status.title, systemImage: status.symbol)
                                    .font(.footnote).foregroundStyle(status.color)
                            }
                            Spacer(minLength: 0)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private var shortcuts: some View {
        Section {
            NavigationLink { IntegrationCommunityView() } label: {
                WorkspaceRow("Community apps", "Apps other developers built on the Warmbly API", symbol: "square.grid.2x2", color: WTheme.special)
            }
            if directory.connections(for: "slack").first != nil {
                NavigationLink { IntegrationSlackView() } label: {
                    WorkspaceRow("Warmbly for Slack", "Assistant, inbox, notifications and member links", symbol: "number", color: WTheme.accentDeep)
                }
            }
            IntegrationSlackPersonalLink()
        }
    }

    @ViewBuilder private var results: some View {
        let rows = shown
        let grouped = filters.grouped(searching: searching)
        if rows.isEmpty {
            Section {
                emptyState
            } footer: {
                directoryFooter
            }
        } else if grouped {
            let byCategory = Dictionary(grouping: rows, by: \.category)
            let keys = categories.filter { byCategory[$0] != nil }
            ForEach(keys, id: \.self) { key in
                Section {
                    ForEach(byCategory[key] ?? []) { row($0) }
                } header: {
                    Text(IntegrationProviders.categoryName(key))
                } footer: {
                    if key == keys.last { directoryFooter }
                }
            }
        } else {
            Section {
                ForEach(rows) { row($0) }
            } header: {
                Text(rows.count == 1 ? "1 result" : "\(rows.count) results")
            } footer: {
                directoryFooter
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        if feed.loading && !feed.loaded && communityOnly {
            HStack { Spacer(); ProgressView("Loading community apps"); Spacer() }.padding(.vertical, 12)
        } else if searching {
            ContentUnavailableView.search(text: search)
        } else if filtered {
            ContentUnavailableView {
                Label("Nothing matches these filters", systemImage: "line.3.horizontal.decrease.circle")
            } actions: {
                Button("Reset filters") { filters = defaultFilters }
            }
        } else if communityOnly && feed.availability == .unsupported {
            ContentUnavailableView("No community directory", systemImage: "square.grid.2x2",
                                   description: Text("This Warmbly server doesn't offer the community app directory."))
        } else if communityOnly {
            Text("No community apps are listed on this server yet.").foregroundStyle(.secondary)
        } else {
            Text("No integrations are offered on this server.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var directoryFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            if feed.loading && !feed.loaded && !communityOnly {
                Text("Loading community apps…")
            }
            if feed.partial {
                Text("Showing the first \((IntegrationCommunityFeed.pageSize * IntegrationCommunityFeed.maxPages).formatted()) community apps. Search and sorting cover only these.")
            }
            if feed.availability == .unsupported && !communityOnly && filters.kind != .official {
                Text("This server doesn't offer community apps, so only official integrations are shown.")
            }
            if filters.kind != .official || communityOnly {
                Text("Community apps are built and supported by their developers, not Warmbly. Only listed apps appear here; choose Open an app link to reach one someone shared.")
            }
        }
    }

    private func row(_ item: IntegrationStoreItem) -> some View {
        NavigationLink {
            switch item {
            case let .builtin(entry): IntegrationEntryView(provider: entry.text("provider"), directory: directory)
            case let .community(app): IntegrationCommunityAppView(slug: app.text("slug"))
            }
        } label: {
            IntegrationStoreRow(item: item, connectionCount: connectionCount(item))
        }
    }

    private func connectionCount(_ item: IntegrationStoreItem) -> Int {
        if case let .builtin(entry) = item { return directory.connections(for: entry.text("provider")).count }
        return 0
    }
}

/// One directory row: mark, name, maker, what it does and its state here.
struct IntegrationStoreRow: View {
    let item: IntegrationStoreItem
    var connectionCount = 0

    var body: some View {
        HStack(spacing: 12) {
            switch item {
            case .builtin: IntegrationGlyph(name: item.name, category: item.category)
            case .community: IntegrationCommunityGlyph(name: item.name)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                    if item.featured { tag("Featured", WTheme.accentDeep) }
                    if item.isBuiltin, item.document.flag("beta") { tag("Beta", WTheme.special) }
                }
                if !item.tagline.isEmpty {
                    Text(item.tagline).font(.footnote).foregroundStyle(WTheme.inkSecondary).lineLimit(2)
                }
                HStack(spacing: 4) {
                    Text(item.developer)
                    if item.isBuiltin {
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(WTheme.accentDeep).accessibilityLabel("Official")
                    } else if item.installs > 0 {
                        Text("· \(item.installs.formatted()) \(item.installs == 1 ? "workspace" : "workspaces")")
                    }
                }
                .font(.caption).foregroundStyle(WTheme.inkTertiary)
            }
            Spacer(minLength: 0)
            trailing
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var trailing: some View {
        if connectionCount > 0 {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(WTheme.positive)
                .accessibilityLabel(connectionCount == 1 ? "Connected" : "\(connectionCount) connections")
        } else if item.comingSoon {
            Text("Coming soon").font(.caption).foregroundStyle(WTheme.inkTertiary)
        } else if !item.isBuiltin, item.document.flag("installed") {
            Text("In use").font(.caption.weight(.medium)).foregroundStyle(WTheme.positive)
                .accessibilityLabel("In use in this workspace")
        }
    }

    private func tag(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption2.weight(.semibold)).padding(.horizontal, 5).padding(.vertical, 1)
            .background(color.opacity(0.12), in: Capsule()).foregroundStyle(color)
    }
}

/// What a built-in integration does, what it asks for, and this workspace's connections to it.
struct IntegrationEntryView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.openURL) private var openURL
    let provider: String
    let directory: IntegrationDirectory
    @State private var connecting = false

    var body: some View {
        if let entry = directory.entry(provider) {
            content(entry)
        } else {
            ContentUnavailableView("Not available", systemImage: "puzzlepiece.extension",
                                   description: Text("This integration isn't offered on this server anymore."))
        }
    }

    private func content(_ entry: WorkspaceDocument) -> some View {
        let name = entry.text("name")
        let oauth = entry.text("auth_method") == "oauth"
        let existing = directory.connections(for: provider)
        let unconfigured = oauth && !entry.flag("configured")
        return List {
            Section {
                HStack(spacing: 14) {
                    IntegrationGlyph(name: name, category: entry.text("category"), size: 48)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name).font(.title3.weight(.semibold))
                        Text(IntegrationProviders.categoryName(entry.text("category"))).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                Text(entry.text("tagline")).foregroundStyle(WTheme.ink)
                if IntegrationAccess.canWrite(env.session) {
                    Button {
                        connecting = true
                    } label: {
                        Label(existing.isEmpty ? "Connect \(name)" : "Connect another account", systemImage: "plus.circle.fill")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(unconfigured)
                } else {
                    Text("Members who manage settings can connect apps.").font(.footnote).foregroundStyle(.secondary)
                }
                if unconfigured {
                    Label("\(name) isn't set up on this Warmbly server yet. An admin needs to add the \(name) app credentials first.",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
            }

            if !existing.isEmpty {
                Section("Your connections") {
                    WorkspaceRows(existing, empty: "") { connection in
                        let status = IntegrationStatus(connection)
                        NavigationLink {
                            IntegrationConnectionView(connection: connection, entry: entry)
                        } label: {
                            WorkspaceRow(connection.text("label", name), status.title, symbol: status.symbol, color: status.color)
                        }
                    }
                }
            }

            // CRM mode is read under the CRM's own gate (`GET /crm/settings`); opening it changes no provider.
            if IntegrationProviders.crm.contains(provider), WorkspaceTool.crm.available(env.session) {
                Section {
                    NavigationLink { CRMProviderView() } label: {
                        WorkspaceRow("\(name) as your CRM", "CRM mode, field mapping, owners, rules and sync health", symbol: "person.crop.rectangle.stack")
                    }
                }
            }

            if !entry.strings("highlights").isEmpty {
                Section("What it does") {
                    ForEach(entry.strings("highlights"), id: \.self) { item in
                        Label(item, systemImage: "checkmark").foregroundStyle(WTheme.ink)
                    }
                }
            }

            Section("How it connects") {
                LabeledContent("Sign-in", value: authName(entry))
                if !entry.text("webhook_hint").isEmpty {
                    Text(entry.text("webhook_hint")).font(.footnote).foregroundStyle(.secondary)
                }
                if IntegrationProviders.automationTools.contains(provider) {
                    Text("No key needed. After connecting, add an automation that sends Warmbly events to your \(name) webhook URL. For \(name) to call Warmbly back, create a scoped key under API keys.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if entry.flag("supports_push") {
                    Label("Contacts can be pushed to \(name) on demand", systemImage: "arrow.up.right.circle")
                }
                if !entry.strings("events").isEmpty {
                    DisclosureGroup("Events it can receive (\(entry.strings("events").count))") {
                        ForEach(entry.strings("events"), id: \.self) { Text(IntegrationProviders.eventName($0)) }
                    }
                }
                if !entry.strings("scopes").isEmpty {
                    DisclosureGroup("Permissions requested (\(entry.strings("scopes").count))") {
                        ForEach(entry.strings("scopes"), id: \.self) { Text($0).font(.footnote.monospaced()) }
                        Label("Tokens are encrypted with your workspace key. Warmbly never sees your password.", systemImage: "lock")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let url = URL(string: entry.text("docs_url")), url.scheme?.lowercased() == "https" {
                    Button("Read the docs", systemImage: "book") { openURL(url) }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $connecting) {
            IntegrationConnectSheet(entry: entry, taken: existing.map { $0.text("label") })
        }
    }

    private func authName(_ entry: WorkspaceDocument) -> String {
        switch entry.text("auth_method") {
        case "oauth": "Sign in with \(entry.text("name"))"
        case "api_key": "API key"
        case "webhook": IntegrationProviders.inbound.contains(provider) ? "Inbound URL" : "Webhook"
        default: entry.text("auth_method").workspaceLabel
        }
    }
}
