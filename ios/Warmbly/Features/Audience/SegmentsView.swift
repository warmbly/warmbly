import SwiftUI
import UIKit

struct SegmentsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var search = ""

    var body: some View {
        if env.session.restricted {
            LeadRestrictedNotice().navigationTitle("Segments")
        } else {
            WorkspaceScreen("Segments", .init("segments")) { page, _ in
                if env.session.canAct(.manageContacts) {
                    Section {
                        if page.rows.count >= 200 {
                            Label("This workspace has 200 segments, the most it can have. Delete one to add another.", systemImage: "exclamationmark.triangle")
                                .font(.footnote).foregroundStyle(WTheme.warning)
                        } else {
                            NavigationLink { SegmentEditor() } label: { Label("New segment", systemImage: "plus") }
                        }
                    }
                }
                Section {
                    WorkspaceRows(page.rows.filter { search.isEmpty || $0.displayTitle.localizedCaseInsensitiveContains(search) },
                                  empty: search.isEmpty ? "No segments yet. A segment is a live group of contacts that match its rules." : "No matching segments.") { row in
                        NavigationLink {
                            SegmentDetail(id: row.recordID)
                        } label: {
                            WorkspaceRow(row.displayTitle, row.text("description"), symbol: "person.2",
                                         color: WorkspaceColorPicker.color(row.text("color"), fallback: WTheme.accentDeep),
                                         value: row.int("contact_count").formatted())
                        }
                        // The ID is what the segments API takes; copying it needs no write role.
                        .contextMenu {
                            Button("Copy segment ID", systemImage: "doc.on.doc") { SegmentID.copy(row.recordID) }
                        }
                        .accessibilityAction(named: "Copy segment ID") { SegmentID.copy(row.recordID) }
                    }
                }
            }
            .searchable(text: $search)
        }
    }
}

struct SegmentDetail: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let id: String
    @State private var catalog: [WorkspaceDocument] = []
    @State private var names = SegmentNames()
    /// The segment a new contact is being added to, fixed from the row the member tapped in.
    @State private var creatingIn: ContactAddContext?
    @State private var createStore = ContactsStore()
    @State private var createLabels = ContactCategoryStore()

    var body: some View {
        let path = "segments/\(id)"
        WorkspaceScreen("Segment", .init(path)) { page, _ in
            let row = page.root
            // Shown only when the answer is the segment asked for.
            if row.recordID.lowercased() != id.lowercased() {
                Section { Label("The server answered with a different segment.", systemImage: "exclamationmark.triangle") }
            } else {
                Section {
                    WorkspaceRow(row.displayTitle, row.text("description"), symbol: "person.2",
                                 color: WorkspaceColorPicker.color(row.text("color"), fallback: WTheme.accentDeep))
                    LabeledContent("Members", value: row.int("contact_count").formatted())
                    if row.int("included_count") > 0 { LabeledContent("Always included", value: row.int("included_count").formatted()) }
                    if row.int("excluded_count") > 0 { LabeledContent("Always excluded", value: row.int("excluded_count").formatted()) }
                    NavigationLink("View members") { SegmentMembersView(segment: row) }
                    NavigationLink("Manual changes") { SegmentOverrides(path: path) }
                    SegmentIDRow(id: id)
                    let context = ContactAddContext.segment(id: id, name: row.displayTitle)
                    if context.allowed(env.session) {
                        Button { creatingIn = context } label: {
                            Label("Add a new contact", systemImage: "person.badge.plus")
                        }
                        .accessibilityHint("Creates a contact and includes it in this segment")
                    }
                }
                Section {
                    WorkspaceRows(row.rows("conditions"), empty: "No rules: only contacts added by hand are members.") { rule in
                        Text(SegmentVocabulary.describe(rule, catalog: catalog, names: names))
                    }
                    if env.session.canAct(.manageContacts) {
                        NavigationLink("Edit segment") { SegmentEditor(segment: row) }
                    }
                } header: {
                    Text(row.text("match") == "any" ? "Members match any rule" : "Members match every rule")
                }
                if env.session.canAct(.manageContacts) {
                    Section {
                        NavigationLink { SegmentMembershipView(segment: row) } label: {
                            Label("Include or exclude contacts", systemImage: "person.crop.circle.badge.checkmark")
                        }
                        NavigationLink { SegmentSplitView(segment: row) } label: {
                            Label("Split by region", systemImage: "globe")
                        }
                    }
                }
                if env.session.canAct(.manageCampaigns) && env.session.can(.viewCampaigns) {
                    Section {
                        NavigationLink { SegmentCampaignView(segment: row) } label: {
                            Label("Add to campaign", systemImage: "paperplane")
                        }
                    } footer: { Text("Link it so members keep joining the campaign, or add today's members once.") }
                }
                if env.session.canAct(.manageContacts) {
                    Section {
                        WorkspaceButton("Delete segment", destructive: true,
                                        confirmation: "Delete \(row.displayTitle)? Its rules and manual changes go; the contacts stay. A segment linked to a campaign or used by another segment can't be deleted until it is detached.") {
                            try await env.api.change(.delete, path)
                            dismiss()
                        }
                    }
                }
            }
        }
        .task(id: env.session.currentOrgID) {
            catalog = (try? await WorkspaceQuery("segments/fields").fetch(env.api).rows) ?? []
            names = await SegmentNames.load(env)
        }
        .fullScreenCover(item: $creatingIn) { context in
            ContactAddFlow(store: createStore, categoryStore: createLabels, context: context) { _ in
                // Counts and member lists read again; the member stays on this segment.
                NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
            }
        }
        .onChange(of: env.session.currentOrgID) { creatingIn = nil }
    }
}

