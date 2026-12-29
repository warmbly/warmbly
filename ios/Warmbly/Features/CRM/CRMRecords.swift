import SwiftUI

enum CRMRecordKind: String {
    case deals, tasks
    var path: String { "crm/" + rawValue }
    var noun: String { self == .deals ? "deal" : "task" }
    var statuses: [String] { self == .deals ? ["open", "won", "lost"] : ["pending", "in_progress", "completed", "cancelled"] }
    static let priorities = ["low", "medium", "high", "urgent"]

    /// The orders `SearchDeals`/`SearchTasks` take. On the wire `reverse: true` means ascending.
    var sorts: [CRMRecordSort] {
        switch self {
        case .tasks:
            [.init("Newest", "created_at", false), .init("Oldest", "created_at", true),
             .init("Due soonest", "due_date", true), .init("Due latest", "due_date", false),
             .init("Priority, high to low", "priority", false), .init("Priority, low to high", "priority", true),
             .init("Recently updated", "updated_at", false), .init("Title, A to Z", "title", true)]
        case .deals:
            [.init("Newest", "created_at", false), .init("Oldest", "created_at", true),
             .init("Recently updated", "updated_at", false),
             .init("Highest value", "value", false), .init("Lowest value", "value", true),
             .init("Closing soonest", "expected_close_date", true), .init("Closing latest", "expected_close_date", false),
             .init("Name, A to Z", "name", true)]
        }
    }

    func sort(_ filters: WorkspaceDocument) -> CRMRecordSort {
        sorts.first { $0.by == filters.text("sort_by") && $0.reverse == filters.flag("reverse") } ?? sorts[0]
    }
}

struct CRMRecordSort: Identifiable {
    let label: String
    let by: String
    let reverse: Bool
    var id: String { by + (reverse ? ":asc" : ":desc") }

    init(_ label: String, _ by: String, _ reverse: Bool) {
        self.label = label
        self.by = by
        self.reverse = reverse
    }
}

extension WorkspaceSource {
    static let deals = Self(query: .init("crm/deals/search", search: [:]))
    static let taskTypes = Self(query: .init("crm/task-types"), id: "name")
    static func stages(_ pipeline: String) -> Self { .init(query: .init("crm/pipelines/\(pipeline)", key: "stages")) }
}

// MARK: - Filters as data

/// The search body the list, the summary and a select-all all send, with nothing empty in it.
enum CRMFilterBody {
    static let orderKeys: Set<String> = ["sort_by", "reverse"]

    static func cleaned(_ document: WorkspaceDocument) -> WorkspaceDocument {
        document.filter { key, value in
            switch value {
            case .null: return false
            case .string(let text): return !text.trimmedField.isEmpty
            case .array(let items): return !items.isEmpty
            case .bool(let flag): return flag || key == "reverse"
            default: return true
            }
        }
    }

    /// Facets that narrow the set; the order changes nothing about which records match.
    static func activeCount(_ document: WorkspaceDocument) -> Int {
        cleaned(document).keys.filter { !orderKeys.contains($0) }.count
    }

    static func date(_ value: WorkspaceValue?) -> Date? {
        guard let raw = value?.text, !raw.isEmpty else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    static func number(_ value: WorkspaceValue?) -> Double? {
        switch value {
        case .number(let decimal): NSDecimalNumber(decimal: decimal).doubleValue
        case .string(let text): Double(text)
        default: nil
        }
    }

    /// The first broken range, said plainly, or nil when every bound agrees with its partner.
    static func rangeProblem(_ document: WorkspaceDocument, kind: CRMRecordKind) -> String? {
        if kind == .deals, let low = number(document["min_value"]), let high = number(document["max_value"]), low > high {
            return "The minimum value is above the maximum."
        }
        if kind == .deals, let low = number(document["min_value"]), low < 0 {
            return "The minimum value can't be negative."
        }
        let pairs: [(String, String, String)] = kind == .tasks
            ? [("due_after", "due_before", "due")]
            : [("close_after", "close_before", "closing"), ("created_after", "created_before", "created")]
        for (after, before, label) in pairs {
            if let start = date(document[after]), let end = date(document[before]), start > end {
                return "The \(label) range ends before it starts."
            }
        }
        return nil
    }

    /// One line per facet, with names instead of ids, for a review the member confirms.
    static func describe(_ document: WorkspaceDocument, kind: CRMRecordKind, directory: CRMDirectory, linked: [String: String] = [:]) -> [String] {
        let filters = cleaned(document)
        var lines: [String] = []
        let query = filters.text("query").trimmedField
        if !query.isEmpty { lines.append("\(kind == .tasks ? "Title" : "Name") contains “\(query)”") }
        if !filters.strings("statuses").isEmpty { lines.append("Status: " + filters.strings("statuses").map(\.workspaceLabel).joined(separator: ", ")) }
        if !filters.strings("priorities").isEmpty { lines.append("Priority: " + filters.strings("priorities").map(\.workspaceLabel).joined(separator: ", ")) }
        if !filters.strings("types").isEmpty { lines.append("Type: " + filters.strings("types").joined(separator: ", ")) }
        if !filters.strings("assigned_to").isEmpty {
            lines.append("Assignee: " + filters.strings("assigned_to").map { directory.member($0) }.joined(separator: ", "))
        }
        if !filters.strings("team_ids").isEmpty {
            lines.append("Team (or a member of it): " + filters.strings("team_ids").map { directory.team($0) }.joined(separator: ", "))
        }
        if !filters.strings("pipeline_ids").isEmpty {
            lines.append("Pipeline: " + filters.strings("pipeline_ids").map { directory.pipeline($0) }.joined(separator: ", "))
        }
        if !filters.strings("stage_ids").isEmpty {
            lines.append("Stage: " + filters.strings("stage_ids").map { directory.stage($0) }.joined(separator: ", "))
        }
        if !filters.strings("campaign_ids").isEmpty { lines.append("Attributed to \(filters.strings("campaign_ids").count) campaigns") }
        if !filters.text("contact_id").isEmpty { lines.append("Contact: " + (linked[filters.text("contact_id")] ?? "the linked contact")) }
        if !filters.text("deal_id").isEmpty { lines.append("Deal: " + (linked[filters.text("deal_id")] ?? "the linked deal")) }
        if let low = number(filters["min_value"]) { lines.append("Value at least \(low.formatted())") }
        if let high = number(filters["max_value"]) { lines.append("Value at most \(high.formatted())") }
        let ranges: [(String, String)] = [("due_after", "Due on or after"), ("due_before", "Due on or before"),
                                          ("close_after", "Closing on or after"), ("close_before", "Closing on or before"),
                                          ("created_after", "Created on or after"), ("created_before", "Created on or before")]
        for (key, label) in ranges {
            if let day = date(filters[key]) { lines.append("\(label) \(day.formatted(date: .abbreviated, time: .omitted))") }
        }
        if filters.flag("overdue") { lines.append("Overdue and still open") }
        return lines
    }
}

/// Names for the ids a list shows, read once per workspace. A name it cannot find says so.
struct CRMDirectory {
    var members: [String: String] = [:]
    var teams: [String: String] = [:]
    var pipelines: [String: String] = [:]
    var stages: [String: String] = [:]
    /// Set once read; before that a missing name is blank rather than called removed.
    var ready = false
    /// Which lists were read to their end; only those may call a missing name removed.
    var membersComplete = false
    var teamsComplete = false
    var pipelinesComplete = false

