import SwiftUI

struct OAuthAppDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let id: String
    var blocked = false
    var changed: () -> Void = {}
    @State private var load = WorkspaceLoad()
    @State private var catalog: DevPermissionCatalog?
    @State private var events: [DevEvent] = []
    @State private var secret: DevSecretItem?

    private var path: String { "oauth/applications/\(id)" }

    var body: some View {
        DevScreen("OAuth app", .init(path), load: load, domains: [.apiKeys, .integrations]) { page in
            content(page.root)
        }
        .sheet(item: $secret) { DevSecretSheet(item: $0) }
        .task(id: env.session.currentOrgID) {
            catalog = try? await DevPermissionCatalog.load(env.api)
            // The catalog sits behind manage settings; without it events are typed by name.
            let root: WorkspaceDocument? = try? await env.api.get("webhooks/event-types")
            events = DevEvent.catalog(root?.rows("event_types") ?? [])
        }
        .onChange(of: env.session.currentOrgID) { dismiss() }
    }

    private func reload() {
        load.reload()
        changed()
    }

    @ViewBuilder private func content(_ app: WorkspaceDocument) -> some View {
        let suspended = app.devDate("suspended_at") != nil
        let name = app.text("name")
        Section {
            HStack(spacing: 12) {
                DevLogo(url: app.text("logo_url"), size: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).font(.headline).foregroundStyle(WTheme.ink)
                    HStack(spacing: 6) {
                        OAuthAppStateTag(app: app)
                        if app.flag("is_public") { DevTag(text: "Public client", color: WTheme.inkSecondary) }
                        if app.flag("dynamically_registered") { DevTag(text: "Self-registered", color: WTheme.inkSecondary) }
                    }
                }
            }
            .padding(.vertical, 4)
            if !app.text("description").isEmpty {
                Text(app.text("description")).foregroundStyle(WTheme.inkSecondary)
            }
            if DevURL.web(app.text("website_url")) {
                LabeledContent("Website", value: DevURL.host(app.text("website_url")))
            }
            LabeledContent("Created", value: app.devStamp("created_at"))
        }
        if suspended {
            Section {
                Label("The instance’s administrators suspended this app\(app.text("suspended_reason").isEmpty ? "." : ": \(app.text("suspended_reason"))") It can’t authorize or use tokens, and only they can lift it.",
                      systemImage: "exclamationmark.octagon")
                    .foregroundStyle(WTheme.negative)
            }
        } else if blocked {
            Section {
                Text("Registering and publishing is blocked here, so changes to the name, logo, website or permissions are refused. Other settings still save.")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
        }
        Section {
            DevValueRow(label: "Client ID", value: app.text("client_id"))
            WorkspaceButton("Rotate client secret", symbol: "arrow.triangle.2.circlepath",
                            confirmation: "Rotate the client secret for \(name)? The current secret stops working immediately, so update the app’s server first.") {
                let response = try await env.api.change(.post, path + "/rotate-secret")
                let value = response.record.text("client_secret")
                guard !value.isEmpty else { throw WorkspaceIssue("The server didn’t return the new secret.") }
                secret = DevSecretItem(title: "New client secret", message: "Put this in the app’s server configuration. The old secret no longer works.",
                                       lines: [.init(label: "Client ID", value: app.text("client_id"), secret: false),
                                               .init(label: "Client secret", value: value)])
            }
        } header: {
            Text("Credentials")
        } footer: {
            Text("The client secret is shown only when the app is registered or the secret is rotated. Rotating asks you to confirm it’s you.")
        }
        Section("Redirect URIs") {
            ForEach(app.strings("redirect_uris"), id: \.self) { uri in
                Text(uri).font(WFont.code(12)).foregroundStyle(WTheme.ink).textSelection(.enabled)
            }
        }
        Section("Access") {
            NavigationLink {
                DevGrantedList(title: "Permissions", mask: app.devMask("scopes"), catalog: catalog)
            } label: {
                LabeledContent("Permissions it may request", value: "\(app.devMask("scopes").nonzeroBitCount)")
            }
        }
        webhook(app)
        Section("Directory") {
            NavigationLink {
                OAuthAppListingView(app: app, suspended: suspended, blocked: blocked)
            } label: {
                Label("Directory listing", systemImage: "square.grid.2x2")
            }
        }
        if !suspended {
            Section {
                NavigationLink {
                    OAuthAppEditor(app: app, saved: reload)
                } label: { Label("Edit app", systemImage: "pencil") }
                AdminPhotoButton(title: app.text("logo_url").isEmpty ? "Upload logo" : "Replace logo", png: true) { file in
                    let _: WorkspaceValue = try await env.api.postMultipart(path + "/logo", fields: [:], file: file)
                    reload()
                }
                .disabled(blocked)
                if !app.text("logo_url").isEmpty {
                    WorkspaceButton("Remove logo", symbol: "trash", destructive: true, confirmation: "Remove this app’s logo?") {
                        try await env.api.change(.delete, path + "/logo")
                        reload()
                    }
                }
            } footer: {
                Text("A PNG or JPEG logo shows on the consent screen and in the directory.")
            }
        }
        Section {
            WorkspaceButton("Delete app", symbol: "trash", destructive: true,
                            confirmation: "Delete \(name)? Every token issued to it is revoked, every workspace that authorized it loses access, and its listing goes with it.") {
                try await env.api.change(.delete, path)
                changed()
                dismiss()
            }
        }
    }

    @ViewBuilder private func webhook(_ app: WorkspaceDocument) -> some View {
        let domains = app.strings("allowed_webhook_domains")
        let url = app.text("webhook_url")
        let subscribed = app.strings("webhook_events")
        Section {
            LabeledContent("Allowed domains", value: domains.isEmpty ? "None" : domains.joined(separator: ", "))
            if url.isEmpty {
                Text("No webhook address, so the app receives no events.").foregroundStyle(WTheme.inkSecondary)
            } else {
                Text(url).font(WFont.code(12)).foregroundStyle(WTheme.ink).textSelection(.enabled)
                LabeledContent("Events", value: subscribed.isEmpty ? "Every event a workspace allows" : "\(subscribed.count)")
            }
        } header: {
            Text("Webhooks")
        } footer: {
            if !url.isEmpty {
                Text("Each workspace that authorizes the app gets an endpoint at this address, limited to the events its grant allows.")
            }
        }
        if !url.isEmpty {
            Section {
                WorkspaceButton("Show signing secret", symbol: "eye") {
                    let response: WorkspaceDocument = try await env.api.get(path + "/webhook-secret")
                    let value = response.text("webhook_secret")
                    guard !value.isEmpty else { throw WorkspaceIssue("The app has no signing secret yet.") }
                    secret = DevSecretItem(title: "Signing secret", message: "Every install of this app signs its deliveries with this secret.",
                                           lines: [.init(label: "Signing secret", value: value)], oneTime: false)
                }
                WorkspaceButton("Rotate signing secret", symbol: "arrow.triangle.2.circlepath",
                                confirmation: "Rotate the signing secret? Deliveries to every install use the new one right away, and the current one stops verifying.") {
                    let response = try await env.api.change(.post, path + "/webhook-secret/rotate")
                    let value = response.record.text("webhook_secret")
                    guard !value.isEmpty else { throw WorkspaceIssue("The server didn’t return the new secret.") }
                    secret = DevSecretItem(title: "New signing secret", message: "Update the app to verify deliveries with this secret.",
                                           lines: [.init(label: "Signing secret", value: value)])
                }
                NavigationLink {
                    OAuthAppInstallsView(id: id)
                } label: { Label("Installs", systemImage: "building.2") }
                NavigationLink {
                    WebhookDeliveriesView(title: "App deliveries", path: path + "/webhook-deliveries", events: events)
                } label: { Label("Deliveries", systemImage: "list.bullet.rectangle") }
            } footer: {
                Text("Showing or rotating the secret asks you to confirm it’s you. Deliveries span every install and can’t be resent from here.")
            }
        }
    }
}