/// Copies a segment's ID, the value the segments API takes.
enum SegmentID {
    @MainActor static func copy(_ id: String) {
        UIPasteboard.general.string = id
    }
}

/// The segment's ID with a copy control, as on the dashboard.
private struct SegmentIDRow: View {
    let id: String
    @State private var copied = false

    var body: some View {
        Button {
            SegmentID.copy(id)
            copied = true
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Segment ID").foregroundStyle(WTheme.ink)
                    Text(id).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Image(systemName: copied ? "checkmark" : "doc.on.doc").foregroundStyle(copied ? WTheme.positive : WTheme.accent)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "Segment ID copied" : "Copy segment ID")
        .accessibilityValue(id)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}

struct ContactResults: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let filter: WorkspaceDocument

    var body: some View {
        WorkspaceScreen(title, .init("contacts/search", query: ["limit": "100"], search: filter)) { page, _ in
            if let total = page.root.object("pagination")["total"] {
                Section { LabeledContent("Contacts", value: total.text) }
            }
            WorkspaceRows(page.rows, empty: "No contacts in this group.") { contact in
                if let decoded = try? APIClient.decoder.decode(Contact.self, from: APIClient.encoder.encode(contact)) {
                    NavigationLink { ContactDetailView(contact: decoded) } label: {
                        WorkspaceRow(contact.displayTitle, contact.text("email"))
                    }
                } else {
                    WorkspaceRow(contact.displayTitle, contact.text("email"))
                }
            }
        }
    }
}

private struct SegmentOverrides: View {
    @Environment(AppEnvironment.self) private var env
    let path: String

    var body: some View {
        WorkspaceScreen("Manual changes", .init("\(path)/overrides")) { page, load in
            Section {
                WorkspaceRows(page.rows, empty: "Everyone follows the segment rules.") { row in
                    let mode = row.text("mode")
                    DisclosureGroup {
                        WorkspaceFacts(record: row, keys: ["email", "company", "created_at"])
                        if env.session.canAct(.manageContacts) {
                            WorkspaceButton("Follow segment rules", confirmation: "Let the rules decide whether \(row.displayTitle) is a member again?") {
                                try await env.api.change(.post, "\(path)/members", [
                                    "contacts": .strings([row.text("contact_id", row.recordID)]), "mode": .string("auto")
                                ])
                                load.reload()
                            }
                        }
                    } label: {
                        WorkspaceRow(row.displayTitle, row.text("email"), symbol: mode == "exclude" ? "minus.circle" : "plus.circle",
                                     color: mode == "exclude" ? WTheme.negative : WTheme.positive,
                                     value: mode == "exclude" ? "Excluded" : mode == "include" ? "Included" : mode.workspaceLabel)
                    }
                }
            } footer: { Text("These contacts are in or out whatever the rules say.") }
        }
    }
}

