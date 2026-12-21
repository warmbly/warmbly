import SwiftUI
import UIKit

/// Clay: the inbound URL rows arrive on, where those rows land, and the table events go back to.
struct ClayConnectorView: View {
    @Environment(AppEnvironment.self) private var env
    let connection: WorkspaceDocument
    @State private var freshURL: String?
    @State private var editingDefaults = false
    @State private var editingOutbound = false
    @State private var action = WorkspaceAction()

    private var id: String { connection.recordID }
    private var path: String { "integrations/clay/\(id)" }
    private var write: Bool { IntegrationAccess.canWrite(env.session) }

    var body: some View {
        WorkspaceScreen(connection.text("label", "Clay"), .init(path)) { page, _ in
            let s = page.root
            statsSection(s)
            inboundSection(s)
            defaultsSection(s)
            outboundSection(s)
        }
        .workspaceAction(action)
        .onChange(of: env.session.currentOrgID) { freshURL = nil }
    }

    private func sendTest() {
        action.run({
            let sent = try await env.api.change(.post, "integrations/connections/\(id)/test").record.int("sent")
            action.notice = sent == 1 ? "Sent a test row to Clay." : "Sent \(sent) test rows to Clay."
        }, in: env.session.currentOrgID, announce: false)
    }

    // MARK: Received rows

    @ViewBuilder private func statsSection(_ s: WorkspaceDocument) -> some View {
        let st = s.object("stats")
        Section("Rows received") {
            ConnectorStats(items: [
                ("Received", st.int("received"), nil),
                ("Created", st.int("created"), WTheme.positive),
                ("Updated", st.int("updated"), nil),
                ("Skipped", st.int("skipped"), nil),
                ("Failed", st.int("failed"), st.int("failed") > 0 ? WTheme.negative : nil)
            ])
            LabeledContent("Last row", value: ConnectorText.date(st.text("last_received_at")))
            if !st.text("last_error").isEmpty {
                Label(st.text("last_error"), systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.negative).textSelection(.enabled)
            }
        }
    }

    // MARK: Inbound URL

