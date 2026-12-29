import SwiftUI

/// Salesforce: sync health and API usage, sync rules, field mapping, imports and the activity log.
struct SalesforceConnectorView: View {
    @Environment(AppEnvironment.self) private var env
    let connection: WorkspaceDocument
    @State private var checks: [WorkspaceDocument]?
    @State private var action = WorkspaceAction()

    private var id: String { connection.recordID }
    private var base: String { "integrations/salesforce/\(id)" }
    private var write: Bool { IntegrationAccess.canWrite(env.session) }
    private var operate: Bool { IntegrationAccess.canOperate(env.session) }

    var body: some View {
        WorkspaceScreen(connection.text("label", "Salesforce"), .init("\(base)/overview")) { page, _ in
            let o = page.root
            statusSection(o)
            if !o.flag("settings_enabled") { offSection }
            countsSection(o)
            apiSection(o)
            Section {
                NavigationLink { SalesforceRulesView(base: base) } label: {
                    WorkspaceRow("Sync rules", "Matching, owners, task logging, Lead status and opt-outs", symbol: "slider.horizontal.3")
                }
                NavigationLink { SalesforceFieldMappingView(base: base) } label: {
                    WorkspaceRow("Field mapping", "Which fields move, which way, and who wins", symbol: "arrow.left.arrow.right")
                }
                NavigationLink { SalesforceImportsView(base: base) } label: {
                    WorkspaceRow("Imports", "Bring in list views and Salesforce campaigns", symbol: "tray.and.arrow.down")
                }
                NavigationLink { SalesforceActivityView(base: base) } label: {
                    WorkspaceRow("Activity log", "Every event sent to Salesforce, with errors and retry", symbol: "list.bullet.rectangle")
                }
            }
            checksSection(o)
        }
        .workspaceAction(action)
        .onChange(of: env.session.currentOrgID) { checks = nil }
    }

    // MARK: Status

