import SwiftUI

struct WebhooksView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var load = WorkspaceLoad()
    @State private var creating = false

    var body: some View {
        Group {
            if env.session.can(.manageSettings) {
                list
            } else {
                DevNoAccess(message: "Webhooks need the manage settings permission.")
            }
        }
        .onChange(of: env.session.can(.manageSettings)) { _, allowed in
            if !allowed { load.reset(); creating = false }
        }
    }

    private var events: [DevEvent] { DevEvent.catalog(load.page?.root.rows("event_types") ?? []) }

    private var list: some View {
        DevScreen("Webhooks", .init("webhooks", key: "endpoints"), load: load, domains: [.settings, .integrations]) { page in
            Section {
                Button { creating = true } label: { Label("Add endpoint", systemImage: "plus") }
                    .disabled(!env.session.canAct(.manageSettings))
            } footer: {
                Text("Warmbly posts signed JSON to each endpoint when events happen in this workspace. Check the X-Warmbly-Signature header with the endpoint’s secret.")
            }
            Section("Endpoints") {
                WorkspaceRows(page.rows, empty: "No endpoints yet.") { endpoint in
                    NavigationLink {
                        WebhookEndpointView(id: endpoint.recordID, changed: load.reload)
                    } label: {
                        WebhookEndpointRow(endpoint: endpoint)
                    }
                }
            }
            Section("Monitoring") {
                NavigationLink {
                    WebhookDeliveriesView(title: "Delivery log", path: "webhooks/deliveries", events: events, redeliver: true)
                } label: { Label("Delivery log", systemImage: "list.bullet.rectangle") }
                NavigationLink { WebhookDropsView() } label: { Label("Throttled events", systemImage: "gauge.with.dots.needle.67percent") }
                NavigationLink { WebhookCatalogView(events: events) } label: { Label("Event catalog", systemImage: "books.vertical") }
            }
        }
        .sheet(isPresented: $creating, onDismiss: load.reload) {
            NavigationStack { WebhookEndpointEditor(endpoint: nil, events: events) }
        }
    }
}

/// Health in one word: paused by the server, turned off, failing, or delivering.
private func webhookHealth(_ endpoint: WorkspaceDocument) -> (String, Color) {
    if endpoint.devDate("auto_disabled_at") != nil { return ("Paused", WTheme.warning) }
    if !endpoint.flag("enabled", true) { return ("Off", WTheme.paused) }
    if endpoint.int("consecutive_failures") > 0 { return ("Failing", WTheme.negative) }
    if endpoint.devDate("last_success_at") != nil { return ("Delivering", WTheme.positive) }
    return ("Waiting", WTheme.inkSecondary)
}

struct WebhookEndpointRow: View {
    let endpoint: WorkspaceDocument

    var body: some View {
        let health = webhookHealth(endpoint)
        let types = endpoint.strings("event_types")
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(DevURL.host(endpoint.text("url")).isEmpty ? endpoint.text("url") : DevURL.host(endpoint.text("url")))
                    .font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(1)
                if !endpoint.text("description").isEmpty {
                    Text(endpoint.text("description")).font(.subheadline).foregroundStyle(WTheme.inkSecondary).lineLimit(2)
                }
                Text(types.isEmpty ? "Every standard event" : "\(types.count) events")
                    .font(.footnote).foregroundStyle(WTheme.inkTertiary)
            }
            Spacer()
            DevTag(text: health.0, color: health.1)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Editor

struct WebhookEndpointEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let endpoint: WorkspaceDocument?
    let events: [DevEvent]
    var saved: () -> Void = {}
    @State private var url: String
    @State private var summary: String
    @State private var types: [String]
    @State private var created: WorkspaceDocument?
    @State private var stored = false
    @State private var action = WorkspaceAction()

    init(endpoint: WorkspaceDocument?, events: [DevEvent], saved: @escaping () -> Void = {}) {
        self.endpoint = endpoint
        self.events = events
        self.saved = saved
        _url = State(initialValue: endpoint?.text("url") ?? "")
        _summary = State(initialValue: endpoint?.text("description") ?? "")
        _types = State(initialValue: endpoint?.strings("event_types") ?? [])
    }