// MARK: - Installs

struct OAuthAppInstallsView: View {
    let id: String
    @State private var load = WorkspaceLoad()

    var body: some View {
        DevScreen("Installs", .init("oauth/applications/\(id)/webhook-endpoints", key: "endpoints"), load: load, domains: [.apiKeys, .integrations]) { page in
            Section {
                WorkspaceRows(page.rows, empty: "No workspace has installed this app’s webhook yet.") { endpoint in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            if !endpoint.flag("enabled", true) {
                                DevTag(text: "Off", color: WTheme.paused)
                            } else if endpoint.devDate("verified_at") != nil {
                                DevTag(text: "Verified", color: WTheme.positive)
                            } else {
                                DevTag(text: "Pending", color: WTheme.warning)
                            }
                            if endpoint.int("consecutive_failures") > 0 {
                                DevTag(text: "\(endpoint.int("consecutive_failures")) failing", color: WTheme.negative)
                            }
                        }
                        Text(endpoint.text("organization_id")).font(WFont.code(11)).foregroundStyle(WTheme.inkSecondary)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Text("Last success \(endpoint.devWhen("last_success_at").lowercased())")
                            .font(.footnote).foregroundStyle(WTheme.inkTertiary)
                        if !endpoint.text("last_failure_reason").isEmpty {
                            Text(endpoint.text("last_failure_reason")).font(.caption).foregroundStyle(WTheme.negative).lineLimit(3)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } footer: {
                Text("One endpoint per workspace that authorized the app, named by workspace ID.")
            }
        }
    }
}

// MARK: - Editor

/// Registers an app, or replaces every editable field of one.
struct OAuthAppEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let app: WorkspaceDocument?
    var saved: () -> Void = {}
    @State private var name: String
    @State private var summary: String
    @State private var website: String
    @State private var redirects: [String]
    @State private var domains: [String]
    @State private var webhookURL: String
    @State private var events: [String]
    @State private var scopes: UInt64
    @State private var catalog: DevPermissionCatalog?
    @State private var catalogIssue: String?
    @State private var eventCatalog: [DevEvent] = []
    @State private var created: WorkspaceDocument?
    @State private var stored = false
    @State private var action = WorkspaceAction()