    @ViewBuilder private func statusSection(_ o: WorkspaceDocument) -> some View {
        let org = o.object("org")
        let status = IntegrationStatus(o)
        Section {
            Label(status.title, systemImage: status.symbol).foregroundStyle(status.color)
            if !o.text("health_detail").isEmpty {
                Text(o.text("health_detail")).font(.footnote).foregroundStyle(.secondary)
            }
            if !org.text("account").isEmpty { LabeledContent("Account", value: org.text("account")) }
            LabeledContent("Environment", value: org.text("environment") == "sandbox" ? "Sandbox" : "Production")
            if !org.text("instance_url").isEmpty {
                LabeledContent("Instance") {
                    Text(org.text("instance_url").replacingOccurrences(of: "https://", with: ""))
                        .multilineTextAlignment(.trailing).textSelection(.enabled)
                }
            }
            if !org.text("login_host").isEmpty {
                LabeledContent("Login host") {
                    Text(org.text("login_host")).font(.body.monospaced())
                        .multilineTextAlignment(.trailing).textSelection(.enabled)
                }
            }
            LabeledContent("Last read from Salesforce", value: ConnectorText.date(o.text("last_pull_at")))
            if !o.text("last_pull_error").isEmpty {
                Label(o.text("last_pull_error"), systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.negative).textSelection(.enabled)
            }
            if o.text("status") == "reauth_required" {
                Text("Reconnect Salesforce from its connection page to resume syncing.").font(.footnote).foregroundStyle(WTheme.warning)
            } else if operate {
                Button("Sync now", systemImage: "arrow.triangle.2.circlepath") {
                    action.run({
                        _ = try await env.api.change(.post, "\(base)/sync-now")
                        action.notice = "Sync started."
                    }, in: env.session.currentOrgID)
                }
                .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder private var offSection: some View {
        Section {
            Label("Sync is off. Nothing is logged to or read from Salesforce until it is turned on.", systemImage: "pause.circle")
                .foregroundStyle(WTheme.warning)
            if write {
                WorkspaceButton("Turn on sync", symbol: "power",
                                confirmation: "Turn on Salesforce sync? Warmbly starts logging activity and writing back with the current sync rules.") {
                    let answer: WorkspaceValue = try await env.api.get("\(base)/settings")
                    var settings = answer.record.object("settings")
                    guard !settings.isEmpty else { throw WorkspaceIssue("The settings couldn't be read. Try again.") }
                    settings["enabled"] = .bool(true)
                    _ = try await env.api.change(.put, "\(base)/settings", settings)
                }
            }
        }
    }

    // MARK: Counts and API

    @ViewBuilder private func countsSection(_ o: WorkspaceDocument) -> some View {
        let c = o.object("counts")
        Section {
            ConnectorStats(items: [
                ("Waiting", c.int("pending"), nil),
                ("Synced, 24h", c.int("synced_24h"), WTheme.positive),
                ("Failed", c.int("failed"), c.int("failed") > 0 ? WTheme.negative : nil),
                ("Skipped, 24h", c.int("skipped_24h"), nil),
                ("Linked records", c.int("linked_records"), nil)
            ])
            if c.int("failed") > 0 {
                NavigationLink { SalesforceActivityView(base: base, initialStatus: "failed") } label: {
                    Label("Review \(ConnectorText.plural(c.int("failed"), "failed event"))", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                }
            }
        } header: {
            Text("Sync")
        }
    }

    @ViewBuilder private func apiSection(_ o: WorkspaceDocument) -> some View {
        let api = o.object("api")
        Section {
            if api.int("max") > 0 {
                LabeledContent("Org usage", value: "\(api.int("used").formatted()) of \(api.int("max").formatted())")
                ProgressView(value: Double(min(api.int("used"), api.int("max"))), total: Double(api.int("max")))
                    .tint(Double(api.int("used")) / Double(api.int("max")) > 0.8 ? WTheme.warning : WTheme.accent)
            }
            LabeledContent("Warmbly today", value: api.int("budget") > 0
                           ? "\(api.int("calls_today").formatted()) of \(api.int("budget").formatted())"
                           : api.int("calls_today").formatted())
        } header: {
            Text("API calls")
        } footer: {
            Text("Salesforce limits API calls per org each day. The budget in sync rules caps Warmbly's share.")
        }
    }

    // MARK: Permission check

    @ViewBuilder private func checksSection(_ o: WorkspaceDocument) -> some View {
        let shown = checks ?? (o.rows("checks").isEmpty ? nil : o.rows("checks"))
        Section {
            if let shown {
                ForEach(shown, id: \.self.checkKey) { c in
                    VStack(alignment: .leading, spacing: 2) {
                        Label(c.text("label", c.text("key")), systemImage: c.flag("ok") ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(c.flag("ok") ? WTheme.positive : WTheme.negative)
                        if !c.text("detail").isEmpty {
                            Text(c.text("detail")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Button(shown == nil ? "Check permissions" : "Check again", systemImage: "checklist") {
                action.run({
                    let answer: WorkspaceValue = try await env.api.get("\(base)/overview", query: ["checks": "1"])
                    checks = answer.record.rows("checks")
                }, in: env.session.currentOrgID, announce: false)
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Permissions")
        } footer: {
            Text("Checks that the connected Salesforce user can read and write what the sync needs.")
        }
    }
}

private extension Dictionary where Key == String, Value == WorkspaceValue {
    var checkKey: String { text("key", text("label")) }
}

// MARK: - Imports

struct SalesforceImportsView: View {
    @Environment(AppEnvironment.self) private var env
    let base: String
    @State private var creating = false
    @State private var editing: SalesforceSourceEdit?
    @State private var deleting: WorkspaceDocument?
    @State private var action = WorkspaceAction()

    private var write: Bool { IntegrationAccess.canWrite(env.session) }
    private var operate: Bool { IntegrationAccess.canOperate(env.session) }

    var body: some View {
        WorkspaceScreen("Imports", .init("\(base)/import-sources")) { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "No imports yet. Import a list view or a Salesforce campaign to bring its people in as contacts.") { s in
                    row(s)
                }
            } footer: {
                Text("Imports that keep syncing check their source every hour. People with Email Opt Out set are suppressed instead of imported.")
            }
        }
        .toolbar {
            if write {
                ToolbarItem(placement: .primaryAction) {
                    Button("New import", systemImage: "plus") { creating = true }
                }
            }
        }
        .sheet(isPresented: $creating) { NavigationStack { SalesforceImportCreateView(base: base) } }
        .sheet(item: $editing) { item in NavigationStack { SalesforceImportEditView(base: base, source: item.source) } }
        .confirmationDialog("Delete the import \"\(deleting?.text("name") ?? "")\"? Contacts it already brought in stay in Warmbly.",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                guard let s = deleting else { return }
                action.run({ _ = try await env.api.change(.delete, "\(base)/import-sources/\(s.recordID)") }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        }
        .workspaceAction(action)
    }

    @ViewBuilder private func row(_ s: WorkspaceDocument) -> some View {
        let r = s.object("last_result")
        let running = s.text("status") == "running"
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(s.text("name", "Salesforce import")).font(.body.weight(.medium))
                Spacer()
                if running { ProgressView().controlSize(.small) }
                Menu {
                    if operate {
                        Button("Run now", systemImage: "arrow.clockwise") {
                            action.run({
                                _ = try await env.api.change(.post, "\(base)/import-sources/\(s.recordID)/run")
                                action.notice = "The import is running."
                            }, in: env.session.currentOrgID)
                        }
                        .disabled(running || !s.flag("enabled"))
                    }
                    if write {
                        Button(s.flag("enabled") ? "Pause" : "Resume", systemImage: s.flag("enabled") ? "pause" : "play") {
                            action.run({
                                _ = try await env.api.change(.patch, "\(base)/import-sources/\(s.recordID)", ["enabled": .bool(!s.flag("enabled"))])
                            }, in: env.session.currentOrgID)
                        }
                        Button("Edit", systemImage: "pencil") { editing = SalesforceSourceEdit(source: s) }
                        Button("Delete", systemImage: "trash", role: .destructive) { deleting = s }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Actions for \(s.text("name", "import"))")
                .disabled(!write && !operate)
            }
            Text(summary(s)).font(.caption).foregroundStyle(.secondary)
            if !r.isEmpty {
                Text([
                    ConnectorText.plural(r.int("imported"), "new"),
                    ConnectorText.plural(r.int("updated"), "updated"),
                    ConnectorText.plural(r.int("linked"), "linked"),
                    ConnectorText.plural(r.int("skipped"), "skipped"),
                    r.int("no_email") > 0 ? ConnectorText.plural(r.int("no_email"), "without email") : "",
                    r.int("opted_out") > 0 ? ConnectorText.plural(r.int("opted_out"), "opted out") : "",
                    r.int("failed") > 0 ? ConnectorText.plural(r.int("failed"), "failed") : ""
                ].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack {
                Text("\(s.int("total_imported").formatted()) imported in all")
                Spacer()
                Text("Last run \(ConnectorText.date(s.text("last_run_at")).lowercased())")
            }
            .font(.caption).foregroundStyle(.secondary)
            if !s.text("last_error").isEmpty {
                Label(s.text("last_error"), systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(WTheme.negative)
            }
        }
        .padding(.vertical, 4)
    }

    private func summary(_ s: WorkspaceDocument) -> String {
        let kind = s.text("source_kind") == "campaign" ? "Campaign" : "\(s.text("object", "Lead")) list view"
        var out = ["\(kind): \(s.text("source_label", s.text("source_id")))"]
        if !s.flag("enabled") { out.append("Paused") } else if s.flag("recurring") { out.append("Syncs every hour") }
        if s.text("status") == "error" { out.append("Error") }
        return out.joined(separator: " · ")
    }
}

struct SalesforceSourceEdit: Identifiable {
    let source: WorkspaceDocument
    var id: String { source.recordID }
}

/// Where an import's contacts land; shared by create and edit.
private struct SalesforceDestinationFields: View {
    @Binding var data: WorkspaceDocument
    var body: some View {
        Section {
            WorkspaceSelection(title: "Add to a campaign", source: .campaigns, selected: $data.singleID("campaign_id"))
            WorkspaceSelection(title: "Segments", source: .segments, multiple: true, selected: $data.strings("segment_ids"))
            WorkspaceSelection(title: "Labels", source: .labels, multiple: true, selected: $data.strings("category_ids"))
            Toggle("Keep in sync", isOn: $data.flag("recurring", default: true))
        } header: {
            Text("Where contacts land")
        } footer: {
            Text("With no campaign, people only become contacts. Keeping in sync checks the source every hour for new people.")
        }
    }
}

struct SalesforceImportCreateView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let base: String
    @State private var data: WorkspaceDocument = ["recurring": .bool(true)]
    @State private var kind = "list_view"
    @State private var object = "Lead"
    @State private var sourceIDs: [String] = []
    @State private var sourceNames: [String: String] = [:]
    @State private var preview: WorkspaceDocument?
    @State private var previewKey = ""
    @State private var previewing = false
    @State private var previewIssue: String?
    /// The Salesforce Campaign as the picker listed it, with the member and workspace it was read for.
    @State private var picked: (owner: WorkspaceOwner?, record: WorkspaceDocument)?

    private var sourceID: String { sourceIDs.first ?? "" }
    private var pickedCampaign: WorkspaceDocument? {
        guard kind == "campaign", let picked, picked.owner == env.session.workspaceOwner, picked.record.recordID == sourceID else { return nil }
        return picked.record
    }
    private var sourceLabel: String { sourceNames[sourceID] ?? sourceID }
    private var selectionKey: String { [kind, object, sourceID].joined(separator: "|") }
    private var importObject: String { kind == "campaign" ? "CampaignMember" : object }

    private var source: WorkspaceSource {
        kind == "campaign"
            ? WorkspaceSource(query: .init("\(base)/campaigns"), searchParam: "q")
            : WorkspaceSource(query: .init("\(base)/list-views", query: ["object": object]), title: "label")
    }

    var body: some View {
        WorkspaceEditor("New Salesforce import", submit: "Create and run", valid: !sourceID.isEmpty,
                        confirmation: "Create this import? Its first run starts right away.", save: save) {
            Section {
                Picker("Import from", selection: Binding(get: { kind }, set: { kind = $0; sourceIDs = [] })) {
                    Text("List view").tag("list_view")
                    Text("Campaign").tag("campaign")
                }
                .pickerStyle(.segmented)
                .onChange(of: kind) { picked = nil }
                .onChange(of: env.session.workspaceOwner) { picked = nil }
                if kind == "list_view" {
                    Picker("Object", selection: Binding(get: { object }, set: { object = $0; sourceIDs = [] })) {
                        Text("Leads").tag("Lead")
                        Text("Contacts").tag("Contact")
                    }
                }
                NavigationLink {
                    if kind == "campaign" {
                        SalesforceCampaignPicker(base: base, selectedID: sourceID) { record in
                            sourceNames[record.recordID] = record.text("name", record.recordID)
                            sourceIDs = [record.recordID]
                            picked = (env.session.workspaceOwner, record)
                        }
                    } else {
                        WorkspacePicker(title: "\(object) list view", source: source, multiple: false, selected: $sourceIDs, names: $sourceNames)
                    }
                } label: {
                    LabeledContent(kind == "campaign" ? "Campaign" : "List view", value: sourceID.isEmpty ? "Choose" : sourceLabel)
                }
                if let campaign = pickedCampaign {
                    SalesforceCampaignFacts(campaign: campaign)
                }
            } footer: {
                Text(kind == "campaign" ? "Imports the campaign's members, Leads and Contacts both. Search campaigns by name."
                     : "A list view's filters decide who is imported, as they do in Salesforce.")
            }
            if !sourceID.isEmpty {
                previewSection
                Section("Name") { TextField(sourceLabel, text: $data.string("name")) }
            }
            SalesforceDestinationFields(data: $data)
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .onChange(of: selectionKey) { preview = nil; previewIssue = nil }
    }

    @ViewBuilder private var previewSection: some View {
        Section {
            if let preview, previewKey == selectionKey {
                let sample = preview.rows("sample")
                LabeledContent("People", value: preview.int("total").formatted())
                if sample.isEmpty { Text("Nobody matches this source.").foregroundStyle(.secondary) }
                ForEach(Array(sample.enumerated()), id: \.offset) { _, r in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(r.text("name", "Unnamed")).font(.subheadline.weight(.medium))
                            if r.flag("already_linked") {
                                Text("Linked").font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(WTheme.accentSoft, in: Capsule())
                            }
                        }
                        Text([r.text("email", "No email"), r.text("object"), r.text("status")].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        let work = [r.text("title"), r.text("company"), r.text("owner_name").isEmpty ? "" : "Owner: " + r.text("owner_name")]
                            .filter { !$0.isEmpty }.joined(separator: ", ")
                        if !work.isEmpty { Text(work).font(.caption).foregroundStyle(.secondary) }
                    }
                    .accessibilityElement(children: .combine)
                }
            } else if previewing {
                ProgressView()
            } else {
                if let previewIssue { Text(previewIssue).font(.footnote).foregroundStyle(WTheme.negative) }
                Button("Preview", systemImage: "eye") { Task { await loadPreview() } }
                    .disabled(!IntegrationAccess.canOperate(env.session))
            }
        } header: {
            Text("Preview")
        }
    }

    private func loadPreview() async {
        let key = selectionKey
        previewing = true
        previewIssue = nil
        defer { previewing = false }
        do {
            let answer = try await env.api.change(.post, "\(base)/import/preview", [
                "source_kind": .string(kind), "object": .string(importObject), "source_id": .string(sourceID)
            ])
            guard key == selectionKey else { return }
            preview = answer.record
            previewKey = key
        } catch {
            if key == selectionKey { previewIssue = error.localizedDescription }
        }
    }

    private func save() async throws {
        let name = data.text("name").trimmedField
        var body: WorkspaceDocument = [
            "name": .string(name.isEmpty ? sourceLabel : name),
            "source_kind": .string(kind),
            "object": .string(importObject),
            "source_id": .string(sourceID),
            "source_label": .string(sourceLabel),
            "category_ids": .strings(data.strings("category_ids")),
            "segment_ids": .strings(data.strings("segment_ids")),
            "recurring": .bool(data.flag("recurring", true))
        ]
        if !data.text("campaign_id").isEmpty { body["campaign_id"] = .string(data.text("campaign_id")) }
        _ = try await env.api.change(.post, "\(base)/import-sources", body)
    }
}

struct SalesforceImportEditView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let base: String
    let source: WorkspaceDocument
    @State private var data: WorkspaceDocument

    init(base: String, source: WorkspaceDocument) {
        self.base = base
        self.source = source
        _data = State(initialValue: source)
    }

    var body: some View {
        WorkspaceEditor("Edit import", valid: !data.text("name").trimmedField.isEmpty, save: save) {
            Section {
                TextField("Name", text: $data.string("name"))
                LabeledContent(source.text("source_kind") == "campaign" ? "Campaign" : "List view", value: source.text("source_label"))
                Toggle("Enabled", isOn: $data.flag("enabled", default: true))
            }
            SalesforceDestinationFields(data: $data)
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }

    private func save() async throws {
        let campaign = data.text("campaign_id")
        _ = try await env.api.change(.patch, "\(base)/import-sources/\(source.recordID)", [
            "name": .string(data.text("name").trimmedField),
            "campaign_id": campaign.isEmpty ? .null : .string(campaign),
            "category_ids": .strings(data.strings("category_ids")),
            "segment_ids": .strings(data.strings("segment_ids")),
            "recurring": .bool(data.flag("recurring", true)),
            "enabled": .bool(data.flag("enabled", true))
        ])
    }
}

// MARK: - Activity

struct SalesforceActivityView: View {
    @Environment(AppEnvironment.self) private var env
    let base: String
    @State private var status: String
    @State private var action = WorkspaceAction()
    @State private var retryingAll = false

    init(base: String, initialStatus: String = "") {
        self.base = base
        _status = State(initialValue: initialStatus)
    }

    private var write: Bool { IntegrationAccess.canWrite(env.session) }

    private var query: WorkspaceQuery {
        var q: [String: String] = ["limit": "50"]
        if !status.isEmpty { q["status"] = status }
        return .init("\(base)/activity", query: q)
    }

    static let kinds: [String: String] = [
        "sent": "Email sent", "replied": "Reply", "opened": "Opened", "clicked": "Clicked",
        "bounced": "Bounced", "unsubscribed": "Unsubscribed", "meeting_booked": "Meeting booked"
    ]

    var body: some View {
        WorkspaceScreen("Activity log", query) {
            Section {
                Picker("Status", selection: $status) {
                    Text("All").tag("")
                    Text("Waiting").tag("pending")
                    Text("Synced").tag("synced")
                    Text("Skipped").tag("skipped")
                    Text("Failed").tag("failed")
                }
                if write {
                    Button("Retry all failed", systemImage: "arrow.clockwise") { retryingAll = true }
                        .buttonStyle(.borderless)
                }
            }
        } content: { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: status.isEmpty ? "Nothing has been sent to Salesforce yet." : "No events with this status.") { a in
                    row(a)
                }
            }
        }
        .confirmationDialog("Retry every failed and skipped event?", isPresented: $retryingAll, titleVisibility: .visible) {
            Button("Retry all") { retry(nil) }
            Button("Cancel", role: .cancel) {}
        }
        .workspaceAction(action)
    }

    @ViewBuilder private func row(_ a: WorkspaceDocument) -> some View {
        let retryable = ["failed", "skipped"].contains(a.text("status"))
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(Self.kinds[a.text("kind")] ?? a.text("kind").workspaceLabel).font(.body.weight(.medium))
                Spacer()
                Text(Self.statusName(a.text("status"))).font(.caption.weight(.medium)).foregroundStyle(Self.statusColor(a.text("status")))
            }
            Text(a.text("contact_email", "Unknown contact")).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Text(ConnectorText.date(a.text("occurred_at")))
                if a.int("attempts") > 1 { Text("· \(a.int("attempts")) attempts") }
                if a.text("status") == "pending", !a.text("next_attempt_at").isEmpty {
                    Text("· next \(ConnectorText.date(a.text("next_attempt_at")).lowercased())")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            if !a.text("detail").isEmpty {
                Text(a.text("detail")).font(.caption)
                    .foregroundStyle(a.text("status") == "failed" ? WTheme.negative : WTheme.inkSecondary)
                    .textSelection(.enabled)
            }
            if !a.text("record_id").isEmpty {
                Text("Record \(a.text("record_id"))").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(.vertical, 4)
        .swipeActions {
            if write && retryable {
                Button("Retry", systemImage: "arrow.clockwise") { retry([a.recordID]) }.tint(WTheme.accent)
            }
        }
        .contextMenu {
            if write && retryable {
                Button("Retry", systemImage: "arrow.clockwise") { retry([a.recordID]) }
            }
        }
    }

    private func retry(_ ids: [String]?) {
        action.run({
            let body: WorkspaceDocument = ids.map { ["ids": .strings($0)] } ?? [:]
            let n = try await env.api.change(.post, "\(base)/activity/retry", body).record.int("requeued")
            action.notice = n == 0 ? "Nothing to retry." : "Queued \(ConnectorText.plural(n, "event")) again."
        }, in: env.session.currentOrgID)
    }

    static func statusName(_ raw: String) -> String {
        switch raw {
        case "pending": "Waiting"
        case "synced": "Synced"
        case "skipped": "Skipped"
        case "failed": "Failed"
        default: raw.workspaceLabel
        }
    }

    static func statusColor(_ raw: String) -> Color {
        switch raw {
        case "synced": WTheme.positive
        case "failed": WTheme.negative
        case "skipped": WTheme.paused
        default: WTheme.accentDeep
        }
    }
}

/// A Salesforce Campaign's status, type and member count; a count the server did not send reads as unavailable, never as zero.
private struct SalesforceCampaignFacts: View {
    let campaign: WorkspaceDocument

    static func members(_ campaign: WorkspaceDocument) -> String {
        guard let count = Int(campaign.text("member_count")) else { return "Member count unavailable" }
        return count == 1 ? "1 member" : "\(count.formatted()) members"
    }

    static func summary(_ campaign: WorkspaceDocument) -> String {
        [campaign.text("status"), campaign.text("type"), members(campaign)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        LabeledContent("Status", value: campaign.text("status", "Not set"))
        LabeledContent("Type", value: campaign.text("type", "Not set"))
        LabeledContent("Members", value: Int(campaign.text("member_count")).map { $0.formatted() } ?? "Unavailable")
    }
}

/// Searches one connection's Salesforce Campaigns; rows show only once they answer the latest search.
private struct SalesforceCampaignPicker: View {
    @Environment(\.dismiss) private var dismiss
    let base: String
    let selectedID: String
    let pick: (WorkspaceDocument) -> Void
    @State private var search = ""
    @State private var term = ""

    init(base: String, selectedID: String, pick: @escaping (WorkspaceDocument) -> Void) {
        self.base = base
        self.selectedID = selectedID
        self.pick = pick
    }

    var body: some View {
        let query = WorkspaceQuery("\(base)/campaigns", query: term.isEmpty ? [:] : ["q": term])
        WorkspaceScreen("Salesforce campaign", query) { page, load in
            if search.trimmedField != term || load.loadedQuery != query {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(term.isEmpty && search.trimmedField.isEmpty ? "Loading…" : "Searching for “\(search.trimmedField)”…").foregroundStyle(.secondary)
                    }
                }
            } else {
                Section {
                    WorkspaceRows(page.rows, empty: term.isEmpty ? "No campaigns in this Salesforce org." : "No campaigns match “\(term)”.") { row in
                        Button {
                            pick(row)
                            dismiss()
                        } label: {
                            HStack {
                                WorkspaceRow(row.text("name", "Unnamed campaign"), SalesforceCampaignFacts.summary(row), symbol: "megaphone")
                                if row.recordID == selectedID {
                                    Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep).accessibilityLabel("Selected")
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text("Up to 50 campaigns, active ones first. Members is Salesforce's count of the campaign's Leads and Contacts.")
                }
            }
        }
        .searchable(text: $search, prompt: "Search Salesforce campaigns")
        .task(id: search) {
            let next = search.trimmedField
            if !next.isEmpty {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
            }
            term = next
        }
    }
}