    private var problem: String? {
        if url.trimmedField.isEmpty { return "Add the endpoint address." }
        if !DevURL.https(url) { return "Use an https address." }
        return nil
    }

    var body: some View {
        Form {
            if let created {
                Section {
                    DevValueRow(label: "Signing secret", value: created.text("secret"), secret: true)
                } header: {
                    Text(DevURL.host(created.text("url")))
                } footer: {
                    Text("Shown once. Verify each delivery’s HMAC signature with it, and answer the first delivery with a 2xx to confirm the endpoint.")
                }
                Section { Toggle("I stored the secret", isOn: $stored) }
            } else {
                Section {
                    TextField("https://example.com/webhooks/warmbly", text: $url)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Description (optional)", text: $summary, axis: .vertical).lineLimit(1...3)
                } header: {
                    Text("Endpoint")
                } footer: {
                    if let problem, !url.isEmpty { Text(problem) }
                }
                Section {
                    DevEventPicker(title: "Events", events: events, selected: $types)
                } footer: {
                    Text("Changing the address or events asks you to confirm it’s you.")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(created != nil ? "Endpoint added" : endpoint == nil ? "New endpoint" : "Edit endpoint")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if created != nil {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(!stored) }
            } else {
                if endpoint == nil {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(endpoint == nil ? "Add" : "Save") { save() }.disabled(problem != nil || action.busy)
                }
            }
        }
        .interactiveDismissDisabled(action.busy || (created != nil && !stored))
        .navigationBarBackButtonHidden(action.busy)
        .workspaceAction(action)
    }

    private func save() {
        // The update replaces every field, enabled included.
        let fields: WorkspaceDocument = [
            "url": .string(url.trimmedField),
            "description": .string(summary.trimmedField),
            "event_types": .strings(types),
            "enabled": .bool(endpoint?.flag("enabled", true) ?? true)
        ]
        action.run {
            if let endpoint {
                try await env.api.change(.patch, "webhooks/\(endpoint.recordID)", fields)
                saved()
                dismiss()
            } else {
                let response = try await env.api.change(.post, "webhooks", fields)
                guard !response.record.text("secret").isEmpty else { throw WorkspaceIssue("The server didn’t return the signing secret.") }
                created = response.record
            }
        }
    }
}

// MARK: - Detail

struct WebhookEndpointView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let id: String
    var changed: () -> Void = {}
    @State private var load = WorkspaceLoad()
    @State private var secret: DevSecretItem?
    @State private var action = WorkspaceAction()

    var body: some View {
        DevScreen("Endpoint", .init("webhooks", key: "endpoints"), load: load, domains: [.settings, .integrations]) { page in
            let events = DevEvent.catalog(page.root.rows("event_types"))
            if let endpoint = page.rows.first(where: { $0.recordID == id }) {
                content(endpoint, events: events)
            } else {
                Section { Text("This endpoint was deleted.").foregroundStyle(WTheme.inkSecondary) }
            }
        }
        .sheet(item: $secret) { DevSecretSheet(item: $0) }
        .workspaceAction(action)
    }