private struct SegmentEditor: View {
    @Environment(AppEnvironment.self) private var env
    let segment: WorkspaceDocument
    @State private var data: WorkspaceDocument
    @State private var catalog: [WorkspaceDocument] = []
    @State private var catalogIssue: String?
    @State private var names = SegmentNames()
    @State private var count: Int?
    @State private var previewIssue: String?

    init(segment: WorkspaceDocument = [:]) {
        self.segment = segment
        _data = State(initialValue: segment.isEmpty
            ? ["match": .string("all"), "color": .string("#4274EA"), "conditions": .array([])]
            : segment.only(["name", "description", "match", "color", "conditions"]))
    }

    private var rules: [WorkspaceDocument] { data.rows("conditions") }
    private var rulesValid: Bool { rules.allSatisfy { SegmentVocabulary.valid($0, catalog: catalog) } }
    private var nameValid: Bool {
        let name = data.text("name").trimmedField
        return !name.isEmpty && name.utf8.count <= 120
    }
    private var descriptionValid: Bool { data.text("description").count <= 1000 }

    var body: some View {
        WorkspaceEditor(segment.isEmpty ? "New segment" : "Edit segment", valid: nameValid && descriptionValid && rulesValid) {
            var body = data
            body["name"] = .string(data.text("name").trimmedField)
            if segment.isEmpty {
                try await env.api.change(.post, "segments", body)
            } else {
                try await env.api.change(.patch, "segments/\(segment.recordID)", body)
            }
        } content: {
            Section {
                WorkspaceFields(data: $data, fields: [
                    .init("name", "Name", required: true), .init("description", "Description", .long)
                ])
                WorkspaceColorPicker(title: "Color", hex: $data.string("color"))
            } footer: {
                if data.text("name").utf8.count > 120 { Text("Names are limited to 120 characters.").foregroundStyle(WTheme.negative) }
                else if !descriptionValid { Text("Descriptions are limited to 1,000 characters.").foregroundStyle(WTheme.negative) }
            }
            Section {
                Picker("Members match", selection: $data.string("match", default: "all")) {
                    Text("Every rule").tag("all")
                    Text("Any rule").tag("any")
                }
                .pickerStyle(.segmented)
                if let issue = catalogIssue {
                    Text(issue).foregroundStyle(WTheme.negative)
                    Button("Reload fields") { Task { await loadCatalog() } }
                } else if catalog.isEmpty {
                    ProgressView()
                } else {
                    OrderedFields("rule", rows: $data.rows("conditions"), limit: 50, initial: {
                        ["field": .string("email"), "operator": .string("contains")]
                    }, title: { rule in
                        SegmentVocabulary.describe(rule, catalog: catalog, names: names)
                    }, validate: { SegmentVocabulary.valid($0, catalog: catalog) }) { rule in
                        SegmentRule(data: rule, catalog: catalog, names: names, selfID: segment.recordID)
                    }
                }
            } header: { Text("Rules") } footer: {
                Text("Membership is live: contacts join and leave as they start or stop matching. Up to 50 rules.")
            }
            Section {
                if !rulesValid {
                    Text("Finish every rule to see how many contacts match.").foregroundStyle(.secondary)
                } else if let previewIssue {
                    Label(previewIssue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                } else if let count {
                    LabeledContent("Matching contacts now", value: count.formatted())
                } else {
                    LabeledContent("Matching contacts now") { ProgressView() }
                }
            } footer: {
                if !segment.isEmpty { Text("Contacts included or excluded by hand are counted as they are set.") }
            }
        }
        .task { await loadCatalog() }
        .task(id: PreviewKey(match: data.text("match"), rules: rules, valid: rulesValid)) { await preview() }
    }

    private struct PreviewKey: Equatable {
        let match: String
        let rules: [WorkspaceDocument]
        let valid: Bool
    }

    private func preview() async {
        count = nil
        previewIssue = nil
        guard rulesValid else { return }
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        var fields = data.only(["conditions", "match"])
        if !segment.isEmpty { fields["id"] = segment["id"] }
        do {
            let value: WorkspaceValue = try await env.api.request(.post, "segments/preview", bodyData: try APIClient.encoder.encode(fields))
            guard !Task.isCancelled else { return }
            count = value.record.int("contact_count")
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { previewIssue = error.localizedDescription }
        }
    }

    private func loadCatalog() async {
        catalogIssue = nil
        do {
            catalog = try await WorkspaceQuery("segments/fields").fetch(env.api).rows
            names = await SegmentNames.load(env)
        } catch { catalogIssue = error.localizedDescription }
    }
}

private struct SegmentRule: View {
    @Binding var data: WorkspaceDocument
    let catalog: [WorkspaceDocument]
    let names: SegmentNames
    /// The segment being edited; it can't be a rule of its own.
    let selfID: String