    func member(_ id: String) -> String { members[id] ?? missing(membersComplete) }
    func team(_ id: String) -> String { teams[id] ?? missing(teamsComplete) }
    func pipeline(_ id: String) -> String { pipelines[id] ?? missing(pipelinesComplete) }
    func stage(_ id: String) -> String { stages[id] ?? missing(pipelinesComplete) }

    static let unknown = "Name unavailable"

    private func missing(_ complete: Bool) -> String {
        guard ready else { return "" }
        return complete ? WorkspaceSource.removed : Self.unknown
    }

    @MainActor
    static func load(_ api: APIClient) async -> CRMDirectory {
        var directory = CRMDirectory()
        if let read = try? await WorkspaceSource.members.query.fetchEvery(api) {
            for row in read.rows { directory.members[row.text("user_id")] = WorkspaceSource.members.name(row) }
            directory.membersComplete = read.complete
        }
        if let read = try? await WorkspaceSource.teams.query.fetchEvery(api) {
            for row in read.rows { directory.teams[row.recordID] = row.displayTitle }
            directory.teamsComplete = read.complete
        }
        if let pipes: [CRMPipeline] = try? await api.get("crm/pipelines") {
            for pipe in pipes {
                directory.pipelines[pipe.id] = pipe.name
                for stage in pipe.stages ?? [] { directory.stages[stage.id] = stage.name }
            }
            directory.pipelinesComplete = true
        }
        directory.ready = true
        return directory
    }
}

// MARK: - Task selection

/// Ticked rows, or every filter match minus unticked rows; only the latter reaches past loaded pages, so it is sent as the filter.
struct CRMTaskSelection: Equatable {
    var all = false
    var ids: [String] = []
    var excluded: [String] = []

    /// An id list is one request body on the server (`maxTaskBulkBatch`).
    static let explicitLimit = 1000
    /// A select-all is refused past this many matches (`models.MaxTaskBulkSelection`).
    static let matchingLimit = 50000

    static func matching() -> Self { .init(all: true) }

    func contains(_ id: String) -> Bool { all ? !excluded.contains(id) : ids.contains(id) }

    /// How many tasks it covers. Once every match is loaded, an unticked row that no longer matches stops counting.
    func count(total: Int, loaded: [String], complete: Bool) -> Int {
        guard all else { return ids.count }
        let stillThere = complete ? excluded.filter { loaded.contains($0) }.count : excluded.count
        return max(total - stillThere, 0)
    }

    /// Ticks or unticks one row; false when ticking it would pass the id-list limit.
    mutating func toggle(_ id: String) -> Bool {
        if all {
            if let index = excluded.firstIndex(of: id) { excluded.remove(at: index) } else { excluded.append(id) }
            return true
        }
        if let index = ids.firstIndex(of: id) { ids.remove(at: index); return true }
        guard ids.count < Self.explicitLimit else { return false }
        ids.append(id)
        return true
    }

    /// Ticks every loaded row up to the limit; false when some were left out.
    mutating func addLoaded(_ loaded: [String]) -> Bool {
        let fresh = Self.unique(loaded).filter { !ids.contains($0) }
        let room = max(Self.explicitLimit - ids.count, 0)
        ids += fresh.prefix(room)
        return fresh.count <= room
    }

    /// Ids in their first order, without blanks or repeats.
    static func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// How many of `group` the selection covers.
    func selectedCount(in group: [String]) -> Int { group.filter { contains($0) }.count }

    /// Toggles a group of loaded rows; returns false, changing nothing, when the group would exceed the limit.
    mutating func toggleGroup(_ group: [String]) -> Bool {
        let members = Self.unique(group)
        guard !members.isEmpty else { return true }
        let on = members.allSatisfy { contains($0) }
        let drop = Set(members)
        if all {
            if on {
                let fresh = members.filter { !excluded.contains($0) }
                guard excluded.count + fresh.count <= Self.matchingLimit else { return false }
                excluded += fresh
            } else {
                excluded.removeAll { drop.contains($0) }
            }
            return true
        }
        if on {
            ids.removeAll { drop.contains($0) }
            return true
        }
        let fresh = members.filter { !ids.contains($0) }
        guard ids.count + fresh.count <= Self.explicitLimit else { return false }
        ids += fresh
        return true
    }
}

// MARK: - List

struct CRMRecords: View {
    @Environment(AppEnvironment.self) private var env
    let kind: CRMRecordKind
    @State private var filters: WorkspaceDocument
    @State private var selection = CRMTaskSelection()
    @State private var selecting = false
    @State private var limitNotice: String?
    @State private var outcome: String?
    @State private var directory = CRMDirectory()
    @AppStorage("crm.tasks.layout") private var layout: CRMTaskLayout = .list

    init(kind: CRMRecordKind, filter: WorkspaceDocument = [:]) {
        self.kind = kind
        _filters = State(initialValue: CRMFilterBody.cleaned(filter))
    }

    private var canManage: Bool { env.session.canAct(.manageContacts) }

    var body: some View {
        // Its filters hold this workspace's ids, so a switch ends the list instead of retargeting it.
        list
            .crmWorkspaceBound()
            .onChange(of: env.session.currentOrgID) { endSelection() }
        .onChange(of: canManage) { if !canManage { endSelection() } }
        .task(id: env.session.currentOrgID) {
            let owner = env.session.workspaceOwner
            let loaded = await CRMDirectory.load(env.api)
            guard !Task.isCancelled, owner == env.session.workspaceOwner else { return }
            directory = loaded
        }
    }