    @ViewBuilder private func inboundSection(_ s: WorkspaceDocument) -> some View {
        let minted = s.flag("inbound_url_minted")
        if let freshURL {
            IntegrationRevealedValue(title: "Your Clay URL", value: freshURL,
                                     footer: "Copy it now. It isn't shown again; make a new one if it is lost.")
        }
        Section {
            if freshURL == nil {
                Label(minted ? "A URL is set. It is shown only when it is made." : "No URL yet.",
                      systemImage: minted ? "link" : "link.badge.plus")
                    .foregroundStyle(minted ? WTheme.ink : WTheme.inkSecondary)
            }
            if write {
                WorkspaceButton(minted ? "Make a new URL" : "Create URL", symbol: "arrow.triangle.2.circlepath",
                                confirmation: minted ? "Make a new URL? The current one stops working at once, so update every Clay column that uses it." : nil) {
                    let answer = try await env.api.change(.post, "integrations/connections/\(id)/rotate-inbound-url")
                    freshURL = ConnectorText.absoluteInboundURL(answer.record.text("inbound_webhook_url"))
                }
            }
            DisclosureGroup("How to send rows from Clay") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("1. In your Clay table, add a column and pick HTTP API.")
                    Text("2. Set the method to POST and paste the URL as the endpoint.")
                    Text("3. Write a JSON body. Type / to insert a column. Only email is required.")
                    Text("4. Run the column on a few rows, check the result, then turn on auto-run.")
                }
                .font(.footnote)
                Text(Self.bodyExample).font(.caption.monospaced()).textSelection(.enabled)
                Button("Copy example body", systemImage: "doc.on.doc") { UIPasteboard.general.string = Self.bodyExample }
                    .buttonStyle(.borderless)
                Text("Recognised keys: email, first_name, last_name, name, company, phone, tags, subscribed and campaign_id. Any other key is saved as a custom field. Up to 100 rows per request.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Send rows from Clay")
        } footer: {
            Text("Each row a Clay HTTP API column runs becomes a Warmbly contact, created or updated by email address.")
        }
    }

    private static let bodyExample = """
    {
      "email": "/Work Email",
      "first_name": "/First Name",
      "last_name": "/Last Name",
      "company": "/Company Name",
      "title": "/Job Title",
      "linkedin_url": "/LinkedIn Profile",
      "tags": "clay, q4-list"
    }
    """

    // MARK: Inbound defaults

    @ViewBuilder private func defaultsSection(_ s: WorkspaceDocument) -> some View {
        let d = s.object("defaults")
        Section {
            LabeledContent("Campaign", value: d.text("campaign_id").isEmpty ? "Only add to contacts" : "Enrolls into a campaign")
            LabeledContent("Labels", value: d.strings("category_ids").isEmpty ? "None" : ConnectorText.plural(d.strings("category_ids").count, "label"))
            LabeledContent("Segments", value: d.strings("segment_ids").isEmpty ? "None" : ConnectorText.plural(d.strings("segment_ids").count, "segment"))
            LabeledContent("Existing contact", value: d.text("dedup") == "skip" ? "Leave it alone" : "Update it")
            LabeledContent("New contacts", value: d.flag("subscribed", true) ? "Subscribed" : "Not subscribed")
            if write {
                Button("Edit defaults", systemImage: "pencil") { editingDefaults = true }.buttonStyle(.borderless)
            }
        } header: {
            Text("What rows become")
        } footer: {
            Text("Applied to every row. A row's own tags are added to these, and a row with campaign_id goes to that campaign instead.")
        }
        .sheet(isPresented: $editingDefaults) {
            NavigationStack { ClayDefaultsEditor(path: path, defaults: d) }
        }
    }

    // MARK: Outbound

    @ViewBuilder private func outboundSection(_ s: WorkspaceDocument) -> some View {
        let out = s.object("outbound")
        let events = out.strings("events")
        Section {
            LabeledContent("Table webhook", value: out.flag("webhook_url_set") ? out.text("webhook_host", "Set") : "Not set")
            LabeledContent("Auth token", value: out.flag("auth_token_set") ? "Set" : "None")
            if events.isEmpty {
                Text("No events are sent.").foregroundStyle(.secondary)
            } else {
                ForEach(events, id: \.self) { Label(IntegrationProviders.eventName($0), systemImage: "arrow.up.right") }
            }
            if write {
                Button(out.flag("webhook_url_set") ? "Edit sending" : "Set up sending", systemImage: "pencil") { editingOutbound = true }
                    .buttonStyle(.borderless)
                if out.flag("webhook_url_set") && !events.isEmpty {
                    Button("Send a test row", systemImage: "paperplane") { sendTest() }.buttonStyle(.borderless)
                }
                if out.flag("webhook_url_set") || out.flag("auth_token_set") || !events.isEmpty {
                    WorkspaceButton("Stop sending to Clay", symbol: "xmark.circle", destructive: true,
                                    confirmation: "Stop sending to Clay? This removes the table webhook, its token and every chosen event.") {
                        _ = try await env.api.change(.patch, path, ["webhook_url": .string(""), "auth_token": .string(""), "events": .array([])])
                    }
                }
            }
        } header: {
            Text("Send events to Clay")
        } footer: {
            Text("Each chosen event adds a row to a Clay table: who it was, what happened, and the campaign.")
        }
        .sheet(isPresented: $editingOutbound) {
            NavigationStack {
                ClayOutboundEditor(path: path, available: s.strings("available_events"), saved: events,
                                   hasURL: out.flag("webhook_url_set"))
            }
        }
    }
}