    private var field: WorkspaceDocument { catalog.first { $0.text("field") == data.text("field") } ?? [:] }
    private var kind: String { field.text("kind", "text") }
    private var operators: [String] { SegmentVocabulary.operators(kind) }

    private var groups: [(String, [WorkspaceDocument])] {
        var order: [String] = []
        var out: [String: [WorkspaceDocument]] = [:]
        for f in catalog {
            let g = f.text("group", "Other")
            if out[g] == nil { order.append(g) }
            out[g, default: []].append(f)
        }
        return order.map { ($0, out[$0] ?? []) }
    }

    var body: some View {
        let op = data.text("operator")
        Section("Rule") {
            Picker("Field", selection: Binding(get: { data.text("field") }, set: { picked in
                let kind = catalog.first { $0.text("field") == picked }?.text("kind") ?? "text"
                data = ["field": .string(picked), "operator": .string(SegmentVocabulary.operators(kind).first ?? "equals")]
            })) {
                ForEach(groups, id: \.0) { group, fields in
                    Section(group) {
                        ForEach(fields, id: \.fieldKey) { Text($0.text("label")).tag($0.text("field")) }
                    }
                }
            }
            Picker("Condition", selection: Binding(get: { op }, set: { next in
                data["operator"] = .string(next)
                data["value"] = nil
                data["values"] = nil
            })) {
                ForEach(operators, id: \.self) { Text(SegmentVocabulary.operatorLabel($0, kind: kind)).tag($0) }
            }
        }
        Section {
            value(op)
        } footer: {
            if !SegmentVocabulary.valid(data, catalog: catalog) { Text(hint(op)).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private func value(_ op: String) -> some View {
        switch op {
        case "is_true", "is_false", "is_empty", "is_not_empty":
            Text("No value needed.").foregroundStyle(.secondary)
        case "in", "not_in":
            switch kind {
            case "enum":
                let labels = field.object("option_labels")
                SegmentOptionPicker(title: "Values", options: field.strings("options").map { ($0, labels.text($0, $0.workspaceLabel)) },
                                    selected: $data.strings("values"))
            case "segment":
                SegmentOptionPicker(title: "Segments", options: names.segments.filter { $0.key != selfID }.sorted { $0.value < $1.value }.map { ($0.key, $0.value) },
                                    selected: $data.strings("values"))
            case "campaign":
                WorkspaceSelection(title: "Campaigns", source: .campaigns, multiple: true, selected: $data.strings("values"))
            default:
                WorkspaceSelection(title: "Labels", source: .labels, multiple: true, selected: $data.strings("values"))
            }
        case "before", "after":
            WorkspaceDateField(title: "Date", value: $data["value"], includesTime: false)
        case "within_days", "not_within_days":
            Stepper("\(max(1, data.int("value", 30))) day\(data.int("value", 30) == 1 ? "" : "s")",
                    value: Binding(get: { max(1, data.int("value", 30)) }, set: { data["value"] = .string(String($0)) }), in: 1...3650)
                .onAppear { if data.text("value").isEmpty { data["value"] = .string("30") } }
        default:
            // A number rule takes a whole number of zero or more, so only digits are kept.
            TextField(kind == "number" ? "Whole number" : "Value", text: Binding(
                get: { data.text("value") },
                set: { data["value"] = .string(kind == "number" ? String($0.filter { $0.isASCII && $0.isNumber }.prefix(18)) : String($0.prefix(500))) }
            ))
            .keyboardType(kind == "number" ? .numberPad : .default)
            .textInputAutocapitalization(.never)
        }
    }

    private func hint(_ op: String) -> String {
        switch op {
        case "in", "not_in": "Choose between 1 and 200 values."
        case "before", "after": "Turn on the date and pick one."
        case "within_days", "not_within_days": "Between 1 and 3,650 days."
        default: kind == "number" ? "Type a whole number, 0 or more." : "Type a value."
        }
    }
}

private extension Dictionary where Key == String, Value == WorkspaceValue {
    var fieldKey: String { text("field") }
}