    private var list: some View {
        WorkspaceScreen(kind.rawValue.workspaceLabel, .init("\(kind.path)/search", query: ["limit": "100"], search: filters)) { page, load in
            let total = page.root.object("pagination").int("total", page.rows.count)
            let active = CRMFilterBody.activeCount(filters)
            Section {
                if canManage && !selecting {
                    NavigationLink("New \(kind.noun)") {
                        CRMRecordEditor(kind: kind, saved: load.reload)
                    }
                }
                NavigationLink {
                    CRMFilters(kind: kind, fields: filters) { data in
                        endSelection()
                        filters = data
                    }
                } label: {
                    LabeledContent(active == 0 ? "Filter" : "Filters (\(active))", value: kind.sort(filters).label)
                }
                if active > 0 {
                    Button("Clear filters") {
                        endSelection()
                        filters = filters.only(Array(CRMFilterBody.orderKeys))
                    }
                }
                NavigationLink {
                    CRMRecordSummary(kind: kind, filters: filters, directory: directory)
                } label: {
                    LabeledContent("Summary", value: "\(total.formatted()) \(total == 1 ? kind.noun : kind.rawValue)")
                }
                if kind == .tasks && canManage {
                    Button(selecting ? "Done selecting" : "Select tasks") {
                        if selecting { endSelection() } else { selecting = true }
                    }
                }
                if let outcome { Text(outcome).font(.footnote).foregroundStyle(.secondary) }
                if kind == .tasks {
                    Picker("Layout", selection: $layout) {
                        ForEach(CRMTaskLayout.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(page.next.isEmpty ? "All \(total.formatted()) matching are shown." : "Showing \(page.rows.count.formatted()) of \(total.formatted()) matching. Load more at the end, or narrow the filters.")
                    if kind == .tasks && layout == .byDue {
                        Text(page.next.isEmpty
                             ? "Grouped by due day in your time zone."
                             : "Groups hold only the \(page.rows.count.formatted()) loaded tasks. Load more to place the rest.")
                    }
                }
            }
            if selecting && kind == .tasks { selectionSection(page: page, total: total) }
            let empty = active == 0 ? "No \(kind.rawValue) yet." : "No \(kind.rawValue) match these filters."
            if kind == .tasks && layout == .byDue {
                dueSections(page.rows, empty: empty)
            } else {
                WorkspaceRows(page.rows, empty: empty) { row in recordRow(row) }
            }
        }
        .alert("Selection limit", isPresented: Binding(get: { limitNotice != nil }, set: { if !$0 { limitNotice = nil } })) {
            Button("OK") {}
        } message: { Text(limitNotice ?? "") }
    }

    @ViewBuilder
    private func selectionSection(page: WorkspacePage, total: Int) -> some View {
        let loaded = CRMTaskSelection.unique(page.rows.map(\.recordID))
        let count = selection.count(total: total, loaded: loaded, complete: page.next.isEmpty)
        let tooMany = selection.all && count > CRMTaskSelection.matchingLimit
        let plan = CRMTaskBulkPlan(selection: selection, filters: filters, shownCount: count, orgID: env.session.currentOrgID)
        Section {
            LabeledContent("Selected", value: count.formatted())
            if selection.all {
                Text(selection.excluded.isEmpty
                     ? "Every task matching the filters, including ones not loaded yet. Tap a row to leave it out."
                     : "Every task matching the filters except the \(selection.excluded.count.formatted()) you unticked.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Tick rows one by one instead") { selection = .init() }
            } else {
                if total > 0 {
                    Button("Select all \(total.formatted()) matching") { selection = .matching() }
                        .disabled(total > CRMTaskSelection.matchingLimit)
                }
                if !loaded.isEmpty && !loaded.allSatisfy(selection.contains) {
                    Button("Tick the \(loaded.count.formatted()) loaded") {
                        if !selection.addLoaded(loaded) {
                            limitNotice = "Only the first \(CRMTaskSelection.explicitLimit.formatted()) were ticked. Select all matching to go past that."
                        }
                    }
                }
            }
            if count > 0 || selection.all {
                Button("Clear selection") { selection = .init() }
            }
            NavigationLink {
                CRMBulkTaskReview(plan: plan, action: .update, directory: directory, finished: finished)
            } label: {
                Label("Change status or priority", systemImage: "slider.horizontal.3")
            }
            .disabled(count == 0 || tooMany)
            NavigationLink {
                CRMBulkTaskReview(plan: plan, action: .delete, directory: directory, finished: finished)
            } label: {
                Label("Delete selected", systemImage: "trash").foregroundStyle(count == 0 || tooMany ? Color.secondary : WTheme.negative)
            }
            .disabled(count == 0 || tooMany)
        } header: {
            Text("Bulk changes")
        } footer: {
            if tooMany {
                Text("More than \(CRMTaskSelection.matchingLimit.formatted()) tasks match. Narrow the filters to change them at once.")
            } else {
                Text("Changing a filter or the workspace ends the selection. You review the exact tasks and changes before anything is sent.")
            }
        }
    }

    @ViewBuilder
    private func recordRow(_ row: WorkspaceDocument) -> some View {
        if selecting && kind == .tasks {
            Button {
                if !selection.toggle(row.recordID) {
                    limitNotice = "Up to \(CRMTaskSelection.explicitLimit.formatted()) tasks can be ticked one by one. Select all matching to go past that."
                }
            } label: {
                taskRow(row, symbol: selection.contains(row.recordID) ? "checkmark.circle.fill" : "circle")
            }
            .disabled(row.recordID.isEmpty)
            .accessibilityAddTraits(selection.contains(row.recordID) ? .isSelected : [])
        } else {
            NavigationLink { CRMRecordDetails(kind: kind, id: row.recordID) } label: {
                if kind == .tasks { taskRow(row, symbol: nil) } else { dealRow(row) }
            }
        }
    }

    /// The loaded rows in due-date groups, each with a count and, while selecting, a toggle for the group.
    @ViewBuilder
    private func dueSections(_ rows: [WorkspaceDocument], empty: String) -> some View {
        let groups = CRMTaskDueGrouping.groups(rows)
        if groups.isEmpty {
            Section { Text(empty).foregroundStyle(.secondary) }
        } else {
            ForEach(groups) { group in
                Section {
                    if selecting { groupToggle(group) }
                    ForEach(group.rows) { item in recordRow(item.row) }
                } header: {
                    HStack {
                        Text(group.bucket.title).foregroundStyle(group.bucket.color)
                        Spacer()
                        Text(group.rows.count.formatted()).monospacedDigit()
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(group.bucket.title), \(group.rows.count.formatted()) loaded \(group.rows.count == 1 ? "task" : "tasks")")
                    .accessibilityAddTraits(.isHeader)
                }
            }
        }
    }

    /// Ticks or unticks only this group's loaded rows; it never reaches tasks that are not loaded.
    private func groupToggle(_ group: CRMTaskDueGroup) -> some View {
        let ids = group.ids
        let picked = selection.selectedCount(in: ids)
        let on = !ids.isEmpty && picked == ids.count
        let symbol = on ? "checkmark.circle.fill" : picked > 0 ? "minus.circle.fill" : "circle"
        let verb = selection.all ? (on ? "Leave out" : "Include") : (on ? "Untick" : "Tick")
        let noun = ids.count == 1 ? "loaded task" : "loaded tasks"
        return Button {
            guard !selection.toggleGroup(ids) else { return }
            limitNotice = selection.all
                ? "Leaving out these \(ids.count.formatted()) would pass the \(CRMTaskSelection.matchingLimit.formatted()) limit, so nothing changed."
                : "Ticking these \(ids.count.formatted()) would pass the \(CRMTaskSelection.explicitLimit.formatted()) you can tick one by one, so nothing changed. Select all matching instead."
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .foregroundStyle(WTheme.accentDeep)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(verb) the \(ids.count.formatted()) \(noun) in \(group.bucket.title)")
                    Text("\(picked.formatted()) of \(ids.count.formatted()) selected. Tasks not loaded yet are not changed.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .disabled(ids.isEmpty)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func taskRow(_ row: WorkspaceDocument, symbol: String?) -> some View {
        let due = CRMFilterBody.date(row["due_date"])
        let done = ["completed", "cancelled"].contains(row.text("status"))
        let overdue = !done && (due.map { $0 < .now } ?? false)
        var parts = [row.text("priority").workspaceLabel, row.text("type")]
        if let due { parts.append((overdue ? "Overdue, due " : "Due ") + due.formatted(date: .abbreviated, time: .shortened)) }
        if !row.text("assigned_to").isEmpty { parts.append(directory.member(row.text("assigned_to"))) }
        if !row.text("assigned_team_id").isEmpty { parts.append(directory.team(row.text("assigned_team_id"))) }
        return WorkspaceRow(row.displayTitle, parts.filter { !$0.trimmedField.isEmpty }.joined(separator: " · "),
                            symbol: symbol, color: overdue ? WTheme.negative : WTheme.accentDeep,
                            value: row.text("status").workspaceLabel)
    }

    private func dealRow(_ row: WorkspaceDocument) -> some View {
        var parts: [String] = []
        let stage = row.object("stage").text("name", directory.stages[row.text("stage_id")] ?? "")
        parts.append(stage)
        parts.append(row.object("contact").displayTitle)
        if let value = CRMFilterBody.number(row["value"]) { parts.append(CRMFormat.currency(value, code: row.text("currency"))) }
        if let close = CRMFilterBody.date(row["expected_close_date"]) { parts.append("Closes " + close.formatted(date: .abbreviated, time: .omitted)) }
        if !row.text("assigned_to").isEmpty { parts.append(directory.member(row.text("assigned_to"))) }
        return WorkspaceRow(row.displayTitle, parts.filter { !$0.trimmedField.isEmpty }.joined(separator: " · "),
                            value: row.text("status").workspaceLabel)
    }

    private func finished(_ plan: CRMTaskBulkPlan, _ message: String) {
        outcome = message
        if selection == plan.selection && filters == plan.filters { selection = .init() }
    }

    private func endSelection() {
        selecting = false
        selection = .init()
    }
}

// MARK: - Bulk review

/// What the member chose on the list, frozen when they open the review.
struct CRMTaskBulkPlan {
    let selection: CRMTaskSelection
    let filters: WorkspaceDocument
    let shownCount: Int
    let orgID: String?
}

private struct CRMBulkTaskReview: View {
    enum Action { case update, delete }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let plan: CRMTaskBulkPlan
    let action: Action
    let directory: CRMDirectory
    let finished: (CRMTaskBulkPlan, String) -> Void

    @State private var status = ""
    @State private var priority = ""
    @State private var scope: Scope?
    @State private var issue: String?
    @State private var linked: [String: String] = [:]
    @State private var provider: String?
    /// The body sent first; a retry after a fresh sign-in sends exactly this again.
    @State private var sent: WorkspaceDocument?
    @State private var result: String?
    /// The last attempt ended without a clear answer, so it may have been applied in part.
    @State private var unclear: String?
    @State private var revision = 0

    /// The selection resolved just now: a fixed id list when the matches fit in one, else the filter.
    struct Scope {
        let id = UUID()
        var body: WorkspaceDocument
        /// The fewest it covers; `upper` the most, when unticked rows may have stopped matching.
        var count: Int
        var upper: Int
        var fixed: Bool
        var matchedNow: Int?

        init(body: WorkspaceDocument, count: Int, upper: Int? = nil, fixed: Bool, matchedNow: Int? = nil) {
            self.body = body
            self.count = count
            self.upper = upper ?? count
            self.fixed = fixed
            self.matchedNow = matchedNow
        }

        var approximate: Bool { upper != count }
    }

    private var changes: WorkspaceDocument {
        var fields: WorkspaceDocument = [:]
        if !status.isEmpty { fields["status"] = .string(status) }
        if !priority.isEmpty { fields["priority"] = .string(priority) }
        return fields
    }

    private static func changeLine(_ fields: WorkspaceDocument) -> String {
        var parts: [String] = []
        if !fields.text("status").isEmpty { parts.append("status to \(fields.text("status").workspaceLabel)") }
        if !fields.text("priority").isEmpty { parts.append("priority to \(fields.text("priority").workspaceLabel)") }
        return "Set " + parts.joined(separator: " and ")
    }

    var body: some View {
        Form {
            if let result {
                Section {
                    Label(result, systemImage: "checkmark.circle.fill").foregroundStyle(WTheme.positive)
                    Button("Done") { dismiss() }
                }
            }
            scopeSection
            if action == .update {
                Section {
                    Picker("Status", selection: $status) {
                        Text("Keep as is").tag("")
                        ForEach(CRMRecordKind.tasks.statuses, id: \.self) { Text($0.workspaceLabel).tag($0) }
                    }
                    Picker("Priority", selection: $priority) {
                        Text("Keep as is").tag("")
                        ForEach(CRMRecordKind.priorities, id: \.self) { Text($0.workspaceLabel).tag($0) }
                    }
                } header: {
                    Text("Change")
                } footer: {
                    Text(status == "completed" ? "Completing a task stamps when it was done and logs it on the linked contact." : "Choose at least one change.")
                }
                .disabled(sent != nil || result != nil)
            }
            if let scope, result == nil {
                Section {
                    if let unclear {
                        Label(unclear, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(WTheme.warning)
                    }
                    if !env.session.canAct(.manageContacts) {
                        Text("Your role no longer lets you change tasks.").foregroundStyle(.secondary)
                    } else if action == .update {
                        // The exact change shown is the one sent, fixed when the button is tapped.
                        let fields = sent?.only(["status", "priority"]) ?? changes
                        let line = Self.changeLine(fields)
                        WorkspaceButton("\(fields.isEmpty ? "Apply" : line) on \(scopeWords(scope))", symbol: "checkmark.circle",
                                        confirmation: "\(unclear == nil ? "" : "The last attempt may have gone through. ")\(line) on \(scopeWords(scope))?") {
                            try await submit(scope, fields: fields)
                        }
                        .disabled(fields.isEmpty || scope.upper == 0)
                    } else {
                        WorkspaceButton("Delete \(scopeWords(scope))", symbol: "trash", destructive: true,
                                        confirmation: "\(unclear == nil ? "" : "The last attempt may have gone through. ")Permanently delete \(scopeWords(scope))?\(provider.map { " They are deleted in \($0) too." } ?? "") This can't be undone.") {
                            try await submit(scope, fields: [:])
                        }
                        .disabled(scope.upper == 0)
                    }
                }
            }
        }
        .navigationTitle(action == .update ? "Change tasks" : "Delete tasks")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: revision) { await resolve() }
        .onChange(of: env.session.currentOrgID) { scope = nil; dismiss() }
        .onChange(of: env.session.user?.id) { scope = nil; dismiss() }
        .onChange(of: env.session.canAct(.manageContacts)) { scope = nil; revision += 1 }
    }

    @ViewBuilder private var scopeSection: some View {
        Section {
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                Button("Count again") { revision += 1 }
            } else if let scope {
                LabeledContent("Tasks", value: scope.approximate ? "\(scope.count.formatted()) to \(scope.upper.formatted())" : scope.count.formatted())
                Text(scopeDetail(scope)).font(.footnote).foregroundStyle(.secondary)
                if plan.selection.all, scope.matchedNow != nil, !scope.approximate, scope.count != plan.shownCount {
                    Label("The list showed \(plan.shownCount.formatted()); \(scope.count.formatted()) match now because teammates changed tasks.",
                          systemImage: "info.circle")
                        .font(.footnote)
                }
                if scope.upper == 0 {
                    Text("Nothing is left to change. Go back and choose again.").foregroundStyle(.secondary)
                }
            } else {
                HStack { ProgressView(); Text("Counting the selection").foregroundStyle(.secondary) }
                    .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Applies to")
        }
        if plan.selection.all {
            Section("Filters") {
                let lines = CRMFilterBody.describe(plan.filters, kind: .tasks, directory: directory, linked: linked)
                if lines.isEmpty { Text("No filters: every task in the workspace.") }
                ForEach(lines, id: \.self) { Text($0) }
            }
        }
    }

    private func scopeWords(_ scope: Scope) -> String {
        if scope.approximate { return "\(scope.count.formatted()) to \(scope.upper.formatted()) tasks" }
        return "\(scope.count.formatted()) \(scope.count == 1 ? "task" : "tasks")"
    }

    private func scopeDetail(_ scope: Scope) -> String {
        if !plan.selection.all { return "The tasks you ticked. Any a teammate deleted since are skipped." }
        let left = plan.selection.excluded.isEmpty ? "" : " The \(plan.selection.excluded.count.formatted()) you unticked are left out."
        if scope.fixed { return "Every task matching the filters below, fixed to that list now, so tasks added later are not touched.\(left)" }
        let range = scope.approximate ? " Some you unticked may no longer match, so the exact number is only known when it runs." : ""
        return "Every task matching the filters below at the moment it runs. Tasks that start or stop matching before then are included or left out.\(left)\(range)"
    }

    /// Counts the selection again just before it is confirmed, so a stale count never widens the write.
    private func resolve() async {
        // An earlier count is not offered while this one runs.
        scope = nil
        issue = nil
        let owner = env.session.workspaceOwner
        do {
            if let settings: CRMSettingsSummary = try? await env.api.get("crm/settings"), settings.isExternal {
                provider = CRMProviderName.label(settings.provider)
            }
            await resolveLinked()
            let resolved = try await resolveScope()
            guard !Task.isCancelled, owner == env.session.workspaceOwner else { return }
            scope = resolved
        } catch is CancellationError {
            return
        } catch {
            guard owner == env.session.workspaceOwner else { return }
            issue = error.localizedDescription
        }
    }

    private static let countMissing = WorkspaceIssue("The server didn't say how many tasks match, so nothing can be changed safely. Count again.")
    private static let changedWhileCounting = WorkspaceIssue("Tasks changed while they were being counted, so the selection couldn't be pinned down. Count again.")

    private static func total(_ root: WorkspaceDocument) -> Int? {
        guard case .number(let value) = root.object("pagination")["total"] else { return nil }
        let total = NSDecimalNumber(decimal: value).intValue
        return total >= 0 ? total : nil
    }

    private func resolveScope() async throws -> Scope {
        let selection = plan.selection
        guard selection.all else {
            guard selection.ids.count <= CRMTaskSelection.explicitLimit else {
                throw WorkspaceIssue("More than \(CRMTaskSelection.explicitLimit.formatted()) tasks are ticked. Go back and select all matching instead.")
            }
            return Scope(body: ["tasks": .strings(selection.ids)], count: selection.ids.count, fixed: true)
        }
        let query = WorkspaceQuery("crm/tasks/search", query: ["limit": "200"], search: plan.filters)
        let first = try await query.fetch(env.api)
        guard let total = Self.total(first.root) else { throw Self.countMissing }
        let excluded = Set(selection.excluded)
        // Small enough to pin down: send the ids themselves, so nothing that starts matching later is touched.
        if total <= CRMTaskSelection.explicitLimit + excluded.count {
            let kept = try await readAll(query, first: first, total: total).filter { !excluded.contains($0) }
            if kept.count <= CRMTaskSelection.explicitLimit {
                return Scope(body: ["tasks": .strings(kept)], count: kept.count, fixed: true, matchedNow: total)
            }
            return filterScope(count: kept.count, upper: kept.count, total: total)
        }
        let low = max(total - excluded.count, 0)
        guard low <= CRMTaskSelection.matchingLimit else {
            throw WorkspaceIssue("\(total.formatted()) tasks match now, more than the \(CRMTaskSelection.matchingLimit.formatted()) one change can cover. Go back and narrow the filters.")
        }
        return filterScope(count: low, upper: total, total: total)
    }

    private func filterScope(count: Int, upper: Int, total: Int) -> Scope {
        var body: WorkspaceDocument = ["all": .bool(true), "filters": .object(plan.filters)]
        if !plan.selection.excluded.isEmpty { body["exclude"] = .strings(plan.selection.excluded) }
        return Scope(body: body, count: count, upper: upper, fixed: false, matchedNow: total)
    }

    /// Every matching id, or a throw when offset pages repeat, skip, loop or disagree on the total.
    private func readAll(_ query: WorkspaceQuery, first: WorkspacePage, total: Int) async throws -> [String] {
        var page = first
        var ids: [String] = []
        var seen = Set<String>()
        var cursors = Set<String>()
        let maxPages = total / 200 + 2
        var pages = 1
        while true {
            for id in page.rows.map(\.recordID) {
                guard !id.isEmpty, seen.insert(id).inserted else { throw Self.changedWhileCounting }
                ids.append(id)
            }
            if page.next.isEmpty { break }
            guard pages < maxPages, cursors.insert(page.next).inserted else { throw Self.changedWhileCounting }
            try Task.checkCancellation()
            page = try await query.fetch(env.api, cursor: page.next)
            guard Self.total(page.root) == total else { throw Self.changedWhileCounting }
            pages += 1
        }
        guard ids.count == total else { throw Self.changedWhileCounting }
        return ids
    }

    private func resolveLinked() async {
        var names: [String: String] = [:]
        let contactID = plan.filters.text("contact_id")
        if !contactID.isEmpty, let row: WorkspaceValue = try? await env.api.get("contacts/\(contactID)") { names[contactID] = row.record.displayTitle }
        let dealID = plan.filters.text("deal_id")
        if !dealID.isEmpty, let row: WorkspaceValue = try? await env.api.get("crm/deals/\(dealID)") { names[dealID] = row.record.displayTitle }
        linked = names
    }

    /// Whether a failure may still have changed tasks: no answer, a timeout or a server fault.
    private static func unclearOutcome(_ error: Error) -> Bool {
        switch error {
        case is URLError: return true
        case let failure as APIError:
            switch failure {
            case .network, .decoding: return true
            case .server(let status, _): return status >= 500 || status == 408
            default: return false
            }
        default: return false
        }
    }

    private func submit(_ chosen: Scope, fields: WorkspaceDocument) async throws {
        guard result == nil else { return }
        guard chosen.id == scope?.id else {
            throw WorkspaceIssue("The selection was counted again, so nothing was sent. Review the new count and confirm again.")
        }
        guard env.session.currentOrgID == plan.orgID else {
            throw WorkspaceIssue("The workspace changed, so nothing was changed. Open the list again in this workspace.")
        }
        guard env.session.canAct(.manageContacts) else { throw WorkspaceIssue("Your role no longer lets you change tasks.") }
        let body = sent ?? (action == .update ? chosen.body.merging(fields) { $1 } : chosen.body)
        if action == .update && body["status"] == nil && body["priority"] == nil { return }
        sent = body
        do {
            let response = try await env.api.change(action == .update ? .patch : .delete, "crm/tasks", body)
            LiveSignal.send(env, LiveCRMPatch.tasks, LiveCRMPatch.taskChange, orgID: plan.orgID)
            let affected = response.record.int("affected")
            let verb = action == .update ? "Changed" : "Deleted"
            let noun = affected == 1 ? "task" : "tasks"
            let message = affected >= chosen.count && !chosen.approximate
                ? "\(verb) \(affected.formatted()) \(noun)."
                : "\(verb) \(affected.formatted()) \(noun). Any others were deleted by a teammate, already in that state or no longer matching."
            unclear = nil
            result = message
            finished(plan, message)
        } catch let failure as APIError where failure.code == "reauth_required" {
            throw failure
        } catch {
            // Count again before anything is sent a second time; the old count is not offered meanwhile.
            sent = nil
            scope = nil
            if Self.unclearOutcome(error) {
                unclear = "The last attempt got no clear answer and may have \(action == .update ? "changed" : "deleted") some tasks"
                    + (provider.map { " here and in \($0)" } ?? "") + ". The count below was taken after it."
            }
            revision += 1
            if let provider {
                throw WorkspaceIssue(error.localizedDescription + " Check the tasks in \(provider) before trying again, since it may have taken part of the change.")
            }
            throw error
        }
    }
}

// MARK: - Summary

/// The server's totals over the whole filtered set, with stage names instead of ids.
private struct CRMRecordSummary: View {
    @Environment(AppEnvironment.self) private var env
    let kind: CRMRecordKind
    let filters: WorkspaceDocument
    let directory: CRMDirectory
    @State private var summary: WorkspaceDocument?
    @State private var issue: String?
    @State private var revision = 0

    var body: some View {
        List {
            if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { revision += 1 }
                }
            }
            if let summary {
                if kind == .tasks { tasks(summary) } else { deals(summary) }
                let lines = CRMFilterBody.describe(filters, kind: kind, directory: directory)
                Section("Filters") {
                    if lines.isEmpty { Text("None: every \(kind.noun) in the workspace.") }
                    ForEach(lines, id: \.self) { Text($0) }
                }
            }
        }
        .overlay { if summary == nil && issue == nil { ProgressView() } }
        .navigationTitle("Summary")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: revision) { await load() }
    }

    private func load() async {
        let owner = env.session.workspaceOwner
        do {
            let value = try await env.api.change(.post, "\(kind.path)/summary", filters)
            guard owner == env.session.workspaceOwner else { return }
            summary = value.record
            issue = nil
        } catch is CancellationError {
        } catch {
            guard owner == env.session.workspaceOwner else { return }
            issue = error.localizedDescription
        }
    }

    @ViewBuilder private func tasks(_ row: WorkspaceDocument) -> some View {
        Section {
            LabeledContent("Matching", value: row.int("total").formatted())
            LabeledContent("Pending", value: row.int("pending_count").formatted())
            LabeledContent("In progress", value: row.int("in_progress_count").formatted())
            LabeledContent("Completed", value: row.int("completed_count").formatted())
            LabeledContent("Cancelled", value: row.int("cancelled_count").formatted())
        }
        Section {
            LabeledContent("Overdue", value: row.int("overdue_count").formatted())
            LabeledContent("High or urgent", value: row.int("high_priority_count").formatted())
        } footer: {
            Text("Overdue counts open tasks whose due time has passed.")
        }
    }

    @ViewBuilder private func deals(_ row: WorkspaceDocument) -> some View {
        let code = row.text("currency")
        let mixed = row.flag("mixed_currency")
        Section {
            LabeledContent("Matching", value: row.int("total").formatted())
            LabeledContent("Open", value: "\(row.int("open_count").formatted()) · \(money(row["open_value"], code))")
            LabeledContent("Won", value: "\(row.int("won_count").formatted()) · \(money(row["won_value"], code))")
            LabeledContent("Lost", value: "\(row.int("lost_count").formatted()) · \(money(row["lost_value"], code))")
        } footer: {
            if mixed { Text("These deals use more than one currency, so the sums add amounts as entered without converting.") }
        }
        let stages = row.rows("stages")
        if !stages.isEmpty {
            Section("Open deals by stage") {
                ForEach(stages.indices, id: \.self) { index in
                    let stage = stages[index]
                    LabeledContent(directory.stage(stage.text("stage_id")),
                                   value: "\(stage.int("count").formatted()) · \(money(stage["value"], code))")
                }
            }
        }
    }

    private func money(_ value: WorkspaceValue?, _ code: String) -> String {
        CRMFormat.currency(CRMFilterBody.number(value) ?? 0, code: code)
    }
}

// MARK: - Filter editor

private struct CRMFilters: View {
    @Environment(AppEnvironment.self) private var env
    let kind: CRMRecordKind
    @State private var data: WorkspaceDocument
    let applied: (WorkspaceDocument) -> Void

    init(kind: CRMRecordKind, fields: WorkspaceDocument, applied: @escaping (WorkspaceDocument) -> Void) {
        self.kind = kind
        self.applied = applied
        _data = State(initialValue: fields)
    }

    private var order: Binding<String> {
        Binding(get: { kind.sort(data).id }, set: { id in
            guard let sort = kind.sorts.first(where: { $0.id == id }) else { return }
            data["sort_by"] = .string(sort.by)
            data["reverse"] = .bool(sort.reverse)
        })
    }

    var body: some View {
        let problem = CRMFilterBody.rangeProblem(data, kind: kind)
        WorkspaceEditor("Filters", submit: "Apply", valid: problem == nil, save: { applied(CRMFilterBody.cleaned(data)) }) {
            Section {
                TextField(kind == .tasks ? "Title contains" : "Name contains", text: $data.string("query"))
                WorkspaceChecks(title: "Status", options: kind.statuses.map { ($0, $0.workspaceLabel) }, selected: $data.strings("statuses"))
                Picker("Order", selection: order) {
                    ForEach(kind.sorts) { Text($0.label).tag($0.id) }
                }
            }
            Section {
                WorkspaceSelection(title: "Assignees", source: .members, multiple: true, selected: $data.strings("assigned_to"))
                if kind == .tasks {
                    WorkspaceSelection(title: "Teams", source: .teams, multiple: true, selected: $data.strings("team_ids"))
                }
            } header: {
                Text("People")
            } footer: {
                if kind == .tasks { Text("A team matches tasks assigned to it and tasks assigned to any of its members.") }
            }
            if kind == .deals { dealFacets } else { taskFacets }
            if let problem {
                Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
            }
            Section {
                Button("Reset filters", role: .destructive) { data = [:] }
            }
        }
    }

    @ViewBuilder private var dealFacets: some View {
        Section("Pipeline") {
            WorkspaceSelection(title: "Pipelines", source: .pipelines, multiple: true, selected: $data.strings("pipeline_ids"))
                .onChange(of: data.strings("pipeline_ids")) { data["stage_ids"] = nil }
            if data.strings("pipeline_ids").count == 1, let pipeline = data.strings("pipeline_ids").first {
                WorkspaceSelection(title: "Stages", source: .stages(pipeline), multiple: true, selected: $data.strings("stage_ids"))
                    .id(pipeline)
            }
            if env.session.can(.viewCampaigns) {
                WorkspaceSelection(title: "Campaigns", source: .campaigns, multiple: true, selected: $data.strings("campaign_ids"))
            }
        }
        Section("Value") {
            WorkspaceFields(data: $data, fields: [.init("min_value", "Minimum", .decimal), .init("max_value", "Maximum", .decimal)])
        }
        Section {
            CRMDayBound(title: "Closing on or after", value: $data["close_after"], edge: .start)
            CRMDayBound(title: "Closing on or before", value: $data["close_before"], edge: .end)
            CRMDayBound(title: "Created on or after", value: $data["created_after"], edge: .start)
            CRMDayBound(title: "Created on or before", value: $data["created_before"], edge: .end)
        } header: {
            Text("Dates")
        } footer: {
            Text("Days include all of that day in your time zone.")
        }
    }

    @ViewBuilder private var taskFacets: some View {
        Section("Task") {
            WorkspaceChecks(title: "Priorities", options: CRMRecordKind.priorities.map { ($0, $0.workspaceLabel) }, selected: $data.strings("priorities"))
            WorkspaceSelection(title: "Task types", source: .taskTypes, multiple: true, selected: $data.strings("types"))
            WorkspaceSelection(title: "Contact", source: .contacts, selected: $data.singleID("contact_id"))
            WorkspaceSelection(title: "Deal", source: .deals, selected: $data.singleID("deal_id"))
        }
        Section {
            Toggle("Overdue only", isOn: $data.flag("overdue"))
            CRMDayBound(title: "Due on or after", value: $data["due_after"], edge: .start)
            CRMDayBound(title: "Due on or before", value: $data["due_before"], edge: .end)
        } header: {
            Text("Due")
        } footer: {
            Text("Overdue means past due and not completed or cancelled. Days include all of that day in your time zone.")
        }
    }
}

/// A day-granular bound sent as an instant: the start of the day for "after", its last second for "before".
private struct CRMDayBound: View {
    enum Edge { case start, end }
    let title: String
    @Binding var value: WorkspaceValue?
    let edge: Edge

    private var day: Date? { CRMFilterBody.date(value) }

    private func set(_ date: Date) {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: date)
        let instant = edge == .start ? start : (calendar.date(byAdding: .day, value: 1, to: start) ?? start).addingTimeInterval(-1)
        value = .string(instant.ISO8601Format())
    }

    var body: some View {
        Toggle(title, isOn: Binding(get: { day != nil }, set: { on in
            if on { set(.now) } else { value = nil }
        }))
        if let day {
            DatePicker(title, selection: Binding(get: { day }, set: set), displayedComponents: [.date])
                .labelsHidden()
        }
    }
}

// MARK: - Details and editor

struct CRMRecordDetails: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let kind: CRMRecordKind
    let id: String
    @State private var directory = CRMDirectory()

