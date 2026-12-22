import SwiftUI

/// Saved lead list layout shared with the dashboard (/me/views/campaign_leads); unknown and `custom:<key>` columns are kept as saved.
@MainActor
@Observable
final class CampaignLeadViewStore {
    nonisolated static let defaults = ["name", "company", "progress", "opened", "clicked", "replied", "current_step", "sender", "last_activity"]
    nonisolated static let builtins: [(id: String, label: String)] = [
        ("name", "Name"), ("company", "Company"), ("phone", "Phone"), ("mail_host", "Email provider"),
        ("progress", "Progress"), ("opened", "Opened"), ("clicked", "Clicked"), ("replied", "Replied"),
        ("current_step", "Current step"), ("sender", "Sender"), ("last_activity", "Last activity"),
        ("created_at", "Added"), ("updated_at", "Last updated"),
    ]
    /// The server's bound on one layout (models.ViewPreferencesMaxColumns).
    nonisolated static let maxColumns = 64

    private(set) var saved: [String] = []
    /// The saved sort in wire terms; nil is the default sort.
    private(set) var savedSort: ContactViewSort?
    private(set) var loaded = false
    /// Custom-field keys a column or sort can name.
    private(set) var customFieldKeys: [String] = []
    private var loadedOrg: String?

    var columns: [String] { saved.isEmpty ? Self.defaults : saved }
    var isDefault: Bool { saved.isEmpty && savedSort == nil }

    nonisolated static func label(_ id: String) -> String {
        if let key = customKey(id) { return key }
        return builtins.first { $0.id == id }?.label ?? id.workspaceLabel
    }

    nonisolated static func customKey(_ id: String) -> String? {
        id.hasPrefix(ContactSort.customPrefix) ? String(id.dropFirst(ContactSort.customPrefix.count)) : nil
    }

    func load(_ api: APIClient, org: String?) async {
        guard loadedOrg != org || !loaded else { return }
        async let keys: WorkspaceValue? = try? await api.get("contacts/custom-fields")
        let fresh: WorkspaceValue? = try? await api.get("me/views/campaign_leads")
        let fields = await keys
        guard let fresh else { return }
        customFieldKeys = fields?.record.strings("data") ?? customFieldKeys
        adopt(fresh.record.object("preferences"))
        loadedOrg = org
    }

    private func adopt(_ prefs: WorkspaceDocument) {
        saved = prefs.strings("columns")
        let sort = prefs.object("sort")
        savedSort = sort.text("by").isEmpty ? nil : ContactViewSort(by: sort.text("by"), reverse: sort.flag("reverse"))
        loaded = true
    }

    /// Writes only what changed; the server keeps the other half.
    func save(_ api: APIClient, columns: [String]?, sort: ContactViewSort?) async throws {
        var body: WorkspaceDocument = [:]
        if let columns {
            var list = columns.filter { $0 != "name" }
            list.insert("name", at: 0)
            body["columns"] = list == Self.defaults ? .array([]) : .strings(list)
        }
        if let sort {
            let isDefault = sort == ContactAdvancedFilters().wireSort
            body["sort"] = .object(["by": .string(isDefault ? "" : sort.by), "reverse": .bool(isDefault ? false : sort.reverse)])
        }
        guard !body.isEmpty else { return }
        let fresh = try await api.change(.put, "me/views/campaign_leads", body)
        adopt(fresh.record.object("preferences"))
    }

    func reset(_ api: APIClient) async throws {
        try await api.change(.delete, "me/views/campaign_leads")
        saved = []
        savedSort = nil
    }
}

/// What one lead column shows for one lead, shared by the row and the lead detail.
enum CampaignLeadColumn {
    /// Columns the row draws in its own places (status pill, counters, step line); the rest are facts.
    static let placed: Set<String> = ["name", "progress", "opened", "clicked", "replied", "current_step", "last_activity"]

    static func symbol(_ id: String) -> String {
        switch id {
        case "company": "building.2"
        case "phone": "phone"
        case "mail_host": "server.rack"
        case "sender": "paperplane"
        case "created_at": "calendar"
        case "updated_at": "clock.arrow.circlepath"
        case "current_step": "arrow.turn.down.right"
        case "last_activity": "clock"
        case "progress": "chart.bar"
        case "opened": "envelope.open"
        case "clicked": "cursorarrow.click"
        case "replied": "arrowshape.turn.up.left"
        default: "text.alignleft"
        }
    }

    /// The value as the detail lists it, or nil when the lead has none.
    static func value(_ id: String, _ lead: CampaignLead) -> String? {
        func clean(_ raw: String?) -> String? {
            let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }
        let progress = lead.progress
        switch id {
        case "name": return lead.displayName
        case "company": return clean(lead.company)
        case "phone": return clean(lead.phone)
        case "mail_host": return clean(lead.mailHost)?.capitalized
        case "sender": return clean(progress?.sender)
        case "progress": return progress?.statusLabel.capitalized
        case "opened": return progress?.opened.map { $0.formatted() }
        case "clicked": return progress?.clicked.map { $0.formatted() }
        case "replied": return progress?.replied.map { $0.formatted() }
        case "current_step": return clean(progress?.currentStep)
        case "last_activity": return progress?.lastActivityAt.map { $0.formatted(date: .abbreviated, time: .shortened) }
        case "created_at": return lead.createdAt.map { $0.formatted(date: .abbreviated, time: .omitted) }
        case "updated_at": return lead.updatedAt.map { $0.formatted(date: .abbreviated, time: .omitted) }
        default:
            guard let key = CampaignLeadViewStore.customKey(id) else { return nil }
            return clean(lead.customFields?[key])
        }
    }

