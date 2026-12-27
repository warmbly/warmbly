import SwiftUI

struct WorkspaceSource: Equatable {
    var query: WorkspaceQuery
    var id = "id"
    var title: String?
    var nested: String?
    /// Where the server takes a search term: a query parameter, or a key in a POST search body.
    var searchParam: String?
    var searchBody: String?
    /// `GET <lookup>/<id>` for a paged source, so a saved id past the first page still reads by name.
    var lookup: String?

    // Paged and server-searched; a saved id is looked up on its own instead of paging the whole list.
    static let contacts = Self(query: .init("contacts/search", query: ["limit": "100"], search: [:]), searchBody: "query", lookup: "contacts")
    static let campaigns = Self(query: .init("campaigns", query: ["limit": "100"]), searchParam: "q", lookup: "campaigns")
    static let mailboxes = Self(query: .init("emails", query: ["limit": "100"]), title: "email", searchParam: "q", lookup: "emails")
    static let social = Self(query: .init("social/accounts", query: ["limit": "100"]), lookup: "social/accounts")
    // Each answers the whole list in one response.
    static let tags = Self(query: .init("auth/me", key: "tags"))
    static let folders = Self(query: .init("auth/me", key: "folders"))
    static let labels = Self(query: .init("auth/me", key: "categories"))
    static let segments = Self(query: .init("segments"))
    static let templates = Self(query: .init("templates"), searchParam: "q")
    static let members = Self(query: .init("organization/members"), id: "user_id", nested: "user")
    static let teams = Self(query: .init("teams"))
    static let roles = Self(query: .init("organization/roles"))
    static let pipelines = Self(query: .init("crm/pipelines"))
    static let automations = Self(query: .init("automations", key: "automations"))
    static let forms = Self(query: .init("forms"))

    var searchesServer: Bool { searchParam != nil || searchBody != nil }

    /// The source's query narrowed by `term` on the server, where it supports that.
    func query(searching term: String) -> WorkspaceQuery {
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return query }
        var narrowed = query
        if let searchParam { narrowed.query[searchParam] = term }
        if let searchBody { narrowed.search = (narrowed.search ?? [:]).merging([searchBody: .string(term)]) { $1 } }
        return narrowed
    }

    func name(_ item: WorkspaceDocument) -> String {
        if let title, !item.text(title).isEmpty { return item.text(title) }
        if let nested, !item.object(nested).displayTitle.isEmpty { return item.object(nested).displayTitle }
        return item.displayTitle
    }
}