    private var route: AppRoute { kind == .deals ? .deal(id: id) : .task(id: id) }

    var body: some View {
        let path = "\(kind.path)/\(id)"
        // Shown, and shared for presence (released once this member may no longer open it), only when the read is this record.
        let record = WorkspaceRecord.root(kind.noun, id: id, presence: route.allowed(env) ? "\(kind == .deals ? "deal" : "task"):\(id)" : nil)
        WorkspaceScreen(kind.noun.workspaceLabel, .init(path), record: record) { page, load in
            let row = page.root
            Section(row.displayTitle) {
                if kind == .deals {
                    let stage = row.object("stage").text("name", directory.stages[row.text("stage_id")] ?? "")
                    if !row.text("pipeline_id").isEmpty { LabeledContent("Pipeline", value: directory.pipeline(row.text("pipeline_id"))) }
                    if !stage.isEmpty { LabeledContent("Stage", value: stage) }
                    if let value = CRMFilterBody.number(row["value"]) {
                        LabeledContent("Value", value: CRMFormat.currency(value, code: row.text("currency")))
                    }
                }
                if !row.text("assigned_to").isEmpty { LabeledContent("Assignee", value: directory.member(row.text("assigned_to"))) }
                if !row.text("assigned_team_id").isEmpty { LabeledContent("Team", value: directory.team(row.text("assigned_team_id"))) }
                WorkspaceBreakdown(record: row, keys: ["status", "description", "type", "priority", "due_date", "completed_at",
                                                       "campaign_name", "expected_close_date", "won_at", "lost_at", "lost_reason",
                                                       "created_at", "updated_at"])
                if !row.text("contact_id").isEmpty {
                    NavigationLink(row.object("contact").displayTitle.isEmpty ? "Linked contact" : row.object("contact").displayTitle) {
                        WorkspaceContact(id: row.text("contact_id"))
                    }
                }
                if !row.text("deal_id").isEmpty {
                    NavigationLink("Linked deal") { CRMRecordDetails(kind: .deals, id: row.text("deal_id")) }
                }
                let external = row.object("external")
                if let url = CRMMeeting.webURL(external.text("url")) {
                    Link(destination: url) {
                        Label("Open in \(CRMProviderName.label(external.text("provider")))", systemImage: "arrow.up.right.square")
                    }
                }
            }
            if kind == .deals {
                Section("Tasks") {
                    NavigationLink("Tasks for this deal") { CRMRecords(kind: .tasks, filter: ["deal_id": .string(id)]) }
                    if env.session.canAct(.manageContacts) {
                        NavigationLink("New task for this deal") {
                            CRMRecordEditor(kind: .tasks, defaults: linkedTaskDefaults(row), saved: load.reload)
                        }
                    }
                }
            } else if env.session.canAct(.manageContacts) {
                let done = ["completed", "cancelled"].contains(row.text("status"))
                WorkspaceButton(done ? "Reopen task" : "Mark complete", symbol: done ? "arrow.uturn.backward" : "checkmark.circle") {
                    let org = env.session.currentOrgID
                    try await env.api.change(.patch, path, ["status": .string(done ? "pending" : "completed")])
                    LiveSignal.send(env, LiveCRMPatch.tasks, LiveCRMPatch.taskChange, orgID: org)
                    load.reload()
                }
            }
            if env.session.canAct(.manageContacts) {
                NavigationLink("Edit \(kind.noun)") { CRMRecordEditor(kind: kind, row: row, saved: load.reload) }
                WorkspaceButton("Delete \(kind.noun)", destructive: true, confirmation: "Delete \(row.displayTitle)?") {
                    let org = env.session.currentOrgID
                    try await env.api.change(.delete, path)
                    if kind == .tasks { LiveSignal.send(env, LiveCRMPatch.tasks, LiveCRMPatch.taskChange, orgID: org) }
                    dismiss()
                }
            }
        }
        .task(id: env.session.currentOrgID) {
            let owner = env.session.workspaceOwner
            let loaded = await CRMDirectory.load(env.api)
            guard !Task.isCancelled, owner == env.session.workspaceOwner else { return }
            directory = loaded
        }
    }

