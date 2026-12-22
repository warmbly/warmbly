import SwiftUI

/// Apollo: list imports, enrichment runs and the API key the connection acts with.
struct ApolloConnectorView: View {
    @Environment(AppEnvironment.self) private var env
    let connection: WorkspaceDocument

    private var id: String { connection.recordID }
    private var base: String { "integrations/apollo/\(id)" }

    var body: some View {
        WorkspaceScreen(connection.text("label", "Apollo"), .init(base)) { page, _ in
            let o = page.root
            Section {
                let status = IntegrationStatus(o)
                Label(status.title, systemImage: status.symbol).foregroundStyle(status.color)
                if !o.text("health_detail").isEmpty {
                    Text(o.text("health_detail")).font(.footnote).foregroundStyle(.secondary)
                }
                if !o.text("account_name").isEmpty || !o.text("account_email").isEmpty {
                    LabeledContent("Acting as", value: o.firstText(["account_name", "account_email"]))
                }
                ConnectorStats(items: [
                    ("Imports", o.int("sources"), nil),
                    ("Contacts imported", o.int("total_imported"), WTheme.positive)
                ])
                LabeledContent("Last import", value: ConnectorText.date(o.text("last_run_at")))
            }
            Section {
                NavigationLink { ApolloImportsView(base: base) } label: {
                    WorkspaceRow("List imports", "Bring saved Apollo lists into Warmbly", symbol: "tray.and.arrow.down")
                }
                NavigationLink { ApolloEnrichmentsView(base: base) } label: {
                    WorkspaceRow("Enrichment", "Fill contacts from Apollo's people database", symbol: "sparkles")
                }
                NavigationLink { ApolloKeyView(base: base, overview: o) } label: {
                    WorkspaceRow("API key", "The key imports and enrichment use", symbol: "key")
                }
            }
        }
    }
}

// MARK: - Imports

struct ApolloImportsView: View {
    @Environment(AppEnvironment.self) private var env
    let base: String
    @State private var creating = false
    @State private var editing: ApolloEditing?
    @State private var deleting: WorkspaceDocument?
    @State private var action = WorkspaceAction()

    private var write: Bool { IntegrationAccess.canWrite(env.session) }
    private var operate: Bool { IntegrationAccess.canOperate(env.session) }