/// Picks ids from a source; results are scoped, and checked items persist across searches and pages.
struct WorkspacePicker: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let title: String
    let source: WorkspaceSource
    let multiple: Bool
    @Binding var selected: [String]
    @Binding var names: [String: String]
    /// The selection field's book, so names it read already show here.
    private let shared: WorkspaceNameBook?
    @State private var own = WorkspaceNameBook()
    @State private var search = ""
    /// The term sent to the server, settled a moment after typing stops.
    @State private var term = ""
    /// What "Clear selection" removed, so it can be put back.
    @State private var cleared: [String]?
    /// Further batches of saved ids the member asked to look up by name.
    @State private var more = 0

    init(title: String, source: WorkspaceSource, multiple: Bool, selected: Binding<[String]>, names: Binding<[String: String]>) {
        self.init(title: title, source: source, multiple: multiple, selected: selected, names: names, book: nil)
    }

    fileprivate init(title: String, source: WorkspaceSource, multiple: Bool, selected: Binding<[String]>,
                     names: Binding<[String: String]>, book: WorkspaceNameBook?) {
        self.title = title
        self.source = source
        self.multiple = multiple
        _selected = selected
        _names = names
        shared = book
    }

    private struct LookupKey: Equatable {
        let ids: [String]
        let scope: WorkspaceNameBook.Scope
        let more: Int
    }

    private var book: WorkspaceNameBook { shared ?? own }
    private var scope: WorkspaceNameBook.Scope { .init(env.session, source) }
    private var settled: String { search.trimmedField }
    /// A server search typed but not sent yet; results on screen belong to the previous term.
    private var pending: Bool { source.searchesServer && settled != term }
    private var query: WorkspaceQuery { source.query(searching: term) }

    /// Whether the book holds names read for this source, member, workspace and access.
    private var fresh: Bool { book.scope == scope }
    /// A fresh name read in this scope first, then the caller's, then why there is none.
    private func label(_ id: String) -> String {
        (fresh ? book.name(id) : nil) ?? names[id] ?? (fresh ? book.title(id) : "Loading name…")
    }
    private func named(_ id: String) -> Bool { (fresh && book.name(id) != nil) || names[id] != nil }
    /// Saved ids no lookup has answered yet.
    private var unchecked: [String] { fresh ? selected.filter { names[$0] == nil && !book.checked($0) } : [] }

    var body: some View {
        WorkspaceScreen(title, query) {
            selectedSection
        } content: { page, load in
            results(page, load)
        }
        .searchable(text: $search, prompt: source.searchesServer ? "Search" : "Filter loaded results")
        .task(id: search) {
            guard source.searchesServer else { return }
            let next = search.trimmedField
            // Clearing the search shows the full list again at once.
            if !next.isEmpty {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
            }
            term = next
        }
        .task(id: LookupKey(ids: selected.filter { names[$0] == nil }, scope: scope, more: more)) {
            // The selection field names its first batch itself; here only a picker of its own, or a member's request for more.
            guard source.lookup != nil, shared == nil || more > 0 else { return }
            await book.resolve(selected.filter { names[$0] == nil }, source: source, readList: false,
                               session: env.session, api: env.api)
        }
        .onChange(of: scope) { old, new in
            // Reused for another source or account: nothing typed or cleared there carries over.
            if old.source != new.source { search = ""; term = "" }
            if old.userID != new.userID || old.orgID != new.orgID || old.source != new.source { cleared = nil }
            more = 0
        }
        .toolbar {
            if multiple {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    @ViewBuilder private var selectedSection: some View {
        if !selected.isEmpty || cleared != nil {
            let repeated = WorkspaceSource.repeated(selected.map(label))
            let unchecked = unchecked
            Section {
                ForEach(selected, id: \.self) { id in
                    let name = label(id)
                    Button {
                        selected.removeAll { $0 == id }
                        if !multiple { dismiss() }
                    } label: {
                        HStack {
                            WorkspaceRow(name, named(id) && !repeated.contains(name) ? "" : (fresh ? book.detail(id) : WorkspaceSource.shortID(id)))
                            Image(systemName: "minus.circle.fill").foregroundStyle(WTheme.inkSecondary)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(name)")
                }
                if source.lookup != nil, !unchecked.isEmpty, !book.resolving {
                    Button("Look up \(min(unchecked.count, WorkspaceNameBook.batch)) more names") { more += 1 }
                        .buttonStyle(.borderless)
                }
                if multiple, selected.count > 1 {
                    Button("Clear selection", role: .destructive) {
                        cleared = selected
                        selected = []
                    }
                    .buttonStyle(.borderless)
                }
                if let cleared {
                    Button("Restore \(cleared.count) cleared") {
                        selected += cleared.filter { !selected.contains($0) }
                        self.cleared = nil
                    }
                    .buttonStyle(.borderless)
                }
            } header: {
                Text(multiple ? "Selected (\(selected.count))" : "Current")
            } footer: {
                if selected.contains(where: { !named($0) }) {
                    Text("Items without a name to show are listed by ID. They stay selected until you remove them.")
                }
            }
        }
    }

    @ViewBuilder private func results(_ page: WorkspacePage, _ load: WorkspaceLoad) -> some View {
        if pending || load.loadedQuery != query {
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(settled.isEmpty ? "Loading…" : "Searching for “\(settled)”…").foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } else {
            let rows = page.rows.filter { row in !row.text(source.id).isEmpty && matches(row) }
            let repeated = WorkspaceSource.repeated(rows.map(source.name))
            Section {
                WorkspaceRows(rows, empty: settled.isEmpty ? "Nothing to choose yet." : "No matches.") { row in
                    choice(row, repeated: repeated)
                }
            } footer: {
                if !source.searchesServer, !settled.isEmpty, !page.next.isEmpty {
                    Text("Filtering only the \(page.rows.count) results loaded so far. Load more to look further.")
                }
            }
            .onChange(of: Self.signature(page.rows, source), initial: true) { remember(page.rows) }
        }
    }

    private func choice(_ row: WorkspaceDocument, repeated: Set<String>) -> some View {
        let id = row.text(source.id)
        let label = source.name(row)
        let detail = source.detail(row)
        let checked = selected.contains(id)
        let subtitle = repeated.contains(label)
            ? [detail, WorkspaceSource.shortID(id)].filter { !$0.isEmpty }.joined(separator: " · ")
            : detail
        return Button {
            names[id] = label
            book.note([row], in: scope)
            if multiple {
                if checked { selected.removeAll { $0 == id } } else { selected.append(id) }
            } else {
                selected = [id]
                dismiss()
            }
        } label: {
            HStack {
                WorkspaceRow(label, subtitle)
                if checked { Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep) }
            }
        }
        .buttonStyle(.borderless)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

    /// A local filter over the rows loaded; a server-searched source already answered for the term.
    private func matches(_ row: WorkspaceDocument) -> Bool {
        source.searchesServer || settled.isEmpty
            || source.name(row).localizedCaseInsensitiveContains(settled)
            || source.detail(row).localizedCaseInsensitiveContains(settled)
    }

    /// Keeps names for the rows on screen, so a selection reads by name after the list moves on.
    private func remember(_ rows: [WorkspaceDocument]) {
        book.note(rows, in: scope)
        for row in rows where selected.contains(row.text(source.id)) {
            let id = row.text(source.id), name = source.name(row)
            if names[id] != name { names[id] = name }
        }
    }

    private static func signature(_ rows: [WorkspaceDocument], _ source: WorkspaceSource) -> String {
        rows.map { $0.text(source.id) + "\u{1F}" + source.name($0) }.joined(separator: "\u{1E}")
    }
}

struct WorkspaceSelection: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let source: WorkspaceSource
    var multiple = false
    @Binding var selected: [String]
    /// Names chosen in the picker, with the scope they were chosen in.
    @State private var picked = Picked()
    @State private var book = WorkspaceNameBook()

    private struct Picked {
        var scope: WorkspaceNameBook.Scope?
        var names: [String: String] = [:]
    }

    private struct Key: Equatable {
        let ids: [String]
        let scope: WorkspaceNameBook.Scope
    }

    private var scope: WorkspaceNameBook.Scope { .init(env.session, source) }
    private var fresh: Bool { book.scope == scope }
    /// Names picked for another member, workspace, access or source never label this one.
    private var names: [String: String] { picked.scope == scope ? picked.names : [:] }

    private var pickedNames: Binding<[String: String]> {
        Binding(get: { names }, set: { picked = Picked(scope: scope, names: $0) })
    }

    private func name(_ id: String) -> String? { (fresh ? book.name(id) : nil) ?? names[id] }

    private var summary: String {
        guard let first = selected.first else { return multiple ? "None" : "Choose" }
        if selected.count > 1 {
            let named = selected.compactMap(name)
            let distinct = Set(named).count == named.count
            return named.count == selected.count && named.count <= 2 && distinct ? named.joined(separator: ", ") : "\(selected.count) selected"
        }
        return name(first) ?? (fresh ? book.title(first) : "Loading name…")
    }

    var body: some View {
        NavigationLink {
            WorkspacePicker(title: title, source: source, multiple: multiple, selected: $selected, names: pickedNames, book: book)
        } label: {
            LabeledContent(title, value: summary)
        }
        .task(id: Key(ids: selected.filter { names[$0] == nil }, scope: scope)) {
            await book.resolve(selected.filter { names[$0] == nil }, source: source, readList: true,
                               session: env.session, api: env.api)
        }
    }
}

extension WorkspaceSource {
    /// Labels for a saved id the list no longer has, or that this member cannot read.
    static let removed = "No longer available"
    static let hidden = "Not available to you"
}

extension WorkspaceQuery {
    /// Every page up to `maxPages`, possibly partial; use `fetchEvery` to know.
    func fetchAll(_ api: APIClient, maxPages: Int = 20) async throws -> [WorkspaceDocument] {
        try await fetchEvery(api, maxPages: maxPages).rows
    }

    /// Every page up to `maxPages` and whether the list ended; a repeated cursor throws, a missing cursor ends incomplete.
    func fetchEvery(_ api: APIClient, maxPages: Int = 20) async throws -> (rows: [WorkspaceDocument], complete: Bool) {
        var page = try await fetch(api)
        var rows = page.rows
        var seen: Set<String> = []
        var fetched = 1
        while !page.next.isEmpty {
            guard fetched < maxPages else { return (rows, false) }
            guard seen.insert(page.next).inserted else { throw WorkspaceQuery.repeatedCursor }
            try Task.checkCancellation()
            page = try await fetch(api, cursor: page.next)
            rows += page.rows
            fetched += 1
        }
        return (rows, !page.incomplete)
    }
}

struct WorkspaceField: Identifiable {
    enum Kind {
        case line, long, secret, url, email, number, decimal, toggle, strings, date, timestamp
        case choice([String])
        case options([(String, String)])
        case multi([String])
        case one(WorkspaceSource)
        case many(WorkspaceSource)
    }

    let id: String
    let label: String
    let kind: Kind
    let required: Bool

    init(_ key: String, _ label: String, _ kind: Kind = .line, required: Bool = false) {
        id = key
        self.label = label
        self.kind = kind
        self.required = required
    }

    func valid(_ document: WorkspaceDocument) -> Bool {
        guard required else { return true }
        let value = document[id]
        return !(value?.strings ?? []).isEmpty || !document.text(id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension Binding where Value == WorkspaceDocument {
    func string(_ key: String, default fallback: String = "") -> Binding<String> {
        Binding<String>(get: { wrappedValue[key]?.text ?? fallback }, set: { wrappedValue[key] = .string($0) })
    }

    func flag(_ key: String, default fallback: Bool = false) -> Binding<Bool> {
        Binding<Bool>(get: { wrappedValue.flag(key, fallback) }, set: { wrappedValue[key] = .bool($0) })
    }

    func object(_ key: String) -> Binding<WorkspaceDocument> {
        Binding<WorkspaceDocument>(get: { wrappedValue.object(key) }, set: { wrappedValue[key] = .object($0) })
    }

    func strings(_ key: String) -> Binding<[String]> {
        Binding<[String]>(get: { wrappedValue.strings(key) }, set: { wrappedValue[key] = .strings($0) })
    }

    func singleID(_ key: String) -> Binding<[String]> {
        Binding<[String]>(get: { wrappedValue.text(key).isEmpty ? [] : [wrappedValue.text(key)] },
                          set: { wrappedValue[key] = $0.first.map(WorkspaceValue.string) ?? .null })
    }

    func rows(_ key: String) -> Binding<[WorkspaceDocument]> {
        Binding<[WorkspaceDocument]>(get: { wrappedValue.rows(key) }, set: { wrappedValue[key] = .records($0) })
    }
}

struct WorkspaceFields: View {
    @Binding var data: WorkspaceDocument
    let fields: [WorkspaceField]

    var body: some View {
        ForEach(fields) { field in
            let label = field.label + (field.required ? " *" : "")
            let key = field.id
            switch field.kind {
            case .toggle: Toggle(label, isOn: $data.flag(key))
            case .choice(let values):
                choices(label, key, values.map { ($0, $0.workspaceLabel) })
            case .options(let values):
                choices(label, key, values)
            case .multi(let values):
                WorkspaceChecks(title: label, options: values.map { ($0, $0.workspaceLabel) }, selected: $data.strings(key))
            case .one(let source):
                WorkspaceSelection(title: label, source: source, selected: $data.singleID(key))
            case .many(let source):
                WorkspaceSelection(title: label, source: source, multiple: true, selected: $data.strings(key))
            case .strings:
                WorkspaceStringList(title: label, values: $data.strings(key))
            case .date, .timestamp:
                WorkspaceDateField(title: label, value: $data[key], includesTime: {
                    if case .timestamp = field.kind { return true }
                    return false
                }())
            case .number, .decimal:
                WorkspaceNumericField(label: label, value: $data[key], decimal: {
                    if case .decimal = field.kind { return true }
                    return false
                }())
            default:
                textField(label, key, field.kind)
            }
        }
    }

    private func choices(_ title: String, _ key: String, _ values: [(String, String)]) -> some View {
        Picker(title, selection: $data.string(key)) {
            if !values.contains(where: { $0.0 == data.text(key) }) {
                Text(data.text(key, "Choose")).tag(data.text(key))
            }
            ForEach(values, id: \.0) { value, label in Text(label).tag(value) }
        }
    }

    @ViewBuilder private func textField(_ label: String, _ key: String, _ kind: WorkspaceField.Kind) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            switch kind {
            case .secret:
                SecureField(label, text: $data.string(key)).textInputAutocapitalization(.never).autocorrectionDisabled()
            case .url:
                TextField(label, text: $data.string(key)).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            case .email:
                TextField(label, text: $data.string(key)).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
            case .long:
                TextField(label, text: $data.string(key), axis: .vertical).lineLimit(4...20)
            default:
                TextField(label, text: $data.string(key), axis: .vertical).lineLimit(1...4)
            }
        }
        .padding(.vertical, 4)
    }
}

extension String {
    var workspaceLabel: String {
        let spaced = replacingOccurrences(of: "_", with: " ")
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }

    var trimmedField: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

private struct WorkspaceNumericField: View {
    let label: String
    @Binding var value: WorkspaceValue?
    let decimal: Bool

    var body: some View {
        LabeledContent(label) {
            if decimal {
                TextField(label, value: Binding<Decimal?>(
                    get: { if case .number(let n) = value { return n }; return nil },
                    set: { value = $0.map(WorkspaceValue.number) }
                ), format: .number)
                .keyboardType(.decimalPad)
            } else {
                TextField(label, value: Binding<Int?>(
                    get: { Int(value?.text ?? "") },
                    set: { value = $0.map(WorkspaceValue.integer) }
                ), format: .number.grouping(.never))
                .keyboardType(.numberPad)
            }
        }
        .multilineTextAlignment(.trailing)
    }
}

struct WorkspaceStringList: View {
    let title: String
    @Binding var values: [String]
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            ForEach(Array(values.enumerated()), id: \.offset) { index, string in
                HStack {
                    Text(string).textSelection(.enabled)
                    Spacer()
                    Button("Remove", systemImage: "minus.circle", role: .destructive) {
                        if values.indices.contains(index) { values.remove(at: index) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(string)")
                }
            }
            HStack {
                TextField("Add to \(title)", text: $draft, axis: .vertical)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit(add)
                Button("Add", action: add).buttonStyle(.borderless).disabled(draft.trimmedField.isEmpty)
            }
        }
        .padding(.vertical, 4)
    }

    private func add() {
        for part in draft.components(separatedBy: .newlines).map(\.trimmedField) where !part.isEmpty && !values.contains(part) {
            values.append(part)
        }
        draft = ""
    }
}

struct WorkspaceChecks: View {
    let title: String
    let options: [(String, String)]
    @Binding var selected: [String]

    var body: some View {
        NavigationLink {
            List {
                ForEach(options, id: \.0) { id, label in
                    Toggle(label, isOn: Binding(
                        get: { selected.contains(id) },
                        set: { enabled in
                            selected.removeAll { $0 == id }
                            if enabled { selected.append(id) }
                        }
                    ))
                }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        } label: {
            LabeledContent(title, value: "\(selected.count) selected")
        }
    }
}

struct WorkspaceDateField: View {
    let title: String
    @Binding var value: WorkspaceValue?
    var includesTime = true

    private var date: Date? {
        guard let raw = value?.text, !raw.isEmpty else { return nil }
        if !includesTime { return try? Date.ISO8601FormatStyle().year().month().day().parse(raw) }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    private func set(_ date: Date) {
        value = .string(includesTime ? date.ISO8601Format() : date.ISO8601Format(.iso8601.year().month().day()))
    }

    var body: some View {
        Toggle(title, isOn: Binding(get: { date != nil }, set: { enabled in
            if enabled { set(.now) } else { value = .null }
        }))
        if date != nil {
            DatePicker(title, selection: Binding(get: { date ?? .now }, set: set),
                       displayedComponents: includesTime ? [.date, .hourAndMinute] : [.date])
                .labelsHidden()
        }
    }
}

struct WorkspaceForm: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let fields: [WorkspaceField]
    let method: APIClient.Method
    let path: String
    let submit: String
    let confirmation: String?
    let saved: (WorkspaceValue) -> Void
    let original: WorkspaceDocument
    @State private var data: WorkspaceDocument
    /// The record's values the member's edits were made against; an edit is a field that differs from these.
    @State private var baseline: WorkspaceDocument
    /// The newest values read for the record, which a save is checked against when it runs.
    @State private var latest: WorkspaceDocument
    /// The record and workspace these values were read for; a save never lands on another.
    @State private var target: Target?

    private struct Target: Equatable {
        let method: APIClient.Method
        let path: String
        let owner: WorkspaceOwner?
    }

    /// The values a save was asked with, fixed when Save was tapped, so a later keystroke never rides along.
    private struct Snapshot {
        let data: WorkspaceDocument
        let baseline: WorkspaceDocument
    }

    init(_ title: String, method: APIClient.Method, path: String, initial: WorkspaceDocument = [:],
         fields: [WorkspaceField], submit: String = "Save", confirmation: String? = nil,
         saved: @escaping (WorkspaceValue) -> Void = { _ in }) {
        self.title = title
        self.fields = fields
        self.method = method
        self.path = path
        self.submit = submit
        self.confirmation = confirmation
        self.saved = saved
        let values = initial.only(fields.map(\.id))
        original = values
        _data = State(initialValue: values)
        _baseline = State(initialValue: values)
        _latest = State(initialValue: values)
    }

    var body: some View {
        let snapshot = Snapshot(data: data, baseline: baseline)
        let clashes = conflicts
        WorkspaceEditor(title, submit: submit, valid: clashes.isEmpty && fields.allSatisfy { $0.valid(data) },
                        confirmation: confirmation) {
            try await commit(snapshot)
        } content: {
            if !clashes.isEmpty { conflictSection(clashes) }
            WorkspaceFields(data: $data, fields: fields)
        }
        .onAppear { if target == nil { target = Target(method: method, path: path, owner: env.session.workspaceOwner) } }
        // Reused for another record: its own values replace the edits made to the last one.
        .onChange(of: path) {
            data = original
            baseline = original
            latest = original
            target = Target(method: method, path: path, owner: env.session.workspaceOwner)
        }
        .onChange(of: original) { merge(original) }
    }

    private func commit(_ snapshot: Snapshot) async throws {
        guard target == Target(method: method, path: path, owner: env.session.workspaceOwner) else {
            throw WorkspaceIssue("This form now belongs to another record or workspace, so nothing was saved. Review it and save again.")
        }
        // A newer read changed a value this save would write: the member reviews it first.
        let stale = fields.filter { field in
            let key = field.id
            let sent = method != .patch || !Self.same(snapshot.data[key], snapshot.baseline[key])
            return sent && !Self.same(latest[key], snapshot.baseline[key]) && !Self.same(latest[key], snapshot.data[key])
        }
        guard stale.isEmpty else {
            throw WorkspaceIssue("\(stale.map(\.label).joined(separator: ", ")) changed while you were saving, so nothing was saved. Review the newer values and save again.")
        }
        // A PATCH sends only edited fields, cleared ones as null or empty so the server doesn't keep the old value.
        let body = method == .patch ? Self.patch(snapshot, fields) : snapshot.data
        if !body.isEmpty || method != .patch { saved(try await env.api.change(method, path, body)) }
    }

    /// Fields the member edited whose record has since changed to a third value.
    private var conflicts: [WorkspaceField] {
        fields.filter { field in
            let key = field.id
            return !Self.same(latest[key], baseline[key]) && !Self.same(data[key], baseline[key]) && !Self.same(data[key], latest[key])
        }
    }

    /// Takes a newer read of the record: untouched fields follow it, edits stay, and a clash waits for the member.
    private func merge(_ newer: WorkspaceDocument) {
        latest = newer
        for key in fields.map(\.id) where !Self.same(newer[key], baseline[key]) {
            if Self.same(data[key], baseline[key]) {
                data[key] = newer[key]
                baseline[key] = newer[key]
            } else if Self.same(data[key], newer[key]) {
                baseline[key] = newer[key]
            }
        }
    }

    private func conflictSection(_ conflicts: [WorkspaceField]) -> some View {
        Section {
            ForEach(conflicts) { field in
                let key = field.id
                VStack(alignment: .leading, spacing: 8) {
                    Text(field.label).font(.subheadline.weight(.medium))
                    Text("Now saved as: \(Self.describe(latest[key], field.kind))")
                        .font(.footnote).foregroundStyle(.secondary)
                    HStack(spacing: 16) {
                        Button("Use the saved value") {
                            data[key] = latest[key]
                            baseline[key] = latest[key]
                        }
                        Button("Keep my edit") { baseline[key] = latest[key] }
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("Changed since you opened this")
        } footer: {
            Text("This record was saved elsewhere while you were editing. Choose which value to keep for each field, then save.")
        }
    }

    private static func patch(_ snapshot: Snapshot, _ fields: [WorkspaceField]) -> WorkspaceDocument {
        var body: WorkspaceDocument = [:]
        for key in fields.map(\.id) where !same(snapshot.data[key], snapshot.baseline[key]) {
            body[key] = snapshot.data[key] ?? .null
        }
        return body
    }

    /// Equal as the form shows them: absent, null, empty text, an empty list and an unset switch all read as empty.
    private static func same(_ a: WorkspaceValue?, _ b: WorkspaceValue?) -> Bool {
        shown(a) == shown(b)
    }

    private static func shown(_ value: WorkspaceValue?) -> WorkspaceValue {
        guard let value else { return .null }
        switch value {
        case .string(let text) where text.isEmpty: return .null
        case .array(let items) where items.isEmpty: return .null
        case .bool(false): return .null
        default: return value
        }
    }

    private static func describe(_ value: WorkspaceValue?, _ kind: WorkspaceField.Kind) -> String {
        if case .null = shown(value) { return "empty" }
        switch kind {
        case .secret: return "a different value"
        case .one: return "a different choice"
        case .many, .multi: return "\(value?.items.count ?? 0) selected"
        default: break
        }
        let text = value?.strings.isEmpty == false ? (value?.strings ?? []).joined(separator: ", ") : (value?.text ?? "")
        return text.isEmpty ? "a different value" : text
    }
}