    init(app: WorkspaceDocument?, saved: @escaping () -> Void = {}) {
        self.app = app
        self.saved = saved
        _name = State(initialValue: app?.text("name") ?? "")
        _summary = State(initialValue: app?.text("description") ?? "")
        _website = State(initialValue: app?.text("website_url") ?? "")
        _redirects = State(initialValue: app?.strings("redirect_uris") ?? [])
        _domains = State(initialValue: app?.strings("allowed_webhook_domains") ?? [])
        _webhookURL = State(initialValue: app?.text("webhook_url") ?? "")
        _events = State(initialValue: app?.strings("webhook_events") ?? [])
        _scopes = State(initialValue: app?.devMask("scopes") ?? 0)
    }

    private static func redirectProblem(_ raw: String) -> String? {
        guard let url = URL(string: raw.trimmedField), let scheme = url.scheme?.lowercased(),
              let host = url.host(), !host.isEmpty else { return "\(raw) isn’t a full address." }
        if url.fragment != nil { return "\(raw) can’t contain a #fragment." }
        let loopback = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
        if scheme != "https", !(scheme == "http" && loopback) { return "\(raw) must use https, or http on localhost." }
        return nil
    }

    /// The server's rule: a leading dot covers the domain and its subdomains, a bare domain only itself.
    private static func hostAllowed(_ host: String, _ domains: [String]) -> Bool {
        let host = host.lowercased()
        return domains.contains { entry in
            let entry = entry.trimmedField.lowercased()
            guard !entry.isEmpty else { return false }
            if entry.hasPrefix(".") {
                let base = String(entry.dropFirst())
                return host == base || host.hasSuffix("." + base)
            }
            return host == entry
        }
    }

    private var problem: String? {
        if name.trimmedField.isEmpty { return "Name the app." }
        if !website.trimmedField.isEmpty, !DevURL.web(website) { return "The website must be an http or https address." }
        let uris = redirects.map(\.trimmedField).filter { !$0.isEmpty }
        if uris.isEmpty { return "Add at least one redirect URI." }
        if let bad = uris.lazy.compactMap(Self.redirectProblem).first { return bad }
        if let bad = domains.first(where: { $0.trimmedField.contains("/") || $0.trimmedField.contains(" ") }) {
            return "\(bad) isn’t a domain. Use a host like hooks.example.com or .example.com."
        }
        let hook = webhookURL.trimmedField
        if !hook.isEmpty {
            if !DevURL.https(hook) { return "The webhook address must use https." }
            if !Self.hostAllowed(DevURL.host(hook), domains) { return "The webhook address must be on one of the allowed domains." }
        }
        if scopes == 0 { return "Choose at least one permission." }
        return nil
    }