private struct ClayDefaultsEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let path: String
    @State private var data: WorkspaceDocument

    init(path: String, defaults: WorkspaceDocument) {
        self.path = path
        var d = defaults
        if d["dedup"] == nil || d.text("dedup").isEmpty { d["dedup"] = .string("update") }
        if d["subscribed"] == nil { d["subscribed"] = .bool(true) }
        _data = State(initialValue: d)
    }

    var body: some View {
        WorkspaceEditor("Clay defaults", save: save) {
            Section {
                WorkspaceSelection(title: "Add to a campaign", source: .campaigns, selected: $data.singleID("campaign_id"))
                WorkspaceSelection(title: "Labels", source: .labels, multiple: true, selected: $data.strings("category_ids"))
                WorkspaceSelection(title: "Pin into segments", source: .segments, multiple: true, selected: $data.strings("segment_ids"))
            } footer: {
                Text("Up to 50 labels and 20 segments. With no campaign, rows only become contacts.")
            }
            Section {
                Picker("When the contact exists", selection: $data.string("dedup", default: "update")) {
                    Text("Update it").tag("update")
                    Text("Leave it alone").tag("skip")
                }
                Toggle("Subscribed to campaigns", isOn: $data.flag("subscribed", default: true))
            } footer: {
                Text("New contacts start subscribed. A row can still send subscribed: false.")
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }

    private func save() async throws {
        // Starts from the loaded defaults, so a field this screen does not edit is sent back unchanged.
        var defaults = data
        defaults["category_ids"] = .strings(data.strings("category_ids"))
        defaults["segment_ids"] = .strings(data.strings("segment_ids"))
        defaults["dedup"] = .string(data.text("dedup", "update"))
        defaults["subscribed"] = .bool(data.flag("subscribed", true))
        defaults["campaign_id"] = data.text("campaign_id").isEmpty ? .null : .string(data.text("campaign_id"))
        _ = try await env.api.change(.patch, path, ["defaults": .object(defaults)])
    }
}

private struct ClayOutboundEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let path: String
    let available: [String]
    let saved: [String]
    let hasURL: Bool
    @State private var url = ""
    @State private var token = ""
    @State private var events: [String] = []

    init(path: String, available: [String], saved: [String], hasURL: Bool) {
        self.path = path
        self.available = available
        self.saved = saved
        self.hasURL = hasURL
        _events = State(initialValue: saved)
    }

    private var valid: Bool {
        let trimmed = url.trimmedField
        if token.trimmedField.count > 512 { return false }
        // The server takes only a Clay table's own webhook host.
        if !trimmed.isEmpty { return URL(string: trimmed)?.host()?.lowercased().contains("clay") == true }
        return hasURL || events.isEmpty
    }

    var body: some View {
        WorkspaceEditor("Send events to Clay", valid: valid, save: save) {
            Section {
                TextField(hasURL ? "Keep the current URL" : "https://api.clay.com/...", text: $url)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Auth token (optional)", text: $token)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: {
                Text("Table webhook")
            } footer: {
                Text(hasURL ? "Leave blank to keep what is saved. The URL and token are stored sealed and never shown again."
                     : "Paste the webhook URL from your Clay table's webhook source.")
            }
            Section {
                ForEach(available, id: \.self) { event in
                    Toggle(IntegrationProviders.eventName(event), isOn: Binding(
                        get: { events.contains(event) },
                        set: { on in
                            events.removeAll { $0 == event }
                            if on { events.append(event) }
                        }
                    ))
                }
            } header: {
                Text("Events")
            } footer: {
                if !hasURL && url.trimmedField.isEmpty && !events.isEmpty {
                    Text("Add the table's webhook URL before choosing events.").foregroundStyle(WTheme.negative)
                }
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }

    private func save() async throws {
        var body: WorkspaceDocument = ["events": .strings(events)]
        if !url.trimmedField.isEmpty { body["webhook_url"] = .string(url.trimmedField) }
        if !token.trimmedField.isEmpty { body["auth_token"] = .string(token.trimmedField) }
        _ = try await env.api.change(.patch, path, body)
    }
}
