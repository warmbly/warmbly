import SwiftUI

/// One connection's health, provider home, configuration, security, deliveries, events, activity and disconnect.
struct IntegrationConnectionView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let connection: WorkspaceDocument
    let entry: WorkspaceDocument?
    @State private var action = WorkspaceAction()
    @State private var configuring = false
    @State private var addingEvent = false
    @State private var signing = false
    @State private var rotatedURL: String?
    @State private var secret: String?
    @State private var removed = false

    private var id: String { connection.recordID }
    private var path: String { "integrations/connections/\(id)" }

    var body: some View {
        let expected = provider
        // Only a read of this exact connection and provider is shown, with its events and runs, and shared for presence.
        let record = WorkspaceRecord.nested("connection", key: "connection", id: id,
                                            presence: id.isEmpty ? nil : "integration_connection:\(id)",
                                            action: IntegrationAccess.canWrite(env.session) ? "editing" : "viewing",
                                            valid: { $0.text("provider") == expected })
        WorkspaceScreen(connection.text("label", "Connection"), .init(path, key: "events"), record: record) { page, _ in
            content(page.root.object("connection"), events: page.rows, runs: page.root.rows("runs"))
        }
        .workspaceAction(action)
        .onChange(of: env.session.currentOrgID) {
            secret = nil
            rotatedURL = nil
            dismiss()
        }
        .onChange(of: removed) { if removed { dismiss() } }
    }

    private var provider: String { connection.text("provider") }
    private var name: String { entry?.text("name") ?? provider.workspaceLabel }
    private var capability: WorkspaceDocument { entry?.object("capability") ?? [:] }
    private var write: Bool { IntegrationAccess.canWrite(env.session) }

    @ViewBuilder
    private func content(_ conn: WorkspaceDocument, events: [WorkspaceDocument], runs: [WorkspaceDocument]) -> some View {
        statusSection(conn)
        homeSection(conn)
        configurationSection(conn)
        if IntegrationProviders.bookings.contains(provider) { bookingSection(conn) }
        if IntegrationProviders.testable.contains(provider) { deliverySection(conn) }
        if entry?.flag("supports_push") == true && IntegrationAccess.canOperate(env.session) {
            Section {
                NavigationLink { IntegrationPushView(connection: conn, name: name) } label: {
                    WorkspaceRow("Push contacts to \(name)", "Create or update up to 500 contacts now, matched by email", symbol: "arrow.up.right.circle")
                }
            }
        }
        eventsSection(conn, events)
        activitySection(runs)
        if !conn.strings("granted_scopes").isEmpty {
            Section {
                DisclosureGroup("Permissions granted (\(conn.strings("granted_scopes").count))") {
                    ForEach(conn.strings("granted_scopes"), id: \.self) { Text($0).font(.footnote.monospaced()) }
                }
            }
        }
        if write {
            Section {
                WorkspaceButton("Disconnect \(name)", symbol: "bolt.slash", destructive: true,
                                confirmation: "Disconnect \(conn.text("label", name))? Automations using it will stop.") {
                    _ = try await env.api.change(.delete, path)
                    removed = true
                }
            } footer: {
                Text("Disconnecting deletes the stored credentials. Records already synced stay where they are.")
            }
        }
    }

    // MARK: Status and recovery

    @ViewBuilder private func statusSection(_ conn: WorkspaceDocument) -> some View {
        let status = IntegrationStatus(conn)
        Section {
            HStack(spacing: 12) {
                IntegrationGlyph(name: name, category: entry?.text("category") ?? "", size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(conn.text("label", name)).font(.headline)
                    if !conn.text("external_account_name").isEmpty {
                        Text(conn.text("external_account_name")).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Label(status.title, systemImage: status.symbol).font(.footnote.weight(.medium)).foregroundStyle(status.color)
                }
            }
            .accessibilityElement(children: .combine)
            if !conn.text("health_detail").isEmpty {
                Text(conn.text("health_detail")).font(.footnote).foregroundStyle(.secondary)
            }
            if !conn.text("last_error").isEmpty {
                Label(conn.text("last_error"), systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.negative).textSelection(.enabled)
            }
            if !conn.text("last_synced_at").isEmpty {
                LabeledContent("Last synced", value: IntegrationText.date(conn.text("last_synced_at")))
            }
            if !conn.text("sync_direction").isEmpty {
                LabeledContent("Direction", value: directionName(conn.text("sync_direction")))
            }
            if conn.text("status") == "reauth_required" {
                if provider == "companyenrich" {
                    Text("To replace your API key, disconnect this connection, then connect CompanyEnrich again from Integrations.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if conn.text("auth_method") == "oauth" {
                    if write {
                        Button("Reconnect \(name) to fix it", systemImage: "arrow.clockwise") { reconnect() }
                            .buttonStyle(.borderedProminent).tint(WTheme.warning)
                    } else {
                        Text("Ask a member who manages settings to reconnect \(name).").font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Disconnect it and connect \(name) again with a new key.").font(.footnote).foregroundStyle(.secondary)
                }
            } else if write && conn.text("auth_method") == "oauth" {
                Button("Reconnect", systemImage: "arrow.clockwise") { reconnect() }.buttonStyle(.borderless)
            }
        }
    }

    private func reconnect() {
        let org = env.session.currentOrgID
        action.run({
            let via = try await WorkspaceOAuth.prepareReturn()
            let start = try await env.api.change(.post, "integrations/oauth/reauth/\(id)", query: via.query)
            do {
                _ = try await IntegrationOAuth.connect(env.api, start: start, via: via)
            } catch WorkspaceOAuth.Failure.cancelled {
                throw CancellationError()
            }
            action.notice = "\(name) is reconnected."
        }, in: org)
    }

    // MARK: Provider homes

    @ViewBuilder private func homeSection(_ conn: WorkspaceDocument) -> some View {
        if IntegrationProviders.specialties.contains(provider) {
            Section {
                NavigationLink { IntegrationProviderView(connection: conn) } label: {
                    WorkspaceRow("\(name) settings", specialtyDetail, symbol: "slider.horizontal.3")
                }
            }
        } else if IntegrationProviders.crm.contains(provider) {
            Section {
                NavigationLink { CRMProviderView() } label: {
                    WorkspaceRow("\(name) as your CRM", "CRM mode, field mapping, owners, rules and sync health", symbol: "person.crop.rectangle.stack")
                }
            }
        } else if provider == "slack" {
            Section {
                NavigationLink { IntegrationSlackView() } label: {
                    WorkspaceRow("Warmbly for Slack", "Assistant, inbox, notification channels and members", symbol: "number")
                }
            }
        }
    }

    private var specialtyDetail: String {
        switch provider {
        case "salesforce": "Sync rules, field mapping, imports and the activity log"
        case "apollo": "List imports, enrichment runs and the API key"
        case "clay": "Inbound URL, where rows land and which events go back"
        default: "Research companies and people, or fill empty contact fields"
        }
    }

    // MARK: Configuration

    @ViewBuilder private func configurationSection(_ conn: WorkspaceDocument) -> some View {
        let directions = capability.strings("directions")
        let booking = capability.flag("supports_booking_link")
        let object = capability.rows("objects").first
        let ownHome = IntegrationProviders.crm.contains(provider) || provider == "salesforce"
        if directions.count > 1 || booking || (object != nil && !ownHome) {
            Section("Setup") {
                if booking {
                    LabeledContent("Booking link", value: bookingLink(conn).isEmpty ? "Not set" : bookingLink(conn))
                }
                if (directions.count > 1 || booking) && write {
                    Button("Edit setup", systemImage: "pencil") { configuring = true }.buttonStyle(.borderless)
                }
                if let object, !ownHome {
                    NavigationLink {
                        IntegrationFieldMappingsView(connectionID: id, object: object, editable: write)
                    } label: {
                        WorkspaceRow("Field mapping", "What each \(object.text("label", "record").lowercased()) gets when Warmbly sends it", symbol: "arrow.left.arrow.right")
                    }
                }
            }
            .sheet(isPresented: $configuring) {
                NavigationStack {
                    IntegrationConfigEditor(path: path, connection: conn, directions: directions, booking: booking)
                }
            }
        }
    }

    private func bookingLink(_ conn: WorkspaceDocument) -> String {
        conn.object("config_capabilities").text("scheduling_url", conn.object("display_fields").text("scheduling_url"))
    }

    private func directionName(_ raw: String) -> String {
        switch raw {
        case "push": "Warmbly to \(name)"
        case "pull": "\(name) to Warmbly"
        case "both": "Both ways"
        default: raw.workspaceLabel
        }
    }

    // MARK: Booking providers

    @ViewBuilder private func bookingSection(_ conn: WorkspaceDocument) -> some View {
        let signed = conn.object("display_fields").flag("inbound_signing")
        Section {
            if let rotatedURL {
                SensitiveValueText(value: rotatedURL).font(.footnote.monospaced())
                Button("Copy new URL", systemImage: "doc.on.doc") { IntegrationText.copySecret(rotatedURL) }.buttonStyle(.borderless)
            }
            LabeledContent("Signed deliveries", value: signed ? "Required" : "Not required")
            if write {
                WorkspaceButton("Rotate inbound URL", symbol: "arrow.triangle.2.circlepath",
                                confirmation: "Create a new inbound URL? The current one stops working at once, so bookings are missed until you paste the new one into \(name).") {
                    let answer = try await env.api.change(.post, "\(path)/rotate-inbound-url")
                    rotatedURL = answer.record.text("inbound_webhook_url")
                }
                Button(signed ? "Replace signing key" : "Set signing key", systemImage: "signature") { signing = true }
                    .buttonStyle(.borderless)
                if signed {
                    WorkspaceButton("Remove signing key", symbol: "xmark.seal", destructive: true,
                                    confirmation: "Remove the signing key? Deliveries will be accepted on the inbound URL alone.") {
                        _ = try await env.api.change(.put, "\(path)/signing-key", ["signing_key": .string("")])
                        action.notice = "Signing key removed."
                    }
                }
            }
        } header: {
            Text("Booking notifications")
        } footer: {
            Text(rotatedURL == nil
                 ? "The inbound URL contains a secret. If it was exposed, rotate it and paste the new one into \(name)."
                 : "Paste the new URL into \(name) now. It isn't shown again.")
        }
        .sheet(isPresented: $signing) {
            NavigationStack { IntegrationSigningKeyEditor(path: path, provider: provider) }
        }
    }

    // MARK: Test delivery and signing secret

    @ViewBuilder private func deliverySection(_ conn: WorkspaceDocument) -> some View {
        Section {
            if write {
                WorkspaceButton("Send test event", symbol: "paperplane") {
                    let sent = try await env.api.change(.post, "\(path)/test").record.int("sent")
                    action.notice = sent == 0
                        ? "Nothing was sent. Add an enabled automation or event that uses this connection first."
                        : "Sent \(sent) test event\(sent == 1 ? "" : "s")."
                }
            }
            if IntegrationProviders.automationTools.contains(provider) && write {
                if let secret {
                    SensitiveValueText(value: secret).font(.footnote.monospaced())
                    Button("Copy signing secret", systemImage: "doc.on.doc") { IntegrationText.copySecret(secret) }.buttonStyle(.borderless)
                    Button("Hide", systemImage: "eye.slash") { self.secret = nil }.buttonStyle(.borderless)
                } else {
                    WorkspaceButton("Reveal signing secret", symbol: "eye") {
                        let answer: WorkspaceValue = try await env.api.get("\(path)/webhook-secret")
                        secret = answer.record.text("signing_secret")
                    }
                }
            }
        } header: {
            Text("Test delivery")
        } footer: {
            if IntegrationProviders.automationTools.contains(provider) {
                Text("Every delivery is signed with X-Warmbly-Signature: t=<unix>,v1=<hmac>, an HMAC-SHA256 of {t}.{body}. Revealing the secret asks you to confirm it's you.")
            } else {
                Text("Sends a sample event through the automations and events that use this connection.")
            }
        }
    }

    // MARK: Events

    @ViewBuilder private func eventsSection(_ conn: WorkspaceDocument, _ events: [WorkspaceDocument]) -> some View {
        let offered = entry?.strings("events") ?? []
        let actions = entry?.strings("action_types") ?? []
        if !events.isEmpty || (!offered.isEmpty && !actions.isEmpty) {
            Section {
                WorkspaceRows(events, empty: "No events are sent to \(name) yet.") { event in
                    HStack {
                        WorkspaceRow(IntegrationProviders.eventName(event.text("event_type")),
                                     IntegrationProviders.actionName(event.text("action")) + (event.flag("enabled", true) ? "" : " · Off"),
                                     symbol: "bolt", color: event.flag("enabled", true) ? WTheme.accentDeep : WTheme.paused)
                        if write {
                            WorkspaceButton("Remove", symbol: "trash", destructive: true,
                                            confirmation: "Stop sending \(IntegrationProviders.eventName(event.text("event_type")).lowercased()) to \(name)?") {
                                _ = try await env.api.change(.delete, "\(path)/events/\(event.recordID)")
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                }
                if write && !offered.isEmpty && !actions.isEmpty {
                    Button("Add event", systemImage: "plus") { addingEvent = true }.buttonStyle(.borderless)
                }
                NavigationLink("Automations using this connection") { IntegrationLinkedAutomations(connectionID: id, name: name) }
            } header: {
                Text("Events")
            } footer: {
                Text("Warmbly sends these events to \(name) as they happen.")
            }
            .sheet(isPresented: $addingEvent) {
                NavigationStack { IntegrationEventEditor(path: path, connectionID: id, events: offered, actions: actions) }
            }
        }
    }

    // MARK: Activity

    @ViewBuilder private func activitySection(_ runs: [WorkspaceDocument]) -> some View {
        Section("Recent activity") {
            WorkspaceRows(Array(runs.prefix(5)), empty: "Nothing yet.") { run in
                IntegrationRunRow(run: run)
            }
            if runs.count > 5 {
                NavigationLink("All activity") { IntegrationRunsView(path: "\(path)/runs") }
            }
        }
    }
}

struct IntegrationRunRow: View {
    let run: WorkspaceDocument

    var body: some View {
        let status = run.text("status")
        let color = status == "success" ? WTheme.positive : status == "error" ? WTheme.negative : WTheme.paused
        let symbol = status == "success" ? "checkmark.circle" : status == "error" ? "exclamationmark.triangle" : "clock"
        let processed = run.int("records_processed")
        WorkspaceRow(run.text("detail", run.text("kind", "Sync").workspaceLabel),
                     [status.workspaceLabel, processed > 0 ? "\(processed) records" : ""].filter { !$0.isEmpty }.joined(separator: " · "),
                     symbol: symbol, color: color, value: IntegrationText.date(run.text("started_at")))
    }
}

struct IntegrationRunsView: View {
    let path: String

    var body: some View {
        WorkspaceScreen("Activity", .init(path, key: "runs")) { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "Nothing yet.") { IntegrationRunRow(run: $0) }
            }
        }
    }
}

/// Sync direction and the booking link, saved together as the web does.
private struct IntegrationConfigEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let path: String
    let connection: WorkspaceDocument
    let directions: [String]
    let booking: Bool
    @State private var direction: String
    @State private var link: String

    init(path: String, connection: WorkspaceDocument, directions: [String], booking: Bool) {
        self.path = path
        self.connection = connection
        self.directions = directions
        self.booking = booking
        _direction = State(initialValue: connection.text("sync_direction", directions.first ?? ""))
        _link = State(initialValue: connection.object("config_capabilities").text("scheduling_url",
                                                                                  connection.object("display_fields").text("scheduling_url")))
    }

    private var linkValid: Bool {
        let value = link.trimmedField
        guard !value.isEmpty else { return true }
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https" && url.host() != nil
    }

    var body: some View {
        WorkspaceEditor("Setup", valid: linkValid) {
            var fields: WorkspaceDocument = [:]
            if directions.count > 1, !direction.isEmpty { fields["sync_direction"] = .string(direction) }
            if booking {
                var caps = connection.object("config_capabilities")
                caps["scheduling_url"] = .string(link.trimmedField)
                fields["config_capabilities"] = .object(caps)
            }
            _ = try await env.api.change(.patch, "\(path)/config", fields)
        } content: {
            if directions.count > 1 {
                Section("Direction") {
                    Picker("Data flows", selection: $direction) {
                        ForEach(directions, id: \.self) { value in
                            Text(value == "push" ? "Warmbly to the app" : value == "pull" ? "The app to Warmbly" : value == "both" ? "Both ways" : value.workspaceLabel).tag(value)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            if booking {
                Section {
                    TextField("https://calendly.com/you/intro", text: $link)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !linkValid { Text("Enter a full https:// address.").font(.footnote).foregroundStyle(WTheme.negative) }
                } header: {
                    Text("Booking link")
                } footer: {
                    Text("A Book a call button appears on contacts and inbox threads, prefilled with the contact's email. Leave it empty to hide the button.")
                }
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }
}

private struct IntegrationSigningKeyEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let path: String
    let provider: String
    @State private var key = ""

    var body: some View {
        WorkspaceEditor("Signing key", valid: key.trimmedField.count >= 8,
                        confirmation: "Save this signing key? Unsigned deliveries are refused from now on.") {
            _ = try await env.api.change(.put, "\(path)/signing-key", ["signing_key": .string(key.trimmedField)])
        } content: {
            Section {
                SecureField("Signing key", text: $key)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced())
            } footer: {
                Text(provider == "calendly"
                     ? "Paste the signing key of your Calendly webhook subscription (the signing_key you set, or the one Calendly returned when it was created). At least 8 characters."
                     : "Paste the secret you set on the Cal.com webhook. At least 8 characters.")
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }
}

/// Wires one Warmbly event to a provider action; the action's settings reuse the automation editor's fields.
private struct IntegrationEventEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let path: String
    /// The connection the rule is added to; its owner and pipeline pickers read from it.
    let connectionID: String
    let events: [String]
    let actions: [String]
    @State private var event: String
    @State private var actionType: String
    @State private var config: WorkspaceDocument = [:]
    @State private var enabled = true

    init(path: String, connectionID: String, events: [String], actions: [String]) {
        self.path = path
        self.connectionID = connectionID
        self.events = events
        self.actions = actions
        _event = State(initialValue: events.first ?? "")
        _actionType = State(initialValue: actions.first ?? "")
    }

    var body: some View {
        WorkspaceEditor("Add event", submit: "Add", valid: !event.isEmpty && !actionType.isEmpty) {
            _ = try await env.api.change(.post, "\(path)/events", [
                "event_type": .string(event), "action": .string(actionType),
                "config": .object(config), "enabled": .bool(enabled)
            ])
        } content: {
            Section {
                Picker("When", selection: $event) {
                    ForEach(events, id: \.self) { Text(IntegrationProviders.eventName($0)).tag($0) }
                }
                Picker("Do", selection: $actionType) {
                    ForEach(actions, id: \.self) { Text(IntegrationProviders.actionName($0)).tag($0) }
                }
                .onChange(of: actionType) { config = [:] }
                Toggle("On", isOn: $enabled)
            }
            if IntegrationActionFields.supported.contains(actionType) {
                IntegrationActionFields(action: actionType, data: $config, connectionID: connectionID)
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }
}

/// Automations whose action steps use this connection.
private struct IntegrationLinkedAutomations: View {
    let connectionID: String
    let name: String

    var body: some View {
        WorkspaceScreen("Automations", .init("automations", key: "automations")) { page, _ in
            let using = page.rows.filter { flow in
                flow.object("graph").rows("nodes").contains { $0.text("connection_id") == connectionID }
            }
            Section {
                WorkspaceRows(using, empty: "No automation uses \(name) yet.") { flow in
                    NavigationLink {
                        AutomationDetailView(id: flow.recordID)
                    } label: {
                        WorkspaceRow(flow.displayTitle, flow.flag("enabled") ? "On" : "Off",
                                     symbol: "point.3.connected.trianglepath.dotted",
                                     color: flow.flag("enabled") ? WTheme.positive : WTheme.paused)
                    }
                }
            }
            Section {
                NavigationLink("All automations") { AutomationsView() }
            }
        }
    }
}