    var body: some View {
        WorkspaceScreen("List imports", .init("\(base)/import-sources")) { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "No imports yet. Import a saved Apollo list to bring its people in as contacts.") { s in
                    row(s)
                }
            } footer: {
                Text("Reading a list spends no Apollo credits. Imports that keep syncing check their list every hour.")
            }
        }
        .toolbar {
            if write && operate {
                ToolbarItem(placement: .primaryAction) {
                    Button("Import a list", systemImage: "plus") { creating = true }
                }
            }
        }
        .sheet(isPresented: $creating) { NavigationStack { ApolloImportCreateView(base: base) } }
        .sheet(item: $editing) { item in
            NavigationStack { ApolloImportEditView(base: base, source: item.source) }
        }
        .confirmationDialog(
            "Delete the import \"\(deleting?.text("name") ?? "")\"? Contacts it already brought in stay in Warmbly.",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { if let s = deleting { delete(s) } }
            Button("Cancel", role: .cancel) {}
        }
        .workspaceAction(action)
    }

    @ViewBuilder private func row(_ s: WorkspaceDocument) -> some View {
        let r = s.object("last_result")
        let running = s.text("status") == "running"
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(s.text("name", "Apollo list")).font(.body.weight(.medium))
                Spacer()
                if running { ProgressView().controlSize(.small) }
                Menu {
                    if operate {
                        Button("Run now", systemImage: "arrow.clockwise") { runNow(s) }.disabled(running || !s.flag("enabled"))
                    }
                    if write {
                        Button(s.flag("enabled") ? "Pause" : "Resume", systemImage: s.flag("enabled") ? "pause" : "play") { toggle(s) }
                        Button("Edit", systemImage: "pencil") { editing = ApolloEditing(source: s) }
                        Button("Delete", systemImage: "trash", role: .destructive) { deleting = s }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Actions for \(s.text("name", "import"))")
                .disabled(!write && !operate)
            }
            Text(tags(s)).font(.caption).foregroundStyle(.secondary)
            if !r.isEmpty {
                Text([
                    ConnectorText.plural(r.int("imported"), "new"),
                    ConnectorText.plural(r.int("updated"), "updated"),
                    r["already_seen"] == nil ? "" : "\(r.int("already_seen").formatted()) already imported",
                    ConnectorText.plural(r.int("skipped"), "skipped"),
                    r.int("no_email") > 0 ? ConnectorText.plural(r.int("no_email"), "without email") : "",
                    s.flag("verified_only") && r.int("unverified") > 0 ? ConnectorText.plural(r.int("unverified"), "unverified") : "",
                    r.int("suppressed") > 0 ? ConnectorText.plural(r.int("suppressed"), "suppressed") : "",
                    r.int("failed") > 0 ? ConnectorText.plural(r.int("failed"), "failed") : ""
                ].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if r.flag("truncated") {
                    Text("This run stopped at its page limit; the next run picks up where it left off.").font(.caption).foregroundStyle(WTheme.warning)
                }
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

    private func tags(_ s: WorkspaceDocument) -> String {
        var out = ["From \(s.text("list_name", "an Apollo list"))"]
        if s.flag("verified_only") { out.append("Verified only") }
        if !s.flag("enabled") { out.append("Paused") } else if s.flag("recurring") { out.append("Syncs every hour") }
        if s.text("status") == "error" { out.append("Error") }
        return out.joined(separator: " · ")
    }

    private func runNow(_ s: WorkspaceDocument) {
        action.run({
            _ = try await env.api.change(.post, "\(base)/import-sources/\(s.recordID)/run")
            action.notice = "The import is running. New contacts appear as it goes."
        }, in: env.session.currentOrgID)
    }

    private func toggle(_ s: WorkspaceDocument) {
        action.run({
            _ = try await env.api.change(.patch, "\(base)/import-sources/\(s.recordID)", ["enabled": .bool(!s.flag("enabled"))])
        }, in: env.session.currentOrgID)
    }

    private func delete(_ s: WorkspaceDocument) {
        action.run({
            _ = try await env.api.change(.delete, "\(base)/import-sources/\(s.recordID)")
        }, in: env.session.currentOrgID)
    }
}

private struct ApolloEditing: Identifiable {
    let source: WorkspaceDocument
    var id: String { source.recordID }
}

/// Where an import's contacts land; shared by create and edit.
private struct ApolloDestinationFields: View {
    @Binding var data: WorkspaceDocument
    var body: some View {
        Section {
            WorkspaceSelection(title: "Add to a campaign", source: .campaigns, selected: $data.singleID("campaign_id"))
            WorkspaceSelection(title: "Segments", source: .segments, multiple: true, selected: $data.strings("segment_ids"))
            WorkspaceSelection(title: "Labels", source: .labels, multiple: true, selected: $data.strings("category_ids"))
        } header: {
            Text("Where contacts land")
        } footer: {
            Text("With no campaign, people only become contacts.")
        }
        Section {
            Toggle("Verified addresses only", isOn: $data.flag("verified_only", default: true))
            Toggle("Keep in sync", isOn: $data.flag("recurring", default: true))
        } footer: {
            Text("Verified only leaves out people whose Apollo email status is not verified; guessed addresses bounce more. Keeping in sync checks the list every hour for new people.")
        }
    }
}

struct ApolloImportCreateView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let base: String
    @State private var lists: [WorkspaceDocument] = []
    @State private var listsIssue: String?
    @State private var loadingLists = true
    @State private var data: WorkspaceDocument = ["verified_only": .bool(true), "recurring": .bool(true)]
    @State private var preview: WorkspaceDocument?
    @State private var previewKey = ""
    @State private var previewing = false
    @State private var previewIssue: String?

    private var listID: String { data.text("list_id") }
    private var listName: String { lists.first { $0.recordID == listID }?.text("name", "Untitled list") ?? "" }
    private var selectionKey: String { listID + "|" + String(data.flag("verified_only", true)) }

    var body: some View {
        WorkspaceEditor("Import an Apollo list", submit: "Create import", valid: !listID.isEmpty, save: save) {
            Section {
                if loadingLists {
                    ProgressView()
                } else if let listsIssue {
                    Label(listsIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await loadLists() } }
                } else if lists.isEmpty {
                    Text("No saved lists of people in Apollo.").foregroundStyle(.secondary)
                } else {
                    Picker("Apollo list", selection: $data.string("list_id")) {
                        Text("Choose").tag("")
                        ForEach(lists, id: \.recordID) { l in
                            Text("\(l.text("name", "Untitled list")) (\(l.int("count").formatted()))").tag(l.recordID)
                        }
                    }
                }
            } footer: {
                Text("Saved lists of people from your Apollo account. Reading a list spends no Apollo credits.")
            }
            if !listID.isEmpty {
                previewSection
                Section("Name") {
                    TextField(listName, text: $data.string("name"))
                }
            }
            ApolloDestinationFields(data: $data)
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .task { await loadLists() }
        .onChange(of: selectionKey) { preview = nil; previewIssue = nil }
    }

    @ViewBuilder private var previewSection: some View {
        Section {
            if let preview, previewKey == selectionKey {
                let sample = preview.rows("sample")
                LabeledContent("People in list", value: preview.int("total").formatted())
                if sample.isEmpty {
                    Text("This list is empty.").foregroundStyle(.secondary)
                }
                ForEach(Array(sample.enumerated()), id: \.offset) { _, r in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(r.text("name", r.text("email", "Unnamed person"))).font(.subheadline.weight(.medium))
                            if r.flag("already_in_warmbly") {
                                Text("In Warmbly").font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(WTheme.accentSoft, in: Capsule())
                            } else if !r.flag("will_import") {
                                Text("Not imported").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Text([r.text("email", "No email"), Self.emailStatus(r.text("email_status"))].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        let work = [r.text("title"), r.text("company")].filter { !$0.isEmpty }.joined(separator: ", ")
                        if !work.isEmpty { Text(work).font(.caption).foregroundStyle(.secondary) }
                    }
                    .opacity(r.flag("will_import") ? 1 : 0.5)
                    .accessibilityElement(children: .combine)
                    .accessibilityHint(r.flag("will_import") ? "" : "Not imported")
                }
            } else if previewing {
                ProgressView()
            } else {
                if let previewIssue { Text(previewIssue).font(.footnote).foregroundStyle(WTheme.negative) }
                Button("Preview the list", systemImage: "eye") { Task { await loadPreview() } }
                    .disabled(!IntegrationAccess.canOperate(env.session))
            }
        } header: {
            Text("Preview")
        } footer: {
            Text("Faded people have no address, an unverified one, or are on your suppression list. They are not imported.")
        }
    }

    static func emailStatus(_ raw: String) -> String {
        switch raw {
        case "verified": "Verified"
        case "guessed": "Guessed"
        case "unavailable": "Unavailable"
        case "bounced": "Bounced"
        case "pending_manual_fulfillment": "Pending"
        case "extrapolated": "Extrapolated"
        case "likely_to_engage": "Likely to engage"
        default: raw.workspaceLabel
        }
    }

    private func loadLists() async {
        loadingLists = true
        listsIssue = nil
        defer { loadingLists = false }
        do {
            let answer: WorkspaceValue = try await env.api.get("\(base)/lists")
            lists = answer.record.rows("data")
        } catch is CancellationError {
        } catch {
            listsIssue = error.localizedDescription
        }
    }

    private func loadPreview() async {
        let key = selectionKey
        previewing = true
        previewIssue = nil
        defer { previewing = false }
        do {
            let answer = try await env.api.change(.post, "\(base)/import/preview", [
                "list_id": .string(listID), "verified_only": .bool(data.flag("verified_only", true))
            ])
            guard key == selectionKey else { return }
            preview = answer.record
            previewKey = key
        } catch {
            if key == selectionKey { previewIssue = error.localizedDescription }
        }
    }

    private func save() async throws {
        var body: WorkspaceDocument = [
            "list_id": .string(listID),
            "list_name": .string(listName),
            "name": .string(data.text("name").trimmedField.isEmpty ? listName : data.text("name").trimmedField),
            "category_ids": .strings(data.strings("category_ids")),
            "segment_ids": .strings(data.strings("segment_ids")),
            "verified_only": .bool(data.flag("verified_only", true)),
            "recurring": .bool(data.flag("recurring", true))
        ]
        if !data.text("campaign_id").isEmpty { body["campaign_id"] = .string(data.text("campaign_id")) }
        _ = try await env.api.change(.post, "\(base)/import-sources", body)
    }
}

struct ApolloImportEditView: View {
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
                LabeledContent("Apollo list", value: source.text("list_name"))
                Toggle("Enabled", isOn: $data.flag("enabled", default: true))
            }
            ApolloDestinationFields(data: $data)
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
            "verified_only": .bool(data.flag("verified_only", true)),
            "recurring": .bool(data.flag("recurring", true)),
            "enabled": .bool(data.flag("enabled", true))
        ])
    }
}