    @ViewBuilder private func content(_ endpoint: WorkspaceDocument, events: [DevEvent]) -> some View {
        let managed = !endpoint.text("managed_by").isEmpty
        let health = webhookHealth(endpoint)
        let types = endpoint.strings("event_types")
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    DevTag(text: health.0, color: health.1)
                    if managed { DevTag(text: "Managed by \(endpoint.text("managed_by").workspaceLabel)", color: WTheme.special) }
                    if !endpoint.text("oauth_application_id").isEmpty { DevTag(text: "App endpoint", color: WTheme.accentDeep) }
                }
                Text(endpoint.text("url")).font(WFont.code(13)).foregroundStyle(WTheme.ink).textSelection(.enabled)
                if !endpoint.text("description").isEmpty {
                    Text(endpoint.text("description")).foregroundStyle(WTheme.inkSecondary)
                }
            }
            .padding(.vertical, 4)
            if !managed {
                Button("Copy address", systemImage: "doc.on.doc") { DevClipboard.copy(endpoint.text("url"), secret: false) }
            }
        } footer: {
            if !endpoint.text("oauth_application_id").isEmpty {
                Text("An OAuth app this workspace authorized created this endpoint. Its address must stay on the app’s allowed domains, and the app’s own settings replace it when they change.")
            }
        }
        if endpoint.devDate("auto_disabled_at") != nil {
            Section {
                Label(endpoint.text("disabled_reason", "Deliveries kept failing, so Warmbly paused this endpoint."),
                      systemImage: "pause.circle").foregroundStyle(WTheme.warning)
            } footer: {
                Text(managed ? "Choose Verify webhook in GraphKit to resume queued events." : "Fix the endpoint, then send a verification challenge or turn it back on.")
            }
        }
        Section("Health") {
            LabeledContent("Last success", value: endpoint.devWhen("last_success_at"))
            LabeledContent("Last failure", value: endpoint.devWhen("last_failure_at"))
            if !endpoint.text("last_failure_reason").isEmpty {
                Text(endpoint.text("last_failure_reason")).font(.footnote).foregroundStyle(WTheme.negative)
            }
            LabeledContent("Failures in a row", value: "\(endpoint.int("consecutive_failures"))")
            LabeledContent("Verified", value: endpoint.devStamp("verified_at", endpoint.flag("ownership_confirmed") ? "Confirmed" : "Not yet"))
        }
        Section("Events") {
            if types.isEmpty {
                Text("Every standard event").foregroundStyle(WTheme.inkSecondary)
            } else {
                ForEach(types, id: \.self) { Text($0).font(WFont.code(13)) }
            }
        }
        Section {
            NavigationLink {
                WebhookDeliveriesView(title: "Deliveries", path: "webhooks/\(id)/deliveries", events: events, redeliver: !managed)
            } label: { Label("Deliveries", systemImage: "list.bullet.rectangle") }
            Button("Send verification challenge", systemImage: "checkmark.seal") {
                action.run {
                    try await env.api.change(.post, "webhooks/\(id)/verify")
                    action.notice = "Challenge sent. Your endpoint confirms it by answering with a 2xx."
                    load.reload()
                }
            }
        } footer: {
            Text("The challenge is a signed request to the endpoint’s address.")
        }
        if managed {
            Section {
                Text("GraphKit created this endpoint, so its address, events and secret are managed there. In GraphKit, open Integrations, then Email, and use the connection’s Webhook tab.")
                    .foregroundStyle(WTheme.inkSecondary)
            }
        } else {
            Section {
                NavigationLink {
                    WebhookEndpointEditor(endpoint: endpoint, events: events) {
                        load.reload()
                        changed()
                    }
                } label: { Label("Edit endpoint", systemImage: "pencil") }
                WorkspaceButton(endpoint.flag("enabled", true) ? "Turn off deliveries" : "Turn on deliveries",
                                symbol: endpoint.flag("enabled", true) ? "pause.circle" : "play.circle") {
                    try await env.api.change(.patch, "webhooks/\(id)", [
                        "url": .string(endpoint.text("url")),
                        "description": .string(endpoint.text("description")),
                        "event_types": .strings(types),
                        "enabled": .bool(!endpoint.flag("enabled", true))
                    ])
                    load.reload()
                    changed()
                }
                WorkspaceButton("Rotate signing secret", symbol: "arrow.triangle.2.circlepath",
                                confirmation: "Rotate the signing secret? New deliveries will use the new secret. A delivery already in progress may still use the current one.") {
                    let response = try await env.api.change(.post, "webhooks/\(id)/rotate-secret")
                    let value = response.record.text("secret")
                    guard !value.isEmpty else { throw WorkspaceIssue("The server didn’t return the new secret.") }
                    secret = DevSecretItem(title: "New signing secret", message: "Update your endpoint to verify deliveries with this secret.",
                                           lines: [.init(label: "Signing secret", value: value)])
                }
            }
            Section {
                WorkspaceButton("Delete endpoint", destructive: true,
                                confirmation: "Delete this endpoint? Its delivery history goes with it.") {
                    try await env.api.change(.delete, "webhooks/\(id)")
                    changed()
                    dismiss()
                }
            }
        }
    }
}
