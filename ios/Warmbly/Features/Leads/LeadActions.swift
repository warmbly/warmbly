import SwiftUI

// MARK: - Batch actions

struct LeadActions: View {
    @Environment(AppEnvironment.self) private var env
    let config: WorkspaceDocument
    let selection: WorkspaceDocument
    /// The businesses the selection covers as last read; 0 with All matching means the count isn't loaded.
    let count: Int
    let changed: () -> Void
    /// Called once the selected businesses are deleted, so the caller drops what pointed at them.
    var deleted: (() -> Void)? = nil
    @State private var response: WorkspaceDocument?
    @State private var resultTitle = ""
    @State private var isDeleted = false
    @State private var action = WorkspaceAction()
    @State private var confirmDelete = false
    @State private var statusChoice: LeadStatus?

    private var all: Bool { selection.flag("all") }
    /// A count a metered action can be confirmed against.
    private var knownCount: Int? { all && count == 0 ? nil : count }
    private var tooMany: Bool { !all && selection.strings("lead_ids").count > LeadPick.cap }

    private var scope: String {
        if all {
            guard count > 0 else { return "every business matching these filters (up to 5,000 by score)" }
            return count >= LeadPick.cap ? "the first 5,000 matching businesses by score" : "all \(count.formatted()) matching businesses"
        }
        return count == 1 ? "one business" : "\(count.formatted()) businesses"
    }

    private var canAct: Bool { env.session.canAct(.manageContacts) }

