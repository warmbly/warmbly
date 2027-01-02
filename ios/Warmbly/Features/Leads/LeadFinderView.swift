import SwiftUI
import MapKit

struct LeadFinderView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        if env.session.restricted {
            LeadRestrictedNotice().navigationTitle("Lead finder")
        } else {
            WorkspaceScreen("Lead finder", .init("leads/config")) { page, _ in
                let config = page.root
                let finder = LeadConfig(config)
                Section {
                    if env.session.canAct(.manageContacts) {
                        NavigationLink { LeadSearchView(config: config) } label: {
                            WorkspaceRow("Find businesses", "Choose a source and search an area of the map", symbol: "map")
                        }
                    }
                    NavigationLink { LeadList(config: config) } label: {
                        WorkspaceRow("All businesses", "Filter, map, enrich, export or add as contacts", symbol: "building.2")
                    }
                    NavigationLink { LeadHistory(config: config) } label: {
                        WorkspaceRow("Searches", "Saved searches and recent results", symbol: "clock")
                    }
                    NavigationLink { LeadRunsView() } label: {
                        WorkspaceRow("Enrichment activity", "Websites being read right now", symbol: "arrow.triangle.2.circlepath")
                    }
                }
                Section {
                    WorkspaceRows(finder.providers, empty: "No sources are set up on this instance.") { provider in
                        DisclosureGroup {
                            Text(provider.text("description")).font(.footnote).foregroundStyle(.secondary)
                            LabeledContent("Price", value: finder.pagePriceText(provider))
                            LabeledContent("Page size", value: provider.int("page_size").formatted())
                            LabeledContent("Pages per search", value: provider.int("max_pages").formatted())
                            if !provider.strings("fields").isEmpty {
                                LabeledContent("Details", value: provider.strings("fields").map(\.workspaceLabel).joined(separator: ", "))
                            }
                        } label: {
                            WorkspaceRow(provider.displayTitle, provider.text("key_source") == "workspace" ? "Your own key" : "",
                                         symbol: provider.flag("available") ? "checkmark.circle" : "key",
                                         color: provider.flag("available") ? WTheme.positive : WTheme.inkTertiary,
                                         value: provider.flag("available") ? "Available" : "Needs a key")
                        }
                    }
                } header: { Text("Sources") } footer: {
                    Text("Sources that need a key are connected under Integrations.")
                }
                Section("Enrichment") {
                    LabeledContent("Reading a website", value: finder.enrichPrice.label())
                    LabeledContent("Finding a person's address", value: finder.personEmailPrice.label())
                    LabeledContent("Web search", value: finder.webSearchPrice.label())
                    LabeledContent("Blocked sites", value: config.object("web_reader").flag("available") ? "Read through a reader service" : "Left unread")
                }
            }
        }
    }
}

// MARK: - Searches

struct LeadHistory: View {
    @Environment(AppEnvironment.self) private var env
    let config: WorkspaceDocument
    @State private var savedOnly = false
    @State private var editing: WorkspaceDocument?

    var body: some View {
        WorkspaceScreen("Searches", .init("leads/searches", query: ["saved": savedOnly ? "true" : "false"]), header: {
            Picker("Show", selection: $savedOnly) {
                Text("Recent").tag(false)
                Text("Saved").tag(true)
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
        }) { page, load in
            Section {
                WorkspaceRows(page.rows, empty: savedOnly ? "No saved searches yet. Save one when you search, or from its menu here." : "No searches here yet.") { row in
                    NavigationLink { LeadList(config: config, search: row) } label: {
                        WorkspaceRow(row.displayTitle.isEmpty ? row.text("location_label", "Search") : row.displayTitle,
                                     [row.text("provider").workspaceLabel, row.text("location_label"), LeadText.date(row.text("last_run_at"))]
                                        .filter { !$0.isEmpty }.joined(separator: " · "),
                                     symbol: row.flag("saved") ? "bookmark.fill" : "clock", value: row.int("result_count").formatted())
                    }
                    .contextMenu { if env.session.canAct(.manageContacts) { manage(row, load: load) } }
                    .swipeActions {
                        if env.session.canAct(.manageContacts) {
                            Button("Edit", systemImage: "pencil") { editing = row }.tint(WTheme.accentDeep)
                        }
                    }
                }
            } footer: {
                Text("Deleting a search keeps the businesses it found.")
            }
        }
        .sheet(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            if let editing {
                // Saving announces the change, so the open list refetches on its own.
                NavigationStack { LeadSearchSettings(search: editing) {} }.environment(\.editorInSheet, true)
            }
        }
    }

    @ViewBuilder private func manage(_ row: WorkspaceDocument, load: WorkspaceLoad) -> some View {
        Button("Rename, save or delete", systemImage: "pencil") { editing = row }
    }
}

private struct LeadSearchSettings: View {
    @Environment(AppEnvironment.self) private var env
    let search: WorkspaceDocument
    let changed: () -> Void
    @State private var name: String
    @State private var saved: Bool
    @State private var action = WorkspaceAction()
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss

