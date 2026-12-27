import SwiftUI

/// Custom field names matched the way the dashboard's `importShared` does.
enum ContactImportFieldMatch {
    /// Lowercased letters and digits only, so "Company Size" and "company_size" meet.
    static func fold(_ key: String) -> String {
        String(key.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// The listed field a heading or typed name refers to: exact first, then one differing only in case or separators.
    static func existing(_ name: String, in names: [String]) -> String? {
        let n = ContactImportMappingRules.normalize(name)
        guard !n.isEmpty else { return nil }
        if names.contains(n) { return n }
        let f = fold(n)
        guard !f.isEmpty else { return nil }
        return names.first { fold($0) == f }
    }

    enum Status: Equatable { case existing, similar(String), unlisted }

    static func status(_ key: String, in names: [String]) -> Status {
        let k = ContactImportMappingRules.normalize(key)
        if names.contains(k) { return .existing }
        if let match = existing(k, in: names) { return .similar(match) }
        return .unlisted
    }

    /// Mirrors the dashboard's address test for its "Use this column" suggestion.
    static func looksLikeEmail(_ value: String) -> Bool {
        value.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil
    }
}

/// The workspace's custom field names from GET /contacts/custom-fields, read for one member, sign-in, workspace and server.
@MainActor @Observable
final class ContactImportFieldKeys {
    struct Scope: Equatable {
        let owner: WorkspaceOwner
        let identity: Int?
        let server: String
    }

    private(set) var names: [String] = []
    private(set) var scope: Scope?
    private(set) var loading = false
    private(set) var issue: String?
    /// The server lists at most this many of the most used names.
    static let listLimit = 200

    func names(for current: Scope?) -> [String] { current != nil && current == scope ? names : [] }
    func loaded(for current: Scope?) -> Bool { current != nil && current == scope }

    func load(_ env: AppEnvironment) async {
        let session = env.session
        guard !session.restricted, session.can(.viewContacts), let owner = session.workspaceOwner else {
            names = []
            scope = nil
            issue = nil
            return
        }
        let identity = await env.api.identity
        let target = Scope(owner: owner, identity: identity, server: APIClient.originKey())
        if scope != target { names = []; scope = nil }
        loading = true
        defer { loading = false }
        do {
            let answer: WorkspaceValue = try await WorkspaceContext.$identity.withValue(identity) {
                try await WorkspaceContext.$owner.withValue(owner) { try await env.api.get("contacts/custom-fields") }
            }
            let now = await env.api.identity
            guard session.workspaceOwner == owner, APIClient.originKey() == target.server, now == identity else { return }
            names = answer.record.strings("data")
            scope = target
            issue = nil
        } catch {
            if error is CancellationError || error is RequestScopeError { return }
            guard session.workspaceOwner == owner else { return }
            issue = ContactsStore.lostAccess(error)
                ? "Your role can't list contact fields. You can still type a field name."
                : "Couldn't load your contact fields. You can still type a field name, or try again."
        }
    }
}

/// Ignored columns with a real heading that can become custom fields in one change, as the dashboard's "Keep as custom fields".
struct ContactImportClaimPlan: Equatable, Identifiable {
    var id: String { items.map { "\($0.index):\($0.key)" }.joined(separator: ",") }

    struct Item: Equatable, Identifiable {
        let index: Int
        let heading: String
        let key: String
        let existing: Bool
        var id: Int { index }
    }

    struct Skip: Equatable, Identifiable {
        let index: Int
        let heading: String
        let reason: String
        var id: Int { index }
    }

    var items: [Item] = []
    var skipped: [Skip] = []

    static func make(columns: ContactImportColumns, mapping: [WorkspaceDocument], hasHeader: Bool, names: [String]) -> Self {
        var plan = Self()
        guard hasHeader else { return plan }
        var claimed = Set(mapping.compactMap(ContactImportMappingRules.identity))
        for i in columns.headings.indices where !columns.blank.contains(i) {
            let target = mapping.first { $0.int("index") == i }?.text("target") ?? "ignore"
            guard target == "ignore" || target.isEmpty else { continue }
            let heading = columns.title(i)
            let listed = ContactImportFieldMatch.existing(heading, in: names)
            let key = listed ?? ContactImportMappingRules.suggestKey(heading)
            if key.isEmpty || !ContactImportMappingRules.validKey(key) {
                plan.skipped.append(.init(index: i, heading: heading, reason: "No usable field name in this heading."))
                continue
            }
            let identity = "custom:" + key.lowercased()
            if claimed.contains(identity) {
                plan.skipped.append(.init(index: i, heading: heading, reason: "Another column already writes “\(key)”."))
                continue
            }
            claimed.insert(identity)
            plan.items.append(.init(index: i, heading: heading, key: key, existing: listed != nil))
        }
        return plan
    }

    /// The mapping with only these columns changed; every other entry, field and position stays as it is.
    func apply(to mapping: [WorkspaceDocument]) -> [WorkspaceDocument] {
        var next = mapping
        for item in items {
            if let at = next.firstIndex(where: { $0.int("index") == item.index }) {
                var entry = next[at]
                entry["target"] = .string("custom")
                entry["custom_key"] = .string(item.key)
                entry["verification_provider"] = nil
                next[at] = entry
            } else {
                next.append(["index": .integer(item.index), "target": .string("custom"), "custom_key": .string(item.key)])
            }
        }
        return next.sorted { $0.int("index") < $1.int("index") }
    }
}

/// Reviews the ignored columns that would become custom fields, then applies exactly those.
struct ContactImportClaimSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let plan: ContactImportClaimPlan
    let fields: ContactImportFieldKeys
    let listed: Bool
    let apply: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(plan.items) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: item.heading).font(.body.weight(.medium))
                            Text(item.existing ? "Fills your field “\(item.key)”" : "Custom field “\(item.key)”")
                                .font(.subheadline).foregroundStyle(item.existing ? WTheme.positive : WTheme.accentDeep)
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Columns to keep (\(plan.items.count))")
                } footer: {
                    Text("Only these ignored columns change. Columns you already mapped stay as they are.")
                }
                if !plan.skipped.isEmpty {
                    Section("Left as ignored (\(plan.skipped.count))") {
                        ForEach(plan.skipped) { skip in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: skip.heading)
                                Text(skip.reason).font(.caption).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                if !listed {
                    Section {
                        if let issue = fields.issue {
                            Text(issue).font(.footnote).foregroundStyle(WTheme.warning)
                        } else {
                            Text("Your existing field names aren't loaded, so names come from the headings.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Button("Load field names") { Task { await fields.load(env) } }
                            .disabled(fields.loading).frame(minHeight: 44)
                    }
                }
                Section {
                    Button {
                        apply()
                        dismiss()
                    } label: {
                        Text("Keep \(plan.items.count) column\(plan.items.count == 1 ? "" : "s")").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(plan.items.isEmpty)
                } footer: {
                    Text("This changes the draft only. Nothing is imported until you start it.")
                }
            }
            .navigationTitle("Keep as custom fields")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onChange(of: env.session.workspaceOwner) { dismiss() }
            .onChange(of: env.session.user?.id) { dismiss() }
        }
    }
}

/// Picks one of the workspace's listed custom fields, searchable, with which column already writes it.
struct ContactImportFieldPicker: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let names: [String]
    let fields: ContactImportFieldKeys
    let listed: Bool
    let current: String
    /// Listed names another column already writes, with that column's number.
    let taken: [String: Int]
    let pick: (String) -> Void
    @State private var search = ""

    var body: some View {
        let term = search.trimmingCharacters(in: .whitespaces)
        let shown = term.isEmpty ? names : names.filter {
            $0.localizedCaseInsensitiveContains(term) || ContactImportFieldMatch.fold($0).contains(ContactImportFieldMatch.fold(term))
        }
        List {
            if !listed {
                Section {
                    if fields.loading {
                        ProgressView()
                    } else {
                        Text(fields.issue ?? "Your field names aren't loaded yet.").font(.footnote).foregroundStyle(.secondary)
                        Button("Try again") { Task { await fields.load(env) } }.frame(minHeight: 44)
                    }
                }
            } else if names.isEmpty {
                Text("No contacts have custom fields yet. Go back and type a name.").foregroundStyle(.secondary)
            } else if shown.isEmpty {
                Text("No listed field matches. Go back and type the name to use it.").foregroundStyle(.secondary)
            }
            ForEach(shown, id: \.self) { name in
                Button {
                    pick(name)
                    dismiss()
                } label: {
                    HStack {
                        Text(verbatim: name).foregroundStyle(WTheme.ink)
                        Spacer()
                        if name == current {
                            Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep)
                        } else if let column = taken[name] {
                            Text("Column \(column)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(name == current ? .isSelected : [])
            }
        }
        .searchable(text: $search, prompt: "Search your fields")
        .navigationTitle("Your custom fields")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if listed, names.count >= ContactImportFieldKeys.listLimit {
                ToolbarItem(placement: .status) {
                    Text("Your most used fields").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// The first sample rows read as the contacts the current mapping makes, as the dashboard's "Preview contacts".
struct ContactImportContactPreview: View {
    let columns: ContactImportColumns
    let mapping: [WorkspaceDocument]
    private static let rows = 8
    private static let shownCustom = 3

    private var inFile: [WorkspaceDocument] { mapping.filter { $0.int("index") < columns.headings.count } }

    /// The last filled cell among the columns mapped to a target, as the importer keeps it.
    private func value(_ row: [String], _ target: String) -> String {
        inFile.filter { $0.text("target") == target }
            .map { row.indices.contains($0.int("index")) ? row[$0.int("index")].trimmingCharacters(in: .whitespacesAndNewlines) : "" }
            .filter { !$0.isEmpty }.last ?? ""
    }

    private var customs: [WorkspaceDocument] {
        inFile.filter { ContactImportMappingRules.isCustom($0.text("target")) && !ContactImportMappingRules.customKey($0).isEmpty }
    }

    /// Other mapped destinations not shown in the card.
    private var others: [WorkspaceDocument] {
        inFile.filter {
            let t = $0.text("target")
            return !["", "ignore", "email", "first_name", "last_name", "company"].contains(t) && !ContactImportMappingRules.isCustom(t)
        }
    }

    var body: some View {
        let samples = Array(columns.samples.prefix(Self.rows))
        let mapsEmail = inFile.contains { $0.text("target") == "email" }
        List {
            if !mapsEmail {
                Label("No column goes to Email yet, so these rows have no address.", systemImage: "envelope.badge")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
            Section {
                if samples.isEmpty {
                    Text("The preview has no data rows.").foregroundStyle(.secondary)
                }
                ForEach(samples.indices, id: \.self) { n in card(samples[n], number: n + 1) }
            } header: {
                Text("First \(samples.count) row\(samples.count == 1 ? "" : "s")")
            } footer: {
                Text("A preview of the first rows only. It doesn't check the whole file. Review the whole file before you start.")
            }
        }
        .navigationTitle("Preview contacts")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func card(_ row: [String], number: Int) -> some View {
        let raw = value(row, "email")
        let address = raw.range(of: #"<([^>]+)>"#, options: .regularExpression).map { String(raw[$0].dropFirst().dropLast()) } ?? raw
        let valid = ContactImportFieldMatch.looksLikeEmail(address)
        let name = [value(row, "first_name"), value(row, "last_name")].filter { !$0.isEmpty }.joined(separator: " ")
        let company = value(row, "company")
        let filled = customs.compactMap { item -> (String, String)? in
            let i = item.int("index")
            let v = row.indices.contains(i) ? row[i].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            return v.isEmpty ? nil : (ContactImportMappingRules.customKey(item), ContactImportColumns.safe(v))
        }
        let extra = others.filter { row.indices.contains($0.int("index")) && !row[$0.int("index")].trimmingCharacters(in: .whitespaces).isEmpty }
        let more = max(0, filled.count - Self.shownCustom) + extra.count
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("Row \(number)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if raw.isEmpty {
                    Label("No email", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(WTheme.negative)
                } else if !valid {
                    Label("Address looks unreadable", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(WTheme.negative)
                }
            }
            Text(verbatim: raw.isEmpty ? "No address" : ContactImportColumns.safe(raw))
                .font(.body.weight(.medium)).foregroundStyle(raw.isEmpty || !valid ? WTheme.negative : WTheme.ink)
                .lineLimit(1)
            LabeledContent("Name") { Text(verbatim: name.isEmpty ? "Not set" : ContactImportColumns.safe(name)).foregroundStyle(name.isEmpty ? .tertiary : .secondary) }
                .font(.subheadline)
            LabeledContent("Company") { Text(verbatim: company.isEmpty ? "Not set" : ContactImportColumns.safe(company)).foregroundStyle(company.isEmpty ? .tertiary : .secondary) }
                .font(.subheadline)
            ForEach(Array(filled.prefix(Self.shownCustom).enumerated()), id: \.offset) { _, pair in
                LabeledContent { Text(verbatim: pair.1).lineLimit(1) } label: { Text(verbatim: pair.0) }
                    .font(.subheadline)
            }
            if more > 0 {
                Text("And \(more) more mapped field\(more == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