// MARK: - Enrichment

struct ApolloEnrichmentsView: View {
    @Environment(AppEnvironment.self) private var env
    let base: String
    @State private var starting = false

    private var canStart: Bool { ApolloEnrichStartView.allowed(env.session) }
    private var query: WorkspaceQuery { .init("\(base)/enrichments") }

    var body: some View {
        WorkspaceScreen("Enrichment", query) {
            Section {
                Text("Apollo matches each contact by address and name, and Warmbly fills in title, seniority, company, LinkedIn, location, website and industry. Addresses are never changed.")
                    .font(.footnote).foregroundStyle(.secondary)
                if canStart {
                    Button("Enrich contacts", systemImage: "sparkles") { starting = true }
                }
            } footer: {
                Text("Apollo charges one credit for each person it finds, and nothing for the ones it does not. Up to 5,000 contacts per run.")
            }
        } content: { page, load in
            let active = page.rows.contains { ["queued", "running"].contains($0.text("status")) }
            // Runs have no realtime progress event, so an active one is polled while this list is open.
            PlacementAutoRefresh(active: active, load: load, query: query, interval: .seconds(5))
            Section("Recent runs") {
                WorkspaceRows(page.rows, empty: "No enrichment runs yet.") { run in runRow(run) }
            }
        }
        .sheet(isPresented: $starting) { NavigationStack { ApolloEnrichStartView(base: base) } }
    }