    private func linkedTaskDefaults(_ row: WorkspaceDocument) -> WorkspaceDocument {
        var defaults: WorkspaceDocument = ["deal_id": .string(id)]
        if !row.text("contact_id").isEmpty { defaults["contact_id"] = .string(row.text("contact_id")) }
        return defaults
    }
}

struct WorkspaceContact: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    @State private var contact: Contact?
    @State private var error: String?
    @State private var revision = 0

    var body: some View {
        Group {
            if let contact { ContactDetailView(contact: contact) }
            else if let error {
                ContentUnavailableView {
                    Label("Contact unavailable", systemImage: "person.crop.circle.badge.exclamationmark")
                } description: { Text(error) } actions: { Button("Try again") { revision += 1 } }
            } else { ProgressView() }
        }
        .task(id: revision) {
            error = nil
            do { contact = try await env.api.get("contacts/\(id)") }
            catch { self.error = error.localizedDescription }
        }
    }
}

/// A record opened from one contact: that contact stays linked, and the note says what else the save attaches.
struct CRMEditorContext: Equatable {
    var contactID: String
    var contactName: String
    /// Who the save affects and any attribution prefilled, in plain words.
    var note: String?
}

struct CRMRecordEditor: View {
    @Environment(AppEnvironment.self) private var env
    let kind: CRMRecordKind
    let row: WorkspaceDocument
    let context: CRMEditorContext?
    let saved: () -> Void
    @State private var data: WorkspaceDocument

