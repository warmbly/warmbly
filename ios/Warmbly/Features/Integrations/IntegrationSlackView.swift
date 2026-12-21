import SwiftUI

/// Warmbly for Slack: app status, the assistant, inbox threads, notification routing and member links.
struct IntegrationSlackView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var action = WorkspaceAction()
    @State private var store = IntegrationSlackSettingsStore()
    @State private var asked: WorkspaceAsk<IntegrationSlackChange>?

    /// Changing settings, reconnecting and removing links: `PermManageSettings`, refused while the workspace is paused.
    private var manage: Bool { IntegrationAccess.canWrite(env.session) }
    /// Every member's link is in the status for those who manage settings, paused or not.
    private var seesLinks: Bool { !env.session.restricted && env.session.can(.manageSettings) }
    private var editable: Bool { manage && store.binding != nil && !store.saving }

    private var changer: IntegrationSlackChanger {
        IntegrationSlackChanger(store: store, action: action, session: env.session, api: env.api, asked: $asked)
    }

    var body: some View {
        WorkspaceScreen("Warmbly for Slack", .init("integrations/slack/status", key: "links")) { page, _ in
            let status = page.root
            let settings = store.binding?.connectionID == status.object("connection").recordID && store.binding != nil
                ? store.settings : status.object("settings")
            banner(status, settings)
                .task(id: status) { store.adopt(status, session: env.session, identity: await env.api.identity) }
            if !status.object("connection").isEmpty {
                assistant(status, settings)
                inbox(settings)
                notifications(settings)
            }
            IntegrationSlackMyLinkSection(status: status)
            members(status, links: page.rows)
        }
        .workspaceAction(action)
        .slackChangeConfirmation(changer)
        .onChange(of: env.session.currentOrgID) { store.clear() }
        .onChange(of: env.session.user?.id) { store.clear() }
    }

    // MARK: Status

    @ViewBuilder private func banner(_ status: WorkspaceDocument, _ settings: WorkspaceDocument) -> some View {
        let connection = status.object("connection")
        let missing = status.strings("missing_scopes")
        Section {
            if !status.flag("app_configured") {
                Label("Slack isn't set up on this Warmbly server yet. Notifications and the assistant are off until the operator adds the Slack app.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
            } else if connection.isEmpty {
                Text("Slack isn't connected to this workspace, or your role can't see its connection. Connect it from Integrations.").foregroundStyle(.secondary)
            } else {
                WorkspaceRow(connection.text("external_account_name", connection.text("label", "Slack")),
                             IntegrationStatus(connection).title, symbol: "number", color: IntegrationStatus(connection).color)
                if !missing.isEmpty {
                    Label("Slack needs to grant new permissions: \(missing.joined(separator: ", ")).", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
                if !missing.isEmpty || connection.text("status") == "reauth_required" {
                    if manage {
                        Button("Reconnect Slack", systemImage: "arrow.clockwise") { reconnect(connection.recordID) }
                    } else {
                        Text(env.session.workspaceWritable ? "Ask a member who manages settings to reconnect Slack."
                             : "This workspace is paused by its reseller, so Slack can't be reconnected right now.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !status.flag("interactive_configured") {
                    Text("Slack posts notifications, but the assistant and buttons need the server operator to set the Slack signing secret.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text(settings.flag("assistant_disabled")
                         ? "Notifications are on. The assistant is turned off for this Slack workspace."
                         : "Notifications and the assistant are on.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if seesLinks && !manage {
                    Text("This workspace is paused by its reseller. Slack settings are read-only until it is active again.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func reconnect(_ id: String) {
        action.run({
            let via = try await WorkspaceOAuth.prepareReturn()
            let start = try await env.api.change(.post, "integrations/oauth/reauth/\(id)", query: via.query)
            do {
                _ = try await IntegrationOAuth.connect(env.api, start: start, via: via)
            } catch WorkspaceOAuth.Failure.cancelled {
                throw CancellationError()
            }
            action.notice = "Slack is reconnected."
        }, in: env.session.currentOrgID)
    }

    // MARK: Settings

    @ViewBuilder private func assistant(_ status: WorkspaceDocument, _ settings: WorkspaceDocument) -> some View {
        Section {
            Toggle("Assistant", isOn: Binding(get: { !settings.flag("assistant_disabled") },
                                              set: { changer.request(.assistantDisabled, to: $0 ? "false" : "true") }))
            Toggle("Only in DMs", isOn: Binding(get: { settings.flag("assistant_dm_only") },
                                                set: { changer.request(.assistantDMOnly, to: $0 ? "true" : "false") }))
                .disabled(settings.flag("assistant_disabled"))
        } header: {
            Text("Assistant")
        } footer: {
            Text("The assistant acts as the Warmbly member linked to the Slack account asking, with that member's permissions. Only in DMs keeps it to DMs and the assistant pane, never channels.")
        }
        .disabled(!editable || !status.flag("interactive_configured"))
    }

    @ViewBuilder private func inbox(_ settings: WorkspaceDocument) -> some View {
        let channel = IntegrationSlackField.inboxChannel.read(settings)
        Section {
            IntegrationSlackChannelField(title: "Channel", value: channel, empty: "Off", editable: editable, store: store,
                                         note: "Prospects' replies post here for anyone in the channel to read. A channel shared with another company through Slack Connect is refused.") {
                changer.request(.inboxChannel, to: $0)
            }
            if !channel.isEmpty {
                Picker("Post", selection: Binding(get: { IntegrationSlackField.inboxScope.read(settings) },
                                                  set: { changer.request(.inboxScope, to: $0) })) {
                    Text("Human replies only").tag("replies")
                    Text("Every inbound message").tag("all")
                }
                .disabled(!editable)
            }
        } header: {
            Text("Inbox in Slack")
        } footer: {
            Text("New inbox replies thread into this channel, where your team can reply from the mailbox, draft with AI, mark the lead, assign it or open it in Warmbly. Human replies only skips auto-replies, out-of-office and bounces.")
        }
    }

    @ViewBuilder private func notifications(_ settings: WorkspaceDocument) -> some View {
        let routes = settings.object("routes").filter { !$0.value.text.trimmedField.isEmpty }
        Section {
            IntegrationSlackChannelField(title: "Default channel", value: IntegrationSlackField.channel.read(settings), empty: "None",
                                         editable: editable, store: store,
                                         note: "Every notification category without its own channel posts here.") {
                changer.request(.channel, to: $0)
            }
            NavigationLink {
                IntegrationSlackRoutes(store: store)
            } label: {
                LabeledContent("Per category", value: routes.isEmpty ? "Default" : "\(routes.count) routed")
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("Workspace notifications post to the default channel unless a category has its own. To use a private channel, invite @Warmbly to it first.")
        }
    }

    // MARK: Links

    @ViewBuilder private func members(_ status: WorkspaceDocument, links: [WorkspaceDocument]) -> some View {
        Section {
            // Other members are drawn only for a full member who manages settings, whatever an earlier read returned.
            if !seesLinks {
                Text("Members who manage settings can see and remove links.").font(.footnote).foregroundStyle(.secondary)
            } else {
                WorkspaceRows(links, empty: "No one has linked a Slack account yet.") { link in
                    let who = link.firstText(["user_name", "user_email"], fallback: "This member")
                    HStack {
                        WorkspaceRow(who, link.text("user_email") == who ? "" : link.text("user_email") + (link.flag("dm_notifications") ? " · DMs on" : ""),
                                     symbol: "person.crop.circle")
                        if manage {
                            WorkspaceButton("Remove", symbol: "xmark.circle", destructive: true,
                                            confirmation: "Remove \(who)'s Slack link? The assistant stops answering them until they link again.") {
                                _ = try await env.api.change(.delete, "integrations/slack/links/\(link.recordID)")
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                }
            }
        } header: {
            Text("Linked members")
        }
    }
}

/// Per-category routes, always drawn from the latest settings the store holds.
private struct IntegrationSlackRoutes: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: IntegrationSlackSettingsStore
    @State private var action = WorkspaceAction()
    @State private var asked: WorkspaceAsk<IntegrationSlackChange>?

    private var editable: Bool { IntegrationAccess.canWrite(env.session) && store.binding != nil && !store.saving }

    private var changer: IntegrationSlackChanger {
        IntegrationSlackChanger(store: store, action: action, session: env.session, api: env.api, asked: $asked)
    }

    /// Categories the server stored that this app does not list yet, kept and still editable.
    private var unknown: [String] {
        store.settings.object("routes").keys.filter { !IntegrationSlackCategories.known.contains($0) }.sorted()
    }

    var body: some View {
        let fallback = store.display(IntegrationSlackField.channel.read(store.settings), empty: "")
        List {
            if store.binding == nil {
                Section { Text("Slack isn't connected to this workspace anymore.").foregroundStyle(.secondary) }
            } else {
                ForEach(IntegrationSlackCategories.groups, id: \.0) { group, categories in
                    Section(group) {
                        ForEach(categories, id: \.0) { key, label in field(key, label, fallback) }
                    }
                }
                if !unknown.isEmpty {
                    Section("Other") {
                        ForEach(unknown, id: \.self) { key in field(key, key.workspaceLabel, fallback) }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Per category")
        .navigationBarTitleDisplayMode(.inline)
        .workspaceAction(action)
        .slackChangeConfirmation(changer)
        .onChange(of: env.session.currentOrgID) { dismiss() }
        .onChange(of: env.session.user?.id) { dismiss() }
    }

    private func field(_ key: String, _ label: String, _ fallback: String) -> some View {
        IntegrationSlackChannelField(title: label, value: IntegrationSlackField.route(key).read(store.settings),
                                     empty: fallback.isEmpty ? "Use default (none)" : "Use default (\(fallback))",
                                     editable: editable, store: store,
                                     note: "\(label) notifications post here instead of the default channel.") { channel in
            changer.request(.route(key), to: channel)
        }
    }
}

/// A channel setting: shows its channel and picks another from the Slack workspace.
struct IntegrationSlackChannelField: View {
    let title: String
    let value: String
    let empty: String
    let editable: Bool
    /// Names saved channel ids within one Slack connection and member; without it, ids show as stored.
    var store: IntegrationSlackSettingsStore? = nil
    /// What choosing a channel here sends, shown in the picker.
    var note = ""
    let pick: @MainActor (String) -> Void

    var body: some View {
        if editable {
            NavigationLink {
                IntegrationSlackChannelPicker(title: title, value: value, empty: empty, note: note, store: store, pick: pick)
            } label: {
                LabeledContent(title, value: display)
            }
        } else {
            LabeledContent(title, value: display)
        }
    }

    private var display: String {
        guard let store else { return value.isEmpty ? empty : value }
        return store.display(value, empty: empty)
    }
}

/// One page of channels for exactly the search typed, read for the member and workspace on screen.
private struct IntegrationSlackChannelPicker: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let title: String
    let value: String
    let empty: String
    let note: String
    let store: IntegrationSlackSettingsStore?
    let pick: @MainActor (String) -> Void
    @State private var search = ""
    @State private var attempt = 0
    @State private var loaded: Loaded?

    private enum Outcome {
        case rows([IntegrationSlackChannel], more: Bool)
        case failed(String, retryable: Bool)
    }

    private struct Loaded {
        let term: String
        let access: String
        let outcome: Outcome
    }

    private struct Request: Equatable {
        let term: String
        let access: String
        let attempt: Int
    }

    private var term: String { search.trimmedField }

    /// Only an answer for the search in the field now, under the access now, is shown or selectable.
    private var shown: Outcome? {
        guard let loaded, loaded.term == term, loaded.access == env.session.shellIdentity else { return nil }
        return loaded.outcome
    }

    var body: some View {
        List {
            Section {
                Button {
                    choose("")
                } label: {
                    HStack {
                        Text(empty).foregroundStyle(WTheme.ink)
                        Spacer()
                        if value.isEmpty { Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep) }
                    }
                }
                .buttonStyle(.borderless)
            } footer: {
                if !note.isEmpty { Text(note) }
            }
            results
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search channels")
        .refreshable { await load(term) }
        .task(id: Request(term: term, access: env.session.shellIdentity, attempt: attempt)) {
            if loaded != nil { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            await load(term)
        }
        .onChange(of: env.session.shellIdentity) { dismiss() }
        .onChange(of: env.session.currentOrgID) { dismiss() }
        .onChange(of: env.session.user?.id) { dismiss() }
    }

    @ViewBuilder private var results: some View {
        switch shown {
        case nil:
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(term.isEmpty ? "Loading channels…" : "Searching…").foregroundStyle(.secondary)
                }
            }
        case .failed(let message, let retryable):
            Section {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                if retryable {
                    Button("Try again", systemImage: "arrow.clockwise") { attempt += 1 }.buttonStyle(.borderless)
                }
            }
        case .rows(let channels, let more):
            Section {
                if channels.isEmpty {
                    Text(term.isEmpty ? "Warmbly can't see any channels yet. Invite @Warmbly to a channel in Slack, then pull to refresh."
                         : "No channel names contain “\(term)”.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(channels, id: \.id) { channel in row(channel) }
                }
            } header: {
                if !channels.isEmpty { Text(term.isEmpty ? "Channels Warmbly can see" : "Matching channels") }
            } footer: {
                if more {
                    Text("Showing the first \(channels.count) channels\(term.isEmpty ? "" : " that match"). Type more of the name to narrow the list.")
                }
            }
        }
    }

    private func row(_ channel: IntegrationSlackChannel) -> some View {
        Button {
            store?.remember(channel)
            choose(channel.id)
        } label: {
            HStack {
                WorkspaceRow("#" + channel.name,
                             channel.isPrivate ? (channel.isMember ? "Private" : "Private · invite @Warmbly first") : "",
                             symbol: channel.isPrivate ? "lock" : "number")
                if channel.id == value {
                    Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep).accessibilityLabel("Selected")
                }
            }
        }
        .buttonStyle(.borderless)
    }

    private func choose(_ id: String) {
        if id != value { pick(id) }
        dismiss()
    }

    private func load(_ term: String) async {
        let access = env.session.shellIdentity
        let owner = env.session.workspaceOwner
        let api = env.api
        let identity = await api.identity
        let query = WorkspaceQuery("integrations/slack/channels", query: term.isEmpty ? [:] : ["q": term])
        let outcome: Outcome
        do {
            let page = try await WorkspaceContext.$identity.withValue(identity) {
                try await WorkspaceContext.$owner.withValue(owner) { try await query.fetch(api) }
            }
            let channels = page.rows.map(IntegrationSlackChannel.init).filter { !$0.id.isEmpty }
            outcome = .rows(channels, more: page.incomplete || page.root.object("pagination").flag("has_more"))
        } catch is CancellationError {
            return
        } catch {
            outcome = Self.failure(error)
        }
        guard !Task.isCancelled, term == self.term, access == env.session.shellIdentity, owner == env.session.workspaceOwner else { return }
        if case .rows(let channels, _) = outcome, let store, store.current(env.session, identity: identity) {
            for channel in channels { store.remember(channel) }
        }
        loaded = Loaded(term: term, access: access, outcome: outcome)
    }

    /// A refusal is final for this screen; an outage, throttle or timeout can be retried.
    private static func failure(_ error: Error) -> Outcome {
        switch error {
        case let scope as RequestScopeError:
            return .failed(scope.localizedDescription, retryable: false)
        case let failure as APIError:
            switch failure {
            case .network, .rateLimited, .decoding:
                return .failed(failure.localizedDescription, retryable: true)
            case .server(let status, _) where status >= 500 || status == 408:
                return .failed(failure.localizedDescription, retryable: true)
            case .server where failure.code == "slack_not_connected":
                return .failed("Slack isn't connected to this workspace anymore.", retryable: false)
            default:
                return .failed(failure.localizedDescription, retryable: false)
            }
        case is URLError:
            return .failed(error.localizedDescription, retryable: true)
        default:
            return .failed(error.localizedDescription, retryable: false)
        }
    }
}