    @ViewBuilder private func runRow(_ r: WorkspaceDocument) -> some View {
        let total = r.int("total"), processed = r.int("processed")
        let active = ["queued", "running"].contains(r.text("status"))
        let complete = max(0, processed - r.int("enriched") - r.int("not_found") - r.int("failed"))
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(ConnectorText.plural(total, "contact")).font(.body.weight(.medium))
                Spacer()
                Text(Self.status(r.text("status"))).font(.caption.weight(.medium))
                    .foregroundStyle(r.text("status") == "error" ? WTheme.negative : r.text("status") == "done" ? WTheme.positive : WTheme.accentDeep)
            }
            Text("\(r.flag("overwrite") ? "Replace with Apollo data" : "Fill empty fields") · started \(ConnectorText.date(r.text("created_at")).lowercased())")
                .font(.caption).foregroundStyle(.secondary)
            if active && total > 0 {
                ProgressView(value: Double(processed), total: Double(total))
            }
            Text([
                "\(processed.formatted()) processed",
                "\(r.int("enriched").formatted()) enriched",
                "\(complete.formatted()) already complete",
                "\(r.int("not_found").formatted()) not found",
                r.int("failed") > 0 ? "\(r.int("failed").formatted()) failed" : "",
                ConnectorText.plural(r.int("credits_consumed"), "credit") + " used"
            ].filter { !$0.isEmpty }.joined(separator: " · "))
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if !r.text("last_error").isEmpty {
                Label(r.text("last_error"), systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(WTheme.negative)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    static func status(_ raw: String) -> String {
        switch raw {
        case "queued": "Queued"
        case "running": "Running"
        case "error": "Stopped"
        default: "Done"
        }
    }
}

/// One Apollo enrichment run over chosen contacts or a search's matches (`contacts:` or `matching:`).
struct ApolloEnrichStartView: View {
    /// `apollo.EnrichCap`: the most contacts one run takes; the server refuses more.
    static let cap = 5000

    private enum Scope: Hashable { case chosen, matching }
    private struct CountRequest: Equatable { let filters: WorkspaceDocument; let attempt: Int }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let base: String
    @State private var scope: Scope
    @State private var contacts: [String]
    @State private var filters: WorkspaceDocument
    @State private var overwrite = false
    /// The count and the filters it was taken for, so a stale count never reaches the confirmation.
    @State private var total: Int?
    @State private var countedFor: WorkspaceDocument?
    @State private var countIssue: String?
    /// Bumped by Try again, so the same filters are counted afresh.
    @State private var countAttempt = 0
    /// The key and bytes of the last start, shared with the contacts list's Apollo action for this connection.
    @State private var charge: ConnectorCharge

    init(base: String, contacts: [String] = [], matching: WorkspaceDocument? = nil) {
        self.base = base
        _scope = State(initialValue: matching == nil ? .chosen : .matching)
        _contacts = State(initialValue: contacts)
        _filters = State(initialValue: matching ?? [:])
        _charge = State(initialValue: ConnectorCharge.at("\(base)/enrichments"))
    }

    /// Starting spends Apollo credits and writes contacts, so it takes both action gates.
    @MainActor static func allowed(_ session: SessionStore) -> Bool {
        IntegrationAccess.canOperate(session) && session.canAct(.useIntegrations) && session.canAct(.manageContacts)
    }

    private var path: String { "\(base)/enrichments" }
    private var canSearch: Bool { env.session.can(.viewContacts) }

    /// The exact request a confirmation covers.
    private var request: WorkspaceDocument {
        var body: WorkspaceDocument = ["overwrite": .bool(overwrite)]
        switch scope {
        case .chosen:
            body["contacts"] = .strings(contacts)
        case .matching:
            body["all"] = .bool(true)
            body["contacts"] = .array([])
            body["filters"] = .object(cleanFilters)
        }
        return body
    }

    /// The tap the Start button stands for: exactly this request, for this member and workspace, against the kept attempt as drawn.
    private var dispatch: KeptAttempt.Dispatch? {
        guard let bytes = try? ConnectorCharge.encode(request) else { return nil }
        return charge.dispatch(path, body: bytes, owner: env.session.workspaceOwner)
    }

    private var cleanFilters: WorkspaceDocument {
        filters.filter { _, value in
            switch value {
            case .null: false
            case .string(let s): !s.trimmedField.isEmpty
            case .array(let items): !items.isEmpty
            default: true
            }
        }
    }

    private var count: Int? {
        switch scope {
        case .chosen: contacts.count
        case .matching: countedFor == cleanFilters ? total : nil
        }
    }

    /// A fresh start needs a count read for the shown filters; asking how an earlier start ended needs none.
    private func valid(_ tap: KeptAttempt.Dispatch?) -> Bool {
        guard Self.allowed(env.session), let tap else { return false }
        return tap.replays || ((count ?? 0) >= 1 && (count ?? 0) <= Self.cap)
    }

    private func confirmation(_ dispatch: KeptAttempt.Dispatch?) -> String {
        let n = count.map { ConnectorText.plural($0, "contact") }
        let what = scope == .matching ? (n.map { "\($0), every contact matching this search" } ?? "every contact matching this search") : (n ?? "")
        if dispatch?.replays == true {
            return "Ask how the earlier start of \(what) ended? It is the same request under its original key, so while the server still remembers it, it answers with that run."
        }
        return (dispatch?.startsOver == true ? "An earlier start may already have queued a run and used credits. Check Recent runs first: this starts a separate run. " : "")
            + "Enrich \(what)? Apollo charges one credit for each person it finds. "
            + (overwrite ? "Fields that already have a value are replaced." : "Only empty fields are filled in.")
    }

    var body: some View {
        let tap = dispatch
        WorkspaceEditor("Enrich contacts", submit: "Start", valid: valid(tap), confirmation: confirmation(tap), save: { try await save(tap) }) {
            if let notice = charge.notice(for: env.session.workspaceOwner) {
                Section {
                    Label(notice, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning)
                } footer: {
                    Text("Recent runs on the Apollo enrichment page show whether it started.")
                }
            }
            if canSearch {
                Section {
                    Picker("Contacts", selection: $scope) {
                        Text("Choose contacts").tag(Scope.chosen)
                        Text("All matching").tag(Scope.matching)
                    }
                    .pickerStyle(.segmented)
                }
            }
            switch scope {
            case .chosen:
                Section {
                    WorkspaceSelection(title: "Contacts", source: .contacts, multiple: true, selected: $contacts)
                } footer: {
                    Text(contacts.count > Self.cap
                         ? "\(ConnectorText.plural(contacts.count, "contact")) chosen. One run takes up to 5,000."
                         : "Choose up to 5,000 contacts.")
                }
            case .matching:
                matchingFilters
                Section {
                    LabeledContent("Matching contacts") {
                        if let count { Text(count.formatted()).monospacedDigit() } else if countIssue == nil { ProgressView() }
                    }
                    if let countIssue {
                        Label(countIssue, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.negative)
                        Button("Try again", systemImage: "arrow.clockwise") { countAttempt += 1 }
                    }
                } footer: {
                    if let count, count > Self.cap {
                        Text("One run takes up to 5,000 contacts. Narrow the search to start.")
                    } else if count == 0 {
                        Text("No contacts match this search.")
                    } else {
                        Text("The run covers every contact matching this search when it starts.")
                    }
                }
            }
            Section {
                Picker("Fields", selection: $overwrite) {
                    Text("Fill empty fields").tag(false)
                    Text("Replace with Apollo data").tag(true)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } footer: {
                Text(overwrite ? "Apollo's values replace what is saved. Addresses are never changed." : "Only empty fields are filled.")
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .task(id: scope == .matching ? CountRequest(filters: cleanFilters, attempt: countAttempt) : nil) { await countMatching() }
        // Ids and counts belong to the workspace and member they were chosen by.
        .onChange(of: env.session.currentOrgID) { dismiss() }
        .onChange(of: env.session.user?.id) { dismiss() }
    }

    @ViewBuilder private var matchingFilters: some View {
        Section("Search") {
            TextField("Name, email or company", text: $filters.string("query"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            WorkspaceSelection(title: "Categories", source: .labels, multiple: true, selected: $filters.strings("category_ids"))
            WorkspaceSelection(title: "Segments", source: .segments, multiple: true, selected: $filters.strings("segment_ids"))
            if env.session.can(.viewCampaigns) {
                WorkspaceSelection(title: "In campaigns", source: .campaigns, multiple: true, selected: $filters.strings("campaign_ids"))
            }
            Picker("Subscription", selection: Binding<String>(
                get: { if case .bool(let on) = filters["subscribed"] ?? .null { return on ? "yes" : "no" }; return "" },
                set: { filters["subscribed"] = $0.isEmpty ? nil : .bool($0 == "yes") }
            )) {
                Text("Any").tag("")
                Text("Subscribed").tag("yes")
                Text("Unsubscribed").tag("no")
            }
            Picker("Verification", selection: $filters.string("verification_status")) {
                Text("Any").tag("")
                ForEach(["valid", "risky", "invalid", "unknown"], id: \.self) { Text($0.workspaceLabel).tag($0) }
            }
        }
    }

    /// The first page of the same search carries its total; one row is enough to read it.
    private func countMatching() async {
        guard scope == .matching else { return }
        let asked = cleanFilters
        // A new count drops the last one, so a failed read never leaves an older total in force.
        total = nil
        countedFor = nil
        countIssue = nil
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        do {
            let page = try await WorkspaceQuery("contacts/search", query: ["limit": "1"], search: asked).fetch(env.api)
            guard !Task.isCancelled, asked == cleanFilters else { return }
            // A missing total is not zero matches; the run never starts on a count it could not read.
            guard let read = Int(page.root.object("pagination").text("total")) else {
                countIssue = "Couldn't count the matching contacts."
                return
            }
            total = read
            countedFor = asked
        } catch {
            guard !Task.isCancelled else { return }
            countIssue = error.localizedDescription
        }
    }

    /// Sends exactly the confirmed request; a fresh-sign-in rerun resends only the bytes prepared under its key.
    private func save(_ tap: KeptAttempt.Dispatch?) async throws {
        guard let tap else { throw WorkspaceIssue("Warmbly couldn't prepare this request, so nothing was sent.") }
        let session = env.session
        let refused = WorkspaceIssue("Your role no longer allows starting enrichment, so nothing was sent.")
        guard Self.allowed(session) else { throw refused }
        let connectionID = base.split(separator: "/").last.map(String.init) ?? "", owner = WorkspaceContext.owner
        // The same run check as the contacts list: a real run for this connection, workspace and member.
        _ = try await charge.send(env.api, tap, accept: { ConnectorAnswer.apolloRun($0, connectionID: connectionID, owner: owner) != nil }) {
            guard Self.allowed(session) else { throw refused }
        }
    }
}

// MARK: - Key

struct ApolloKeyView: View {
    @Environment(AppEnvironment.self) private var env
    let base: String
    let overview: WorkspaceDocument
    @State private var key = ""
    @State private var action = WorkspaceAction()

    var body: some View {
        Form {
            Section {
                let name = overview.text("account_name"), email = overview.text("account_email")
                if name.isEmpty && email.isEmpty {
                    Text("A key is saved for this connection.")
                } else {
                    LabeledContent("Acting as", value: name.isEmpty ? email : (email.isEmpty ? name : "\(name) (\(email))"))
                }
            } footer: {
                Text("Warmbly calls Apollo with your own key, so imports and enrichment use your Apollo plan and credits. The key is encrypted and never shown again.")
            }
            if IntegrationAccess.canWrite(env.session) {
                Section {
                    SecureField("New Apollo API key", text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .font(.body.monospaced())
                    Button("Check and save", systemImage: "checkmark.shield") { replace() }
                        .disabled(key.trimmedField.isEmpty || action.busy)
                } header: {
                    Text("Replace the key")
                } footer: {
                    Text("Create keys in Apollo under Settings, Integrations, API. A master key works; a restricted key needs lists, contact search and people enrichment.")
                }
            }
        }
        .navigationTitle("API key")
        .navigationBarTitleDisplayMode(.inline)
        .workspaceAction(action)
        .onChange(of: env.session.currentOrgID) { key = "" }
    }

    private func replace() {
        let value = key.trimmedField
        action.run({
            _ = try await env.api.change(.put, "\(base)/key", ["api_key": .string(value)])
            key = ""
            action.notice = "Apollo API key replaced."
        }, in: env.session.currentOrgID)
    }
}