    /// `defaults` prefill a new record without making it an edit; `context` pins it to one contact, so a save never relinks it.
    init(kind: CRMRecordKind, row: WorkspaceDocument = [:], defaults: WorkspaceDocument = [:],
         context: CRMEditorContext? = nil, saved: @escaping () -> Void = {}) {
        self.kind = kind
        self.row = row
        self.context = context
        self.saved = saved
        var initial = row.isEmpty ? defaults : row
        if let context, row.isEmpty { initial["contact_id"] = .string(context.contactID) }
        _data = State(initialValue: initial)
    }

    /// After an accepted save: task changes refresh teammates' task views; a deal's new stage refreshes its pipeline's board.
    private func signal(_ changes: WorkspaceDocument, orgID: String?) {
        if kind == .tasks {
            LiveSignal.send(env, LiveCRMPatch.tasks, LiveCRMPatch.taskChange, orgID: orgID)
        } else if changes["stage_id"] != nil, !row.isEmpty, !data.text("stage_id").isEmpty {
            LiveSignal.send(env, LiveCRMPatch.deals(data.text("pipeline_id")),
                            LiveCRMPatch.dealMove(row.recordID, stageID: data.text("stage_id")), orgID: orgID)
        }
    }

    /// Campaign and mailbox pickers read campaigns-gated lists; a member who can't read them neither sees nor sends them.
    private var showsAttribution: Bool { env.session.can(.viewCampaigns) }