    /// The short form the row's fact line uses, labelled where the value alone is ambiguous.
    static func fact(_ id: String, _ lead: CampaignLead) -> String? {
        guard !placed.contains(id), let value = value(id, lead) else { return nil }
        switch id {
        case "sender": return "via \(value)"
        case "created_at": return "added \(value)"
        case "updated_at": return "updated \(value)"
        case "company", "phone", "mail_host": return value
        default: return "\(CampaignLeadViewStore.label(id)): \(value)"
        }
    }
}

/// Native column chooser and sort for the leads list, with reset to the default layout.
struct CampaignLeadViewSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let view: CampaignLeadViewStore
    let leads: CampaignLeadsStore
    @State private var columns: [String]
    /// The sort being chosen, in the shared filter model so its wire form matches the contacts list.
    @State private var sort: ContactAdvancedFilters
    @State private var action = WorkspaceAction()
    @State private var confirmReset = false

    init(view: CampaignLeadViewStore, leads: CampaignLeadsStore) {
        self.view = view
        self.leads = leads
        _columns = State(initialValue: view.columns)
        _sort = State(initialValue: leads.filters)
    }

    private var hidden: [String] {
        CampaignLeadViewStore.builtins.map(\.id).filter { !columns.contains($0) }
    }

    private var hiddenCustom: [String] {
        view.customFieldKeys.map { ContactSort.customPrefix + $0 }.filter { !columns.contains($0) }
    }

    /// A saved sort this build cannot read is left untouched unless the member picks another.
    private var foreignSort: String? {
        guard let saved = view.savedSort else { return nil }
        var probe = ContactAdvancedFilters()
        return probe.applyWire(saved) ? nil : saved.by
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    sortPicker
                    Picker("Order", selection: $sort.reverse) {
                        Text(sort.orderLabels.natural).tag(false)
                        Text(sort.orderLabels.reversed).tag(true)
                    }
                } header: { Text("Sort") } footer: {
                    if let foreignSort {
                        Text("Your saved sort, \(foreignSort), is kept until you choose another here.")
                    }
                }
                Section {
                    ForEach(columns, id: \.self) { id in
                        HStack {
                            Label(CampaignLeadViewStore.label(id), systemImage: CampaignLeadColumn.symbol(id))
                            if CampaignLeadViewStore.customKey(id) != nil {
                                Spacer()
                                Text("Custom field").font(WFont.meta(11)).foregroundStyle(WTheme.inkTertiary)
                            }
                        }
                        .deleteDisabled(id == "name")
                        .moveDisabled(id == "name")
                    }
                    .onMove { from, to in
                        columns.move(fromOffsets: from, toOffset: max(1, to))
                    }
                    .onDelete { offsets in
                        columns.remove(atOffsets: IndexSet(offsets.filter { columns[$0] != "name" }))
                    }
                } header: { Text("Shown") } footer: {
                    Text("Rows show these in this order and the lead's page lists every one. Your layout is shared with the dashboard's leads table. Name always stays first.")
                }
                if !hidden.isEmpty {
                    Section("Hidden") {
                        ForEach(hidden, id: \.self) { id in addButton(id) }
                    }
                }
                if !hiddenCustom.isEmpty {
                    Section("Custom fields") {
                        ForEach(hiddenCustom, id: \.self) { id in addButton(id) }
                    }
                }
                Section {
                    Button("Reset to default", role: .destructive) { confirmReset = true }
                        .disabled(view.isDefault)
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Columns and sort")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
            }
            .confirmationDialog("Reset columns and sort?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Reset", role: .destructive) {
                    action.run({
                        try await view.reset(env.api)
                        leads.filters.sortBy = .createdAt
                        leads.filters.customSort = nil
                        leads.filters.reverse = false
                        dismiss()
                    }, in: env.session.currentOrgID, announce: false)
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This also resets the leads table on the dashboard for you.") }
            .workspaceAction(action)
        }
    }

    private var sortPicker: some View {
        Picker("Sort by", selection: Binding(
            get: { sort.wireSort.by },
            set: { by in
                if let key = ContactSort.customKey(by) {
                    sort.sortBy = .createdAt
                    sort.customSort = key
                } else if let builtin = ContactSort(rawValue: by) {
                    sort.sortBy = builtin
                    sort.customSort = nil
                }
            }
        )) {
            ForEach(ContactSort.allCases, id: \.self) { Text($0.label).tag($0.rawValue) }
            let keys = ContactSortFieldKeys.merge(view.customFieldKeys, current: sort.customSort)
            if !keys.isEmpty {
                Section("Custom fields") {
                    ForEach(keys, id: \.self) { key in Text(key).tag(ContactSort.customPrefix + key) }
                }
            }
        }
    }

    private func addButton(_ id: String) -> some View {
        Button {
            withAnimation { columns.append(id) }
        } label: {
            Label(CampaignLeadViewStore.label(id), systemImage: "plus.circle")
        }
        .disabled(columns.count >= CampaignLeadViewStore.maxColumns)
    }

    private func save() {
        let chosen = sort.wireSort
        // A sort this build cannot read stays saved unless the member picked a different one here.
        let differsFromSaved = foreignSort == nil && (view.savedSort ?? ContactAdvancedFilters().wireSort) != chosen
        let sortChanged = chosen != leads.filters.wireSort || differsFromSaved
        let columnsChanged = columns != view.columns
        let chosenColumns = columns
        let picked = sort
        action.run({
            try await view.save(env.api, columns: columnsChanged ? chosenColumns : nil, sort: sortChanged ? chosen : nil)
            if sortChanged {
                leads.filters.sortBy = picked.sortBy
                leads.filters.customSort = picked.customSort
                leads.filters.reverse = picked.reverse
            }
            dismiss()
        }, in: env.session.currentOrgID, announce: false)
    }
}