    var body: some View {
        List {
            if let response {
                Section(resultTitle) { LeadOutcome(title: resultTitle, record: response) }
            }
            if !isDeleted {
                if tooMany {
                    Label("Select at most 5,000 businesses at a time. Clear some and try again.", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
                if canAct {
                    Section("Status") {
                        ForEach(LeadStatus.allCases) { s in
                            Button { statusChoice = s } label: { Label("Mark \(s.label.lowercased())", systemImage: s.symbol) }
                        }
                    }
                }
                Section {
                    if canAct {
                        NavigationLink("Tags and notes") {
                            LeadBatchEditor(title: "Update businesses", path: "leads", selection: selection, fields: [
                                .init("add_tags", "Add tags", .strings), .init("remove_tags", "Remove tags", .strings), .init("notes", "Replace notes", .long)
                            ], confirmation: "Update \(scope)?") { show("Updated", $0) }
                        }
                        NavigationLink {
                            LeadEnrichSheet(config: config, selection: selection, count: knownCount)
                        } label: { Label("Enrich", systemImage: "doc.text.magnifyingglass") }
                        NavigationLink {
                            LeadAddContacts(selection: selection, scope: scope) { show("Added to contacts", $0) }
                        } label: { Label("Add to contacts", systemImage: "person.crop.circle.badge.plus") }
                    }
                    NavigationLink {
                        LeadExport(config: config, selection: selection, scope: scope, count: knownCount)
                    } label: { Label("Export", systemImage: "square.and.arrow.up") }
                } header: { Text("Selected · \(scope)") } footer: {
                    if all {
                        Text("Actions on All matching cover what matches these filters when they run, capped at the 5,000 with the best score.")
                    }
                }
                if canAct {
                    Section {
                        Button("Delete businesses", systemImage: "trash", role: .destructive) { confirmDelete = true }
                    } footer: { Text("Deleting removes them from the lead finder. Contacts already made from them stay.") }
                }
            }
        }
        .navigationTitle("Lead actions")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Mark \(scope) as \(statusChoice?.label.lowercased() ?? "")?",
                            isPresented: Binding(get: { statusChoice != nil }, set: { if !$0 { statusChoice = nil } }), titleVisibility: .visible) {
            Button("Mark \(statusChoice?.label.lowercased() ?? "")") {
                guard let s = statusChoice else { return }
                let body = selection.merging(["status": .string(s.rawValue)]) { $1 }
                action.run({
                    let value = try await LeadFinderError.translate { try await env.api.change(.patch, "leads", body) }
                    show("Updated", value.record)
                }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if statusChoice == .dismissed { Text("Dismissed businesses are hidden from the list until you show them under Filters.") }
        }
        .confirmationDialog("Permanently delete \(scope) from the lead finder?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                action.run({
                    let value = try await LeadFinderError.translate { try await env.api.change(.delete, "leads", selection) }
                    isDeleted = true
                    show("Deleted", value.record)
                    deleted?()
                }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This can't be undone. Contacts already made from them stay.") }
        .workspaceAction(action)
    }

    private func show(_ title: String, _ result: WorkspaceDocument) {
        resultTitle = title
        response = result
        changed()
    }
}

/// What a batch action reports, in words.
private struct LeadOutcome: View {
    let title: String
    let record: WorkspaceDocument

    var body: some View {
        if record["updated"] != nil, record["imported"] == nil { LabeledContent("Updated", value: record.int("updated").formatted()) }
        if record["deleted"] != nil { LabeledContent("Deleted", value: record.int("deleted").formatted()) }
        if record["imported"] != nil {
            LabeledContent("Selected", value: record.int("selected").formatted())
            LabeledContent("New contacts", value: record.int("imported").formatted())
            LabeledContent("Updated contacts", value: record.int("updated").formatted())
            if record.int("people") > 0 { LabeledContent("From people", value: record.int("people").formatted()) }
            ForEach([("skipped", "Skipped"), ("no_email", "No address"), ("unverified", "Left out, not verified"),
                     ("guessed", "Left out, address guessed"), ("suppressed", "On your suppression list"), ("failed", "Failed")], id: \.0) { key, label in
                if record.int(key) > 0 { LabeledContent(label, value: record.int(key).formatted()) }
            }
            let errors = record.rows("errors")
            if !errors.isEmpty {
                DisclosureGroup("\(errors.count) row error\(errors.count == 1 ? "" : "s")") {
                    ForEach(Array(errors.prefix(50).enumerated()), id: \.offset) { _, e in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.text("email").isEmpty ? "Row \(e.int("line"))" : e.text("email")).font(.subheadline)
                            Text(e.text("reason")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if errors.count > 50 { Text("And \(errors.count - 50) more.").font(.footnote).foregroundStyle(.secondary) }
                }
            }
        }
    }
}

private struct LeadBatchEditor: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let path: String
    let selection: WorkspaceDocument
    let fields: [WorkspaceField]
    let confirmation: String
    let saved: (WorkspaceDocument) -> Void
    @State private var data: WorkspaceDocument = [:]

    private var payload: WorkspaceDocument {
        var out: WorkspaceDocument = [:]
        for key in ["add_tags", "remove_tags"] where !data.strings(key).isEmpty { out[key] = .strings(data.strings(key)) }
        // Notes go only once the box was touched, so an untouched box doesn't clear everyone's notes.
        if let notes = data["notes"] { out["notes"] = notes }
        return out
    }

    var body: some View {
        WorkspaceEditor(title, submit: "Apply", valid: !payload.isEmpty, confirmation: confirmation) {
            let body = selection.merging(payload) { original, _ in original }
            saved(try await LeadFinderError.translate { try await env.api.change(.patch, path, body) }.record)
        } content: {
            WorkspaceFields(data: $data, fields: fields)
        }
    }
}

// MARK: - Enrich

/// Starts an enrichment run with its options and price reviewed, then follows it live.
struct LeadEnrichSheet: View {
    @Environment(AppEnvironment.self) private var env
    let config: WorkspaceDocument
    let selection: WorkspaceDocument
    /// How many businesses it covers as last read; nil when that isn't known.
    let count: Int?
    @State private var verify = true
    @State private var people = true
    @State private var webSearch: Bool
    @State private var attempt = LeadAttempt()
    @State private var action = WorkspaceAction()
    @State private var asked: LeadAsk?
    @State private var run: WorkspaceDocument?
    @State private var showRuns = false

    init(config: WorkspaceDocument, selection: WorkspaceDocument, count: Int?) {
        self.config = config
        self.selection = selection
        self.count = count
        // The server searches the web unless told not to; only a known-free search starts on.
        _webSearch = State(initialValue: LeadConfig(config).webSearchPrice == .free)
    }

    private var finder: LeadConfig { LeadConfig(config) }
    private var useWebSearch: Bool { finder.webSearchAvailable && webSearch }
    private var request: WorkspaceDocument {
        selection.merging(["verify": .bool(verify), "people": .bool(people), "web_search": .bool(useWebSearch)]) { $1 }
    }
    private var plan: LeadConfig.EnrichPlan { finder.enrichPlan(count: count ?? 0, people: people, webSearch: useWebSearch) }
    private var subject: String {
        guard let count, count > 0 else { return "these businesses" }
        return count == 1 ? "this business" : "\(count.formatted()) businesses"
    }

    /// Why it can't start from here, if it can't.
    private var blocked: String? {
        if !env.session.canAct(.manageContacts) { return "Your role doesn't let you enrich businesses." }
        guard let count, count > 0 else {
            return "The number of matching businesses isn't loaded, so the price can't be shown. Go back to the list, let it load, and try again."
        }
        if !selection.flag("all"), selection.strings("lead_ids").count > LeadPick.cap { return "Select at most 5,000 businesses at a time." }
        return plan.blocked
    }

    /// Everything the confirmation stands for: the exact request, the count and every price it may charge.
    private var signature: String? {
        guard let bytes = try? LeadAttempt.encode(request) else { return nil }
        return String(decoding: bytes, as: UTF8.self) + "|\(count ?? -1)|" + plan.signature
    }

    var body: some View {
        Form {
            if let run {
                LeadRunSummary(run: run)
                NavigationLink("Follow progress") { LeadRunView(id: run.recordID, initial: run) }
            } else {
                LeadAttemptNotice(attempt: $attempt, charged: plan.paid, inspectTitle: "Check enrichment activity") { showRuns = true }
                Section {
                    Toggle("Verify addresses", isOn: $verify)
                    Toggle("Find people", isOn: $people)
                    if finder.webSearchAvailable {
                        Toggle(isOn: $webSearch) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Search the web when a site is missing or blocked")
                                Text(finder.webSearchPrice.label("a search")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: { Text("Options") } footer: {
                    Text("Reads each business's website for addresses, phone numbers and socials\(people ? ", and the people it names" : "").")
                }
                Section("Price") {
                    if !plan.lines.isEmpty { Text(plan.text).font(.footnote) }
                    if plan.paid { LeadBalanceRow() }
                }
                Section {
                    Button { ask() } label: {
                        Label("Enrich \(subject)", systemImage: "doc.text.magnifyingglass").frame(maxWidth: .infinity)
                    }
                    .disabled(blocked != nil)
                    if let blocked { Text(blocked).font(.footnote).foregroundStyle(.secondary) }
                }
            }
        }
        .navigationTitle("Enrich")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(asked?.message ?? "", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                            titleVisibility: .visible, presenting: asked) { ask in
            Button("Start enrichment") { start(ask) }
            Button("Cancel", role: .cancel) {}
        }
        .navigationDestination(isPresented: $showRuns) { LeadRunsView() }
        .workspaceAction(action)
    }

    private func ask() {
        guard blocked == nil, let signature else { return }
        if attempt.needsConsent("leads/enrich", request, owner: env.session.workspaceOwner) {
            action.error = LeadAttempt.consentMessage
            return
        }
        asked = LeadAsk(owner: env.session.workspaceOwner, signature: signature, message: "Enrich \(subject)? \(plan.text)")
    }

    private func start(_ ask: LeadAsk) {
        // A changed option, count, price, role or member never inherits the confirmation.
        guard ask.owner == env.session.workspaceOwner, ask.signature == signature, blocked == nil, let count else {
            action.error = LeadAsk.changed
            return
        }
        let body = request
        let reviewed = plan
        let options = (people: people, webSearch: useWebSearch)
        action.run({
            let fresh = try await LeadRecheck.config(env.api)
            guard fresh.enrichPlan(count: count, people: options.people, webSearch: options.webSearch).signature == reviewed.signature else {
                throw WorkspaceIssue("The price of enrichment changed since you reviewed it, so nothing ran. Review it again.")
            }
            try await LeadRecheck.sameCount(env.api, selection, reviewed: count)
            let prepared = try attempt.prepare("leads/enrich", body, owner: env.session.workspaceOwner)
            let value: WorkspaceValue
            do {
                value = try await env.api.leadSend(prepared)
            } catch {
                throw attempt.failed(error, charged: reviewed.paid)
            }
            attempt.succeeded()
            run = value.record
        }, in: env.session.currentOrgID)
    }
}

// MARK: - Add to contacts

private struct LeadAddContacts: View {
    @Environment(AppEnvironment.self) private var env
    let selection: WorkspaceDocument
    let scope: String
    let saved: (WorkspaceDocument) -> Void
    @State private var data: WorkspaceDocument = [
        "who": .string("business"), "verified_only": .bool(true), "include_guessed": .bool(false),
        "keep_existing": .bool(true), "skip_active_in_other_campaigns": .bool(true)
    ]

    private var campaigns: [String] { data.strings("campaign_ids") }

    private var confirmation: String {
        var text = "Add contacts from \(scope)?"
        if !campaigns.isEmpty {
            text += " They join \(campaigns.count == 1 ? "the chosen campaign" : "\(campaigns.count) campaigns"); an active campaign starts emailing them on its schedule."
        }
        return text
    }

    var body: some View {
        WorkspaceEditor("Add to contacts", submit: "Add", confirmation: confirmation) {
            var body = selection
            for (key, value) in data { body[key] = value }
            saved(try await LeadFinderError.translate { try await env.api.change(.post, "leads/contacts", body) }.record)
        } content: {
            Section {
                Picker("Add", selection: $data.string("who")) {
                    Text("Each business's address").tag("business")
                    Text("The people found").tag("people")
                    Text("Both").tag("both")
                }
                Toggle("Only verified addresses", isOn: $data.flag("verified_only"))
                if data.text("who") != "business" {
                    Toggle("Include worked-out addresses nothing confirmed", isOn: $data.flag("include_guessed"))
                }
                Toggle("Keep existing contacts as they are", isOn: $data.flag("keep_existing"))
            } footer: {
                Text("A contact already in the workspace is updated rather than added twice. Addresses on your suppression list are never added.")
            }
            Section("Organize") {
                WorkspaceFields(data: $data, fields: [.init("category_ids", "Labels", .many(.labels)), .init("segment_ids", "Segments", .many(.segments))])
            }
            if env.session.canAct(.manageCampaigns) {
                Section {
                    WorkspaceFields(data: $data, fields: [.init("campaign_ids", "Enroll in campaigns", .many(.campaigns))])
                    if !campaigns.isEmpty {
                        Toggle("Skip people another campaign is emailing", isOn: $data.flag("skip_active_in_other_campaigns"))
                    }
                } header: { Text("Campaigns") } footer: {
                    Text(campaigns.isEmpty ? "Optional. Contacts can join a campaign later."
                         : "A running campaign starts emailing new contacts on its schedule. A paused or draft one waits until it starts.")
                }
            }
        }
    }
}


// MARK: - Export

/// Builds a lead file with the server's own column list, in file order, and saves it through Files.
private struct LeadExport: View {
    let config: WorkspaceDocument
    let selection: WorkspaceDocument
    let scope: String
    let count: Int?
    @State private var format = "csv"
    @State private var rows = "leads"
    /// The member's picks; kept across row modes, so switching back restores the people column.
    @State private var columns: [String]

    init(config: WorkspaceDocument, selection: WorkspaceDocument, scope: String, count: Int?) {
        self.config = config
        self.selection = selection
        self.scope = scope
        self.count = count
        _columns = State(initialValue: config.strings("default_export_columns"))
    }

    private static let formats = [("csv", "CSV", "Any spreadsheet or CRM"), ("xlsx", "Excel", "Frozen header, numbers as numbers"),
                                  ("json", "JSON", "For scripts and tools")]

    /// Every business column the server offers, in file order.
    private var catalog: [(key: String, label: String)] {
        var out: [(key: String, label: String)] = []
        for c in config.rows("export_columns") where !c.text("key").isEmpty {
            out.append((key: c.text("key"), label: c.text("label", c.text("key").workspaceLabel)))
        }
        return out
    }
    private var offered: [(key: String, label: String)] { rows == "people" ? catalog.filter { $0.key != "people" } : catalog }
    private var personColumns: [String] { config.rows("person_columns").map { $0.text("label") }.filter { !$0.isEmpty } }
    /// What is sent: offered picks only, in the server's order.
    private var sent: [String] { offered.map(\.key).filter(columns.contains) }
    private var knowsColumns: Bool { !catalog.isEmpty }

    private var filename: String {
        let day = Date().formatted(Date.ISO8601FormatStyle(timeZone: TimeZone(identifier: "UTC") ?? .current).year().month().day())
        return "\(rows == "people" ? "lead-people" : "leads")-\(day).\(format)"
    }

    private var payload: WorkspaceDocument {
        var options: WorkspaceDocument = ["format": .string(format), "rows": .string(rows)]
        if knowsColumns { options["columns"] = .strings(sent) }
        return selection.merging(options) { _, value in value }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Covers", value: scope.prefix(1).uppercased() + scope.dropFirst())
            } footer: {
                if selection.flag("all") {
                    Text("Uses the filters as they were when you opened these actions. The file holds what matches them when it's made, up to the 5,000 with the best score.")
                }
            }
            Section {
                Picker("One row per", selection: $rows) {
                    Text("Business").tag("leads")
                    Text("Person").tag("people")
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(rows == "people"
                     ? "One row for each person found, with their business's columns repeated. Businesses with nobody found are left out."
                     : "One row for each business, with its own address\(columns.contains("people") ? " and everyone found listed in the People column" : "").")
            }
            Section("Format") {
                Picker("Format", selection: $format) {
                    ForEach(Self.formats, id: \.0) { id, label, _ in Text(label).tag(id) }
                }
                .pickerStyle(.segmented)
                if let hint = Self.formats.first(where: { $0.0 == format })?.2 { Text(hint).font(.footnote).foregroundStyle(.secondary) }
            }
            if rows == "people" {
                Section {
                    if personColumns.isEmpty {
                        Text("Each row starts with the person's details as the server lists them.").font(.footnote)
                    } else {
                        Text(personColumns.joined(separator: ", ")).font(.footnote)
                    }
                } header: { Text("Person columns, always first") }
            }
            Section {
                if knowsColumns {
                    NavigationLink {
                        LeadColumnPicker(options: offered, selected: $columns, defaults: config.strings("default_export_columns"))
                    } label: {
                        LabeledContent(rows == "people" ? "Business columns" : "Columns", value: "\(sent.count) of \(offered.count)")
                    }
                    if sent.isEmpty {
                        Text("Pick at least one column.").font(.footnote).foregroundStyle(WTheme.warning)
                    }
                } else {
                    Text("The column list couldn't be read, so the file uses the server's default business columns. Refresh the lead finder to choose columns.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                if knowsColumns {
                    Text(rows == "people" ? "\(personColumns.count) person columns, then \(sent.count) business column\(sent.count == 1 ? "" : "s")." : "\(sent.count) column\(sent.count == 1 ? "" : "s").")
                }
            }
            Section {
                WorkspaceExport(title: "Save file", path: "leads/export", filename: filename, bodyFields: payload)
                    .disabled(knowsColumns && sent.isEmpty)
            } footer: {
                Text("The file is built on the server and saved where you choose in Files.")
            }
        }
        .navigationTitle("Export leads")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Business columns as checkmarks in file order, with All and Default.
private struct LeadColumnPicker: View {
    let options: [(key: String, label: String)]
    @Binding var selected: [String]
    let defaults: [String]

    var body: some View {
        List {
            Section {
                Button("All") { selected = Array(Set(selected).union(options.map(\.key))) }
                Button("Default") { selected = defaults }
                Button("None") { selected = selected.filter { key in !options.contains { $0.key == key } } }
            }
            Section {
                ForEach(options, id: \.key) { option in
                    Toggle(option.label, isOn: Binding(
                        get: { selected.contains(option.key) },
                        set: { on in
                            selected.removeAll { $0 == option.key }
                            if on { selected.append(option.key) }
                        }
                    ))
                }
            } footer: { Text("Columns are written in this order, whatever order you pick them in.") }
        }
        .navigationTitle("Columns")
        .navigationBarTitleDisplayMode(.inline)
    }
}