    private var valid: Bool {
        if let context, row.isEmpty, data.text("contact_id") != context.contactID { return false }
        if kind == .tasks { return !data.text("title").trimmedField.isEmpty }
        return !data.text("name").trimmedField.isEmpty && !data.text("pipeline_id").isEmpty && !data.text("stage_id").isEmpty
    }

    var body: some View {
        WorkspaceEditor((row.isEmpty ? "New " : "Edit ") + kind.noun, valid: valid) {
            let path = row.isEmpty ? kind.path : "\(kind.path)/\(row.recordID)"
            if !row.isEmpty {
                // The API takes the last write; a teammate's newer save is checked for here.
                let fresh: WorkspaceDocument = try await env.api.get(path)
                guard fresh.text("updated_at") == row.text("updated_at") else {
                    throw WorkspaceIssue("A teammate changed this \(kind.noun) while you were editing. Go back to see their version, then make your change again.")
                }
            }
            var skipped: Set<String> = ["contact", "stage", "external", "campaign_name"]
            if context != nil, !row.isEmpty { skipped.insert("contact_id") }
            if !showsAttribution { skipped.formUnion(["campaign_id", "source_mailbox_id"]) }
            let changes = data.filter { $0.value != row[$0.key] && !skipped.contains($0.key) }
            if let context, row.isEmpty, changes.text("contact_id") != context.contactID {
                throw WorkspaceIssue("This \(kind.noun) is no longer linked to \(context.contactName), so nothing was saved.")
            }
            let org = env.session.currentOrgID
            if !changes.isEmpty {
                try await env.api.change(row.isEmpty ? .post : .patch, path, changes)
                signal(changes, orgID: org)
            }
            saved()
        } content: {
            if let context {
                Section {
                    LabeledContent("Contact", value: context.contactName)
                } header: {
                    Text("Linked to")
                } footer: {
                    if let note = context.note { Text(note) }
                }
            }
            if kind == .tasks {
                Section("Task") {
                    WorkspaceFields(data: $data, fields: [
                        .init("title", "Title", required: true), .init("description", "Description", .long), .init("type", "Type", .one(.taskTypes)),
                        .init("priority", "Priority", .choice(CRMRecordKind.priorities)), .init("due_date", "Due", .timestamp),
                        .init("assigned_team_id", "Team", .one(.teams))
                    ])
                    if row.isEmpty {
                        if context == nil {
                            WorkspaceFields(data: $data, fields: [.init("contact_id", "Contact", .one(.contacts)), .init("deal_id", "Deal", .one(.deals))])
                        } else {
                            WorkspaceFields(data: $data, fields: [.init("deal_id", "Deal", .one(.deals))])
                        }
                    }
                }
            } else {
                Section("Deal") {
                    WorkspaceFields(data: $data, fields: [.init("name", "Name", required: true)])
                    if context == nil {
                        WorkspaceFields(data: $data, fields: [.init("contact_id", "Contact", .one(.contacts))])
                    }
                    WorkspaceFields(data: $data, fields: [
                        .init("value", "Value", .decimal), .init("currency", "Currency"), .init("expected_close_date", "Expected close", .timestamp)
                    ])
                    if row.isEmpty {
                        WorkspaceDealStage(data: $data)
                        if showsAttribution {
                            WorkspaceFields(data: $data, fields: [.init("campaign_id", "Campaign", .one(.campaigns)), .init("source_mailbox_id", "Mailbox", .one(.mailboxes))])
                        }
                    } else {
                        WorkspaceSelection(title: "Stage", source: .stages(row.text("pipeline_id")), selected: $data.singleID("stage_id"))
                    }
                }
            }
            Section {
                WorkspaceSelection(title: "Assignee", source: .members, selected: $data.singleID("assigned_to"))
                if !row.isEmpty {
                    WorkspaceFields(data: $data, fields: [.init("status", "Status", .choice(kind.statuses))])
                    if data.text("status") == "lost" { TextField("Reason lost", text: $data.string("lost_reason"), axis: .vertical) }
                }
            }
        }
    }
}