    init(search: WorkspaceDocument, changed: @escaping () -> Void) {
        self.search = search
        self.changed = changed
        _name = State(initialValue: search.text("name"))
        _saved = State(initialValue: search.flag("saved"))
    }

    var body: some View {
        WorkspaceEditor("Search", save: {
            try await env.api.change(.patch, "leads/searches/\(search.recordID)", ["name": .string(name.trimmedField), "saved": .bool(saved)])
            changed()
        }) {
            Section {
                TextField("Name", text: $name)
                Toggle("Saved", isOn: $saved)
            }
            Section {
                Button("Delete search", role: .destructive) { confirmDelete = true }
            } footer: { Text("The businesses it found stay in the lead finder.") }
        }
        .confirmationDialog("Delete this search?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                action.run({
                    try await env.api.change(.delete, "leads/searches/\(search.recordID)")
                    changed()
                    dismiss()
                }, in: env.session.currentOrgID)
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Its businesses stay in the lead finder.") }
        .workspaceAction(action)
    }
}

// MARK: - Selection

/// Picked ids or all matches; the server takes no exclusions, so "all" becomes ids only once every match is loaded.
struct LeadPick: Equatable {
    var ids: Set<String> = []
    var all = false

    static let cap = 5000

    var isEmpty: Bool { ids.isEmpty && !all }

    /// Toggles one lead. With everything selected, it succeeds only when every match is loaded.
    @discardableResult
    mutating func toggle(_ id: String, loaded: [String], total: Int) -> Bool {
        if all {
            guard loaded.count >= total else { return false }
            all = false
            ids = Set(loaded)
        }
        if !ids.insert(id).inserted { ids.remove(id) }
        return true
    }

    func payload(_ filter: WorkspaceDocument) -> WorkspaceDocument {
        all ? ["all": .bool(true), "filter": .object(filter)] : ["lead_ids": .strings(ids.sorted())]
    }

    func count(total: Int) -> Int { all ? min(total, Self.cap) : ids.count }
}

// MARK: - List

struct LeadList: View {
    enum Mode: String { case list, map }

    @Environment(AppEnvironment.self) private var env
    let config: WorkspaceDocument
    @State private var search: WorkspaceDocument
    @State private var refine = LeadRefine()
    @State private var typed = ""
    @State private var sort = "recent"
    @State private var mode = Mode.list
    @State private var region: MKCoordinateRegion?
    @State private var editingFilter = false
    @State private var selecting = false
    @State private var pick = LeadPick()
    @State private var notice: String?
    @State private var opened: String?
    @State private var nextPage = WorkspaceAction()
    @State private var attempt = LeadAttempt()
    @State private var askedNext: LeadAsk?
    @State private var lastTotal = 0

    init(config: WorkspaceDocument, search: WorkspaceDocument = [:]) {
        self.config = config
        _search = State(initialValue: search)
    }

    private var searchID: String? { search.isEmpty ? nil : search.recordID }
    private var filter: WorkspaceDocument { refine.filter(searchID: searchID, bounds: region?.roundedBounds) }
    /// The map draws every match; limiting to the view would only ever show what is already in view.
    private var mapFilter: WorkspaceDocument { refine.filter(searchID: searchID, bounds: nil) }
    private var canAct: Bool { env.session.canAct(.manageContacts) }
    private var provider: WorkspaceDocument { LeadConfig(config).provider(search.text("provider")) ?? [:] }