    var body: some View {
        Form {
            if let created {
                Section {
                    DevValueRow(label: "Client ID", value: created.text("client_id"))
                    DevValueRow(label: "Client secret", value: created.text("client_secret"), secret: true)
                } header: {
                    Text(created.text("name"))
                } footer: {
                    Text("This is the only time the client secret is shown. Keep it on the app’s server, never in a browser or mobile app.")
                }
                Section { Toggle("I stored the client secret", isOn: $stored) }
            } else {
                fields
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(created != nil ? "App registered" : app == nil ? "Register app" : "Edit app")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if created != nil {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(!stored) }
            } else {
                if app == nil {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(app == nil ? "Register" : "Save") { save() }.disabled(problem != nil || catalog == nil || action.busy)
                }
            }
        }
        .interactiveDismissDisabled(action.busy || (created != nil && !stored))
        .navigationBarBackButtonHidden(action.busy)
        .workspaceAction(action)
        .task { await loadCatalogs() }
        .onChange(of: env.session.currentOrgID) { if created == nil { dismiss() } }
    }

    @ViewBuilder private var fields: some View {
        Section("App") {
            TextField("Name", text: $name)
            TextField("What it does (optional)", text: $summary, axis: .vertical).lineLimit(1...4)
            TextField("Website (optional)", text: $website)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
        }
        Section {
            WorkspaceStringList(title: "Redirect URIs", values: $redirects)
        } header: {
            Text("Redirect URIs")
        } footer: {
            Text("Matched exactly. Use https, or http on localhost for a program on the same machine.")
        }
        Section {
            if let catalog {
                DevAccessFields(catalog: catalog, allowed: catalog.appScopes | (app?.devMask("scopes") ?? 0), mask: $scopes)
            } else if let catalogIssue {
                Label(catalogIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                Button("Try again") { Task { await loadCatalogs() } }
            } else {
                ProgressView()
            }
        } header: {
            Text("Permissions it may request")
        } footer: {
            Text("A member approving the app grants at most these, and never more than their own role.")
        }
        Section {
            WorkspaceStringList(title: "Allowed webhook domains", values: $domains)
            TextField("https://hooks.example.com/warmbly", text: $webhookURL)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            if !webhookURL.trimmedField.isEmpty {
                DevEventPicker(title: "Events", events: eventCatalog, selected: $events, emptyMeaning: "Every event a workspace allows")
            }
        } header: {
            Text("Webhooks")
        } footer: {
            Text("The webhook address must use https on an allowed domain. .example.com covers example.com and its subdomains; example.com covers only itself. Leave the address empty for no events.")
        }
        if app != nil {
            Section {
                Text("Changing the name, website or permissions takes a featured listing out of the featured row.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        }
        if let problem, catalog != nil {
            Section { Text(problem).foregroundStyle(WTheme.warning) }
        }
    }

    private func loadCatalogs() async {
        catalogIssue = nil
        do {
            let loaded = try await DevPermissionCatalog.load(env.api)
            if app == nil, scopes == 0 { scopes = loaded.readOnly & loaded.appScopes }
            catalog = loaded
        } catch {
            catalogIssue = error.localizedDescription
        }
        let root: WorkspaceDocument? = try? await env.api.get("webhooks/event-types")
        eventCatalog = DevEvent.catalog(root?.rows("event_types") ?? [])
    }

    private func save() {
        guard problem == nil else { return }
        let hook = webhookURL.trimmedField
        // The update replaces every field; an empty logo keeps the current one.
        let fields: WorkspaceDocument = [
            "name": .string(name.trimmedField),
            "description": .string(summary.trimmedField),
            "website_url": .string(website.trimmedField),
            "redirect_uris": .strings(redirects.map(\.trimmedField).filter { !$0.isEmpty }),
            "allowed_webhook_domains": .strings(domains.map(\.trimmedField).filter { !$0.isEmpty }),
            "webhook_url": .string(hook),
            "webhook_events": .strings(hook.isEmpty ? [] : events),
            "scopes": .devMask(scopes)
        ]
        action.run({
            if let app {
                try await env.api.change(.patch, "oauth/applications/\(app.recordID)", fields)
                saved()
                dismiss()
            } else {
                let response = try await env.api.change(.post, "oauth/applications", fields)
                guard !response.record.text("client_secret").isEmpty else { throw WorkspaceIssue("The server didn’t return the client secret.") }
                created = response.record
            }
        }, in: env.session.currentOrgID)
    }
}