    private var query: WorkspaceQuery {
        .init("leads/query", search: ["filter": .object(filter), "sort": .string(sort), "limit": .integer(100)], cursorInBody: true)
    }

    private var title: String {
        guard !search.isEmpty else { return "Businesses" }
        return search.text("name").isEmpty ? search.text("location_label", "Search results") : search.text("name")
    }

    var body: some View {
        Group {
            if env.session.restricted {
                LeadRestrictedNotice()
            } else if mode == .list {
                WorkspaceScreen(title, query, header: { header }) { page, load in
                    listContent(page, load)
                }
            } else {
                List {
                    header
                    selectionSection(total: nil, loaded: [])
                    LeadResultsMap(config: config, filter: mapFilter, area: search.object("area"), region: $region,
                                   pick: $pick, selecting: selecting) { opened = $0 }
                }
                .listStyle(.insetGrouped)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .searchable(text: $typed, prompt: "Business, place or address")
        .task(id: typed) {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, typed != refine.q else { return }
            refine.q = typed
        }
        .onChange(of: filter) {
            pick = LeadPick()
            lastTotal = 0
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(selecting ? "Done" : "Select") {
                    pick = LeadPick()
                    selecting.toggle()
                }
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Filters", systemImage: "line.3.horizontal.decrease") { editingFilter = true }
            }
        }
        .sheet(isPresented: $editingFilter) {
            NavigationStack {
                LeadFilters(refine: refine, config: config, searchID: searchID, hasMapView: region != nil) { refine = $0 }
            }
        }
        .navigationDestination(item: $opened) { id in LeadDetail(id: id, config: config) }
        .alert("Selection", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("Turn off All matching") { pick = LeadPick() }
            Button("Keep", role: .cancel) {}
        } message: { Text(notice ?? "") }
        .confirmationDialog(askedNext?.message ?? "", isPresented: Binding(get: { askedNext != nil }, set: { if !$0 { askedNext = nil } }),
                            titleVisibility: .visible, presenting: askedNext) { ask in
            Button(nextPrice.charge.map { "Fetch for \(LeadMoney.text($0))" } ?? "Fetch next page") { fetchNext(ask) }
            Button("Cancel", role: .cancel) {}
        }
        .workspaceAction(nextPage)
    }

    // MARK: Header

    @ViewBuilder private var header: some View {
        Section {
            Picker("View", selection: $mode) {
                Label("List", systemImage: "list.bullet").tag(Mode.list)
                Label("Map", systemImage: "map").tag(Mode.map)
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            let chips = refine.chips
            if !chips.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(chips) { chip in
                            Button {
                                chip.clear(&refine)
                                if chip.id == "q" { typed = "" }
                            } label: {
                                Label(chip.label, systemImage: "xmark").labelStyle(LeadChipLabel())
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Remove filter \(chip.label)")
                        }
                    }
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
            }
        }
        if !search.isEmpty {
            searchContext
            LeadAttemptNotice(attempt: $attempt, charged: nextPrice.charge != nil, inspectTitle: "Check the search", inspect: refreshSearch)
        }
    }

    private var nextPrice: LeadPrice { LeadConfig(config).searchPrice(provider) }

    private var nextBody: WorkspaceDocument {
        ["search_id": .string(search.recordID), "language": .string(Locale.current.language.languageCode?.identifier ?? "en")]
    }

    /// Everything the next-page confirmation stands for.
    private var nextSignature: String {
        [search.recordID, String(search.int("pages_fetched")), search.text("provider"), nextPrice.token].joined(separator: "|")
    }

    private var nextPageText: String {
        let name = provider.displayTitle.isEmpty ? search.text("provider").workspaceLabel : provider.displayTitle
        var text = "Fetch the next page of up to \(provider.int("page_size")) results from \(name)?"
        switch nextPrice {
        case .each(let cost): text += " This charges \(LeadMoney.text(cost)) to the workspace balance, refunded if the search fails."
        case .ownKey: text += " Your own \(name) key is billed by \(name); Warmbly charges nothing."
        default: text += " There is no Warmbly charge."
        }
        return text
    }

    /// Why the next page can't be fetched from here, if it can't.
    private var nextBlocked: String? {
        switch nextPrice {
        case .unavailable: "\(provider.displayTitle.isEmpty ? "This source" : provider.displayTitle) isn't connected any more, so no more pages can be fetched."
        case .unknown: "The price of another page couldn't be read, so it can't be fetched. Pull to refresh the lead finder."
        default: nil
        }
    }

    private var searchContext: some View {
        Section {
            LabeledContent("Source", value: LeadConfig(config).providerName(search.text("provider")))
            if !search.text("location_label").isEmpty { LabeledContent("Place", value: search.text("location_label")) }
            LabeledContent("Area", value: LeadGeo.describe(search.object("area")))
            LabeledContent("Found", value: search.int("result_count").formatted())
            LabeledContent("Pages", value: "\(search.int("pages_fetched")) of \(max(provider.int("max_pages"), search.int("pages_fetched")))")
            if search.flag("has_more") {
                if canAct {
                    LabeledContent("Next page", value: nextPrice.label())
                    Button("Fetch next page", systemImage: "arrow.down.circle") { askNext() }
                        .disabled(nextBlocked != nil || nextPage.busy)
                    if let nextBlocked { Text(nextBlocked).font(.footnote).foregroundStyle(.secondary) }
                    if nextPrice.charge != nil { LeadBalanceRow() }
                }
            } else {
                Text("This source has no more results for this search.").font(.footnote).foregroundStyle(.secondary)
            }
        } header: { Text("Search") }
    }

    private func askNext() {
        guard canAct, nextBlocked == nil, !nextPage.busy else { return }
        if attempt.needsConsent("leads/search", nextBody, owner: env.session.workspaceOwner) {
            nextPage.error = LeadAttempt.consentMessage
            return
        }
        askedNext = LeadAsk(owner: env.session.workspaceOwner, signature: nextSignature, message: nextPageText)
    }

    private func fetchNext(_ ask: LeadAsk) {
        // A changed search, page, source, price or member never inherits the confirmation.
        guard ask.owner == env.session.workspaceOwner, ask.signature == nextSignature, canAct else {
            nextPage.error = LeadAsk.changed
            return
        }
        let reviewed = nextPrice
        let body = nextBody
        let providerID = search.text("provider")
        nextPage.run({
            let fresh = try await LeadRecheck.config(env.api)
            try LeadRecheck.same(reviewed, fresh.searchPrice(fresh.provider(providerID) ?? [:]), what: "another page")
            let prepared = try attempt.prepare("leads/search", body, owner: env.session.workspaceOwner)
            let value: WorkspaceValue
            do {
                value = try await env.api.leadSend(prepared)
            } catch {
                throw attempt.failed(error, charged: reviewed.charge != nil)
            }
            attempt.succeeded()
            let next = value.record.object("search")
            if !next.isEmpty { search = next }
            let found = value.record.int("found")
            var note = found > 0 ? "\(found.formatted()) more found." : "No more results in this area."
            if let charged = LeadMoney.amount(value.record, "charged_usd"), charged > 0 { note += " Charged \(LeadMoney.text(charged))." }
            nextPage.notice = note
        }, in: env.session.currentOrgID)
    }

    /// Reads the search again after an unclear attempt, so its page count shows what the server holds.
    private func refreshSearch() {
        let id = search.recordID
        nextPage.run({
            for saved in ["false", "true"] {
                let rows = try await WorkspaceQuery("leads/searches", query: ["saved": saved]).fetch(env.api).rows
                if let row = rows.first(where: { $0.recordID == id }) {
                    search = row
                    return
                }
            }
        }, in: env.session.currentOrgID, announce: true)
    }

    // MARK: Selection

    @ViewBuilder private func selectionSection(total: Int?, loaded: [String]) -> some View {
        if selecting {
            Section {
                if let total {
                    Toggle(total > LeadPick.cap ? "All matching (first 5,000 by score)" : "All \(total.formatted()) matching", isOn: Binding(
                        get: { pick.all },
                        set: { pick = LeadPick(ids: [], all: $0) }
                    ))
                    .disabled(total == 0)
                }
                if !pick.isEmpty {
                    let count = pick.count(total: total ?? lastTotal)
                    NavigationLink {
                        LeadActions(config: config, selection: pick.payload(filter), count: count, changed: {}) {
                            pick = LeadPick()
                            selecting = false
                        }
                    } label: {
                        Label(pick.all && count == 0 ? "Actions for all matching" : "Actions for \(count.formatted()) business\(count == 1 ? "" : "es")", systemImage: "ellipsis.circle")
                    }
                    Button("Clear selection") { pick = LeadPick() }
                }
            } footer: {
                if pick.all {
                    Text("Actions cover every business matching these filters\(total.map { $0 > LeadPick.cap ? ", up to the 5,000 with the best score" : "" } ?? ""). To leave some out, turn this off and pick them one by one.")
                } else if mode == .map {
                    Text("Tap a pin, then add it to the selection. Use the list to select everything matching.")
                } else {
                    Text("Tap businesses to pick them, or select everything matching these filters.")
                }
            }
        }
    }

    // MARK: List content

    @ViewBuilder private func listContent(_ page: WorkspacePage, _ load: WorkspaceLoad) -> some View {
        let reported: Int? = { if case .number = page.root.object("pagination")["total"] { return page.root.object("pagination").int("total") }; return nil }()
        // Without a reported total, All matching is not offered: a confirmation never rests on a guessed count.
        let total = reported ?? page.rows.count
        let loaded = page.rows.map(\.recordID)
        selectionSection(total: reported, loaded: loaded)
        Section {
            Picker("Sort", selection: $sort) {
                Text("Newest").tag("recent")
                Text("Best score").tag("score")
                Text("Rating").tag("rating")
                Text("Most reviews").tag("reviews")
                Text("Name").tag("name")
            }
            if refine.inView, region == nil {
                Text("Open the map once to set the area “In map view” uses.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .task(id: TotalKey(filter: filter, total: reported ?? 0)) { lastTotal = reported ?? 0 }
        Section {
            if page.rows.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(search.isEmpty ? "No businesses match these filters." : "No businesses from this search match these filters.")
                    if refine.hideDismissed && refine.statuses.isEmpty {
                        Text("Dismissed businesses are hidden. Show them under Filters.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(.secondary)
            }
            ForEach(page.rows, id: \.recordID) { row in
                let id = row.recordID
                if selecting {
                    Button {
                        if !pick.toggle(id, loaded: loaded, total: total) {
                            notice = "All \(total.formatted()) matching businesses are selected. The server can't leave single businesses out of that, so turn off All matching and pick them one by one, or narrow the filters."
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: pick.all || pick.ids.contains(id) ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(pick.all ? WTheme.inkSecondary : WTheme.accentDeep)
                            LeadRow(lead: row)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(pick.all || pick.ids.contains(id) ? .isSelected : [])
                } else {
                    NavigationLink { LeadDetail(id: id, config: config) } label: { LeadRow(lead: row) }
                        .swipeActions(edge: .trailing) {
                            if canAct {
                                if LeadStatus.of(row) != .dismissed {
                                    Button("Dismiss", systemImage: "eye.slash") { setStatus(id, .dismissed) }.tint(.gray)
                                }
                                if LeadStatus.of(row) != .saved {
                                    Button("Save", systemImage: "bookmark") { setStatus(id, .saved) }.tint(.purple)
                                }
                            }
                        }
                        .contextMenu {
                            if canAct {
                                ForEach(LeadStatus.allCases) { s in
                                    Button(s.label, systemImage: s.symbol) { setStatus(id, s) }.disabled(LeadStatus.of(row) == s)
                                }
                            }
                        }
                }
            }
        } header: {
            Text("\(total.formatted()) business\(total == 1 ? "" : "es")")
        }
    }

    private func setStatus(_ id: String, _ status: LeadStatus) {
        nextPage.run({
            try await env.api.change(.patch, "leads/\(id)", ["status": .string(status.rawValue)])
        }, in: env.session.currentOrgID)
    }
}

/// The total the list last read, tied to the filter it was read for.
private struct TotalKey: Equatable {
    let filter: WorkspaceDocument
    let total: Int
}

private struct LeadChipLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon.font(.caption2.weight(.bold))
        }
        .font(.footnote)
    }
}

/// One business in a list: where it is, how reachable, and how far enrichment got.
struct LeadRow: View {
    let lead: WorkspaceDocument

    var body: some View {
        let status = LeadStatus.of(lead)
        let enrichment = LeadEnrichment(rawValue: lead.text("enrichment_status")) ?? .none
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(lead.displayTitle).font(.body.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(2)
                Spacer(minLength: 8)
                Text("\(lead.int("score"))")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(WTheme.inkSecondary)
                    .accessibilityLabel("Score \(lead.int("score"))")
            }
            let place = [lead.text("category"), lead.text("city")].filter { !$0.isEmpty }.joined(separator: " · ")
            if !place.isEmpty { Text(place).font(.subheadline).foregroundStyle(WTheme.inkSecondary).lineLimit(1) }
            HStack(spacing: 10) {
                Label(status.label, systemImage: status.symbol).foregroundStyle(status.color)
                if let verdict = lead.leadEmailVerdict {
                    Label(verdict.label, systemImage: "envelope").foregroundStyle(verdict.color)
                        .accessibilityLabel("Email \(verdict.label)")
                }
                if lead.int("people_count") > 0 {
                    Label("\(lead.int("people_count"))", systemImage: "person.2").foregroundStyle(WTheme.inkSecondary)
                        .accessibilityLabel("\(lead.int("people_count")) people")
                }
                if enrichment != .none {
                    Label(enrichment.label, systemImage: enrichment == .queued ? "hourglass" : "doc.text.magnifyingglass")
                        .foregroundStyle(enrichment.color)
                }
                if !lead.text("contact_id").isEmpty {
                    Image(systemName: "person.crop.circle.badge.checkmark").foregroundStyle(WTheme.positive)
                        .accessibilityLabel("In contacts")
                }
            }
            .font(.caption)
            .labelStyle(.titleAndIcon)
            .lineLimit(1)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Filters

private struct LeadFilters: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var draft: LeadRefine
    let config: WorkspaceDocument
    let searchID: String?
    let hasMapView: Bool
    let apply: (LeadRefine) -> Void
    @State private var facets: WorkspaceDocument = [:]

    init(refine: LeadRefine, config: WorkspaceDocument, searchID: String?, hasMapView: Bool, apply: @escaping (LeadRefine) -> Void) {
        _draft = State(initialValue: refine)
        self.config = config
        self.searchID = searchID
        self.hasMapView = hasMapView
        self.apply = apply
    }

    var body: some View {
        Form {
            Section("Reach") {
                ForEach(LeadRefine.Reach.allCases) { r in
                    Toggle(r.label, isOn: Binding(
                        get: { draft.reach.contains(r) },
                        set: { on in
                            if on {
                                draft.reach.insert(r)
                                // Has a website and has none cannot both hold.
                                if r == .website { draft.reach.remove(.noWebsite) }
                                if r == .noWebsite { draft.reach.remove(.website) }
                            } else { draft.reach.remove(r) }
                        }
                    ))
                }
                Toggle("Not in contacts yet", isOn: $draft.hideContacts)
            }
            Section {
                ForEach(LeadStatus.allCases) { s in
                    Toggle(isOn: member($draft.statuses, s)) {
                        Label(s.label, systemImage: s.symbol)
                    }
                }
                Toggle("Hide dismissed", isOn: $draft.hideDismissed).disabled(!draft.statuses.isEmpty)
            } header: { Text("Status") } footer: {
                Text(draft.statuses.isEmpty ? "With no status picked, every status shows except dismissed while Hide dismissed is on." : "Only the statuses picked show.")
            }
            Section("Enrichment") {
                ForEach(LeadEnrichment.allCases) { e in
                    Toggle(e.label, isOn: member($draft.enrichment, e))
                }
            }
            Section("Business") {
                facetPicker("Category", key: "categories", selection: $draft.category)
                facetPicker("Tag", key: "tags", selection: $draft.tag)
                Toggle("Exclude chains", isOn: $draft.excludeChains)
                ForEach(LeadConfig(config).providers, id: \.recordID) { p in
                    Toggle("From \(p.displayTitle)", isOn: member($draft.providers, p.recordID))
                }
            }
            Section {
                Picker("Minimum rating", selection: $draft.minRating) {
                    Text("Any").tag(Double?.none)
                    ForEach([3.0, 3.5, 4.0, 4.5], id: \.self) { Text("\($0.formatted())+ stars").tag(Optional($0)) }
                }
                PreciseIntegerField(title: "Minimum reviews", state: .whole(draft.minReviews), range: 0...Int(Int32.max), unit: "reviews",
                                    format: { $0 == 0 ? "Any" : "\($0.formatted())+ reviews" }, steps: [1, 10, 100],
                                    shortcuts: [PreciseIntegerShortcut(label: "Any", value: 0)],
                                    check: { n in draft.maxReviews > 0 && n > draft.maxReviews ? "The minimum can't be above the maximum of \(draft.maxReviews.formatted()) reviews." : nil }) {
                    if let n = $0 { draft.minReviews = n }
                }
                PreciseIntegerField(title: "Maximum reviews", state: .whole(draft.maxReviews), range: 0...Int(Int32.max), unit: "reviews",
                                    format: { $0 == 0 ? "Any" : "Up to \($0.formatted()) reviews" }, steps: [1, 10, 100],
                                    shortcuts: [PreciseIntegerShortcut(label: "Any", value: 0)],
                                    check: { n in n > 0 && n < draft.minReviews ? "The maximum can't be below the minimum of \(draft.minReviews.formatted()) reviews." : nil }) {
                    if let n = $0 { draft.maxReviews = n }
                }
                PreciseIntegerField(title: "Minimum score", state: .whole(draft.minScore), range: 0...100, unit: "of 100",
                                    format: { $0 == 0 ? "Any" : "\($0)+ of 100" }, steps: [1, 5, 10],
                                    shortcuts: [PreciseIntegerShortcut(label: "Any", value: 0)]) {
                    if let n = $0 { draft.minScore = n }
                }
            } header: {
                Text("Ratings and score")
            } footer: {
                if reviewsInverted {
                    Text("Minimum reviews is above the maximum, so nothing would match. Change one before applying.").foregroundStyle(WTheme.negative)
                } else {
                    Text("0 means any.")
                }
            }
            Section {
                Toggle("Only what the map shows", isOn: $draft.inView).disabled(!hasMapView && !draft.inView)
            } footer: {
                Text(hasMapView ? "Limits the list to the area last shown on the map." : "Open the map view first to choose the area.")
            }
            Section {
                Button("Reset filters", role: .destructive) { draft = LeadRefine(q: draft.q) }
            }
        }
        .navigationTitle("Filters")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Apply") { apply(draft); dismiss() }.disabled(reviewsInverted) }
        }
        .task {
            var scope: WorkspaceDocument = [:]
            if let searchID { scope["search_id"] = .string(searchID) }
            let response: WorkspaceDocument? = try? await env.api.post("leads/facets", body: ["filter": scope])
            facets = response ?? [:]
        }
    }

    private var reviewsInverted: Bool { draft.maxReviews > 0 && draft.minReviews > draft.maxReviews }

    private func member<T: Hashable>(_ set: Binding<Set<T>>, _ value: T) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(value) }, set: { on in
            if on { set.wrappedValue.insert(value) } else { set.wrappedValue.remove(value) }
        })
    }

    private func facetPicker(_ title: String, key: String, selection: Binding<String>) -> some View {
        Picker(title, selection: selection) {
            Text("Any").tag("")
            if !selection.wrappedValue.isEmpty, !facets.rows(key).contains(where: { $0.text("value") == selection.wrappedValue }) {
                Text(selection.wrappedValue).tag(selection.wrappedValue)
            }
            ForEach(facets.rows(key).map { ($0.text("value"), $0.int("count")) }, id: \.0) { value, count in
                Text("\(value) (\(count))").tag(value)
            }
        }
    }
}
